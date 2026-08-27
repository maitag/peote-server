// End-to-end integration harness for the Haxe peote-server port.
//
// Spawns the compiled Neko server and drives real TCP and WebSocket clients,
// asserting the exact bytes the server relays. Covers the joint protocol
// (create / enter / relay / broadcast / leave / delete / keep-alive), streaming
// edge cases (fragmentation, coalescing, big chunks), robustness (malformed
// input, connection limits), disconnect notifications, joint isolation, and
// WebSocket relay (ws<->ws and raw<->ws).
//
//   haxe build.hxml && node test/harness.js

const net = require('net');
const cp = require('child_process');
const crypto = require('crypto');
const path = require('path');

const PORT = 7681;

// Which server build to launch. Defaults to the Neko build; override to run the
// same suite against another target, e.g.:
//   SERVER_CMD=python3 SERVER_ARGS=bin/peote-server.py node test/harness.js
//   SERVER_CMD=hl      SERVER_ARGS=bin/peote-server.hl node test/harness.js
//   SERVER_CMD=bin/cpp/Main SERVER_ARGS= node test/harness.js
const SERVER_CMD = process.env.SERVER_CMD || 'neko';
const SERVER_ARGS = process.env.SERVER_ARGS !== undefined
  ? (process.env.SERVER_ARGS ? process.env.SERVER_ARGS.split(' ') : [])
  : ['bin/peote-server.n'];
const STARTUP_MS = process.env.STARTUP_MS ? parseInt(process.env.STARTUP_MS,10) : 600;
function spawnServer(configPath) {
  return cp.spawn(SERVER_CMD, [...SERVER_ARGS, configPath], { cwd: ROOT });
}
const HOST = 'localhost';
const ROOT = path.resolve(__dirname, '..');
const GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

let failures = 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const hex = (buf) => [...buf].join(',');

// ---- shared client base: accumulates received (application) bytes in rx ----
class Client {
  constructor(name) { this.name = name; this.rx = Buffer.alloc(0); }
  push(bytes) { this.rx = Buffer.concat([this.rx, Buffer.from(bytes)]); }

  async waitFor(len, ms) {
    const start = Date.now();
    while (this.rx.length < len) { if (Date.now() - start > ms) break; await sleep(10); }
  }
  async expect(label, expected, ms = 2000) {
    const exp = Buffer.from(expected);
    await this.waitFor(exp.length, ms);
    const got = this.rx.slice(0, exp.length);
    if (Buffer.compare(got, exp) === 0) {
      console.log(`  ok   [${this.name}] ${label}: [${hex(exp)}]`);
    } else {
      failures++;
      console.log(`  FAIL [${this.name}] ${label}: expected [${hex(exp)}] got [${hex(got)}] (rx=[${hex(this.rx)}])`);
    }
    this.rx = this.rx.slice(exp.length);
  }
  expectIdle(label) {
    if (this.rx.length === 0) console.log(`  ok   [${this.name}] ${label}: idle`);
    else { failures++; console.log(`  FAIL [${this.name}] ${label}: expected idle got [${hex(this.rx)}]`); }
  }
}

class RawClient extends Client {
  connect() {
    return new Promise((resolve, reject) => {
      this.sock = net.connect(PORT, HOST, () => resolve());
      this.closed = false;
      this.sock.on('data', (d) => this.push(d));
      this.sock.on('close', () => { this.closed = true; });
      this.sock.on('error', () => {});
      this.sock.once('error', reject);
    });
  }
  send(buf) { this.sock.write(Buffer.from(buf)); }
  close() { if (this.sock) this.sock.destroy(); }
  async waitClosed(ms = 2000) {
    const start = Date.now();
    while (!this.closed) { if (Date.now() - start > ms) break; await sleep(10); }
    return this.closed;
  }
}

