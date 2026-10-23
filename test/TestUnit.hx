import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import peote.server.Bin;
import peote.server.Config;
import peote.server.Logger;
import peote.server.Joints;
import peote.server.WebSocket;
import peote.server.Sha1;

/**
	On-target unit tests for the pieces that don't need a live socket: the joints
	routing model, the WebSocket codec, and config parsing. Run with:

	  haxe -cp src -cp test -main TestUnit --interp

	Exits non-zero if any assertion fails.
*/
class TestUnit {
	static var passed = 0;
	static var failed = 0;
	static var section = "";

	static function sec(s:String) {
		section = s;
		Sys.println("\n== " + s + " ==");
	}

	static function ok(cond:Bool, name:String, ?detail:String) {
		if (cond) {
			passed++;
			Sys.println("  ok   " + name);
		} else {
			failed++;
			Sys.println("  FAIL " + name + (detail != null ? "  (" + detail + ")" : ""));
		}
	}

	static function eqInt(name:String, got:Int, exp:Int) {
		ok(got == exp, name, "got " + got + " expected " + exp);
	}

	static function eqStr(name:String, got:String, exp:String) {
		ok(got == exp, name, "got '" + got + "' expected '" + exp + "'");
	}

	static function bytesToArr(b:Bytes):Array<Int> {
		return [for (i in 0...b.length) b.get(i)];
	}

	static function eqBytes(name:String, got:Bytes, exp:Array<Int>) {
		ok(bytesToArr(got).join(",") == exp.join(","), name, "got [" + bytesToArr(got).join(",") + "] expected [" + exp.join(",") + "]");
	}

	static function newJoints():Joints {
		var cfg = new Config();
		return new Joints(cfg, new Logger(cfg));
	}

	static function main() {
		testSha1();
		testJoints();
		testJointsLimits();
		testWebSocketCodec();
		testHandshake();
		testConfig();

		Sys.println("\n" + (failed == 0 ? "ALL UNIT TESTS PASSED (" + passed + ")" : failed + " FAILED, " + passed + " passed"));
		Sys.exit(failed == 0 ? 0 : 1);
	}

	// ------------------------------------------------------------------ SHA-1
	static function testSha1() {
		sec("Sha1: known-answer vectors (RFC 3174 / NIST)");
		eqStr("SHA1('')", Sha1.make(Bytes.ofString("")).toHex(), "da39a3ee5e6b4b0d3255bfef95601890afd80709");
		eqStr("SHA1('abc')", Sha1.make(Bytes.ofString("abc")).toHex(), "a9993e364706816aba3e25717850c26c9cd0d89d");
		eqStr("SHA1('abc...' 448-bit)", Sha1.make(Bytes.ofString("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")).toHex(),
			"84983e441c3bd26ebaae4aa1f95129e5e54670f1");
		eqStr("SHA1('The quick brown fox...')", Sha1.make(Bytes.ofString("The quick brown fox jumps over the lazy dog")).toHex(),
			"2fd4e1c67a2d28fced849ee1bb76e7391b93eb12");
		// a message that crosses the 64-byte block boundary
		eqStr("SHA1(64 'a')", Sha1.make(Bytes.ofString("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")).toHex(),
			"0098ba824b5c16427bd7a1122a5a442a25ec644d");
	}

