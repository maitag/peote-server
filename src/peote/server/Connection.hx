package peote.server;

import haxe.io.Bytes;
import sys.net.Socket;
import peote.server.Joints.UserIn;

enum abstract ConnState(Int) {
	var Handshake;
	var HandshakeWebSocket;
	var Connected;
}

/**
	One connected client — the per-session "heap" plus the joint-protocol parser
	from `Peote/Client.pm` (`_parse_client_input` and helpers).

	The parser is a byte-level state machine driven incrementally: bytes arrive in
	arbitrary pieces, so all parse state (`bytesLeft`, `jointNr`, `recieverId`,
	`command`, ...) lives on the connection and survives between reads, and any
	unconsumed tail is stashed in `inputLeft` for the next call. Sends to other
	users go through the owning `Server`.
*/
class Connection {
	public var id:Int; // session id == user id in the joints model
	public var socket:Socket;
	public var addr:String;
	public var port:Int;
	public var closed:Bool = false;

	public var state:ConnState = Handshake;
	public var isWebSocket:Bool = false;

	// outgoing buffer, flushed by the reactor
	public var outBuf:Bytes = Bin.EMPTY;

	// timers (absolute times from haxe.Timer.stamp(); <=0 means inactive)
	public var loginDeadline:Float = -1;
	public var nextAliveAt:Float = -1;

	// handshake / websocket framing buffers
	var handshakeBuf:Bytes = Bin.EMPTY;
	var wsBuf:Bytes = Bin.EMPTY;
	var wsFragment:Bytes = Bin.EMPTY; // payload of a WS message still being reassembled

	// ---- joint protocol parser state (the Perl $heap fields) ----
	var inputLeft:Bytes = Bin.EMPTY;
	var bytesLeft:Int = 0;
	var jointNr:Null<Int> = null;
	var recieverId:Null<Int> = null; // normal mode receiver (a user id)
	var recieverMap:Null<Map<Int, UserIn>> = null; // broadcast mode receivers
	var excludeRecieverNr:Null<Int> = null;
	var broadcast:Null<Int> = null;
	var first:Bytes = Bin.EMPTY;
	var command:Null<Int> = null;
	var commandNr:Null<Int> = null;

	var server:Server;

	public function new(server:Server, id:Int, socket:Socket, addr:String, port:Int) {
		this.server = server;
		this.id = id;
		this.socket = socket;
		this.addr = addr;
		this.port = port;
	}

	public inline function appendOut(b:Bytes):Void {
		outBuf = Bin.concat(outBuf, b);
	}

	// ---- inbound data, dispatched by connection state ----------------------

	public function feed(input:Bytes):Void {
		switch (state) {
			case Handshake, HandshakeWebSocket:
				handshakeFeed(input);
			case Connected:
				if (isWebSocket) {
					wsBuf = Bin.concat(wsBuf, input);
					decodeWebSocket();
				} else {
					parseJointInput(input);
				}
		}
	}

	// Port of client_handshake: sniff the first byte, run the websocket handshake
	// if it looks like an HTTP request, otherwise treat the stream as raw.
	function handshakeFeed(input:Bytes):Void {
		handshakeBuf = Bin.concat(handshakeBuf, input);

		if (state == Handshake) {
			if (handshakeBuf.length > 0 && handshakeBuf.get(0) == "G".code) {
				state = HandshakeWebSocket;
			} else {
				state = Connected;
			}
		}

		if (state == HandshakeWebSocket) {
			var res = WebSocket.parseHandshake(handshakeBuf);
			if (res != null) {
				isWebSocket = true;
				appendOut(res.response); // raw, un-framed handshake response
				state = Connected;
				loginDeadline = -1; // reached 'connected'
				wsBuf = (res.consumed < handshakeBuf.length) ? handshakeBuf.sub(res.consumed, handshakeBuf.length - res.consumed) : Bin.EMPTY;
				handshakeBuf = Bin.EMPTY;
				decodeWebSocket();
			}
		} else if (state == Connected) {
			// raw path: replay everything buffered so far into the joint parser
			loginDeadline = -1;
			var buffered = handshakeBuf;
			handshakeBuf = Bin.EMPTY;
			parseJointInput(buffered);
		}
	}

