package peote.server;

import haxe.io.Bytes;

/**
	Minimal, dependency-free SHA-1 (RFC 3174) over bytes.

	Used for the WebSocket handshake accept key so the crypto is fully
	self-contained on every target. In particular it avoids `haxe.crypto.Sha1`,
	which on the HashLink target maps to the native `fmt.hdll` library (pulling in
	png/jpeg/vorbis) — with this, HL needs only its core runtime.

	All arithmetic is masked to 32 bits with `>>> 0` (not `& 0xFFFFFFFF`, which Haxe
	compiles to `& -1` — a no-op on 64-bit-Int targets like PHP). This keeps it
	correct on 32-bit-Int (neko/cpp/hl), arbitrary-precision-Int (python) and
	64-bit-Int (php) targets alike. Verified against RFC 3174 / NIST known-answer
	vectors in the unit tests and exercised on every runtime target by the WebSocket
	integration scenarios.
*/
class Sha1 {
	public static function make(msg:Bytes):Bytes {
		var h0 = 0x67452301, h1 = 0xEFCDAB89, h2 = 0x98BADCFE, h3 = 0x10325476, h4 = 0xC3D2E1F0;

		var ml = msg.length;
		// pad to a multiple of 64: append 0x80, then zeros, then the 64-bit big-endian
		// bit length. Messages here are tiny, so the high 32 bits of the length are 0.
		var totalLen = (((ml + 8) >> 6) + 1) << 6;
		var b = Bytes.alloc(totalLen);
		b.blit(0, msg, 0, ml);
		b.set(ml, 0x80);
		var bitLen = ml * 8;
		b.set(totalLen - 4, (bitLen >>> 24) & 0xFF);
		b.set(totalLen - 3, (bitLen >>> 16) & 0xFF);
		b.set(totalLen - 2, (bitLen >>> 8) & 0xFF);
		b.set(totalLen - 1, bitLen & 0xFF);

		var w = new Array<Int>();
		for (i in 0...80) w.push(0);

		var i = 0;
		while (i < totalLen) {
			for (t in 0...16) {
				w[t] = (b.get(i + t * 4) << 24) | (b.get(i + t * 4 + 1) << 16) | (b.get(i + t * 4 + 2) << 8) | b.get(i + t * 4 + 3);
			}
			for (t in 16...80) {
				w[t] = rotl(w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16], 1);
			}

			var a = h0, bb = h1, c = h2, d = h3, e = h4;
			for (t in 0...80) {
				var f, k;
				if (t < 20) { f = (bb & c) | (~bb & d); k = 0x5A827999; }
				else if (t < 40) { f = bb ^ c ^ d; k = 0x6ED9EBA1; }
				else if (t < 60) { f = (bb & c) | (bb & d) | (c & d); k = 0x8F1BBCDC; }
				else { f = bb ^ c ^ d; k = 0xCA62C1D6; }
				var tmp = add32(add32(add32(add32(rotl(a, 5), f), e), k), w[t]);
				e = d;
				d = c;
				c = rotl(bb, 30);
				bb = a;
				a = tmp;
			}

			h0 = add32(h0, a);
			h1 = add32(h1, bb);
			h2 = add32(h2, c);
			h3 = add32(h3, d);
			h4 = add32(h4, e);
			i += 64;
		}

		var out = Bytes.alloc(20);
		writeWord(out, 0, h0);
		writeWord(out, 4, h1);
		writeWord(out, 8, h2);
		writeWord(out, 12, h3);
		writeWord(out, 16, h4);
		return out;
	}

	// Keep the low 32 bits of a value. Built from a non-zero shift and `& 0xFFFF`:
	// `& 0xFFFFFFFF` is unusable (Haxe compiles it to `& -1`, a no-op on 64-bit ints)
	// and `x >>> 0` is unusable too (Haxe's unsigned shift short-circuits shift-by-0
	// and returns the value unmasked). This reconstructs the low 32 bits explicitly,
	// staying in [0, 2^32) on 64-bit-Int targets (PHP) and being a faithful identity
	// on 32-bit-Int targets (neko/cpp/hl).
	static inline function m32(x:Int):Int {
		return (x & 0xFFFF) | (((x >>> 16) & 0xFFFF) << 16);
	}

	static inline function add32(a:Int, b:Int):Int {
		return m32(a + b);
	}

	static inline function rotl(x:Int, n:Int):Int {
		x = m32(x); // bound x < 2^32 so `x << n` can't overflow into a float on PHP
		return m32((x << n) | (x >>> (32 - n)));
	}

	static inline function writeWord(b:Bytes, o:Int, v:Int):Void {
		b.set(o, (v >>> 24) & 0xFF);
		b.set(o + 1, (v >>> 16) & 0xFF);
		b.set(o + 2, (v >>> 8) & 0xFF);
		b.set(o + 3, v & 0xFF);
	}
}
