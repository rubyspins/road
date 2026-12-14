# frozen_string_literal: true

require "digest/sha1"
require_relative "transport"

class Road
  module WebSocket
    MAX_MESSAGE = 4 * 1024 * 1024
    GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    def self.accept(request)
      return nil unless request.method == "GET" && request.header("upgrade").to_s.downcase == "websocket"
      connection = request.header("connection").to_s.downcase.split(",").map(&:strip)
      return nil unless connection.include?("upgrade") && request.header("sec-websocket-version") == "13"

      key = request.header("sec-websocket-key").to_s
      return nil unless key.match?(/\A[A-Za-z0-9+\/]{22}==\z/) && key.unpack1("m0").bytesize == 16

      [Digest::SHA1.digest(key + GUID)].pack("m0") # base64 without the base64 gem
    rescue ArgumentError
      nil
    end

    class Connection
      def initialize(transport, fd, handler)
        @transport = transport
        @fd = fd
        @handler = handler
        @pending = "".b
        @message = "".b
        @fragment = 0
        @closed = false
        @pinged_after = -1.0
        @tick_every = 0.0
        @tick_due = 0.0
      end

      def open = @handler.opened(self)
      def closed? = @closed

      def disconnected
        Road::BROADCAST.forget(self)
        @handler.closed(self)
      end

      # Receive every Road.broadcast(channel, message) on this connection, from any
      # worker process, as a text frame.
      def subscribe(channel)
        Road::BROADCAST.subscribe(channel, self)
        self
      end

      def unsubscribe(channel)
        Road::BROADCAST.unsubscribe(channel, self)
        self
      end

      # Calls the handler's tick(connection) every seconds (at least 0.05), first after
      # that long, until the connection closes. every(0) stops it.
      def every(seconds)
        @tick_every = seconds <= 0 ? 0.0 : (seconds < 0.05 ? 0.05 : seconds.to_f)
        @tick_due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @tick_every
        self
      end

      # The monotonic time of the next tick, or -1.0 when none is due.
      def tick_due = @tick_every > 0 && !@closed ? @tick_due : -1.0

      def tick(now)
        @tick_due = now + @tick_every
        @handler.tick(self)
      end
      def send_binary(message) = send_frame(2, message)
      def send_text(message) = send_frame(1, message)
      # A delayed sweep still sends the ping. Receiving any data starts a new idle period.
      def expired?(now, last_read)
        return true if @closed || now - last_read >= 60

        if now - last_read >= 30 && @pinged_after != last_read
          @pinged_after = last_read
          send_frame(9, "")
        end
        @closed
      end

      def receive(chunk)
        @pending << chunk.b
        until @closed || @pending.bytesize < 2
          consumed = read_frame
          break if consumed.zero?
          @pending = @pending.byteslice(consumed..)
        end
      end

      def close(code)
        send_frame(8, [code].pack("n"))
        @closed = true
      end

      private

      def read_frame
        first = @pending.getbyte(0)
        second = @pending.getbyte(1)
        final = (first & 128) != 0
        opcode = first & 15
        length = second & 127
        offset = 2

        return refuse(1002) if (first & 112) != 0 || (second & 128).zero?
        return refuse(1002) unless [0, 1, 2, 8, 9, 10].include?(opcode)
        return refuse(1002) if opcode >= 8 && (!final || length > 125)

        if length >= 126
          width = length == 126 ? 2 : 8
          return 0 if @pending.bytesize < offset + width
          size = 0
          width.times do |index|
            size = (size << 8) | @pending.getbyte(offset + index)
            return refuse(1009) if size > MAX_MESSAGE
          end
          return refuse(1002) if size < (width == 2 ? 126 : 65_536)

          length = size
          offset += width
        end

        end_at = offset + 4 + length
        return 0 if @pending.bytesize < end_at
        payload = "".b
        length.times do |index|
          payload << (@pending.getbyte(offset + 4 + index) ^ @pending.getbyte(offset + (index & 3)))
        end
        handle_frame(opcode, final, payload)
        end_at
      end

      def handle_frame(opcode, final, payload)
        case opcode
        when 8
          return refuse(1002) if payload.bytesize == 1
          if payload.bytesize >= 2
            code = payload.unpack1("n")
            valid = (code >= 1000 && code <= 1014 && ![1004, 1005, 1006].include?(code)) || code.between?(3000, 4999)
            return refuse(1002) unless valid
            return refuse(1007) unless payload.byteslice(2..).force_encoding(Encoding::UTF_8).valid_encoding?
          end
          send_frame(8, payload)
          @closed = true
        when 9
          send_frame(10, payload)
        when 10
          nil
        else
          data_frame(opcode, final, payload)
        end
      end

      def data_frame(opcode, final, payload)
        if opcode.zero?
          return refuse(1002) if @fragment.zero?
        else
          return refuse(1002) unless @fragment.zero?
          @fragment = opcode
        end
        return refuse(1009) if @message.bytesize + payload.bytesize > MAX_MESSAGE

        @message << payload
        return unless final

        if @fragment == 1
          @message.force_encoding(Encoding::UTF_8)
          return refuse(1007) unless @message.valid_encoding?
        end
        @handler.received(self, @message)
        @message = "".b
        @fragment = 0
      end

      def refuse(code)
        close(code)
        0
      end

      def send_frame(opcode, message)
        return false if @closed

        length = message.bytesize
        prefix = 128 | opcode
        header = if length < 126
                   [prefix, length].pack("CC")
                 elsif length < 65_536
                   [prefix, 126, length].pack("CCn")
                 else
                   [prefix, 127, 0, length].pack("CCNN")
                 end
        written = @transport.write(@fd, header + message.b)
        @closed = true unless written
        written
      end
    end
  end

  if RUBY_ENGINE != "spinel"
    module WebSocket
      # The Connection's transport over a hijacked Rack socket. Writes are serialized:
      # the reader thread (pongs, ticks) and request threads (Road.broadcast) share it.
      class RackTransport
        def initialize(io)
          @io = io
          @lock = Mutex.new
        end

        def write(_fd, str)
          @lock.synchronize { @io.write(str) }
          true
        rescue SystemCallError, IOError
          false
        end
      end

      UNSUPPORTED = "This server cannot hand the socket over (no rack.hijack). Run the app under " \
                    "Puma, or under Road::Server natively."

      # Upgrades a Rack request whose route called websocket(handler): takes the socket
      # (full rack.hijack, as Puma offers), writes the 101 and runs the connection on a
      # thread of its own: reads, pings after 30 s idle, closes at 60 s, and calls the
      # handler's tick on schedule (Connection#every). Road.broadcast reaches sockets in
      # this process only; Puma workers are separate processes, so state shared between
      # them needs every(seconds) polling or the native server.
      def self.rack(env, res)
        hijack = env["rack.hijack"]
        unless hijack
          warn "road: websocket refused with 501: #{UNSUPPORTED}"
          return [501, {"content-type" => "text/plain"}, [UNSUPPORTED + "\n"]]
        end
        io = hijack.call
        io = env["rack.hijack_io"] unless io.respond_to?(:write)
        begin
          res.headers.delete("content-length")
          io.write(res.write_to(+""))
          Thread.new { serve(io, res.upgrade) }
        rescue StandardError
          io.close rescue nil
          raise
        end
        [-1, {}, []]
      end

      def self.serve(io, handler)
        socket = Connection.new(RackTransport.new(io), 0, handler)
        socket.open
        last_read = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        until socket.closed?
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          due = socket.tick_due
          wait = 1.0
          wait = [[due - now, 0.0].max, wait].min if due > 0
          if IO.select([io], nil, nil, wait)
            chunk = io.read_nonblock(16_384, exception: false)
            break if chunk.nil?
            next if chunk == :wait_readable
            last_read = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            socket.receive(chunk)
          end
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          due = socket.tick_due
          socket.tick(now) if due > 0 && due <= now
          break if socket.expired?(now, last_read)
        end
      rescue StandardError => error
        warn "websocket: #{error.class}: #{error.message}"
      ensure
        io.close rescue nil
        socket&.disconnected
      end
    end
  end

  # Road.broadcast's registry in one process: channel => subscribed connections, plus
  # the outboxes of every worker's inbox when the server runs forked workers.
  class Broadcast
    def initialize
      @lock = Mutex.new if RUBY_ENGINE != "spinel"
      @channels = {}
      @outboxes = []
      @own = -1
      @dropped = 0
    end

    # Set by Road::Server in each forked process: every worker's outbox, and which one
    # is this process's own (-1 in the jobs process).
    def join(outboxes, own)
      @outboxes = outboxes
      @own = own
    end

    # Rack callbacks and request threads share this registry. Take snapshots
    # under the lock, but never hold it across a write to a client.
    def subscribe(channel, connection)
      if RUBY_ENGINE == "spinel"
        add_subscriber(channel, connection)
      else
        @lock.synchronize { add_subscriber(channel, connection) }
      end
    end

    def add_subscriber(channel, connection)
      list = @channels[channel]
      if list.nil?
        list = []
        @channels[channel] = list
      end
      list << connection unless list.include?(connection)
    end

    def unsubscribe(channel, connection)
      if RUBY_ENGINE == "spinel"
        remove_subscriber(channel, connection)
      else
        @lock.synchronize { remove_subscriber(channel, connection) }
      end
    end

    def remove_subscriber(channel, connection)
      list = @channels[channel]
      return if list.nil?
      list.delete(connection)
      @channels.delete(channel) if list.empty?
    end

    def forget(connection)
      if RUBY_ENGINE == "spinel"
        @channels.keys.each { |channel| remove_subscriber(channel, connection) }
      else
        @lock.synchronize { @channels.keys.each { |channel| remove_subscriber(channel, connection) } }
      end
    end

    def deliver(channel, message)
      list = if RUBY_ENGINE == "spinel"
               @channels[channel]&.dup
             else
               @lock.synchronize { @channels[channel]&.dup }
             end
      return 0 if list.nil?
      sent = 0
      list.each do |connection|
        next if connection.closed?
        sent += 1 if connection.send_text(message)
      end
      sent
    end

    # Delivers here and sends to every other worker. A message that cannot be queued for
    # a worker (its inbox is full) is dropped for that worker and counted in dropped.
    def publish(channel, message)
      raise ArgumentError, "broadcast channel must not contain a newline" if channel.include?("\n")
      packet = channel.b + "\n" + message.b
      raise ArgumentError, "broadcast over #{Road::Bus::MAX} bytes" if packet.bytesize > Road::Bus::MAX
      @outboxes.each_with_index do |fd, index|
        next if index == @own
        @dropped += 1 unless Road::Bus.send(fd, packet)
      end
      deliver(channel, message.dup.force_encoding(Encoding::UTF_8))
    end

    # A packet that arrived on this worker's inbox.
    def receive(packet)
      cut = packet.index("\n")
      return 0 if cut.nil?
      channel = packet.byteslice(0, cut).force_encoding(Encoding::UTF_8)
      message = packet.byteslice(cut + 1, packet.bytesize - cut - 1).force_encoding(Encoding::UTF_8)
      deliver(channel, message)
    end

    def dropped = @dropped
  end

  BROADCAST = Broadcast.new

  # Sends message as a text frame to every WebSocket subscribed to channel
  # (connection.subscribe), in every worker process of this Road::Server and from its
  # jobs process. Up to Road::Bus::MAX bytes (channel and message); send an id and let
  # the sockets read the rest when it is bigger. Returns the subscribers reached in this
  # process. Without a Road::Server (Rack, tests) it reaches this process only.
  def self.broadcast(channel, message) = BROADCAST.publish(channel, message)

  def self.websocket(handler)
    accept = WebSocket.accept(req)
    halt(400, { error: "websocket_required" }) unless accept
    res.status = 101
    res["upgrade"] = "websocket"
    res["connection"] = "Upgrade"
    res["sec-websocket-accept"] = accept
    res.upgrade = handler
    nil
  end
end