// A minimal WebSocket client: handshake, masked binary sends, decode server frames.
class WsClient extends Client {
  connect() {
    return new Promise((resolve, reject) => {
      this.sock = net.connect(PORT, HOST);
      this.closed = false;
      this.hsBuf = Buffer.alloc(0);
      this.frameBuf = Buffer.alloc(0);
      this.done = false;
      this.sock.on('close', () => { this.closed = true; });
      this.sock.on('error', () => {});
      this.sock.on('connect', () => {
        this.key = crypto.randomBytes(16).toString('base64');
        this.sock.write(
          'GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
          'Sec-WebSocket-Key: ' + this.key + '\r\nSec-WebSocket-Version: 13\r\n\r\n');
      });
      this.sock.on('data', (d) => {
        if (!this.done) {
          this.hsBuf = Buffer.concat([this.hsBuf, d]);
          const end = this.hsBuf.indexOf('\r\n\r\n');
          if (end < 0) return;
          const header = this.hsBuf.slice(0, end).toString();
          const accept = crypto.createHash('sha1').update(this.key + GUID).digest('base64');
          if (!/101 Switching Protocols/.test(header) || !header.includes('Sec-WebSocket-Accept: ' + accept)) {
            reject(new Error('bad ws handshake: ' + header)); return;
          }
          this.done = true;
          this.frameBuf = this.hsBuf.slice(end + 4);
          this.decode();
          resolve();
        } else {
          this.frameBuf = Buffer.concat([this.frameBuf, d]);
          this.decode();
        }
      });
    });
  }
  // decode unmasked server frames, appending payloads to rx
  decode() {
    let b = this.frameBuf, pos = 0;
    while (b.length - pos >= 2) {
      const b1 = b[pos + 1];
      let len = b1 & 0x7f, hlen = 2;
      if (len === 126) { if (b.length - pos < 4) break; len = (b[pos + 2] << 8) | b[pos + 3]; hlen = 4; }
      else if (len === 127) { break; } // not used by this server for our payloads
      if (b.length - pos < hlen + len) break;
      const opcode = b[pos] & 0x0f;
      const payload = b.slice(pos + hlen, pos + hlen + len);
      pos += hlen + len;
      if (opcode === 0x1 || opcode === 0x2 || opcode === 0x0) this.push(payload);
    }
    this.frameBuf = b.slice(pos);
  }
  send(buf) {
    const payload = Buffer.from(buf);
    const mask = crypto.randomBytes(4);
    const n = payload.length;
    let header;
    if (n < 126) header = Buffer.from([0x82, 0x80 | n]);
    else header = Buffer.from([0x82, 0x80 | 126, (n >> 8) & 0xff, n & 0xff]);
    const masked = Buffer.alloc(n);
    for (let i = 0; i < n; i++) masked[i] = payload[i] ^ mask[i % 4];
    this.sock.write(Buffer.concat([header, mask, masked]));
  }
  close() { if (this.sock) this.sock.destroy(); }
}

// deterministic PRNG (LCG) so stress-test failures reproduce
function makeRng(seed) {
  let s = seed >>> 0;
  return () => { s = (Math.imul(s, 1664525) + 1013904223) >>> 0; return s / 4294967296; };
}

// A full raw peote-net client: parses the server's framing into owner/member data
// and command responses, and can create/enter joints and send in either direction.
// Used by the echo stress test (adapted from peote-net-test's methodology).
class PeoteClient {
  constructor(name) {
    this.name = name; this.rx = Buffer.alloc(0);
    this.cmdNr = 10; this.pending = new Map();
    this.onOwnerData = null;  // (jointNrOwn, userNr, payload)  owner receives from a member
    this.onMemberData = null; // (jointNrIn, payload)           member receives from the owner
  }
  connect() {
    return new Promise((resolve, reject) => {
      this.sock = net.connect(PORT, HOST, () => resolve());
      this.sock.on('data', (d) => { this.rx = Buffer.concat([this.rx, d]); this.parse(); });
      this.sock.on('error', () => {});
      this.sock.once('error', reject);
    });
  }
  close() { if (this.sock) this.sock.destroy(); }

