package peote.server;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.crypto.Base64;
// peote.server.Sha1 (same package) — a pure-Haxe SHA-1, so the handshake needs no
// native crypto (notably HashLink's fmt.hdll).

typedef HandshakeResult = {
	response:Bytes, // the HTTP 101 response to send back
	consumed:Int // number of bytes consumed from the input (rest is frame data)
};

typedef DecodeResult = {
	messages:Array<Bytes>, // complete application messages (binary/text, reassembled)
	pongs:Array<Bytes>, // pong payloads to send in reply to received pings
	close:Bool, // a close frame was received
	rest:Bytes, // undecoded trailing bytes (incomplete frame)
	frag:Bytes // payload of a message still being reassembled (feed back next call)
};

/**
	Minimal, dependency-free WebSocket support for the server side.

	Replaces the original's use of `Protocol::WebSocket::Handshake::Server` and
	`Protocol::WebSocket::Frame`. Only what a relay needs: the server handshake
	(SHA1 + Base64 accept key) and binary/text frame decode/encode, plus close
	and ping/pong handling. Fragmented messages are reassembled.
*/
class WebSocket {
	static inline var GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

	/**
		Parse an HTTP upgrade request out of `buf`. Returns null while the header
		is still incomplete (no CRLFCRLF yet), otherwise the 101 response and the
		number of header bytes consumed.
	*/
	public static function parseHandshake(buf:Bytes):Null<HandshakeResult> {
		var text = buf.toString();
		var end = text.indexOf("\r\n\r\n");
		if (end < 0) return null; // header not complete yet
		var header = text.substr(0, end);

		var key:String = null;
		for (line in header.split("\r\n")) {
			var c = line.indexOf(":");
			if (c < 0) continue;
			var name = StringTools.trim(line.substr(0, c)).toLowerCase();
			if (name == "sec-websocket-key") {
				key = StringTools.trim(line.substr(c + 1));
				break;
			}
		}

		var accept = (key != null) ? Base64.encode(Sha1.make(Bytes.ofString(key + GUID))) : "";
		var response = "HTTP/1.1 101 Switching Protocols\r\n"
			+ "Upgrade: websocket\r\n"
			+ "Connection: Upgrade\r\n"
			+ "Sec-WebSocket-Accept: " + accept + "\r\n"
			+ "\r\n";

		return {response: Bytes.ofString(response), consumed: end + 4};
	}

	/**
		Decode as many complete frames as `buf` holds. `fragIn` carries the payload
		of a message split across several frames (empty on the first call); pass the
		returned `frag` back in on the next call for the same connection.

		A plain `Bytes` accumulator is used deliberately: reusing a `BytesBuffer`
		across calls is unsafe because `getBytes()` consumes it.
	*/
	public static function decode(buf:Bytes, fragIn:Bytes):DecodeResult {
		var messages:Array<Bytes> = [];
		var pongs:Array<Bytes> = [];
		var close = false;
		var frag:Bytes = (fragIn != null) ? fragIn : Bin.EMPTY;
		var pos = 0;
		var len = buf.length;

		while (true) {
			if (len - pos < 2) break; // need at least the two header bytes
			var start = pos;
			var b0 = buf.get(pos++);
			var b1 = buf.get(pos++);
			var fin = (b0 & 0x80) != 0;
			var opcode = b0 & 0x0F;
			var masked = (b1 & 0x80) != 0;
			var payloadLen = b1 & 0x7F;

			if (payloadLen == 126) {
				if (len - pos < 2) { pos = start; break; }
				payloadLen = (buf.get(pos) << 8) | buf.get(pos + 1);
				pos += 2;
			} else if (payloadLen == 127) {
				if (len - pos < 8) { pos = start; break; }
				// 64-bit length; we only support the low 32 bits (payloads are small here)
				payloadLen = 0;
				for (i in 0...8) payloadLen = (payloadLen << 8) | buf.get(pos + i);
				pos += 8;
			}

			var mask:Bytes = null;
			if (masked) {
				if (len - pos < 4) { pos = start; break; }
				mask = buf.sub(pos, 4);
				pos += 4;
			}

			if (len - pos < payloadLen) { pos = start; break; } // frame not fully arrived

			var payload = buf.sub(pos, payloadLen);
			pos += payloadLen;
			if (masked) {
				for (i in 0...payloadLen) payload.set(i, payload.get(i) ^ mask.get(i % 4));
			}

			switch (opcode) {
				case 0x0, 0x1, 0x2: // continuation / text / binary
					frag = (frag.length == 0) ? payload : Bin.concat(frag, payload);
					if (fin) {
						messages.push(frag);
						frag = Bin.EMPTY;
					}
				case 0x8: // close
					close = true;
				case 0x9: // ping -> reply pong with same payload
					pongs.push(payload);
				case 0xA: // pong -> ignore
				default: // unknown control frame -> ignore
			}
		}

		var rest = (pos < len) ? buf.sub(pos, len - pos) : Bin.EMPTY;
		return {messages: messages, pongs: pongs, close: close, rest: rest, frag: frag};
	}

	/** Encode an unmasked server->client binary frame. */
	public static function encodeBinary(payload:Bytes):Bytes {
		return encodeFrame(0x2, payload);
	}

	/** Encode an unmasked pong frame. */
	public static function encodePong(payload:Bytes):Bytes {
		return encodeFrame(0xA, payload);
	}

	static function encodeFrame(opcode:Int, payload:Bytes):Bytes {
		var buf = new BytesBuffer();
		buf.addByte(0x80 | opcode); // FIN + opcode
		var n = payload.length;
		if (n < 126) {
			buf.addByte(n); // unmasked (server frames must not be masked)
		} else if (n <= 0xFFFF) {
			buf.addByte(126);
			buf.addByte((n >> 8) & 0xFF);
			buf.addByte(n & 0xFF);
		} else {
			buf.addByte(127);
			buf.addByte(0);
			buf.addByte(0);
			buf.addByte(0);
			buf.addByte(0);
			buf.addByte((n >> 24) & 0xFF);
			buf.addByte((n >> 16) & 0xFF);
			buf.addByte((n >> 8) & 0xFF);
			buf.addByte(n & 0xFF);
		}
		buf.addBytes(payload, 0, payload.length);
		return buf.getBytes();
	}
}
