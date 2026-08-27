# peote-server (Haxe port)

A Haxe port of the Perl 5 / POE `peote-server` — a TCP socket server speaking the
"joints" protocol used by [PeoteNet](https://github.com/maitag/peote-net) for
crossplatform network coding. It relays data between many clients with only
`<= 2` bytes of overhead per packet: up to 128 joints (open channels) per user and
up to 256 users per joint.

This port is a faithful, byte-for-byte reimplementation of the original protocol
(see `../Peote/*.pm`). Raw TCP clients and WebSocket clients are both served on the
same port, auto-detected per connection.

## Design

- **Cross-target `sys.net.*`** — one source, compiles to hxcpp (native binary),
  HashLink, Neko, Java/JVM or Python. No external haxelib dependencies.
- **Single-threaded `Socket.select()` reactor** — reproduces POE's single-threaded
  event model. This is deliberate: the joints routing tables are shared mutable
  state the original mutates without locks, so a single-threaded reactor keeps that
  invariant (and avoids data races a thread-per-connection design would introduce).
- **WebSocket support is hand-rolled** with only the Haxe standard library
  (`haxe.crypto.Sha1` + `Base64` for the handshake, byte ops for the frame codec) —
  replacing the original's `Protocol::WebSocket` dependency.

## Source layout

| File | Ports | Role |
|------|-------|------|
| `src/Main.hx` | `peote-server.pl` | entry point |
| `src/peote/server/Server.hx` | `Server.pm` + socket/session plumbing of `Client.pm` | the `select()` reactor: listen, accept, read/write, timers, send helpers, teardown |
| `src/peote/server/Connection.hx` | `Client.pm` (`_parse_client_input` & co.) | per-connection state + the joint-protocol byte parser |
| `src/peote/server/Joints.hx` | `Joints.pm` | the routing model (users, joints, connect/disconnect/broadcast) |
| `src/peote/server/WebSocket.hx` | `Protocol::WebSocket::*` usage | server handshake + binary frame decode/encode |
| `src/peote/server/Config.hx` | `MaiConfig.pm` | config-file parsing + defaults |
| `src/peote/server/Logger.hx` | `MaiLogger.pm` | logging (file/STDOUT, ACCESS/ERROR types) |
| `src/peote/server/Bin.hx` | — | small `haxe.io.Bytes` helpers |

## Requirements

Haxe 4.x. For the default Neko build, the Neko VM (`apt install haxe neko`).

## Build & run

```bash
cd haxe
haxe build.hxml                       # -> bin/peote-server.n (Neko)
neko bin/peote-server.n [config-path]  # default config: ./peote-server.conf
```

The config file is the same format as the Perl server's `peote-server.conf`
(see `../peote-server.conf`). If no path is given it looks for `peote-server.conf`
in the working directory.

### Other targets (same source)

```bash
haxe -cp src -main Main -python bin/peote-server.py   # python3 bin/peote-server.py
haxe -cp src -main Main -hl bin/peote-server.hl        # HashLink
haxe -cp src -main Main -cpp bin/cpp                    # native (needs: haxelib install hxcpp)
```

> To listen on all interfaces (not just localhost), set `address` to `0.0.0.0` in
> the config.

## Tests

An end-to-end harness (Node.js, no dependencies) spawns the Neko build and drives
real TCP + WebSocket clients, asserting the exact bytes the server relays —
create / enter / member↔owner relay / broadcast (with and without exclusion) /
leave / delete / keep-alive, plus fragmented input, a 200-byte big chunk, error
responses, and the WebSocket handshake + frame codec.

```bash
haxe build.hxml
node test/harness.js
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
