# Runs probes/broadcast.rb with two workers and a jobs process. One HTTP request
# broadcasts and every socket hears it; then the jobs process (always another process)
# broadcasts and every socket hears that too. Which worker accepts a socket is up to the
# kernel, so the check does not depend on it. A ticking socket counts to three and stops.
require "socket"
require "timeout"

port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
trigger = File.expand_path("build/broadcast-trigger-#{Process.pid}")
File.delete(trigger) if File.exist?(trigger)
pid = Process.spawn({ "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "2", "TRIGGER" => trigger },
                    *ARGV, out: File::NULL)
sockets = []

def connect(port)
  Timeout.timeout(5) do
    loop do
      begin
        break TCPSocket.new("127.0.0.1", port)
      rescue Errno::ECONNREFUSED
        sleep 0.025
      end
    end
  end
end

def upgrade(sock, path)
  sock.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" \
             "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" \
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
  status = sock.gets
  nil while (line = sock.gets) && line != "\r\n"
  raise "no upgrade: #{status.inspect}" unless status.start_with?("HTTP/1.1 101")
end

def text(sock)
  opcode, length = sock.read(2).unpack("CC")
  length = sock.read(2).unpack1("n") if length == 126
  payload = sock.read(length)
  opcode == 129 ? payload : text(sock)
end

def http(port, line)
  s = TCPSocket.new("127.0.0.1", port)
  s.write("#{line} HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  s.read.split("\r\n\r\n", 2).last
ensure
  s&.close
end

begin
  Timeout.timeout(20) do
    8.times do
      sock = connect(port)
      upgrade(sock, "/room")
      text(sock) # "worker <pid>"
      sockets << sock
    end
    puts "#{sockets.size} sockets open"
    reached = http(port, "POST /say?text=hello")
    puts "broadcast answered #{reached =~ /"reached_here":\d+/ ? "with a count" : reached}"
    heard = sockets.count { |sock| text(sock) == "hello" }
    puts "#{heard == sockets.size ? "every" : "only #{heard} of"} socket heard it"
    File.write(trigger, "")
    heard = sockets.count { |sock| text(sock) == "from the jobs process" }
    puts "from the jobs process: #{heard == sockets.size ? "every" : "only #{heard} of"} socket heard it"
    puts http(port, "GET /too_big")

    ticker = connect(port)
    upgrade(ticker, "/ticks")
    3.times { puts text(ticker) }
    quiet = IO.select([ticker], nil, nil, 0.5).nil?
    puts quiet ? "ticks stopped" : "ticks kept going"
    ticker.close
  end
ensure
  sockets.each(&:close)
  Process.kill("TERM", pid)
  Process.wait(pid)
end
