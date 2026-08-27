package peote.server;

import haxe.io.Bytes;
import haxe.io.Eof;
import haxe.io.Error;
import sys.net.Socket;
import sys.net.Host;

/**
	The server reactor — a port of `Peote/Server.pm` plus the socket/session
	plumbing of `Peote/Client.pm`.

	POE's single-threaded event loop is reproduced with a `Socket.select()` loop:
	one thread, non-blocking sockets, per-connection out buffers and timers. The
	single-threaded model is deliberate — the joints state is shared mutable data
	the original mutates without locks, and a select loop keeps that invariant.

	Two timers per connection match the original:
	  - a 5s login timeout, armed at accept and cleared once a client reaches the
	    connected state (raw immediately, websocket after the handshake);
	  - a 5s idle keep-alive: 5s after the last send to a client, a keep-alive
	    command is pushed (which itself reschedules the next one).
*/
class Server {
	public var config:Config;
	public var logger:Logger;
	public var joints:Joints;

	var listener:Socket;
	var conns:Map<Int, Connection> = new Map();
	var ipcount:Map<Int, String> = new Map(); // connection id -> client address
	// socket -> connection. Kept here rather than on Socket.custom because that field
	// is public on some targets but private on others (e.g. Lua); an ObjectMap works
	// everywhere and by identity.
	var socketConn:Map<Socket, Connection> = new Map();
	var nextId:Int = 1;
	var running:Bool = false;

	static inline var LOGIN_TIMEOUT = 5.0;
	static inline var ALIVE_INTERVAL = 5.0;

	public function new(config:Config, logger:Logger) {
		this.config = config;
		this.logger = logger;
		this.joints = new Joints(config, logger);
	}

	public function run():Void {
		var addr = config.get("address");
		var port = config.getInt("port");

		listener = new Socket();
		// Match the original's `Reuse => 'yes'`: allow re-binding a port still in
		// TIME_WAIT after a restart. The neko/hxcpp/hl socket layers set SO_REUSEADDR
		// in bind() already; Haxe's Python and PHP targets do not, so set it here.
		#if python
		@:privateAccess (cast listener.__s : python.lib.socket.Socket)
			.setsockopt(python.lib.Socket.SOL_SOCKET, python.lib.Socket.SO_REUSEADDR, true);
		#elseif php
		php.Global.socket_set_option(@:privateAccess listener.__s, php.Const.SOL_SOCKET, (php.Syntax.code("SO_REUSEADDR") : Int), 1);
		#end
		listener.bind(new Host(addr), port);
		listener.listen(1024);
		// NOTE (C# / hxcs): this is why the C# target can't currently host the server.
		// hxcs's accept() constructs a .NET NetworkStream, which .NET forbids on a
		// non-blocking socket (accepted sockets inherit the listener's blocking mode).
		// A blocking-socket reactor variant would run on C#, but that trades away the
		// non-blocking write backpressure below — so the API is left unchanged here.
		listener.setBlocking(false);

		logger.log("+ server " + addr + ":" + port + " started\n");
		running = true;

		while (running) {
			var readSet:Array<Socket> = [listener];
			var writeSet:Array<Socket> = [];
			for (c in conns) {
				if (c.closed) continue;
				readSet.push(c.socket);
				if (c.outBuf.length > 0) writeSet.push(c.socket);
			}

			var timeout = computeTimeout();
			var ready:Array<Socket>;
			try {
				ready = selectReadable(readSet, writeSet, timeout);
			} catch (e:Dynamic) {
				continue; // a socket dropped between building the set and select; rebuild
			}

			for (s in ready) {
				if (s == null) continue; // defensive
				if (s == listener) acceptNew();
				else {
					var c = socketConn.get(s);
					if (c != null && !c.closed) readFrom(c);
				}
			}

			processTimers();
			flushAll();
		}
	}