  // reassemble complete chunks by their declared length (handles TCP split/coalesce)
  parse() {
    let b = this.rx, pos = 0;
    while (true) {
      if (b.length - pos < 1) break;
      const size1 = b[pos];
      if (size1 === 0) {                          // command chunk: [0][len][payload]
        if (b.length - pos < 2) break;
        const len = b[pos + 1];
        if (b.length - pos < 2 + len) break;
        this.onCommand(b.slice(pos + 2, pos + 2 + len));
        pos += 2 + len;
      } else {
        let hdr, dataLen;
        if (size1 < 128) { hdr = 1; dataLen = size1; }
        else { if (b.length - pos < 2) break; hdr = 2; dataLen = (size1 - 128) * 256 + b[pos + 1]; }
        if (b.length - pos < hdr + dataLen) break;
        this.onDataChunk(b.slice(pos + hdr, pos + hdr + dataLen));
        pos += hdr + dataLen;
      }
    }
    this.rx = b.slice(pos);
  }
  onCommand(payload) {
    const first = payload[0];
    if (this.pending.has(first)) { const r = this.pending.get(first); this.pending.delete(first); r(payload); }
    // otherwise it's a server notification (0/1/2) or keep-alive -> ignore
  }
  onDataChunk(body) {
    const j = body[0];
    if (j >= 128) { if (this.onOwnerData) this.onOwnerData(j - 128, body[1], body.slice(2)); }
    else { if (this.onMemberData) this.onMemberData(j, body.slice(1)); }
  }
  sendCommand(cmd, payloadBytes) {
    const nr = this.cmdNr++; if (this.cmdNr > 250) this.cmdNr = 10;
    return new Promise((resolve) => {
      this.pending.set(nr, resolve);
      this.sock.write(Buffer.from([0, cmd, nr, payloadBytes.length, ...payloadBytes]));
    });
  }
  async create(name) { const p = await this.sendCommand(0, [...Buffer.from(name)]); return { status: p[1], nr: p[2] }; }
  async enter(name) { const p = await this.sendCommand(1, [...Buffer.from(name)]); return { status: p[1], nr: p[2] }; }
  frame(body) {
    const L = body.length;
    const hdr = L < 128 ? [L] : [(L >> 8) + 128, L & 255];
    return Buffer.from([...hdr, ...body]);
  }
  sendToOwner(jointNrIn, payload) { this.sock.write(this.frame(Buffer.from([jointNrIn, ...payload]))); }
  sendToMember(jointNrOwn, userNr, payload) { this.sock.write(this.frame(Buffer.from([jointNrOwn + 128, userNr, ...payload]))); }
}

const ROOM = [...Buffer.from('room')];

// -------------------------------------------------------------- scenarios ---
async function rawScenario() {
  console.log('\n== raw TCP: create / enter / relay / broadcast / leave / delete / keep-alive ==');
  const A = new RawClient('A'); await A.connect(); await sleep(150);
  A.send([0, 0, 7, 4, ...ROOM]);
  await A.expect('create ok', [0, 3, 7, 0, 0]);

  const Bc = new RawClient('B'); await Bc.connect(); await sleep(150);
  Bc.send([0, 1, 9, 4, ...ROOM]);
  await Bc.expect('enter ok', [0, 3, 9, 0, 0]);
  await A.expect('owner sees B connect', [0, 4, 0, 0, 0, 0]);

  Bc.send([3, 0, 0x68, 0x69]);
  await A.expect('owner receives from B', [4, 128, 0, 0x68, 0x69]);

  A.send([4, 128, 0, 0x79, 0x6f]);
  await Bc.expect('member receives from A', [3, 0, 0x79, 0x6f]);

  const C = new RawClient('C'); await C.connect(); await sleep(150);
  C.send([0, 1, 11, 4, ...ROOM]);
  await C.expect('C enter ok', [0, 3, 11, 0, 0]);
  await A.expect('owner sees C connect', [0, 4, 0, 0, 0, 1]);

  A.send([1, 1, 3, 128, 0x41, 0x42]);
  await Bc.expect('B gets broadcast', [3, 0, 0x41, 0x42]);
  await C.expect('C gets broadcast', [3, 0, 0x41, 0x42]);

  A.send([1, 0, 4, 128, 0, 0x43, 0x44]);
  await C.expect('C gets excl-broadcast', [3, 0, 0x43, 0x44]);
  await sleep(200);
  Bc.expectIdle('B excluded from broadcast');

  Bc.send([0, 2, 13, 1, 0]);
  await A.expect('owner sees B leave', [0, 5, 0, 1, 0, 0, 0]);

  A.send([0, 3, 15, 1, 0]);
  await C.expect('C sees joint deleted', [0, 4, 0, 2, 0, 0]);

  console.log('  .. waiting ~5s for keep-alive ..');
  await C.expect('C keep-alive', [0, 4, 0, 255, 0, 0], 6500);

  A.close(); Bc.close(); C.close();
}

