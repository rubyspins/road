# Road.broadcast across forked workers and Connection#every (probes/broadcast_check.rb).
require_relative '../lib/road/server'

class RoomSocket
  def opened(socket)
    socket.subscribe('room')
    socket.send_text("worker #{Process.pid}")
  end

  def received(_socket, _data) = nil
  def closed(_socket) = nil
  def tick(_socket) = nil
end

class TickSocket
  def initialize
    @count = 0
  end

  def opened(socket)
    socket.every(0.1)
  end

  def received(_socket, _data) = nil
  def closed(_socket) = nil

  def tick(socket)
    @count += 1
    socket.send_text("tick #{@count}")
    socket.every(0) if @count == 3
  end
end

class BroadcastApp < Road
  get('/up') { { ok: true } }
  get('/room') { websocket(RoomSocket.new) }
  get('/ticks') { websocket(TickSocket.new) }
  post('/say') { { reached_here: Road.broadcast('room', query['text'].to_s) } }
  get('/too_big') do
    Road.broadcast('room', 'x' * 3000)
    { sent: true }
  rescue ArgumentError => e
    { refused: e.message }
  end
end

# The jobs process is never one of the workers, so its broadcast always crosses
# processes: the check asks for one by creating TRIGGER.
TRIGGER = ENV.fetch("TRIGGER", "build/broadcast-trigger")
server = Road::Server.from_env(BroadcastApp.handler)
server.every(0.05) do
  if File.exist?(TRIGGER)
    File.delete(TRIGGER)
    Road.broadcast('room', 'from the jobs process')
  end
end
server.run
