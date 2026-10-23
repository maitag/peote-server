package peote.server;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;

/**
	Small byte helpers used throughout the joint protocol.

	The original Perl worked on byte strings and used `pack("C1", ...)` / `unpack`.
	Here everything is `haxe.io.Bytes`; these helpers cover the handful of
	operations the port needs (concat, an empty singleton, and building a chunk
	out of a list of byte values).
*/
class Bin {
	public static var EMPTY(default, null):Bytes = Bytes.alloc(0);

	/** Concatenate two byte buffers into a fresh one. */
	public static inline function concat(a:Bytes, b:Bytes):Bytes {
		var buf = new BytesBuffer();
		buf.addBytes(a, 0, a.length);
		buf.addBytes(b, 0, b.length);
		return buf.getBytes();
	}

	/** Build a byte buffer from a list of integer values (each masked to a byte). */
	public static function of(values:Array<Int>):Bytes {
		var b = Bytes.alloc(values.length);
		for (i in 0...values.length) b.set(i, values[i] & 0xFF);
		return b;
	}

	public static inline function one(v:Int):Bytes {
		var b = Bytes.alloc(1);
		b.set(0, v & 0xFF);
		return b;
	}
}