async function edgeScenario() {
  console.log('\n== edge: fragmentation, coalescing, big chunks, errors ==');

  // fragmented create across separate reads
  const D = new RawClient('D'); await D.connect(); await sleep(100);
  D.send([0, 0]); await sleep(60);
  D.send([31, 2]); await sleep(60);
  D.send([120]); await sleep(60);
  D.send([121]);
  await D.expect('fragmented create ok', [0, 3, 31, 0, 0]);

  // two commands coalesced into one write -> two responses
  const E = new RawClient('E'); await E.connect(); await sleep(100);
  E.send([0, 0, 51, 1, 0x61, 0, 0, 52, 1, 0x62]); // create "a" then create "b"
  await E.expect('coalesced create #1', [0, 3, 51, 0, 0]);
  await E.expect('coalesced create #2', [0, 3, 52, 0, 1]);

  // big chunk owner -> member, and the same split across two writes
  const O = new RawClient('O'); await O.connect(); await sleep(100);
  O.send([0, 0, 33, 3, 0x62, 0x69, 0x67]); await O.expect('O create ok', [0, 3, 33, 0, 0]);
  const F = new RawClient('F'); await F.connect(); await sleep(100);
  F.send([0, 1, 35, 3, 0x62, 0x69, 0x67]); await F.expect('F enter ok', [0, 3, 35, 0, 0]);
  await O.expect('O sees F connect', [0, 4, 0, 0, 0, 0]);

  const data = []; for (let i = 0; i < 200; i++) data.push(65 + (i % 26));
  const body = [128, 0, ...data];
  const s1 = (body.length >> 8) + 128, s2 = body.length & 255;
  O.send([s1, s2, ...body]);
  const relayed = [0, ...data];
  const rs1 = (relayed.length >> 8) + 128, rs2 = relayed.length & 255;
  await F.expect('F gets 200-byte big chunk', [rs1, rs2, ...relayed]);

  // errors: enter missing joint, duplicate create
  const G = new RawClient('G'); await G.connect(); await sleep(100);
  G.send([0, 1, 37, 4, ...[...Buffer.from('nope')]]);
  await G.expect('enter missing joint err', [0, 3, 37, 1, 1]);
  const H = new RawClient('H'); await H.connect(); await sleep(100);
  H.send([0, 0, 39, 3, ...[...Buffer.from('dup')]]);
  await H.expect('create dup ok', [0, 3, 39, 0, 0]);
  H.send([0, 0, 41, 3, ...[...Buffer.from('dup')]]);
  await H.expect('create dup again err', [0, 3, 41, 1, 2]);

  D.close(); E.close(); O.close(); F.close(); G.close(); H.close();
}

async function robustnessScenario() {
  console.log('\n== robustness: malformed input disconnects only the offender ==');
  // X sends an unknown control command -> server disconnects X but stays up
  const X = new RawClient('X'); await X.connect(); await sleep(100);
  // control command 99 (unknown), command_nr 0, chunksize 1, 1-byte payload -> a
  // complete command chunk, which the server dispatches and rejects.
  X.send([0, 99, 0, 1, 0]);
  const gone = await X.waitClosed(2000);
  if (gone) console.log('  ok   [X] unknown command disconnected the client');
  else { failures++; console.log('  FAIL [X] unknown command did not disconnect'); }

  // a fresh client can still use the server afterwards
  const Z = new RawClient('Z'); await Z.connect(); await sleep(100);
  Z.send([0, 0, 61, 3, ...[...Buffer.from('srv')]]);
  await Z.expect('server still serving after bad input', [0, 3, 61, 0, 0]);
  Z.close();
}

