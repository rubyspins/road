# Road::Server: a plain-Ruby HTTP/1.1 keep-alive server for CRuby and Spinel native.
#
# One event loop per process, never a Thread, so Spinel links its single-threaded
# runtime. Native builds use epoll or kqueue and raw descriptors
# (lib/road/transport.rb); CRuby uses TCPSocket and IO.select. WORKERS forked
# processes share the listener.
#
#   Road::Server.from_env(App.handler).run   # BIND, PORT, WORKERS, IDLE_TIMEOUT
#
# The handler is any object with
#   respond(method, target, headers, body, out, body_path)  # append the HTTP response to out
#   file_to_send                                            # then: a file to stream, or nil
# where headers is the raw header block. Road apps pass App.handler, their router.
#
# Big bodies never sit whole in memory. A request body over SPOOL_AT bytes (1 MiB;
# env SPOOL_AT) goes to an owner-only temporary file as it arrives, and the handler gets
# its path (body ""); the file is removed after the response. A file response
# (send_file) is streamed from disk a chunk at a time after its head. Both collect
# garbage every Road::COLLECT_EVERY bytes (8 MiB). Streaming writes block this worker while the
# client reads, as every write here does, so keep a buffering proxy (nginx) in front.
#
# Limits for a public box: a head over MAX_HEAD bytes gets 431, a body over
# MAX_BODY bytes (64 KiB; the MAX_BODY env var raises it, e.g. for uploads) gets 413, and a connection idle for IDLE_TIMEOUT seconds is
# closed.
#
# SIGTERM stops the server gracefully within SHUTDOWN_TIMEOUT seconds (5): each worker stops
# accepting, closes idle keep-alive connections, sends open WebSockets a 1001 close,
# finishes requests already being handled or still arriving (and file responses being
# read), and exits 0 when none is left or the deadline passes. At the deadline, what is
# left is cancelled: an unfinished upload never reaches the app and its temporary file is
# removed, and a client that stopped reading a download gets fewer bytes than its
# Content-Length. The parent kills a worker or job still running one second after the
# deadline. A repeated SIGTERM changes nothing. A worker or jobs process whose parent
# dies stops the same way. docs/operations.md has the details.
require "socket"
require_relative "../road"
require_relative "transport"

require_relative "websocket"

