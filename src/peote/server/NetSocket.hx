package peote.server;

import haxe.io.Bytes;

/**
	A thin socket abstraction covering exactly what the reactor needs
	(bind / listen / setBlocking / accept / peer / read / write / close + a static
	`select`). It exists so the JVM target can use `java.nio` channels — its
	`sys.net.Socket.select` and `setBlocking` are unimplemented — while every other
	target keeps using `sys.net.Socket`.

	The dual implementation is confined to this file behind a single `#if`. All
	per-target socket quirks live here too (SO_REUSEADDR on Python/PHP, the broken
	`Socket.select` on PHP, Lua and Go), so the reactor in `Server.hx` stays single-source.
*/
#if (java || jvm)
// ------------------------------------------------------------------ JVM (nio) --
import java.nio.ByteBuffer;
import java.nio.channels.Selector;
import java.nio.channels.SelectionKey;
import java.nio.channels.SocketChannel;
import java.nio.channels.ServerSocketChannel;
import java.net.InetSocketAddress;

class NetSocket {
	// One shared selector drives the whole reactor; every channel registers with it.
	static var selector:Selector;

	var server:ServerSocketChannel; // set on the listener
	var channel:SocketChannel; // set on accepted clients
	var key:SelectionKey;

	public function new() {
		if (selector == null) selector = Selector.open();
	}

	public function bind(host:String, port:Int):Void {
		server = ServerSocketChannel.open();
		server.configureBlocking(false);
		server.setOption(java.net.StandardSocketOptions.SO_REUSEADDR, true);
		server.bind(new InetSocketAddress(host, port));
		key = server.register(selector, SelectionKey.OP_ACCEPT);
		key.attach(this);
	}

	// ServerSocketChannel.bind() already listens; channels are configured
	// non-blocking at creation — so these two are no-ops on nio.
	public inline function listen(connections:Int):Void {}

	public inline function setBlocking(b:Bool):Void {}

	public function accept():NetSocket {
		var ch = server.accept();
		ch.configureBlocking(false);
		var ns = new NetSocket();
		ns.channel = ch;
		ns.key = ch.register(selector, SelectionKey.OP_READ);
		ns.key.attach(ns);
		return ns;
	}

	public function peer():{host:String, port:Int} {
		var addr = cast(channel.getRemoteAddress(), InetSocketAddress);
		return {host: addr.getAddress().getHostAddress(), port: addr.getPort()};
	}

	public function readBytes(buf:Bytes, pos:Int, len:Int):Int {
		// Read straight into the Bytes' backing byte[] — no intermediate copy.
		var bb = ByteBuffer.wrap(buf.getData(), pos, len);
		var n:Int = channel.read(bb);
		if (n < 0) throw new haxe.io.Eof();
		if (n == 0) throw haxe.io.Error.Blocked;
		return n;
	}

	public function writeBytes(buf:Bytes, pos:Int, len:Int):Int {
		return channel.write(ByteBuffer.wrap(buf.getData(), pos, len));
	}

	public function close():Void {
		if (key != null) key.cancel();
		try if (channel != null) channel.close() catch (e:Dynamic) {}
		try if (server != null) server.close() catch (e:Dynamic) {}
	}

	public static function select(read:Array<NetSocket>, write:Array<NetSocket>, timeout:Null<Float>):Array<NetSocket> {
		// Channels are already registered; set this round's interest ops — every read
		// socket wants OP_READ/OP_ACCEPT, and those with pending output also OP_WRITE
		// (so a backpressured socket becoming writable wakes select).
		var wantWrite = new haxe.ds.ObjectMap<NetSocket, Bool>();
		for (ns in write) wantWrite.set(ns, true);
		for (ns in read) {
			if (ns.key == null || !ns.key.isValid()) continue;
			var base = (ns.server != null) ? SelectionKey.OP_ACCEPT : SelectionKey.OP_READ;
			ns.key.interestOps(wantWrite.exists(ns) ? base | SelectionKey.OP_WRITE : base);
		}

		if (timeout == null) selector.select();
		else if (timeout <= 0) selector.selectNow();
		else selector.select(cast Math.ceil(timeout * 1000));

		var out:Array<NetSocket> = [];
		var keys = selector.selectedKeys();
		var it = keys.iterator();
		while (it.hasNext()) {
			var k:SelectionKey = it.next();
			it.remove();
			if (k.isValid() && (k.isAcceptable() || k.isReadable())) out.push(cast k.attachment());
		}
		return out;
	}
}
#else
// -------------------------------------------------------------- sys.net.Socket --
import sys.net.Socket;
import sys.net.Host;

