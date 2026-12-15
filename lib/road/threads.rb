# Opt-in thread pool and native thread-safe request isolation for Road and Road::Server.
#
# Requiring this file links Spinel's threaded runtime so Road::Server can serve fast
# requests while other requests wait on I/O, queries, sleeps, or password hashes:
#
#   require "road"
#   require "road/server"
#   require "road/threads"
#   Road::Server.from_env(App.handler).run   # THREADS=8 QUEUE_LIMIT=128
#
# Apps that do not require "road/threads" keep Spinel's single-threaded runtime with
# zero overhead. With THREADS=N (N > 0), the event loop keeps every socket and hands
# complete requests to a bounded pool of N threads; results return over a wake-up pipe
# and are written non-blockingly in strict pipelined order per connection. When the
# pool's queue is full, new requests answer 503 Service Unavailable immediately.
#
# Each thread gets its own Road::Context (sessions, params, cookies, observers) and its
# own Road::SQLiteSessions connection. App code using Road::SQLite or Spinoff directly
# should open one connection per thread (Spinoff connections belong to one thread).
require_relative "../road"
require_relative "server"

class Road
  THREAD_TEMP_LOCK = Mutex.new

  def self.next_temp_id
    THREAD_TEMP_LOCK.synchronize { TEMP_SEQ[0] += 1 }
  end

  class Router
    def serve(method, path, query, head, body, out, body_path = nil)
      reentered = !@observer.nil? && Road.observing?
      req = Request.new.reset(method, path, query, head, body, nil, body_path)
      res = dispatch(req, Response.new)
      res.write_to(out, method == "HEAD")
      unless reentered
        @upgrade_to = res.status == 101 ? res.upgrade : nil
        file = res.file_path
        @file_to_send = method == "HEAD" || NO_BODY.include?(res.status) ? nil : file
      end
      req.cleanup
      out
    end
  end

  if RUBY_ENGINE == "spinel"
    def self.thread_id = Thread.current.object_id

    class Lock
      INIT_LOCK = Mutex.new

      def initialize
        @mutex = Mutex.new
      end

      def synchronize
        m = @mutex
        m = INIT_LOCK.synchronize { @mutex ||= Mutex.new } if m.nil?
        m.synchronize { yield }
      end
    end

    class ThreadContext
      def current = Thread.current[:road_context] || @shared
    end

    def self.dispatching? = !Thread.current[:road_context].nil?
    def self.observing? = Thread.current[:road_observing] == true

    def self.set_observing(value)
      Thread.current[:road_observing] = value ? true : nil
    end

    class Router
      private

      def dispatch(req, res)
        local = Thread.current
        outer = local[:road_context]
        ctx = Context.new
        ctx.outer = outer
        local[:road_context] = ctx
        begin
          run(req, res)
        ensure
          local[:road_context] = outer
        end
      end

      def run_observed(sink, ctx, req, res, node, route, values, store)
        prev_observer = ctx.observer
        prev_router = ctx.observer_router
        prev_outcome = ctx.request_outcome
        nested = enclosing_observer?(ctx, sink)
        ctx.observer = sink
        ctx.observer_router = self
        ctx.request_outcome = "ok"
        if nested
          notify_phase_start(sink, "nested_request")
        else
          notify_request_start(sink, req.method, route ? route.pattern : "(unmatched)")
        end
        begin
          wrapped(0, req, res, node, route, values)
          if ctx.session && res.status < 500
            protect(req, res) do
              observe_phase(sink, "session.save") { store.save_session(ctx) }
            end
          end
        rescue Exception
          ctx.request_outcome = "error"
          raise
        ensure
          outcome = res.status >= 500 ? "error" : ctx.request_outcome
          if nested
            notify_phase_finish(sink, outcome)
          else
            notify_request_finish(sink, res.status, outcome)
          end
          ctx.observer = prev_observer
          ctx.observer_router = prev_router
          ctx.request_outcome = prev_outcome
        end
      end
    end
  end

  class Server
    def self.threaded_supported? = true

    class WorkItem
      attr_reader :fd, :conn_id, :req

      def initialize(fd, conn_id, req)
        @fd = fd
        @conn_id = conn_id
        @req = req
      end
    end

    class DoneItem
      attr_reader :fd, :conn_id, :out, :file_to_send, :upgrade_to, :close_conn

      def initialize(fd, conn_id, out, file_to_send, upgrade_to, close_conn)
        @fd = fd
        @conn_id = conn_id
        @out = out
        @file_to_send = file_to_send
        @upgrade_to = upgrade_to
        @close_conn = close_conn
      end
    end

    class PendingFrame
      attr_reader :fd, :conn_id, :bytes

      def initialize(fd, conn_id, bytes)
        @fd = fd
        @conn_id = conn_id
        @bytes = bytes
      end
    end

    # Keeps WebSocket writes (including Road.broadcast from pool threads) on the event loop.
    class ThreadedWriter
      def initialize(server, net, done_lock, ws_writes, wake_w, loop_thread, conn_id)
        @server = server
        @net = net
        @done_lock = done_lock
        @ws_writes = ws_writes
        @wake_w = wake_w
        @loop_thread = loop_thread
        @conn_id = conn_id
      end

      def write(fd, str)
        return true if str.empty?
        if Thread.current.equal?(@loop_thread)
          @server.write_nonblock(@net, fd, str)
        else
          should_wake = @done_lock.synchronize do
            was_empty = @ws_writes.empty?
            @ws_writes << PendingFrame.new(fd, @conn_id, str)
            was_empty
          end
          Road::WakePipe.wake(@wake_w) if should_wake
          true
        end
      end
    end

    def wake_loop
      w = @wake_w
      Road::WakePipe.wake(w) if w && w >= 0
    end

    def threaded_event_loop(server)
      net = RUBY_ENGINE == "spinel" ? Road::NativeTransport.new : Road::SelectTransport.new
      net.listen(server)
      net.watch(@inbox) if @inbox >= 0
      wake_r, wake_w = Road::WakePipe.open
      @wake_w = wake_w
      net.watch(wake_r)
      @net = net
      listener = server.fileno
      loop_thread = Thread.current
      bufs = {}
      seen = {}
      conns = {}
      next_id = 0
      in_flight = {}
      pending = [0] # exact count of requests running in pool threads + queued in work_q
      capacity = @threads + @queue_limit
      work_q = Queue.new
      done_lock = Mutex.new
      done = []
      ws_writes = []
      pool = Array.new(@threads) { Thread.new { pool_worker(work_q, done_lock, done, wake_w) } }
      tick = @idle_timeout < 1.0 ? @idle_timeout : 1.0
      next_sweep = Process.clock_gettime(Process::CLOCK_MONOTONIC) + tick
      draining = false
      while true
        if @stopping
          unless draining
            draining = true
            begin_stop_threaded(net, server, bufs, seen, conns, in_flight)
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
          sweep_idle_threaded(net, bufs, seen, conns, in_flight, now)
          next_sweep = now + tick
        end
        writable = net.writable
        unless writable.empty?
          writable.each { |fd| flush_writer_threaded(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now) }
        end
        ready.each do |fd|
          if fd == wake_r
            Road::WakePipe.drain(wake_r)
            drain_ws_writes(net, bufs, seen, conns, done_lock, ws_writes)
            drain_done(net, bufs, seen, conns, in_flight, pending, capacity, work_q, done_lock, done, ws_writes, wake_w, loop_thread, now)
            next
          end
          if fd == @inbox
            read_inbox(net)
            next
          end
          if fd == listener
            accepted = 0
            while accepted < ACCEPT_BATCH
              client = net.accept
              break if client < 0
              next_id += 1
              bufs[client] = ""
              seen[client] = now
              conns[client] = next_id
              accepted += 1
            end
            next
          end
          next unless bufs.key?(fd)
          seen[fd] = now
          chunk = net.read(fd)
          next if chunk == ""
          if chunk.nil?
            close_threaded_conn(net, bufs, seen, conns, fd)
            next
          end
          if @websockets.key?(fd)
            rest = websocket_bytes(@websockets[fd], chunk)
            close_threaded_conn(net, bufs, seen, conns, fd) if rest.nil?
            next
          end
          cur = bufs[fd]
          data = cur.empty? ? chunk : cur + chunk
          if in_flight.key?(fd) || @writers.key?(fd)
            # Keep pipelined bytes in bufs[fd] until the active request/response finishes.
            bufs[fd] = data.dup
          else
            submit_next(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, data, now)
          end
        end
        run_ticks(now) if @tick_at > 0 && now >= @tick_at
      end
      finish_stop_threaded(net, bufs, seen, conns, pending, work_q, pool, wake_r, wake_w)
    end

    private

    def pool_worker(work_q, done_lock, done, wake_w)
      while (job = work_q.pop)
        req = job.req
        out = nil
        file = nil
        upgrade = nil
        begin
          if @handler.is_a?(Road::Router)
            res = @handler.respond_isolated(req.method, req.target, req.headers, req.body, req.body_path)
            out = res.out
            file = res.file_to_send
            upgrade = res.upgrade_to
          else
            out = +""
            @handler.respond(req.method, req.target, req.headers, req.body, out, req.body_path)
            file = @handler.file_to_send
            upgrade = @handler.upgrade_to if @handler.respond_to?(:upgrade_to)
          end
        rescue StandardError => e
          warn "road thread worker: #{e.class}: #{e.message}"
          out = "HTTP/1.1 500 Internal Server Error\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
          file = nil
          upgrade = nil
        ensure
          File.delete(req.body_path) if req.body_path && File.exist?(req.body_path)
        end
        item = DoneItem.new(job.fd, job.conn_id, out, file, upgrade, req.close_conn)
        should_wake = done_lock.synchronize do
          was_empty = done.empty?
          done << item
          was_empty
        end
        Road::WakePipe.wake(wake_w) if should_wake
      end
    end

    # Parses at most one complete request from data and submits it to the thread pool,
    # keeping any pipelined trailing bytes in bufs[fd] so responses stay strictly ordered.
    def submit_next(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, data, now)
      err_out = +""
      rest = parse_one(fd, data, err_out)
      req = @parsed
      if req.nil?
        if rest.nil?
          ok = write_response(net, fd, err_out, nil, true, now)
          close_threaded_conn(net, bufs, seen, conns, fd) if !ok || !@writers.key?(fd)
          bufs[fd] = "" if bufs.key?(fd)
        else
          bufs[fd] = rest.empty? ? "" : rest.dup
        end
        return
      end
      @parsed = nil
      if pending[0] >= capacity
        File.delete(req.body_path) if req.body_path && File.exist?(req.body_path)
        ok = write_response(net, fd, SERVICE_UNAVAILABLE, nil, true, now)
        close_threaded_conn(net, bufs, seen, conns, fd) if !ok || !@writers.key?(fd)
        bufs[fd] = "" if bufs.key?(fd)
        return
      end
      cid = conns[fd]
      pending[0] += 1
      in_flight[fd] = cid
      bufs[fd] = rest.empty? ? "" : rest.dup
      work_q << WorkItem.new(fd, cid, req)
    end

    def drain_ws_writes(net, bufs, seen, conns, done_lock, ws_writes)
      frames = done_lock.synchronize do
        next nil if ws_writes.empty?
        batch = ws_writes.dup
        ws_writes.clear
        batch
      end
      return if frames.nil?
      frames.each do |frame|
        fd = frame.fd
        next unless conns[fd] == frame.conn_id
        close_threaded_conn(net, bufs, seen, conns, fd) unless write_nonblock(net, fd, frame.bytes)
      end
    end

    def drain_done(net, bufs, seen, conns, in_flight, pending, capacity, work_q, done_lock, done, ws_writes, wake_w, loop_thread, now)
      items = done_lock.synchronize do
        next nil if done.empty?
        batch = done.dup
        done.clear
        batch
      end
      return if items.nil?
      items.each do |item|
        pending[0] -= 1
        fd = item.fd
        in_flight.delete(fd) if in_flight[fd] == item.conn_id
        next unless conns[fd] == item.conn_id
        seen[fd] = now
        ok = write_response(net, fd, item.out, item.file_to_send, item.close_conn, now)
        unless ok
          close_threaded_conn(net, bufs, seen, conns, fd)
          next
        end
        upgrade = item.upgrade_to
        if upgrade && !@writers.key?(fd)
          writer = ThreadedWriter.new(self, net, done_lock, ws_writes, wake_w, loop_thread, item.conn_id)
          socket = WebSocket::Connection.new(writer, fd, upgrade)
          @websockets[fd] = socket
          rest = bufs[fd]
          bufs[fd] = ""
          begin
            socket.open
            socket.receive(rest) if rest && !rest.empty?
            note_tick(socket)
          rescue StandardError => error
            warn "websocket: #{error.class}: #{error.message}"
            close_threaded_conn(net, bufs, seen, conns, fd)
            next
          end
          close_threaded_conn(net, bufs, seen, conns, fd) if socket.closed?
          next
        end
        next if @writers.key?(fd)
        if item.close_conn
          close_threaded_conn(net, bufs, seen, conns, fd)
          next
        end
        advance_conn(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now)
      end
    end

    def advance_conn(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now)
      cur = bufs[fd]
      if cur && !cur.empty?
        submit_next(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, cur, now)
      elsif @stopping && !@spools.key?(fd) && !@writers.key?(fd) && !in_flight.key?(fd) && !@websockets.key?(fd)
        close_threaded_conn(net, bufs, seen, conns, fd)
      end
    end

    def flush_writer_threaded(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now)
      writer = @writers[fd]
      return unless writer
      state = writer.flush(net, fd, now)
      if state == :closed
        close_threaded_conn(net, bufs, seen, conns, fd)
        return
      end
      seen[fd] = writer.since if seen.key?(fd) && writer.since > seen[fd]
      return if state == :more
      @writers.delete(fd)
      net.unwatch_write(fd)
      if writer.close_after
        close_threaded_conn(net, bufs, seen, conns, fd)
        return
      end
      socket = @websockets[fd]
      if socket
        close_threaded_conn(net, bufs, seen, conns, fd) if socket.closed?
        return
      end
      advance_conn(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now) unless in_flight.key?(fd)
    end

    def begin_stop_threaded(net, server, bufs, seen, conns, in_flight)
      net.unlisten
      server.close rescue nil
      net.write_wait = @shutdown_timeout
      idle = []
      bufs.each do |fd, buf|
        socket = @websockets[fd]
        socket.close(1001) if socket && !socket.closed?
        idle << fd if socket || (buf.empty? && !@spools.key?(fd) && !@writers.key?(fd) && !in_flight.key?(fd))
      end
      idle.each { |fd| close_threaded_conn(net, bufs, seen, conns, fd) }
    end

    def finish_stop_threaded(net, bufs, seen, conns, pending, work_q, pool, wake_r, wake_w)
      @wake_w = -1
      work_q.close
      bufs.keys.each { |fd| close_threaded_conn(net, bufs, seen, conns, fd) }
      pool.each(&:join) if pending[0] == 0
      Road::WakePipe.close(wake_r, wake_w)
    end

    def sweep_idle_threaded(net, bufs, seen, conns, in_flight, now)
      idle = []
      seen.each do |fd, last|
        next if in_flight.key?(fd)
        writer = @writers[fd]
        if writer && now - writer.since >= WRITE_STALL
          idle << fd
          next
        end
        socket = @websockets[fd]
        if socket
          idle << fd if socket.expired?(now, last)
        else
          idle << fd if now - last >= @idle_timeout
        end
      end
      idle.each { |fd| close_threaded_conn(net, bufs, seen, conns, fd) }
    end

    def close_threaded_conn(net, bufs, seen, conns, fd)
      conns.delete(fd)
      close_conn(net, bufs, seen, fd)
    end
  end
end