	// Return the read-ready sockets. Everywhere except PHP this is a thin wrapper
	// over Socket.select. On PHP the stdlib Socket.select maps its results back
	// through a resource->object table that breaks after accept() (it returns null
	// entries, and on PHP 8 crashes in spl_object_id), so we call socket_select
	// directly — raw resource ids are stable (verified on PHP 7.4 and 8).
	static function selectReadable(read:Array<Socket>, write:Array<Socket>, timeout:Null<Float>):Array<Socket> {
		#if php
		var map = new Map<Int, Socket>();
		var rawRead = new php.NativeIndexedArray<php.Resource>();
		for (s in read) {
			var r:php.Resource = @:privateAccess s.__s;
			map.set(phpSocketId(r), s);
			rawRead.push(r);
		}
		var rawWrite = new php.NativeIndexedArray<php.Resource>();
		for (s in write) rawWrite.push(@:privateAccess s.__s);
		var rawOther = new php.NativeIndexedArray<php.Resource>();
		var sec:Null<Int> = timeout == null ? null : Std.int(timeout);
		var usec:Int = timeout == null ? 0 : Std.int((timeout % 1) * 1000000);
		php.Global.socket_select(rawRead, rawWrite, rawOther, sec, usec);
		var out:Array<Socket> = [];
		php.Syntax.foreach(rawRead, function(k:Int, r:php.Resource) {
			var s = map.get(phpSocketId(r));
			if (s != null) out.push(s);
		});
		return out;
		#else
		return Socket.select(read, write, [], timeout).read;
		#end
	}

	#if php
	// Stable id for a socket, matching how the PHP sockets extension represents them:
	// resources on PHP 7 (`(int)`), objects on PHP 8+ (`spl_object_id`).
	static inline function phpSocketId(r:php.Resource):Int {
		return (php.Syntax.code("PHP_VERSION_ID") : Int) < 80000 ? php.Syntax.int(r) : php.Global.spl_object_id(cast r);
	}
	#end

	function acceptNew():Void {
		var sock:Socket;
		try {
			sock = listener.accept();
		} catch (e:Dynamic) {
			return; // nothing actually pending
		}

		var addr:String;
		var port:Int;
		try {
			var peer = sock.peer();
			addr = peer.host.toString();
			port = peer.port;
		} catch (e:Dynamic) {
			addr = "?";
			port = 0;
		}

		logger.log("client create " + addr + ":" + port + "\n");

		// count existing connections from the same address
		var perIp = 1;
		for (a in ipcount) if (a == addr) perIp++;

		if (perIp <= config.getInt("max_connections_per_ip")) {
			sock.setBlocking(false);
			var conn = new Connection(this, nextId++, sock, addr, port);
			socketConn.set(sock, conn);
			conns.set(conn.id, conn);
			ipcount.set(conn.id, addr);
			conn.loginDeadline = now() + LOGIN_TIMEOUT;
			logger.log('[${conn.id}] Accepted connection from $addr:$port\n');
		} else {
			logger.log('Connection from $addr:$port refused ($perIp connected, ${config.getInt("max_connections_per_ip")} allowed)\n');
			try sock.close() catch (e:Dynamic) {}
		}
	}

	function readFrom(conn:Connection):Void {
		// One read per readiness event — select re-signals while data remains. This
		// avoids relying on a non-blocking read throwing haxe.io.Error.Blocked once
		// the socket drains (targets differ; PHP does not), keeping the path portable.
		var tmp = Bytes.alloc(65536);
		var n = 0;
		try {
			n = conn.socket.input.readBytes(tmp, 0, tmp.length);
		} catch (e:Eof) {
			disconnectClient(conn);
			return;
		} catch (e:Error) {
			if (e == Error.Blocked) return; // spurious wakeup: nothing to read yet
			disconnectClient(conn);
			return;
		} catch (e:Dynamic) {
			disconnectClient(conn);
			return;
		}
		if (n <= 0) {
			disconnectClient(conn);
			return;
		}
		// Parsing one connection's bytes must never take down the server: a bug or
		// malformed input drops only that client.
		try {
			conn.feed(tmp.sub(0, n));
		} catch (e:Dynamic) {
			logger.log('[${conn.id}] Client ${conn.addr}:${conn.port} input error: $e\n', "ERROR");
			disconnectClient(conn);
		}
	}

	function flushAll():Void {
		for (c in [for (c in conns) c]) {
			if (!c.closed && c.outBuf.length > 0) flushOut(c);
		}
	}

