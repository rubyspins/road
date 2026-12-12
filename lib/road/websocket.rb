# frozen_string_literal: true

require "digest/sha1"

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
      end

      def open = @handler.opened(self)
      def closed? = @closed
      def disconnected = @handler.closed(self)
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