	// ---------------------------------------------------------------- Joints
	static function testJoints() {
		sec("Joints: create / connect / relay lookups");
		var j = newJoints();

		// create
		j.addUser(1);
		eqInt("create first joint -> nr 0", j.create(1, Bytes.ofString("room")), 0);
		eqInt("create second joint -> nr 1", j.create(1, Bytes.ofString("room2")), 1);
		eqInt("create duplicate -> -2", j.create(1, Bytes.ofString("room")), -2);

		// connect errors
		j.addUser(2);
		var r = j.connect(2, Bytes.ofString("ghost"));
		eqInt("connect missing joint -> -1", r.userNr, -1);
		r = j.connect(1, Bytes.ofString("room"));
		eqInt("connect own joint -> -2", r.userNr, -2);

		// connect success
		r = j.connect(2, Bytes.ofString("room"));
		eqInt("connect ok: userNr 0", r.userNr, 0);
		eqInt("connect ok: jointNrIn 0", r.jointNrIn, 0);
		eqInt("connect ok: ownerId 1", r.ownerId, 1);
		eqInt("connect ok: ownerNr 0", r.ownerNr, 0);

		// connect twice -> -3
		r = j.connect(2, Bytes.ofString("room"));
		eqInt("connect twice -> -3", r.userNr, -3);

		// toJoint (member 2 -> owner 1)
		var t = j.toJoint(2, 0);
		eqInt("toJoint userIdOwn", t.userIdOwn, 1);
		eqInt("toJoint jointNrOwn", t.jointNrOwn, 0);
		eqInt("toJoint userNrIn", t.userNrIn, 0);
		t = j.toJoint(2, 99);
		eqInt("toJoint miss -> -1", t.jointNrOwn, -1);

		// fromJoint (owner 1 -> member reciever 0)
		var f = j.fromJoint(1, 0, 0);
		eqInt("fromJoint userIdIn", f.userIdIn, 2);
		eqInt("fromJoint jointNrIn", f.jointNrIn, 0);
		f = j.fromJoint(1, 0, 9);
		eqInt("fromJoint missing member -> -1", f.userIdIn, -1);
		f = j.fromJoint(2, 0, 0);
		eqInt("fromJoint not owner -> -2", f.userIdIn, -2);

		// broadcast map
		var m = j.fromJointBroadcast(1, 0);
		ok(m != null && m.exists(0) && m.get(0).userIdIn == 2, "fromJointBroadcast returns members");
		ok(j.fromJointBroadcast(2, 0) == null, "fromJointBroadcast not owner -> null");

		// disconnect
		var d = j.disconnect(2, 0);
		eqInt("disconnect userIdOwn", d.userIdOwn, 1);
		eqInt("disconnect jointNrOwn", d.jointNrOwn, 0);
		eqInt("disconnect userNrIn", d.userNrIn, 0);
		ok(j.toJoint(2, 0).jointNrOwn == -1, "after disconnect toJoint miss");
		ok(!j.fromJointBroadcast(1, 0).exists(0), "after disconnect member gone from joint");
		eqInt("disconnect again -> -1", j.disconnect(2, 0).userIdOwn, -1);

		// slot reuse: two members then disconnect first, new member reuses slot 0
		var jj = newJoints();
		jj.addUser(10);
		jj.create(10, Bytes.ofString("x"));
		jj.addUser(11);
		jj.addUser(12);
		jj.addUser(13);
		eqInt("member A userNr 0", jj.connect(11, Bytes.ofString("x")).userNr, 0);
		eqInt("member B userNr 1", jj.connect(12, Bytes.ofString("x")).userNr, 1);
		jj.disconnect(11, 0);
		eqInt("member C reuses userNr 0", jj.connect(13, Bytes.ofString("x")).userNr, 0);

		// deleteJoint notifies remaining members
		var list = jj.deleteJoint(10, 0);
		ok(list != null && list.length == 2, "deleteJoint returns 2 disconnected members", list == null ? "null" : "" + list.length);
		ok(jj.fromJointBroadcast(10, 0) == null, "joint gone after deleteJoint");

		// deleteUser returns both notification lists
		var ju = newJoints();
		ju.addUser(20); // owner
		ju.create(20, Bytes.ofString("o"));
		ju.addUser(21); // member of 20's joint
		ju.connect(21, Bytes.ofString("o"));
		ju.addUser(22); // owner of another joint that 20 joined
		ju.create(22, Bytes.ofString("p"));
		ju.connect(20, Bytes.ofString("p"));
		var du = ju.deleteUser(20);
		ok(du != null, "deleteUser returns result");
		ok(du.listIn.length == 1 && du.listIn[0].recipient == 21, "deleteUser: member 21 notified their joint is gone");
		ok(du.listOwn.length == 1 && du.listOwn[0].recipient == 22, "deleteUser: owner 22 notified user left");
		ok(ju.deleteUser(999) == null, "deleteUser missing user -> null");

		// getPortalList
		var jp = newJoints();
		jp.addUser(30);
		jp.create(30, Bytes.ofString("alpha"));
		jp.create(30, Bytes.ofString("beta"));
		var pl = jp.getPortalList();
		ok(pl.indexOf("'alpha'") >= 0 && pl.indexOf("'beta'") >= 0 && pl.charAt(0) == "[" && pl.charAt(pl.length - 1) == "]",
			"getPortalList lists visible joints", pl);
	}