	function flushOut(conn:Connection):Void {
		try {
			var n = conn.socket.output.writeBytes(conn.outBuf, 0, conn.outBuf.length);
			if (n >= conn.outBuf.length) conn.outBuf = Bin.EMPTY;
			else conn.outBuf = conn.outBuf.sub(n, conn.outBuf.length - n);
		} catch (e:Error) {
			if (e != Error.Blocked) disconnectClient(conn); // keep buffered on Blocked
		} catch (e:Dynamic) {
			disconnectClient(conn);
		}
	}

	function processTimers():Void {
		var t = now();
		for (conn in [for (c in conns) c]) {
			if (conn.closed) continue;
			if (conn.loginDeadline > 0 && t >= conn.loginDeadline) {
				logger.log('[${conn.id}] Login-Timeout for ${conn.addr}:${conn.port}\n');
				disconnectClient(conn);
				continue;
			}
			if (conn.nextAliveAt > 0 && t >= conn.nextAliveAt) {
				sendCommandChunk(conn.id, Bin.of([0, 255, 0, 0])); // keep-alive
			}
		}
	}

	function computeTimeout():Null<Float> {
		var t = now();
		var min:Null<Float> = null;
		for (conn in conns) {
			if (conn.closed) continue;
			if (conn.loginDeadline > 0) min = pickMin(min, conn.loginDeadline - t);
			if (conn.nextAliveAt > 0) min = pickMin(min, conn.nextAliveAt - t);
		}
		if (min == null) return null; // block until I/O
		return (min < 0) ? 0 : min;
	}

	static inline function pickMin(a:Null<Float>, b:Float):Float {
		return (a == null || b < a) ? b : a;
	}

	// ---- sending (ports of _send_chunk / _send_command_chunk / client_send) ----

	// client_send: frame for the recipient's transport, buffer it, (re)arm keep-alive.
	function clientSend(conn:Connection, message:Bytes):Void {
		var out = conn.isWebSocket ? WebSocket.encodeBinary(message) : message;
		conn.appendOut(out);
		conn.nextAliveAt = now() + ALIVE_INTERVAL;
	}

	// _send_chunk: prefix the data with a small (1-byte) or big (2-byte) size header.
	public function sendChunk(receiverId:Int, data:Bytes):Void {
		var conn = conns.get(receiverId);
		if (conn == null || conn.closed) return;
		var size = data.length;
		var msg:Bytes;
		if (size < 128) {
			msg = Bin.concat(Bin.one(size), data);
		} else {
			msg = Bin.concat(Bin.of([(size >> 8) + 128, size & 255]), data);
		}
		clientSend(conn, msg);
	}

	// _send_command_chunk: a leading 0 marks a command chunk, then its length.
	public function sendCommandChunk(receiverId:Int, data:Bytes):Void {
		var conn = conns.get(receiverId);
		if (conn == null || conn.closed) return;
		clientSend(conn, Bin.concat(Bin.of([0, data.length]), data));
	}

	// ---- teardown (port of _deleteUser + client_error/timeout cleanup) ----

	public function disconnectClient(conn:Connection):Void {
		if (conn.closed) return;
		conn.closed = true;

		deleteUser(conn.id); // notify peers still connected
		ipcount.remove(conn.id);
		conns.remove(conn.id);
		socketConn.remove(conn.socket);
		try conn.socket.close() catch (e:Dynamic) {}

		logger.log('[${conn.id}] Client ${conn.addr}:${conn.port} closed connection.\n');
	}

	// _deleteUser: drop the user from the joints model and notify everyone affected.
	function deleteUser(userId:Int):Void {
		var res = joints.deleteUser(userId);
		if (res == null) return;

		for (e in res.listIn) {
			// notify a member their joint is gone: servercommand 2, reason 1
			sendCommandChunk(e.recipient, Bin.of([0, 2, e.jointNr, 1]));
		}
		for (e in res.listOwn) {
			// notify an owner a user left: servercommand 1, reason 1
			sendCommandChunk(e.recipient, Bin.of([0, 1, e.jointNrOwn, e.userNr, 1]));
		}
	}

	static inline function now():Float {
		return haxe.Timer.stamp();
	}
}