class Road
  class Server
    BAD_REQUEST = "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    LENGTH_REQUIRED = "HTTP/1.1 411 Length Required\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    HEAD_TOO_LARGE = "HTTP/1.1 431 Request Header Fields Too Large\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    BODY_TOO_LARGE = "HTTP/1.1 413 Content Too Large\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    MAX_HEAD = 8192
    MAX_BODY = 65536
    BACKLOG = 1024     # the kernel caps it (somaxconn: 128 on macOS, 4096 on recent Linux)
    ACCEPT_BATCH = 256 # connections accepted per wake before serving ready sockets
    CONTENT_LENGTH = /^content-length:/i
    TRANSFER_ENCODING = /^transfer-encoding:/i
    CONNECTION_CLOSE = /^connection:[^\r\n]*close/i

    def self.content_length(headers)
      return 0 unless headers.match?(CONTENT_LENGTH)
      length = -1
      headers.split("\r\n").each do |line|
        next unless line.match?(CONTENT_LENGTH)
        return -1 unless length < 0
        digits = line[/\Acontent-length:[ \t]*(\d+)[ \t]*\z/i, 1]
        return -1 if digits.nil? || digits.bytesize > 18
        length = digits.to_i
      end
      length
    end

    def self.close_requested?(headers)
      headers.match?(CONNECTION_CLOSE)
    end

    SHUTDOWN_TIMEOUT = 5.0

    # Builds a server from BIND, PORT, WORKERS, IDLE_TIMEOUT, MAX_BODY, SPOOL_AT and
    # SHUTDOWN_TIMEOUT in ENV.
    def self.from_env(handler)
      new(handler, ENV.fetch("BIND", "127.0.0.1"), ENV.fetch("PORT", "4592").to_i,
          ENV.fetch("WORKERS", "1").to_i, ENV.fetch("IDLE_TIMEOUT", "10").to_f,
          ENV.fetch("MAX_BODY", MAX_BODY.to_s).to_i, Road::SPOOL_AT,
          ENV.fetch("SHUTDOWN_TIMEOUT", SHUTDOWN_TIMEOUT.to_s).to_f)
    end

    def initialize(handler, host, port, workers, idle_timeout = 10.0, max_body = MAX_BODY, spool_at = Road::SPOOL_AT,
                   shutdown_timeout = SHUTDOWN_TIMEOUT)
      @handler = handler
      @host = host
      @port = port
      @workers = workers
      @idle_timeout = idle_timeout
      @max_body = max_body
      @spool_at = spool_at
      @jobs = []
      @websockets = {}
      @upgrade = nil
      @spools = {} # fd => Spool, for bodies still arriving
      @file = nil  # set by drain when a response's file must be streamed next
      @shutdown_timeout = shutdown_timeout
      @stopping = false # set by SIGTERM
      @stop_at = 0.0    # the deadline, set with @stopping
      @net = nil        # the event loop's transport, woken by SIGTERM
      @parent = 0       # in a forked worker or jobs process, the parent's pid
      @inboxes = []     # Road.broadcast: one inbox per worker, when forked
      @outboxes = []
      @inbox = -1       # this worker's
      @tick_at = 0.0    # the next WebSocket tick (Connection#every), 0 when none
    end

    # Runs the block every seconds, first after that long, in one process of its own beside
    # the workers: a job may block (an HTTP call, a slow query) without holding up requests,
    # and it runs once however many workers there are. An error it raises goes to stderr and
    # the job runs again next time. Call it before run:
    #
    #   server = Road::Server.from_env(App.handler)
    #   server.every(300) { Payments.refresh_open }
    #   server.run
    #
    # The process is forked, so it shares no memory with the workers: pass results through
    # the database. Open a SQLite connection after the fork (lazily), never before it.
    def every(seconds, &block)
      @jobs << Job.new(seconds, block)
      self
    end

    # A block to run every so many seconds.
    class Job
      attr_reader :due

      def initialize(seconds, block)
        @seconds = seconds
        @block = block
        @due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      end

      def run
        @block.call
      rescue StandardError => e
        $stderr.puts "job every #{@seconds}s: #{e.message} (#{e.class})"
      ensure
        @due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @seconds
      end
    end

    # A request body on its way into a temporary file.
    class Spool
      attr_reader :path, :method, :target, :headers, :remaining

      def initialize(method, target, headers, length)
        @method = method
        @target = target
        @headers = headers
        @remaining = length
        @path = Road.temp_path("body")
        @io = Road.create_temp(@path)
        @moved = 0
      end

      # Writes what belongs to the body and returns the bytes after it.
      def feed(bytes)
        take = bytes.bytesize < @remaining ? bytes.bytesize : @remaining
        Road.write_all(@io, take == bytes.bytesize ? bytes : bytes.byteslice(0, take)) if take > 0
        @remaining -= take
        @moved = Road.collect_every(@moved + take)
        take == bytes.bytesize ? "" : bytes.byteslice(take, bytes.bytesize - take)
      end

      def close = @io.close

      def discard
        @io.close rescue nil
        File.delete(@path) if File.exist?(@path)
      end
    end

    # Serves every complete request (head plus Content-Length body) in buf, appending
    # the responses to out. Returns the bytes of an unfinished request, or nil when
    # the connection must close. It stops after a response whose file must be streamed
    # (@file), returning the bytes after it.
    def drain(fd, buf, out)
      loop do
        spool = @spools[fd]
        if spool
          buf = spool.feed(buf)
          return buf if spool.remaining > 0
          @spools.delete(fd)
          spool.close
          @handler.respond(spool.method, spool.target, spool.headers, "", out, spool.path)
          File.delete(spool.path) if File.exist?(spool.path)
          @file = @handler.file_to_send
          return nil if Server.close_requested?(spool.headers)
          return buf if @file
          next
        end
        head_end = buf.index("\r\n\r\n")
        return buf.bytesize > MAX_HEAD ? reject(out, HEAD_TOO_LARGE) : buf if head_end.nil?
        return reject(out, HEAD_TOO_LARGE) if head_end > MAX_HEAD

        line_end = buf.index("\r\n")
        request_line = buf.byteslice(0, line_end)
        headers = buf.byteslice(line_end + 2, head_end - line_end - 2) || ""
        # The body's size must be known before it is read: a chunked body (no
        # Content-Length) is refused rather than misread as the next request.
        return reject(out, LENGTH_REQUIRED) if headers.match?(TRANSFER_ENCODING)
        length = Server.content_length(headers)
        return reject(out, BAD_REQUEST) if length.negative?
        method, target, version = request_line.split(" ", 3)
        # The matched route's max_body, else MAX_BODY: decided before buffering or spooling.
        limit = target ? @handler.body_limit(method, target) : -1
        limit = @max_body if limit < 0
        return reject(out, BODY_TOO_LARGE) if length > limit

        body_start = head_end + 4
        if length > @spool_at
          return reject(out, BAD_REQUEST) if version.nil?
          @spools[fd] = Spool.new(method, target, headers, length)
          buf = buf.byteslice(body_start, buf.bytesize - body_start) || ""
          next
        end
        return buf if buf.bytesize < body_start + length
        return reject(out, BAD_REQUEST) if version.nil?

        body = buf.byteslice(body_start, length)
        buf = buf.byteslice(body_start + length, buf.bytesize)
        @handler.respond(method, target, headers, body, out, nil)
        @file = @handler.file_to_send
        @upgrade = @handler.upgrade_to if @handler.respond_to?(:upgrade_to)
        return buf if @upgrade
        return nil if Server.close_requested?(headers)
        return buf if @file
      end
    end

    # Serves what arrived on fd: drains it, writes the responses, streams any file
    # response, and drains again after it. Returns the bytes kept for later, or nil when
    # the connection must close.
    def serve_bytes(net, fd, data)
      out = +""
      rest = drain(fd, data, out)
      ok = true
      while true
        ok = net.write(fd, out) if ok && !out.empty?
        file = @file
        @file = nil
        ok = stream_file(net, fd, file) if ok && file
        break unless ok && file && rest && !rest.empty?
        out = +""
        rest = drain(fd, rest, out)
      end
      upgrade = @upgrade
      @upgrade = nil
      if ok && upgrade
        socket = WebSocket::Connection.new(net, fd, upgrade)
        @websockets[fd] = socket
        socket.open
        socket.receive(rest) if rest && !rest.empty?
        note_tick(socket)
        return socket.closed? ? nil : ""
      end
      ok ? rest : nil
    rescue StandardError => error
      raise error unless @websockets.key?(fd)

      warn "websocket: #{error.class}: #{error.message}"
      nil
    end

    # Sends the file at path a chunk at a time. False when the client went away.
    def stream_file(net, fd, path)
      source = Road::Chunks.new("", path, true) # each chunk is written before the next read
      while (chunk = source.read)
        if @stopping
          left = @stop_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return false if left <= 0
          net.write_wait = left
        end
        return false unless net.write(fd, chunk)
      end
      true
    end

    def reject(out, response)
      out << response
      nil
    end

    # Mummy-style loop: one poller watches every socket and the loop reads only the
    # ready ones, so an idle keep-alive socket costs no read attempt.
    # Wakes at least once a second to close connections idle past @idle_timeout.
    def event_loop(server)
      if RUBY_ENGINE == "spinel"
        net = Road::NativeTransport.new
      else
        net = Road::SelectTransport.new
      end
      net.listen(server)
      net.watch(@inbox) if @inbox >= 0
      @net = net
      listener = server.fileno
      bufs = {}
      seen = {}
      tick = @idle_timeout < 1.0 ? @idle_timeout : 1.0
      next_sweep = Process.clock_gettime(Process::CLOCK_MONOTONIC) + tick
      draining = false
      while true
        if @stopping
          unless draining
            draining = true
            begin_stop(net, server, bufs, seen)
            listener = -1
            tick = 0.05
          end
          break if bufs.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @stop_at
        end
        wait = tick
        if @tick_at > 0
          left = @tick_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          wait = left < 0 ? 0.0 : left if left < wait
        end
        ready = net.wait(wait)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if now >= next_sweep
          stop_gracefully if orphaned?
          sweep_idle(net, bufs, seen, now)
          next_sweep = now + tick
        end
        ready.each do |fd|
          if fd == @inbox
            read_inbox(net)
            next
          end
          if fd == listener
            # Drain the accept queue: one accept per wake lets a connection burst
            # overflow the listen backlog, and clients then see connect timeouts.
            accepted = 0
            while accepted < ACCEPT_BATCH
              client = net.accept
              break if client < 0
              bufs[client] = ""
              seen[client] = now
              accepted += 1
            end
            next
          end
          next unless bufs.key?(fd)
          seen[fd] = now
          chunk = net.read(fd)
          next if chunk == ""
          rest = nil
          if chunk
            pending = bufs[fd]
            if @websockets.key?(fd)
              rest = websocket_bytes(@websockets[fd], chunk)
            else
              rest = serve_bytes(net, fd, pending.empty? ? chunk : pending + chunk)
            end
          end
          if rest.nil? || (@stopping && rest.empty? && !@spools.key?(fd) && !@websockets.key?(fd))
            close_conn(net, bufs, seen, fd) # while stopping, a connection closes after its last response
          else
            # A transport may reuse its read buffer, and rest can be that buffer or a
            # slice of it: keep a copy.
            bufs[fd] = rest.empty? ? "" : rest.dup
          end
        end
        run_ticks(now) if @tick_at > 0 && now >= @tick_at
      end
      finish_stop(net, bufs, seen)
    end

    # Delivers the broadcasts other processes sent to this worker (Road.broadcast).
    def read_inbox(net)
      while true
        packet = net.read(@inbox)
        break if packet.nil? || packet == ""
        Road::BROADCAST.receive(packet.dup)
      end
    rescue StandardError => error
      warn "broadcast: #{error.class}: #{error.message}"
    end

    # Calls the handlers whose tick is due (Connection#every), then finds the next one.
    def run_ticks(now)
      @tick_at = 0.0
      @websockets.values.each do |socket|
        due = socket.tick_due
        next if due < 0
        if due <= now
          begin
            socket.tick(now)
          rescue StandardError => error
            warn "websocket tick: #{error.class}: #{error.message}"
          end
          due = socket.tick_due
        end
        @tick_at = due if due > 0 && (@tick_at <= 0 || due < @tick_at)
      end
    end

    # A connection may start a tick from any callback: keep the earliest due time.
    def note_tick(socket)
      due = socket.tick_due
      @tick_at = due if due > 0 && (@tick_at <= 0 || due < @tick_at)
    end

    # Stops accepting and closes what is idle: keep-alive connections with no request
    # under way, and WebSockets (after a 1001 close). Connections in the middle of a
    # request stay until it is answered or the deadline passes.
    def begin_stop(net, server, bufs, seen)
      net.unlisten
      server.close rescue nil
      net.write_wait = @shutdown_timeout
      idle = []
      bufs.each do |fd, buf|
        socket = @websockets[fd]
        socket.close(1001) if socket && !socket.closed?
        idle << fd if socket || (buf.empty? && !@spools.key?(fd))
      end
      idle.each { |fd| close_conn(net, bufs, seen, fd) }
    end

    # Closes whatever is left when the worker stops at the deadline: an unfinished upload
    # loses its temporary file and never reaches the app.
    def finish_stop(net, bufs, seen)
      bufs.keys.each { |fd| close_conn(net, bufs, seen, fd) }
    end

    def websocket_bytes(socket, chunk)
      socket.receive(chunk)
      note_tick(socket)
      socket.closed? ? nil : ""
    rescue StandardError => error
      warn "websocket: #{error.class}: #{error.message}"
      nil
    end

    def close_conn(net, bufs, seen, fd)
      socket = @websockets.delete(fd)
      spool = @spools.delete(fd)
      spool&.discard
      bufs.delete(fd)
      seen.delete(fd)
      net.close(fd)
      socket&.disconnected
    rescue StandardError => error
      warn "websocket close: #{error.class}: #{error.message}"
    end

    # Closes every client connection idle for at least @idle_timeout seconds.
    def sweep_idle(net, bufs, seen, now)
      idle = []
      seen.each do |fd, last|
        socket = @websockets[fd]
        if socket
          idle << fd if socket.expired?(now, last)
        else
          idle << fd if now - last >= @idle_timeout
        end
      end
      idle.each { |fd| close_conn(net, bufs, seen, fd) }
    end

    # Listens and runs the event loop in @workers forked processes sharing the listener.
    # A block with yield inside fork is refused by Spinel, so fork calls a method.
    # SIGTERM (systemd stop) stops gracefully and exits 0; the parent passes it on to its
    # workers and waits for them (stop_children). The parent restarts a worker that exits
    # on its own. Jobs (every) add one more process.
    def run
      server = TCPServer.new(@host, @port)
      server.listen(BACKLOG)
      $stdout.puts "listening on #{@host}:#{@port} workers=#{@workers} engine=#{RUBY_ENGINE}"
      $stdout.flush
      if @workers > 1 || !@jobs.empty?
        pids = []
        @parent = Process.pid
        @workers.times do
          inbox, outbox = Road::Bus.pair
          @inboxes << inbox
          @outboxes << outbox
        end
        @workers.times { |i| pids << fork { worker(server, i) } }
        pids << fork { work_jobs(server) } unless @jobs.empty?
        Signal.trap("TERM") { stop_children(server, pids) }
        supervise(server, pids)
      else
        worker(server, -1)
      end
    end

    # Closes the parent's copy of the listener, so new connections are refused once the
    # workers have closed theirs, passes SIGTERM on, and waits for every child until one
    # second after the deadline; a child still running then is killed. Exits 0.
    def stop_children(server, pids)
      return if @stopping
      @stopping = true
      server.close rescue nil
      pids.each { |pid| Process.kill("TERM", pid) rescue nil }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @shutdown_timeout + 1.0
      live = pids.dup
      until live.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        live = live.reject { |pid| reaped?(pid) }
        sleep 0.02 unless live.empty?
      end
      live.each do |pid|
        $stderr.puts "process #{pid} still running #{@shutdown_timeout + 1.0} s after SIGTERM; killing it"
        Process.kill("KILL", pid) rescue nil
        Process.wait(pid) rescue nil
      end
      exit 0
    end

    def reaped?(pid)
      !Process.wait(pid, Process::WNOHANG).nil?
    rescue SystemCallError
      true
    end

    # Replaces a worker that exits on its own (a crash, an OOM kill), after a one-second
    # pause so a worker that dies while starting cannot spin the parent.
    def supervise(server, pids)
      loop do
        pid, status = Process.wait2
        i = pids.index(pid)
        next if i.nil?
        how = status.exitstatus.nil? ? "on a signal" : "with status #{status.exitstatus}"
        $stderr.puts "worker #{pid} exited #{how}; starting another"
        sleep 1
        pids[i] = i < @workers ? fork { worker(server, i) } : fork { work_jobs(server) }
      end
    end

    # The jobs process: runs whatever is due, then sleeps until the next one is. At SIGTERM
    # a job already running finishes (the parent kills it one second after the deadline),
    # and no other starts.
    def work_jobs(server)
      Signal.trap("TERM") { @stopping = true }
      @handler.reset_after_fork if @handler.is_a?(Road::Router)
      Road::BROADCAST.join(@outboxes, -1)
      server.close # only the workers accept
      until @stopping
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @jobs.each { |job| job.run if job.due <= now && !@stopping }
        due = @jobs.map { |job| job.due }.min
        while !@stopping && (wait = due - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
          sleep(wait < 0.05 ? wait : 0.05)
          @stopping = true if orphaned?
        end
      end
    end

    # A worker: the event loop until it has stopped. index is its place among the forked
    # workers (its broadcast inbox), -1 when the server runs in one process.
    def worker(server, index)
      Signal.trap("TERM") { stop_gracefully }
      if index >= 0
        @handler.reset_after_fork if @handler.is_a?(Road::Router)
        @inbox = @inboxes[index]
        Road::BROADCAST.join(@outboxes, index)
      end
      event_loop(server)
    end

    # True in a forked process whose parent has died (SIGKILL, an OOM kill): it would
    # otherwise keep serving on the port with no one to stop it. It then stops as at
    # SIGTERM. Checked once a tick (at most a second) in workers, every 50 ms in jobs.
    def orphaned?
      @parent != 0 && Process.ppid != @parent
    end

    # A repeated SIGTERM changes nothing: systemd's default KillMode=control-group sends one
    # to every process of the unit, and the parent passes on another.
    def stop_gracefully
      return if @stopping
      @stop_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @shutdown_timeout
      @stopping = true
      @net&.wake(@stop_at)
    end
  end
end
