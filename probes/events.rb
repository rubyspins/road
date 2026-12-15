# Server-Sent Events parity app (probes/events_check.rb).
require_relative "../lib/road/server"
require_relative "../lib/road/session"
require_relative "../lib/road/conditional_get"

SECRET = "0123456789abcdef0123456789abcdef"
TRIGGER = ENV.fetch("TRIGGER", "build/events-trigger")
CLOSE_LOG = ENV.fetch("CLOSE_LOG", "")

class EventsApp < Road
  sessions secret: SECRET

  STATS = {
    "etag_opens" => 0,
    "tracked_closes" => 0,
    "error_closes" => 0
  }

  after do
    set_header "x-after", "sse"
  end

  get "/up" do
    { ok: true }
  end

  get "/stats" do
    STATS
  end

  get "/session-check" do
    { seen: session["seen"].to_s }
  end

  get "/orders" do
    session["seen"] = "1"
    events(keep_alive: 0) do |socket|
      socket.retry(2500)
      socket.comment("hello")
      if socket.last_event_id == "42"
        socket.send_event("replayed", event: "replay", id: "43")
      else
        socket.send_event("line1\nline2", event: "ready", id: "1")
      end
      socket.subscribe("orders")
      socket.on_close do |_s|
        File.open(CLOSE_LOG, "a") { |f| f.puts("closed") } unless CLOSE_LOG.empty?
      end
    end
  end

  post "/broadcast" do
    ev = query["event"]
    ev = nil if ev.nil? || ev.empty?
    ev_id = query["id"]
    ev_id = nil if ev_id.nil? || ev_id.empty?
    { reached_here: Road.broadcast("orders", query["data"].to_s, event: ev, id: ev_id) }
  end

  get "/once" do
    events(keep_alive: 0) do |socket|
      socket.send_event("one-shot", event: "done", id: "9")
      socket.close
    end
  end

  get "/keepalive" do
    events(keep_alive: 0.12) do |socket|
      socket.send_event("connected")
    end
  end

  get "/ticks" do
    events(keep_alive: 0) do |socket|
      n = 0
      socket.every(0.08) do |s|
        n += 1
        s.send_event("tick #{n}", event: "tick", id: n.to_s)
        s.close if n == 3
      end
    end
  end

  get "/etag" do
    etag "ev-1"
    events(keep_alive: 0) do |socket|
      STATS["etag_opens"] += 1
      socket.send_event("fresh")
      socket.close
    end
  end

  get "/boom" do
    events(keep_alive: 0) do |socket|
      socket.on_close { |_s| STATS["error_closes"] += 1 }
      socket.send_event("before-boom")
      raise "sse boom"
    end
  end

  get "/tracked" do
    events(keep_alive: 0) do |socket|
      socket.subscribe("tracked")
      socket.send_event("ready")
      socket.on_close { |_s| STATS["tracked_closes"] += 1 }
    end
  end

  post "/ping-tracked" do
    { reached: Road.broadcast("tracked", "ping") }
  end

  get "/validate" do
    results = []
    begin
      Road::Events.format_event("ok", event: "bad\nname")
    rescue ArgumentError
      results << "bad_event"
    end
    begin
      Road::Events.format_event("ok", id: "bad\0id")
    rescue ArgumentError
      results << "bad_id"
    end
    begin
      Road::Events.format_retry(-1)
    rescue ArgumentError
      results << "bad_retry"
    end
    { refused: results }
  end
end

server = Road::Server.from_env(EventsApp.handler)
server.every(0.05) do
  if File.exist?(TRIGGER)
    File.delete(TRIGGER)
    Road.broadcast("orders", "from-job", event: "job", id: "43")
  end
end
server.run