	static function testJointsLimits() {
		sec("Joints: capacity limits (128 joints, 256 users)");

		// 128 joints per owner
		var j = newJoints();
		j.addUser(1);
		var allOk = true;
		for (i in 0...128) if (j.create(1, Bytes.ofString("j" + i)) != i) allOk = false;
		ok(allOk, "owner can create joints 0..127");
		eqInt("129th create -> -1 (full)", j.create(1, Bytes.ofString("overflow")), -1);

		// 128 in-joints per user
		var j2 = newJoints();
		j2.addUser(500); // the joiner
		for (o in 0...129) {
			j2.addUser(1000 + o);
			j2.create(1000 + o, Bytes.ofString("room" + o));
		}
		var joinOk = true;
		for (o in 0...128) if (j2.connect(500, Bytes.ofString("room" + o)).jointNrIn != o) joinOk = false;
		ok(joinOk, "user can enter joints 0..127");
		eqInt("129th enter -> -5 (user full)", j2.connect(500, Bytes.ofString("room128")).userNr, -5);

		// 256 users per joint
		var j3 = newJoints();
		j3.addUser(1);
		j3.create(1, Bytes.ofString("big"));
		var fillOk = true;
		for (u in 0...256) {
			j3.addUser(2000 + u);
			if (j3.connect(2000 + u, Bytes.ofString("big")).userNr != u) fillOk = false;
		}
		ok(fillOk, "joint accepts users 0..255");
		j3.addUser(9999);
		eqInt("257th user -> -4 (joint full)", j3.connect(9999, Bytes.ofString("big")).userNr, -4);
	}

	// ------------------------------------------------------------- WebSocket
	// build a masked client->server frame, as a browser would send
	static function maskFrame(opcode:Int, payload:Bytes, fin:Bool):Bytes {
		var mask = Bytes.ofString("MASK"); // deterministic 4-byte mask
		var buf = new BytesBuffer();
		buf.addByte((fin ? 0x80 : 0x00) | opcode);
		var n = payload.length;
		if (n < 126) {
			buf.addByte(0x80 | n);
		} else {
			buf.addByte(0x80 | 126);
			buf.addByte((n >> 8) & 0xFF);
			buf.addByte(n & 0xFF);
		}
		buf.addBytes(mask, 0, 4);
		for (i in 0...n) buf.addByte(payload.get(i) ^ mask.get(i % 4));
		return buf.getBytes();
	}