	function decodeWebSocket():Void {
		var r = WebSocket.decode(wsBuf, wsFragment);
		wsBuf = r.rest;
		wsFragment = r.frag;
		for (p in r.pongs) appendOut(WebSocket.encodePong(p));
		for (m in r.messages) if (m.length > 0) parseJointInput(m);
		if (r.close) server.disconnectClient(this);
	}

	// ---- the joint protocol -------------------------------------------------

	function parseJointInput(input:Bytes):Void {
		var buf = Bin.concat(inputLeft, input);
		inputLeft = Bin.EMPTY;
		var pos = 0;
		var len = buf.length;

		while (pos < len && !closed) {
			if (command != null) {
				// ===================== COMMAND CHUNK =====================
				if (commandNr == null) {
					if (len - pos >= 2) {
						commandNr = buf.get(pos++); // command_nr (client request id)
						bytesLeft = buf.get(pos++); // command payload size
					} else {
						inputLeft = buf.sub(pos, len - pos);
						break;
					}
				} else {
					if (len - pos >= bytesLeft) {
						pos = dispatchCommand(buf, pos);
						bytesLeft = 0;
						command = null;
						commandNr = null;
					} else {
						inputLeft = buf.sub(pos, len - pos);
						break;
					}
				}
			} else if (bytesLeft == 0) {
				// ===================== NEW DATA CHUNK ====================
				jointNr = null;
				recieverId = null;
				recieverMap = null;

				if (len - pos >= 2) {
					var size1 = buf.get(pos++);
					if (size1 < 128) {
						if (size1 == 0) {
							command = buf.get(pos++); // -> control command mode
						} else if (size1 == 1) {
							broadcast = buf.get(pos++); // -> broadcast mode
						} else {
							bytesLeft = size1; // small chunk
						}
					} else {
						var size2 = buf.get(pos++);
						bytesLeft = (size1 - 128) * 256 + size2; // big chunk
					}
				} else {
					inputLeft = buf.sub(pos, len - pos);
					break;
				}
			} else {
				// ===================== DATA CHUNK BODY ===================
				if (jointNr == null) {
					jointNr = buf.get(pos++); // grab joint_nr
					bytesLeft--;

					if (jointNr < 128) {
						// a member sending TO the joint owner
						var t = server.joints.toJoint(id, jointNr);
						recieverId = t.userIdOwn;
						if (t.jointNrOwn > -1) {
							first = Bin.of([t.jointNrOwn + 128, t.userNrIn]);
							if (len - pos > 0) pos = sendAnzBytes(buf, pos, len, recieverId);
						}
						// else: joint gone; recieverId is -1, remaining bytes are drained below
					}
					// else (joint_nr >= 128): owner sending; resolve receiver next iteration
				} else if (broadcast == null) {
					// ---------------- NORMAL MODE ----------------
					if (recieverId == null) {
						var recieverNr = buf.get(pos++); // grab reciever_nr
						bytesLeft--;
						var f = server.joints.fromJoint(id, jointNr - 128, recieverNr);
						recieverId = f.userIdIn;
						if (f.jointNrIn > -1) {
							first = Bin.one(f.jointNrIn);
							if (len - pos > 0) pos = sendAnzBytes(buf, pos, len, recieverId);
						}
						// else: user gone; recieverId is -1, remaining bytes drained via the rest branch
					} else {
						// continuation of the current chunk
						pos = sendAnzBytes(buf, pos, len, recieverId);
					}
				} else {
					// ---------------- BROADCAST MODE ----------------
					if (recieverMap == null) {
						if (broadcast == 0) {
							excludeRecieverNr = buf.get(pos++); // grab exclude_reciever_nr
							bytesLeft--;
						} else {
							excludeRecieverNr = null;
						}
						recieverMap = server.joints.fromJointBroadcast(id, jointNr - 128);
						if (recieverMap != null) {
							if (len - pos > 0) {
								pos = broadcastAnzBytes(buf, pos, len);
								if (bytesLeft == 0) broadcast = null;
							}
						} else {
							broadcast = null; // joint gone
						}
					} else {
						pos = broadcastAnzBytes(buf, pos, len);
						if (bytesLeft == 0) broadcast = null;
					}
				}
			}
		}
	}