class NetSocket {
	var sock:Socket;

	public function new(?wrap:Socket) {
		sock = (wrap != null) ? wrap : new Socket();
	}

	public function bind(host:String, port:Int):Void {
		// Match the original's `Reuse => 'yes'`. neko/hxcpp/hl set SO_REUSEADDR in
		// bind() already; Haxe's Python and PHP targets do not, so set it here.
		#if python
		@:privateAccess (cast sock.__s : python.lib.socket.Socket)
			.setsockopt(python.lib.Socket.SOL_SOCKET, python.lib.Socket.SO_REUSEADDR, true);
		#elseif php
		php.Global.socket_set_option(@:privateAccess sock.__s, php.Const.SOL_SOCKET, (php.Syntax.code("SO_REUSEADDR") : Int), 1);
		#end
		sock.bind(new Host(host), port);
	}

	public inline function listen(connections:Int):Void {
		// On Lua, luasocket's bind() already binds *and* listens, and the std's
		// listen() would replace the bound socket with a fresh unbound one — so skip it.
		#if !lua
		sock.listen(connections);
		#end
	}

	public inline function setBlocking(b:Bool):Void {
		#if lua
		// Haxe's Lua setBlocking only flips a flag; put the real luasocket handle into
		// non-blocking mode so receive()/accept() return immediately.
		if (!b) luaHandle().settimeout(0);
		#elseif cs
		// Keep sockets BLOCKING on C#: .NET forbids the NetworkStream that hxcs's
		// accept() builds on a non-blocking socket (accepted sockets inherit the
		// listener's mode). `select` still drives readiness, and readFrom() does a
		// single read per event, so blocking sockets never actually block on read;
		// writes block (the write-backpressure trade-off noted in the README).
		#else
		sock.setBlocking(b);
		#end
	}

	public inline function accept():NetSocket
		return new NetSocket(sock.accept());

	public inline function close():Void
		sock.close();

	public function peer():{host:String, port:Int} {
		var p = sock.peer();
		return {host: p.host.toString(), port: p.port};
	}

	public function readBytes(buf:Bytes, pos:Int, len:Int):Int {
		#if lua
		// Haxe's Lua readBytes reads one byte at a time and blocks until `len` arrive.
		// Instead do a single non-blocking receive: on a short read luasocket returns
		// (nil, 'timeout', partial) — the third value the typed API drops — so grab the
		// partial.
		var r = (cast luaHandle() : LuaReceiver).receive(len);
		var s:String = (r.data != null) ? r.data : r.partial;
		// Use native (byte-based) string ops — Haxe's Lua String is UTF-8-aware via
		// luautf8, which would mangle/erroring on binary bytes (e.g. 0x80).
		var n = (s == null) ? 0 : lua.NativeStringTools.len(s);
		if (n == 0) {
			if (r.err == "closed") throw new haxe.io.Eof();
			throw haxe.io.Error.Blocked;
		}
		for (i in 0...n) buf.set(pos + i, lua.NativeStringTools.byte(s, i + 1));
		return n;
		#else
		return sock.input.readBytes(buf, pos, len);
		#end
	}

	public inline function writeBytes(buf:Bytes, pos:Int, len:Int):Int
		return sock.output.writeBytes(buf, pos, len);