	static function testWebSocketCodec() {
		sec("WebSocket: frame encode/decode");

		// encode small binary frame
		eqBytes("encode small binary", WebSocket.encodeBinary(Bytes.ofString("hi")), [0x82, 2, 0x68, 0x69]);

		// encode 200-byte frame -> extended 16-bit length
		var big = Bytes.alloc(200);
		var enc = WebSocket.encodeBinary(big);
		ok(enc.get(0) == 0x82 && enc.get(1) == 126 && enc.get(2) == 0 && enc.get(3) == 200 && enc.length == 204,
			"encode 200-byte binary uses 16-bit length header");

		// decode a single masked frame
		var frame = maskFrame(0x2, Bytes.ofString("hello"), true);
		var r = WebSocket.decode(frame, Bin.EMPTY);
		ok(r.messages.length == 1 && r.messages[0].toString() == "hello", "decode single masked binary frame");
		ok(r.rest.length == 0 && !r.close && r.pongs.length == 0, "decode leaves no rest / no control");

		// roundtrip arbitrary bytes through mask + decode
		var payload = Bin.of([0, 128, 255, 1, 2, 3, 0]);
		var rt = WebSocket.decode(maskFrame(0x2, payload, true), Bin.EMPTY);
		eqBytes("roundtrip binary payload", rt.messages[0], [0, 128, 255, 1, 2, 3, 0]);

		// two frames in one buffer
		var two = Bin.concat(maskFrame(0x2, Bytes.ofString("ab"), true), maskFrame(0x2, Bytes.ofString("cd"), true));
		var r2 = WebSocket.decode(two, Bin.EMPTY);
		ok(r2.messages.length == 2 && r2.messages[0].toString() == "ab" && r2.messages[1].toString() == "cd", "decode two frames in one buffer");

		// REGRESSION: two *separate* complete messages, feeding frag back between
		// calls (as a connection does). This is the path that crashed when frag was
		// a reused BytesBuffer consumed by getBytes(): the 2nd call threw OutsideBounds.
		var s1 = WebSocket.decode(maskFrame(0x2, Bytes.ofString("one"), true), Bin.EMPTY);
		ok(s1.messages.length == 1 && s1.messages[0].toString() == "one", "sequential message #1 decodes");
		var s2 = WebSocket.decode(maskFrame(0x2, Bytes.ofString("two"), true), s1.frag);
		ok(s2.messages.length == 1 && s2.messages[0].toString() == "two", "sequential message #2 decodes (no reused-buffer crash)");

		// fragmented message: binary(fin=0) + continuation(fin=1), feeding frag back
		var part1 = maskFrame(0x2, Bytes.ofString("Hel"), false);
		var part2 = maskFrame(0x0, Bytes.ofString("lo!"), true);
		var fr1 = WebSocket.decode(part1, Bin.EMPTY);
		ok(fr1.messages.length == 0 && fr1.frag.toString() == "Hel", "fragment 1 yields no message, frag carried");
		var fr2 = WebSocket.decode(part2, fr1.frag);
		ok(fr2.messages.length == 1 && fr2.messages[0].toString() == "Hello!", "continuation reassembles fragmented message");
		// ...and a further complete message after a reassembly still works
		var fr3 = WebSocket.decode(maskFrame(0x2, Bytes.ofString("next"), true), fr2.frag);
		ok(fr3.messages.length == 1 && fr3.messages[0].toString() == "next", "complete message after reassembly still works");

		// partial frame -> buffered as rest, no message
		var full = maskFrame(0x2, Bytes.ofString("partial"), true);
		var half = full.sub(0, 5);
		var rp = WebSocket.decode(half, Bin.EMPTY);
		ok(rp.messages.length == 0 && rp.rest.length == 5, "incomplete frame kept as rest");

		// ping -> pong with same payload; close -> flagged
		var ping = WebSocket.decode(maskFrame(0x9, Bytes.ofString("pp"), true), Bin.EMPTY);
		ok(ping.pongs.length == 1 && ping.pongs[0].toString() == "pp", "ping yields pong payload");
		var enc2 = WebSocket.encodePong(Bytes.ofString("pp"));
		eqBytes("encodePong frame", enc2, [0x8A, 2, 0x70, 0x70]);
		var close = WebSocket.decode(maskFrame(0x8, Bytes.alloc(0), true), Bin.EMPTY);
		ok(close.close, "close frame sets close flag");
	}

	static function testHandshake() {
		sec("WebSocket: handshake (RFC 6455 vector)");

		// incomplete header -> null
		ok(WebSocket.parseHandshake(Bytes.ofString("GET / HTTP/1.1\r\nHost: x\r\n")) == null, "incomplete handshake -> null");

		// RFC 6455 example key/accept
		var req = "GET /chat HTTP/1.1\r\nHost: server.example.com\r\nUpgrade: websocket\r\n"
			+ "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
			+ "Sec-WebSocket-Version: 13\r\n\r\nTRAILER";
		var res = WebSocket.parseHandshake(Bytes.ofString(req));
		ok(res != null, "handshake parsed");
		var text = res.response.toString();
		ok(text.indexOf("101 Switching Protocols") >= 0, "response is HTTP 101");
		ok(text.indexOf("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") >= 0, "correct RFC 6455 accept key");
		ok(res.consumed == req.length - "TRAILER".length, "consumed stops at end of header, leaving trailing bytes");
	}

	// ---------------------------------------------------------------- Config
	static function testConfig() {
		sec("Config: defaults + file parsing");

		var def = new Config();
		eqInt("default port 7680", def.getInt("port"), 7680);
		eqInt("default max_connections_per_ip 13", def.getInt("max_connections_per_ip"), 13);
		eqStr("default logging on", def.get("logging"), "on");

		var tmp = "bin/_test_cfg.conf";
		sys.FileSystem.createDirectory("bin");
		sys.io.File.saveContent(tmp, "# a comment\nport = 9999\nlogging = off\n"
			+ "max_connections_per_ip = not_a_number\nbogus_key = whatever\naddress = example.com\n");
		var c = Config.read(tmp);
		eqInt("override port 9999", c.getInt("port"), 9999);
		eqStr("override logging off", c.get("logging"), "off");
		eqStr("address parsed", c.get("address"), "example.com");
		eqInt("invalid number keeps default 13", c.getInt("max_connections_per_ip"), 13);
		ok(c.getBool("logging") == false, "getBool reflects off");
		sys.FileSystem.deleteFile(tmp);
	}
}