async function disconnectNotifyScenario() {
  console.log('\n== disconnect notifications (socket close) ==');
  // owner closes -> member is told the joint is gone (reason 1)
  const O = new RawClient('O2'); await O.connect(); await sleep(100);
  O.send([0, 0, 71, 4, ...[...Buffer.from('gone')]]);
  await O.expect('owner create', [0, 3, 71, 0, 0]);
  const M = new RawClient('M2'); await M.connect(); await sleep(100);
  M.send([0, 1, 73, 4, ...[...Buffer.from('gone')]]);
  await M.expect('member enter', [0, 3, 73, 0, 0]);
  await O.expect('owner sees member', [0, 4, 0, 0, 0, 0]);
  O.close();
  await M.expect('member told joint gone (reason 1)', [0, 4, 0, 2, 0, 1]);
  M.close();

  // member closes -> owner is told the user left (reason 1)
  const O3 = new RawClient('O3'); await O3.connect(); await sleep(100);
  O3.send([0, 0, 81, 4, ...[...Buffer.from('stay')]]);
  await O3.expect('owner create', [0, 3, 81, 0, 0]);
  const M3 = new RawClient('M3'); await M3.connect(); await sleep(100);
  M3.send([0, 1, 83, 4, ...[...Buffer.from('stay')]]);
  await M3.expect('member enter', [0, 3, 83, 0, 0]);
  await O3.expect('owner sees member', [0, 4, 0, 0, 0, 0]);
  M3.close();
  await O3.expect('owner told user left (reason 1)', [0, 5, 0, 1, 0, 0, 1]);
  O3.close();
}

async function isolationScenario() {
  console.log('\n== joint isolation: no cross-talk between joints ==');
  // owner P1 owns joint "p1" with member Q1; owner P2 owns "p2" with member Q2
  const P1 = new RawClient('P1'); await P1.connect(); await sleep(80);
  P1.send([0, 0, 91, 2, 0x70, 0x31]); await P1.expect('P1 create', [0, 3, 91, 0, 0]);
  const P2 = new RawClient('P2'); await P2.connect(); await sleep(80);
  P2.send([0, 0, 92, 2, 0x70, 0x32]); await P2.expect('P2 create', [0, 3, 92, 0, 0]);
  const Q1 = new RawClient('Q1'); await Q1.connect(); await sleep(80);
  Q1.send([0, 1, 93, 2, 0x70, 0x31]); await Q1.expect('Q1 enter p1', [0, 3, 93, 0, 0]);
  await P1.expect('P1 sees Q1', [0, 4, 0, 0, 0, 0]);
  const Q2 = new RawClient('Q2'); await Q2.connect(); await sleep(80);
  Q2.send([0, 1, 94, 2, 0x70, 0x32]); await Q2.expect('Q2 enter p2', [0, 3, 94, 0, 0]);
  await P2.expect('P2 sees Q2', [0, 4, 0, 0, 0, 0]);

  // P1 broadcasts to its joint; only Q1 should receive it
  P1.send([1, 1, 3, 128, 0x5a, 0x5a]);
  await Q1.expect('Q1 gets P1 broadcast', [3, 0, 0x5a, 0x5a]);
  await sleep(200);
  Q2.expectIdle('Q2 not affected by P1 broadcast');
  P2.expectIdle('P2 not affected by P1 broadcast');

  P1.close(); P2.close(); Q1.close(); Q2.close();
}