	// Port of _send_anz_bytes: send up to bytesLeft bytes of the current chunk,
	// prefixed with `first`, to recieverId. Returns the new cursor position.
	function sendAnzBytes(buf:Bytes, pos:Int, len:Int, recieverId:Int):Int {
		var avail = len - pos;
		var inputSend:Bytes;
		if (bytesLeft >= avail) {
			inputSend = buf.sub(pos, avail);
			bytesLeft -= avail;
			pos = len;
		} else {
			inputSend = buf.sub(pos, bytesLeft);
			pos += bytesLeft;
			bytesLeft = 0;
		}
		server.sendChunk(recieverId, Bin.concat(first, inputSend));
		return pos;
	}

	// Port of _broadcast_anz_bytes: send the current chunk to every member of the
	// joint, except the excluded slot when one was given.
	function broadcastAnzBytes(buf:Bytes, pos:Int, len:Int):Int {
		var avail = len - pos;
		var inputSend:Bytes;
		if (bytesLeft >= avail) {
			inputSend = buf.sub(pos, avail);
			bytesLeft -= avail;
			pos = len;
		} else {
			inputSend = buf.sub(pos, bytesLeft);
			pos += bytesLeft;
			bytesLeft = 0;
		}
		for (k in recieverMap.keys()) {
			if (excludeRecieverNr == null || excludeRecieverNr != k) {
				var v = recieverMap.get(k);
				server.sendChunk(v.userIdIn, Bin.concat(Bin.one(v.jointNrIn), inputSend));
			}
		}
		return pos;
	}

	// Handle a control command (0 create, 1 enter, 2 leave, 3 delete). Returns the
	// new cursor position after consuming the command payload.
	function dispatchCommand(buf:Bytes, pos:Int):Int {
		switch (command) {
			case 0: // CREATE OWN JOINT
				var jointId = buf.sub(pos, bytesLeft);
				pos += bytesLeft;
				server.joints.addUser(id);
				var jointNr = server.joints.create(id, jointId);
				if (jointNr > -1) {
					server.logger.log('[$id] Client $addr:$port GIVE JOINT\n');
					server.sendCommandChunk(id, Bin.of([commandNr, 0, jointNr]));
				} else {
					server.sendCommandChunk(id, Bin.of([commandNr, 1, -jointNr]));
					server.logger.log('[$id] Client $addr:$port FAILS TO CREATE JOINT $jointNr\n');
				}

			case 1: // ENTER IN JOINT
				var jointId = buf.sub(pos, bytesLeft);
				pos += bytesLeft;
				server.joints.addUser(id);
				var c = server.joints.connect(id, jointId);
				if (c.userNr > -1) {
					server.logger.log('[$id] Client $addr:$port GET JOINT\n');
					server.sendCommandChunk(id, Bin.of([commandNr, 0, c.jointNrIn]));
					// tell the OWNER a new user connected: servercommand 0
					server.sendCommandChunk(c.ownerId, Bin.of([0, 0, c.ownerNr, c.userNr]));
				} else {
					server.logger.log('[$id] Client $addr:$port FAILS TO ENTER\n');
					server.sendCommandChunk(id, Bin.of([commandNr, 1, -c.userNr]));
				}

			case 2: // LEAVE JOINT
				var jointNrIn = buf.get(pos++);
				var d = server.joints.disconnect(id, jointNrIn);
				if (d.userIdOwn > -1) {
					// notify owner: servercommand 1 (user disconnects), reason 0
					server.sendCommandChunk(d.userIdOwn, Bin.of([0, 1, d.jointNrOwn, d.userNrIn, 0]));
				}

			case 3: // DELETE JOINT
				var jointNrOwn = buf.get(pos++);
				var list = server.joints.deleteJoint(id, jointNrOwn);
				if (list != null) {
					for (e in list) {
						// notify member: servercommand 2 (joint deleted), reason 0
						server.sendCommandChunk(e.recipient, Bin.of([0, 2, e.jointNr, 0]));
					}
				}

			default: // unknown command -> error or DOS attempt
				server.logger.log('[$id] Client $addr:$port COMMAND FAILURE\n');
				server.disconnectClient(this);
		}
		return pos;
	}
}