	public static function select(read:Array<NetSocket>, write:Array<NetSocket>, timeout:Null<Float>):Array<NetSocket> {
		#if php
		// Haxe's PHP Socket.select maps results back through a table that breaks after
		// accept (null entries; spl_object_id crash on PHP 8), so call socket_select
		// ourselves — raw resource ids are stable (verified on PHP 7.4 and 8).
		var map = new Map<Int, NetSocket>();
		var rawRead = new php.NativeIndexedArray<php.Resource>();
		for (ns in read) {
			var r:php.Resource = @:privateAccess ns.sock.__s;
			map.set(phpSocketId(r), ns);
			rawRead.push(r);
		}
		var rawWrite = new php.NativeIndexedArray<php.Resource>();
		for (ns in write) rawWrite.push(@:privateAccess ns.sock.__s);
		var rawOther = new php.NativeIndexedArray<php.Resource>();
		var sec:Null<Int> = timeout == null ? null : Std.int(timeout);
		var usec:Int = timeout == null ? 0 : Std.int((timeout % 1) * 1000000);
		php.Global.socket_select(rawRead, rawWrite, rawOther, sec, usec);
		var out:Array<NetSocket> = [];
		php.Syntax.foreach(rawRead, function(k:Int, r:php.Resource) {
			var ns = map.get(phpSocketId(r));
			if (ns != null) out.push(ns);
		});
		return out;
		#elseif lua
		// Haxe's Lua Socket.select wraps ready sockets in fresh objects with no
		// recoverable handle, so call luasocket.select directly over our own handles
		// (which do expose `_socket`) and map the results back by identity.
		var recvt = lua.Table.fromArray([for (ns in read) ns.luaHandle()]);
		var sendt = lua.Table.fromArray([for (ns in write) ns.luaHandle()]);
		var res = lua.lib.luasocket.Socket.select(recvt, sendt, timeout);
		var out:Array<NetSocket> = [];
		for (h in lua.Table.toArray(res.read)) {
			for (ns in read)
				if ((ns.luaHandle() : Dynamic) == h) {
					out.push(ns);
					break;
				}
		}
		return out;
		#else
		// Socket.select returns the same Socket instances we passed; map them back to
		// their NetSocket wrappers by identity.
		var lookup = new haxe.ds.ObjectMap<Socket, NetSocket>();
		var rawRead:Array<Socket> = [];
		for (ns in read) {
			lookup.set(ns.sock, ns);
			rawRead.push(ns.sock);
		}
		var rawWrite:Array<Socket> = [for (ns in write) ns.sock];
		#if go
		// WORKAROUND: hx2go's Socket.select is broken (see Hx2goSelectWorkaround at the
		// end of this file). Once fixed upstream, delete this #if, the workaround block,
		// and restore the standard call:
		// var res = Socket.select(rawRead, rawWrite, [], timeout);
		var res = Hx2goSelectWorkaround.select(rawRead, timeout);
		#else
		var res = Socket.select(rawRead, rawWrite, [], timeout);
		#end
		var out:Array<NetSocket> = [];
		for (s in res.read) {
			var ns = lookup.get(s);
			if (ns != null) out.push(ns);
		}
		return out;
		#end
	}

	#if php
	// resources on PHP 7 (`(int)`), objects on PHP 8+ (`spl_object_id`).
	static inline function phpSocketId(r:php.Resource):Int {
		return (php.Syntax.code("PHP_VERSION_ID") : Int) < 80000 ? php.Syntax.int(r) : php.Global.spl_object_id(cast r);
	}
	#end

	#if lua
	// The underlying luasocket handle behind Haxe's sys.net.Socket.
	inline function luaHandle():lua.lib.luasocket.Socket
		return @:privateAccess sock._socket;
	#end
}

#if lua
// luasocket's receive() returns (data, err, partial); `lua.Result` only exposes the
// first two, so re-type the call to recover `partial` (the bytes read on a short read).
@:multiReturn extern class LuaReceiveResult {
	var data:String;
	var err:String;
	var partial:String;
}

extern class LuaReceiver {
	function receive(n:Int):LuaReceiveResult;
}
#end

#if go
// ==================== WORKAROUND: hx2go Socket.select — delete as a block ====================
// hx2go's Socket.select probes each client with a deadline-bounded `reader.peek(1).sure()`,
// so an idle client's probe timing out THROWS instead of reporting "not ready" — one idle
// client fails the whole select. This drop-in replacement (read set only, which is all
// NetSocket uses) treats the timeout as not-ready; the listener's probe is fine as-is.
// It reaches into hx2go's private Socket fields, so an upstream refactor may break the
// build here. Once upstream is fixed: delete this block and the `#if go` in
// NetSocket.select (restoring the standard Socket.select call there).
private class Hx2goSelectWorkaround {
	public static function select(read:Array<Socket>, timeout:Null<Float>):{read:Array<Socket>} {
		var deadline = timeout == null ? null : haxe.Timer.stamp() + timeout;
		while (true) {
			var out = [for (s in read) if (readReady(s)) s];
			if (out.length > 0 || (deadline != null && haxe.Timer.stamp() >= deadline)) return {read: out};
		}
	}

	// Readable (or at EOF / errored, so the next read surfaces it) within a short probe.
	static function readReady(s:Socket):Bool @:privateAccess {
		if (s.serverMode) return s.readReady();
		if (s.reader.buffered() > 0) return true;
		s.conn.setReadDeadline(go.Time.now().add(go.Go.int64(go.Time.millisecond) * 1));
		var t = s.reader.peek(1).tuple();
		s.conn.setReadDeadline(Socket.zeroTime());
		return t.error == null || t.error.error().indexOf("timeout") < 0;
	}
}
// ================================== END WORKAROUND ==================================
#end
#end