async function wsRelayScenario() {
  console.log('\n== websocket relay: ws<->ws and raw<->ws ==');
  // ws owner + ws member relay through a joint
  const WO = new WsClient('WO'); await WO.connect(); await sleep(120);
  WO.send([0, 0, 101, 5, ...[...Buffer.from('wschn')]]);
  await WO.expect('WO create ok', [0, 3, 101, 0, 0]);
  const WM = new WsClient('WM'); await WM.connect(); await sleep(120);
  WM.send([0, 1, 103, 5, ...[...Buffer.from('wschn')]]);
  await WM.expect('WM enter ok', [0, 3, 103, 0, 0]);
  await WO.expect('WO sees WM connect', [0, 4, 0, 0, 0, 0]);
  // WM (member) -> WO (owner)
  WM.send([3, 0, 0x77, 0x6d]);
  await WO.expect('WO receives from WM (ws->ws)', [4, 128, 0, 0x77, 0x6d]);
  // WO (owner) -> WM (member)
  WO.send([4, 128, 0, 0x6f, 0x6b]);
  await WM.expect('WM receives from WO (ws->ws)', [3, 0, 0x6f, 0x6b]);
  WO.close(); WM.close();

  // mixed: raw owner + ws member
  const RO = new RawClient('RO'); await RO.connect(); await sleep(100);
  RO.send([0, 0, 111, 3, ...[...Buffer.from('mix')]]);
  await RO.expect('RO create ok', [0, 3, 111, 0, 0]);
  const WSm = new WsClient('WSm'); await WSm.connect(); await sleep(120);
  WSm.send([0, 1, 113, 3, ...[...Buffer.from('mix')]]);
  await WSm.expect('WSm enter ok', [0, 3, 113, 0, 0]);
  await RO.expect('RO sees WSm connect', [0, 4, 0, 0, 0, 0]);
  WSm.send([3, 0, 0x31, 0x32]);
  await RO.expect('raw owner receives from ws member', [4, 128, 0, 0x31, 0x32]);
  RO.send([4, 128, 0, 0x33, 0x34]);
  await WSm.expect('ws member receives from raw owner', [3, 0, 0x33, 0x34]);
  RO.close(); WSm.close();
}

// Echo round-trip stress/fuzz — adapted from peote-net-test: concurrent owner/member
// pairs bounce random-sized random-byte payloads through the relay and verify the
// returned bytes match exactly. Exercises small+big chunk framing, TCP
// coalescing/splitting, concurrency, volume, and end-to-end integrity.
async function echoStressScenario() {
  // Overridable for heavier local/CI stress: ECHO_PAIRS / ECHO_MSGS / ECHO_MAXLEN / ECHO_SEED
  const env = (k, d) => (process.env[k] ? parseInt(process.env[k], 10) : d);
  const PAIRS = env('ECHO_PAIRS', 8), MSGS = env('ECHO_MSGS', 40),
    MAXLEN = env('ECHO_MAXLEN', 400), SEED = env('ECHO_SEED', 0xC0FFEE);
  console.log(`\n== echo round-trip stress (${PAIRS} pairs x ${MSGS} random msgs, <= ${MAXLEN}B, adapted from peote-net-test) ==`);
  const rng = makeRng(SEED);
  let totalMsgs = 0, totalBytes = 0, ok = true;
  const details = [];

  const tasks = [];
  for (let i = 0; i < PAIRS; i++) {
    // pre-generate this pair's payloads from the shared seeded rng (before await, so
    // sizes are deterministic regardless of connection timing)
    const payloads = [];
    for (let k = 0; k < MSGS; k++) {
      const len = 1 + Math.floor(rng() * MAXLEN);
      const p = Buffer.alloc(len);
      for (let b = 0; b < len; b++) p[b] = Math.floor(rng() * 256);
      payloads.push(p); totalMsgs++; totalBytes += len;
    }
    tasks.push((async () => {
      const owner = new PeoteClient('own' + i), member = new PeoteClient('mem' + i);
      await owner.connect(); await member.connect();
      const jn = 'echo' + i;
      const cr = await owner.create(jn);
      if (cr.status !== 0) { ok = false; details.push(`pair ${i}: create status ${cr.status}`); return; }
      owner.onOwnerData = (jointNrOwn, userNr, payload) => owner.sendToMember(jointNrOwn, userNr, payload); // echo
      const en = await member.enter(jn);
      if (en.status !== 0) { ok = false; details.push(`pair ${i}: enter status ${en.status}`); return; }

      const recv = [];
      member.onMemberData = (jointNrIn, payload) => recv.push(Buffer.from(payload));
      for (const p of payloads) member.sendToOwner(en.nr, p);

      const sent = Buffer.concat(payloads);
      const start = Date.now();
      const waitMs = Math.max(8000, (MSGS * MAXLEN) / 5); // scales with per-pair volume
      const recvLen = () => recv.reduce((a, c) => a + c.length, 0);
      while (recvLen() < sent.length && Date.now() - start < waitMs) await sleep(15);
      const got = Buffer.concat(recv);
      if (got.length !== sent.length || Buffer.compare(got, sent) !== 0) {
        ok = false; details.push(`pair ${i}: sent ${sent.length}B got ${got.length}B, bytes ${Buffer.compare(got, sent) === 0 ? 'match' : 'DIFFER'}`);
      }
      owner.close(); member.close();
    })());
  }
  await Promise.all(tasks);

  if (ok) console.log(`  ok   ${totalMsgs} messages / ${totalBytes} bytes round-tripped byte-exact across ${PAIRS} concurrent joints`);
  else { failures++; console.log('  FAIL echo stress:\n    ' + details.join('\n    ')); }
}

