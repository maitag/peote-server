# peote-server

[![CI](https://github.com/maitag/peote-server/actions/workflows/ci.yml/badge.svg)](https://github.com/maitag/peote-server/actions/workflows/ci.yml)

A cross-platform TCP + WebSocket relay server speaking the
[peote-net](https://github.com/maitag/peote-net) **"joints"** protocol, written in
Haxe. It relays data between many clients with only `<= 2` bytes of overhead per
packet: up to 128 joints (open channels) per user and up to 256 users per joint.

Raw TCP clients and WebSocket clients are both served on the same port,
auto-detected per connection — so native peote-net clients and browser/JS clients
share one server and can talk to each other through the same joint.

## Design

- **Cross-target networking** — one source runs on **Neko, HashLink, hxcpp
  (native binary), Python, PHP** (7.4 and 8.x), **the JVM, C#, Lua and Go** (via
  [hx2go](https://github.com/go2hx/hx2go)) — every Haxe target with sockets. The full
  integration suite passes on all of them in CI. Most use `sys.net.Socket`; where its
  `select` is unusable (JVM, Lua, Go) or its non-blocking mode breaks (C#),
  [`NetSocket`](src/peote/server/NetSocket.hx) supplies a per-target backend
  (`java.nio` on the JVM, raw `luasocket` on Lua, its own select on Go, blocking
  sockets on C#) behind a single `#if`. No external haxelib dependencies.
  (See [Target support](#target-support) for the details.)
- **Single-threaded `Socket.select()` reactor** — reproduces the original's
  single-threaded event model. This is deliberate: the joints routing tables are
  shared mutable state mutated without locks, so a single-threaded reactor keeps
  that invariant and avoids data races a thread-per-connection design would add.
- **WebSocket support is hand-rolled** with no dependencies — a small pure-Haxe
  `Sha1` (so no native crypto, e.g. HashLink's `fmt.hdll`) + `haxe.crypto.Base64`
  for the handshake, and byte ops for the frame codec.
- **Hardened** — a parse error or malformed input drops only the offending
  connection; it can never take down the server.

## Source layout

```
haxelib.json          library metadata
build.hxml            build the server (Neko by default)
test.hxml             run the unit tests
peote-server.conf     sample / default config
src/
  Main.hx             entry point
  peote/server/
    Server.hx         the select() reactor: listen/accept, I/O, timers, teardown
    Connection.hx     per-connection state + the joint-protocol byte parser
    Joints.hx         the routing model (users, joints, connect/disconnect/broadcast)
    WebSocket.hx      server handshake + binary frame decode/encode
    NetSocket.hx      socket abstraction (sys.net; java.nio on JVM; luasocket on Lua; blocking on C#; own select on Go)
    Config.hx         config-file parsing + defaults
    Logger.hx         logging (file / STDOUT, ACCESS / ERROR types)
    Bin.hx            small haxe.io.Bytes helpers
test/
  TestUnit.hx         on-target unit tests (Joints, WebSocket codec, Config)
  harness.js          socket-level integration tests (Node, no deps)
  test.conf, maxconn.conf   test fixtures
```

## Requirements

Haxe 4.x. For the default Neko build, the Neko VM (e.g. `apt install haxe neko`).

## Build & run

```bash
haxe build.hxml                        # -> bin/peote-server.n (Neko)
neko bin/peote-server.n [config-path]  # default config: ./peote-server.conf
```

The config file format is unchanged from the original (see `peote-server.conf`).
If no path is given it looks for `peote-server.conf` in the working directory. To
listen on all interfaces rather than localhost, set `address = 0.0.0.0`.

### Other targets (same source)

Each is built the same way and runs the full test suite in CI:

```bash
# Python
haxe -cp src -main Main -python bin/peote-server.py && python3 bin/peote-server.py peote-server.conf
# HashLink (needs the `hl` runtime)
haxe -cp src -main Main -hl bin/peote-server.hl && hl bin/peote-server.hl peote-server.conf
# C++ native binary (needs: haxelib install hxcpp)
haxe -cp src -main Main -cpp bin/cpp && ./bin/cpp/Main peote-server.conf
# JVM (needs: haxelib install hxjava)
haxe -cp src -main Main --jvm bin/peote-server.jar && java -jar bin/peote-server.jar peote-server.conf
# C# (needs: haxelib install hxcs, and mono to run)
haxe -cp src -main Main -cs bin/cs && mono bin/cs/bin/Main.exe peote-server.conf
# Lua (needs: luarocks install luasocket lrexlib-pcre2 bit32 luautf8 luv)
haxe -cp src -main Main -lua bin/peote-server.lua -D lua_ver=5.4 && lua5.4 bin/peote-server.lua peote-server.conf
# Go (needs: Haxe 5 nightly, Go, and haxelib git hx2go https://github.com/go2hx/hx2go)
haxe -cp src -main Main -lib hx2go --xml bin/go/target.xml --custom-target go=bin/go \
  && (cd bin/go/main && go build -o ../peote-server-go .) && bin/go/peote-server-go peote-server.conf
```

## Target support

The reactor needs a `sys.net.Socket` that fully supports non-blocking mode +
`select`. Where a target's standard library falls short, it's noted below (each
was verified in this repo, not assumed):

| Target | Status | Notes |
|--------|--------|-------|
| **Neko** | ✅ runs | full suite in CI |
| **HashLink** | ✅ runs | full suite in CI (core runtime only — the pure-Haxe SHA-1 avoids `fmt.hdll`) |
| **C++** (hxcpp) | ✅ runs | full suite in CI; native binary |
| **Python** | ✅ runs | full suite in CI |
| **PHP** | ✅ runs | full suite in CI on **PHP 7.4 and 8.3** (needs the `sockets` + `mbstring` extensions). Haxe's own `sys/net/Socket.select` is broken here — it returns null entries after `accept` (and crashes in `spl_object_id` on PHP 8) — so `NetSocket` calls `socket_select` itself |
| **JVM / Java** | ✅ runs | full suite in CI. Its `sys.net.Socket.select` / `setBlocking` throw `NotImplementedException` (4.3 and the 5.0 nightly), so `NetSocket` uses a `java.nio` (`Selector` + channels) backend instead |
| **C#** (hxcs) | ✅ runs | full suite in CI (mono). .NET forbids the `NetworkStream` that hxcs's `accept()` builds on a non-blocking socket, so `NetSocket` keeps sockets **blocking** on C# — `select` still drives readiness and reads are one-per-event; the only trade-off is that writes block (vs. the non-blocking write backpressure other targets get) |
| **Lua** | ✅ runs | full suite in CI (needs `-D lua_ver=5.4` and the `luasocket` / `lrexlib-pcre2` / `bit32` / `luautf8` / `luv` rocks). Haxe's Lua `sys/net/Socket` is unusable for a reactor (its `select` loses handles, `listen` drops the bound socket, and `readBytes` blocks byte-by-byte), so `NetSocket` drives `luasocket` directly and reads bytes with native (non-UTF-8) string ops |
| **Go** (hx2go) | ✅ runs | full suite in CI (Haxe 5 nightly + latest hx2go; hx2go needs `--xml <out>/target.xml` for RTTI and resolves output paths relative to the cwd). hx2go's `Socket.select` throws when an idle client's readiness probe times out — failing the whole select whenever any client is idle — so `NetSocket` polls with its own probe that treats the timeout as not-ready. Like C#, writes block |

## Use as a library

Add it as a dependency (`haxelib dev peote-server .`, or install) and use the
classes directly — e.g. embed the server, or reuse the joints model / protocol:

```haxe
import peote.server.Config;
import peote.server.Logger;
import peote.server.Server;

var config = Config.read("peote-server.conf");
var server = new Server(config, new Logger(config));
server.run(); // blocks in the select() reactor
```

`peote.server.Joints` (the routing model) and `peote.server.WebSocket` (the frame
codec) are usable standalone and have no socket dependency.

## Tests

Two layers, both runnable from the repo root:

```bash
haxe test.hxml           # unit tests: Joints model, WebSocket codec, Config (on-target, via --interp)
haxe build.hxml && node test/harness.js   # integration: real TCP + WebSocket clients against the Neko build
```

The integration harness launches the Neko build by default; point it at any other
target's build with `SERVER_CMD` / `SERVER_ARGS` (CI runs it against every target):

```bash
SERVER_CMD=python3      SERVER_ARGS=bin/peote-server.py node test/harness.js
SERVER_CMD=hl           SERVER_ARGS=bin/peote-server.hl node test/harness.js
SERVER_CMD=bin/cpp/Main SERVER_ARGS=  node test/harness.js
SERVER_CMD=php          SERVER_ARGS=bin/php/index.php node test/harness.js
SERVER_CMD=java         SERVER_ARGS="-jar bin/peote-server.jar" node test/harness.js
SERVER_CMD=mono         SERVER_ARGS=bin/cs/bin/Main.exe node test/harness.js
SERVER_CMD=lua5.4       SERVER_ARGS=bin/peote-server.lua node test/harness.js
```

The unit tests cover the routing model (create/connect/disconnect/broadcast,
slot reuse, and the 128-joint / 256-user capacity limits), the WebSocket frame
codec (mask/unmask, fragmentation, ping/pong/close, the RFC 6455 handshake vector)
and config parsing. The integration suite drives the full joint protocol end to
end — create / enter / member↔owner relay / broadcast (with and without
exclusion) / leave / delete / keep-alive — plus fragmentation, coalescing, a
200-byte big chunk, malformed-input robustness, disconnect notifications, joint
isolation, the connection-per-ip limit, and WebSocket relay (ws↔ws and raw↔ws).

It also includes an **echo round-trip stress test** (adapted from
[peote-net-test](https://github.com/maitag/peote-net/tree/master/testing/peote-net-test)):
concurrent owner/member pairs bounce random-sized random-byte payloads through the
relay and verify the returned bytes match exactly — fuzzing chunk framing, TCP
segmentation, concurrency and volume. Turn it up with env vars, e.g.:

```bash
ECHO_PAIRS=24 ECHO_MSGS=150 ECHO_MAXLEN=2000 node test/harness.js
```

## The joints protocol (wire format)

All integers are single unsigned bytes unless noted.

**Chunk header** (client→server and server→client data):
- first byte `size`:
  - `2..127` → small chunk of `size` bytes,
  - `>=128` → big chunk, next byte `size2`; length = `(size-128)*256 + size2`,
  - `0` → **control command** follows (next byte is the command),
  - `1` → **broadcast** follows (next byte is the broadcast mode), then a normal chunk.

**Data chunk body** begins with `joint_nr`:
- `joint_nr < 128` — a member sending to the joint owner. Relayed to the owner as
  `[joint_nr_OWN + 128][user_nr_IN][data]`.
- `joint_nr >= 128` — the owner sending. Next byte is `reciever_nr` (normal) or, in
  broadcast mode 0, `exclude_reciever_nr`. Relayed to each member as
  `[joint_nr_IN][data]`.

**Control commands** (client→server): `[0][command][command_nr][size][payload]`
- `0` create joint (payload = joint id), `1` enter joint (payload = joint id),
  `2` leave joint (payload = `joint_nr_IN`), `3` delete joint (payload = `joint_nr_OWN`).
- Response echoes the client's `command_nr`: `[command_nr][0][joint_nr]` on success,
  `[command_nr][1][error_code]` on failure.

**Server notifications** (server→client command chunks, first payload byte is the
server command): `0` a user connected `[0,0,joint_nr_OWN,user_nr]`, `1` a user left
`[0,1,joint_nr_OWN,user_nr,reason]`, `2` a joint is gone `[0,2,joint_nr_IN,reason]`
(`reason` 0 = explicit delete/leave, 1 = a disconnect). Keep-alive is `[0,255,0,0]`,
pushed after 5s of send-idle to a client.

## License

GPL v3 — see `LICENSE`.
