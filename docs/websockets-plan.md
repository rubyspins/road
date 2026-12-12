# WebSockets in Road: plan

Status: proposal, nothing implemented. Written 2026-12-09 against Road's server
(`lib/road/server.rb`), MummyNG 0.7.0 (shogi-dojo/mummy, `6da4fb5`) and Whisky 0.1.3.

## What the Nim packages do

**MummyNG** (server). A route upgrades its request with `request.upgradeToWebSocket()`,
which writes the 101 handshake and returns a `WebSocket` handle. From then on the event
loop owns the socket: it parses frames, answers pings, runs the close handshake, and
posts `OpenEvent`, `MessageEvent`, `ErrorEvent` and `CloseEvent` to one
`websocketHandler(websocket, event, message)` given to `newServer`. Events queue per
WebSocket (`websocketQueues`) and a worker thread claims a socket's queue
(`websocketClaimed`), so one socket's events run one at a time and in order while
different sockets run in parallel. `websocket.send` and `close` only enqueue, so any
thread can call them; the loop writes.

**Whisky** (client). A small blocking client: `newWebSocket(url)`, `send(data, kind)`,
`receiveMessage(timeout)`, `close`. No event loop, so it suits tests, scripts and
service-to-service calls.

## What carries over to Road, and what does not

Road's loop already works like Mummy's: one poller, read only the ready sockets. The
difference is that Road never runs a Thread, so there are no worker threads to hand
events to. The handler runs on the loop itself, like Road's HTTP handlers do: one
process serves one event at a time, and a slow handler blocks that worker, exactly as a
slow route does today. Ordering per socket comes for free.

Forked workers do not share sockets, so a broadcast reaches only the clients of one
process. Mummy gets cross-socket broadcast from shared memory; Road needs a different
answer (phase 3).

## Proposed API

The upgrade is a route, so filters, `session`, `halt 401` and typed segments all apply
before a socket opens. The handler is an object with plain methods, which Spinel
dispatches statically. A stored block per event would also compile, but an object keeps
per-socket state in instance variables.

```ruby
class ChatSocket < Road::WebSocket::Handler
  def initialize(room, user) = (@room = room; @user = user)

  def open(ws)                     # after the 101 is written
    ROOMS[@room] << ws
  end

  def message(ws, data, binary)    # a whole message, fragments joined
    ROOMS[@room].each { |peer| peer.send("#{@user}: #{data}") }
  end

  def close(ws, code, reason)      # either side closed, or the connection dropped
    ROOMS[@room].delete(ws)
  end
end

class App < Road
  get "/chat/:room" do |room|
    halt 401 unless session["user_id"]
    websocket ChatSocket.new(room, session["user_id"])  # 101, or 400 if not an upgrade
  end
end
```

`ws.send(text)`, `ws.send(bytes, binary: true)`, `ws.close(code = 1000, reason = "")`
and `ws.ping` only queue bytes on the connection, as Mummy's do. The loop writes them
when the socket is writable.

## Server work

1. **Handshake.** Validate `Upgrade: websocket`, `Connection: upgrade`,
   `Sec-WebSocket-Version: 13`, `Sec-WebSocket-Key`. `Sec-WebSocket-Accept` is
   base64(SHA-1(key + GUID)). SHA-1 comes from Spinel's `openssl`/`digest` package, the
   same one sessions use, required only by apps that use WebSockets. Check `Origin`
   against an allow-list, since browsers send cookies on cross-site upgrades.
2. **Connection modes.** Each descriptor is HTTP or WebSocket. `drain` hands a
   WebSocket's bytes to the frame parser instead of the HTTP parser.
3. **Frame codec, in plain Ruby.**
   - Opcodes: text, binary, continuation, close, ping, pong.
   - Client frames must be masked; unmask them.
   - Join fragments into one message.
   - Text must be valid UTF-8 (close 1007 if not).
   - Control frames are at most 125 bytes and never fragmented.
   - Limits: `MAX_FRAME` and `MAX_MESSAGE`, else close 1009.
   - Pure functions, so they get their own CRuby/native parity probe.
4. **Writes and back-pressure.** Today a response is written as soon as it is built. A
   socket can have queued data at any time, so each connection gets an outbound buffer.
   The poller watches writability only while that buffer is non-empty, and a peer that
   stops reading is closed past a cap.
5. **Liveness.**
   - `sweep_idle` sends a ping after `PING_INTERVAL` of silence.
   - It closes the socket when no pong arrives within the timeout.
   - Idle sockets are exempt from the HTTP idle timeout.
6. **Shutdown.** On SIGTERM, send close 1001 to every socket, wait briefly, then exit. (Done: the close is sent and the socket closed at once; see [operations.md](operations.md).)
7. **CRuby.** `Road::Server` on CRuby uses the same code over `IO.select`. Behind Puma
   or Rack, the upgrade can use `rack.hijack` later; that path is not needed for
   native parity.

## Phases

| Phase | Scope | Done when |
| --- | --- | --- |
| 1 | Frame codec and handshake as pure functions, `probes/websocket/codec.rb` | Native output equals CRuby on encode/decode, masking, fragments, UTF-8 and close codes |
| 2 | Server modes, outbound buffers, `websocket` helper, echo and chat probes driven by a Whisky-style blocking client (`Road::WebSocket::Client`) | `bin/probe` passes, and the [Autobahn testsuite](https://github.com/crossbario/autobahn-testsuite) fuzzing client passes its core cases against the native server |
| 3 | Cross-worker broadcast | A message sent in one worker reaches sockets in all workers |
| 4 | Load | k6's `k6/ws` scenario in `examples/board/load`, connections held per MB and messages per CPU-second against Mummy on the 1-vCPU box |

Phase 3 options, in order of preference:

- **One worker for WebSocket apps.** Natively one core goes far, and it is the simplest
  answer.
- **The parent relays.** Each worker gets a socketpair to the supervisor, and the parent
  fans a published message out to the other workers, which deliver it to their local
  sockets. Still no threads.
- **An external broker** (Redis pub/sub, NATS) for apps that run on several machines
  anyway.

## Risks

- **Handlers run on the loop.** A handler that does slow work (a big SQLite query)
  stalls every socket in that worker. The docs should say so, as Mummy's do for its
  worker threads.
- **Memory per idle socket.** Its buffers and handler object are what bound connections
  per box. Measure it in phase 4.
- **Spinel and the per-connection state.** It has to be a typed object per descriptor
  (mode, parser state, outbound buffer, handler). Prove that compiles in phase 1 before
  the server work starts.