async function maxConnScenario() {
  console.log('\n== connection limit (max_connections_per_ip = 2) ==');
  const srv = spawnServer('test/maxconn.conf');
  srv.stderr.on('data', (d) => process.stdout.write('  [maxsrv-err] ' + d));
  await sleep(STARTUP_MS);
  try {
    const mk = () => new Promise((resolve) => {
      const s = net.connect(7683, HOST);
      let closedFast = false;
      s.on('close', () => { closedFast = true; });
      s.on('error', () => {});
      s.on('connect', () => setTimeout(() => resolve({ s, closed: () => closedFast }), 300));
    });
    const c1 = await mk();
    const c2 = await mk();
    const c3 = await mk();
    await sleep(300);
    const ok12 = !c1.closed() && !c2.closed();
    const ok3 = c3.closed();
    if (ok12 && ok3) console.log('  ok   3rd connection from same ip refused, first two kept');
    else { failures++; console.log(`  FAIL limit: c1closed=${c1.closed()} c2closed=${c2.closed()} c3closed=${c3.closed()}`); }
    c1.s.destroy(); c2.s.destroy(); c3.s.destroy();
  } finally {
    srv.kill('SIGTERM');
    await sleep(200);
  }
}

async function wsHandshakeSmoke() {
  console.log('\n== websocket handshake smoke (accept key) ==');
  const sock = net.connect(PORT, HOST);
  await new Promise((r) => sock.once('connect', r));
  let rx = Buffer.alloc(0);
  sock.on('data', (d) => { rx = Buffer.concat([rx, d]); });
  const key = crypto.randomBytes(16).toString('base64');
  sock.write('GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
    'Sec-WebSocket-Key: ' + key + '\r\nSec-WebSocket-Version: 13\r\n\r\n');
  const start = Date.now();
  while (rx.indexOf('\r\n\r\n') < 0 && Date.now() - start < 2000) await sleep(10);
  const header = rx.slice(0, rx.indexOf('\r\n\r\n')).toString();
  const accept = crypto.createHash('sha1').update(key + GUID).digest('base64');
  if (/101 Switching Protocols/.test(header) && header.includes('Sec-WebSocket-Accept: ' + accept))
    console.log('  ok   handshake 101 + correct Sec-WebSocket-Accept');
  else { failures++; console.log('  FAIL handshake:\n' + header); }
  sock.destroy();
}

async function main() {
  const server = spawnServer('test/test.conf');
  server.stderr.on('data', (d) => process.stdout.write('  [srv-err] ' + d));
  await sleep(STARTUP_MS);

  try {
    await rawScenario();
    await edgeScenario();
    await robustnessScenario();
    await disconnectNotifyScenario();
    await isolationScenario();
    await wsHandshakeSmoke();
    await wsRelayScenario();
    await echoStressScenario();
    await maxConnScenario();
  } catch (e) {
    failures++;
    console.log('EXCEPTION: ' + (e && e.stack || e));
  } finally {
    server.kill('SIGTERM');
    await sleep(200);
  }

  console.log('\n' + (failures === 0 ? 'ALL INTEGRATION TESTS PASSED' : failures + ' TEST(S) FAILED'));
  process.exit(failures === 0 ? 0 : 1);
}

main();
