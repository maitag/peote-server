// End-to-end test harness for the Haxe peote-server port.
//
// Spawns the compiled Neko server, drives a full raw-TCP scenario across three
// clients (create / enter / member->owner / owner->member / broadcast /
// leave / delete / keep-alive), then a WebSocket handshake smoke test, and
// asserts the exact bytes the server relays back.

const net = require('net');
const cp = require('child_process');
const crypto = require('crypto');
const path = require('path');

const PORT = 7681;
const HOST = 'localhost';
const SERVER_CWD = path.resolve(__dirname, '..');

let failures = 0;
const B = (...a) => Buffer.from(a);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function hex(buf) { return [...buf].join(','); }

// A raw client that accumulates everything it receives.
class RawClient {
  constructor(name) {
    this.name = name;
    this.rx = Buffer.alloc(0);
    this.sock = null;
  }
  connect() {
    return new Promise((resolve, reject) => {
      this.sock = net.connect(PORT, HOST, () => resolve());
      this.sock.on('data', (d) => { this.rx = Buffer.concat([this.rx, d]); });
      this.sock.on('error', reject);
    });
  }
  send(buf) { this.sock.write(Buffer.from(buf)); }
  close() { if (this.sock) this.sock.destroy(); }

  // Wait until at least `len` bytes have arrived (or timeout).
  async waitFor(len, ms = 2000) {
    const start = Date.now();
    while (this.rx.length < len) {
      if (Date.now() - start > ms) break;
      await sleep(10);
    }
  }
  // Assert the next `expected.length` unread bytes equal `expected`, consume them.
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
    if (this.rx.length === 0) {
      console.log(`  ok   [${this.name}] ${label}: idle`);
    } else {
      failures++;
      console.log(`  FAIL [${this.name}] ${label}: expected idle got [${hex(this.rx)}]`);
    }
  }
}

const ROOM = [...Buffer.from('room')]; // [114,111,111,109]

async function rawScenario() {
  console.log('\n== raw TCP scenario ==');
  const A = new RawClient('A');
  await A.connect(); await sleep(150); // id=1

  // 1) A creates joint "room" (command 0), command_nr=7
  A.send([0, 0, 7, 4, ...ROOM]);
  await A.expect('create ok', [0, 3, 7, 0, 0]); // [0,len=3, cmd_nr=7, status=0, joint_nr=0]

  const Bc = new RawClient('B');
  await Bc.connect(); await sleep(150); // id=2

  // 2) B enters "room" (command 1), command_nr=9
  Bc.send([0, 1, 9, 4, ...ROOM]);
  await Bc.expect('enter ok', [0, 3, 9, 0, 0]);          // to B: joint_nr_IN=0
  await A.expect('owner sees B connect', [0, 4, 0, 0, 0, 0]); // servercmd0: joint_nr_OWN=0,user_nr=0

  // 3) B (member) sends "hi" to owner. joint_nr=0(<128), body=[0,'h','i'], size=3
  Bc.send([3, 0, 0x68, 0x69]);
  await A.expect('owner receives from B', [4, 128, 0, 0x68, 0x69]); // [size=4, jnrOwn+128=128, userNr=0, hi]

  // 4) A (owner) sends "yo" to member B. joint_nr=128, reciever_nr=0, body size=4
  A.send([4, 128, 0, 0x79, 0x6f]);
  await Bc.expect('member receives from A', [3, 0, 0x79, 0x6f]); // [size=3, jnrIn=0, yo]

  // 5) C enters, then broadcast
  const C = new RawClient('C');
  await C.connect(); await sleep(150); // id=3
  C.send([0, 1, 11, 4, ...ROOM]);
  await C.expect('C enter ok', [0, 3, 11, 0, 0]);        // C joint_nr_IN=0
  await A.expect('owner sees C connect', [0, 4, 0, 0, 0, 1]); // user_nr=1

  // 5b) broadcast mode 1 (no exclude): [1,1, size=3, joint_nr=128, 'A','B']
  A.send([1, 1, 3, 128, 0x41, 0x42]);
  await Bc.expect('B gets broadcast', [3, 0, 0x41, 0x42]);
  await C.expect('C gets broadcast', [3, 0, 0x41, 0x42]);

  // 5c) broadcast mode 0 excluding user_nr 0 (B): [1,0, size=4, 128, exclude=0, 'C','D']
  A.send([1, 0, 4, 128, 0, 0x43, 0x44]);
  await C.expect('C gets excl-broadcast', [3, 0, 0x43, 0x44]);
  await sleep(200);
  Bc.expectIdle('B excluded from broadcast');

  // 6) B leaves joint (command 2), command_nr=13, joint_nr_IN=0
  Bc.send([0, 2, 13, 1, 0]);
  await A.expect('owner sees B leave', [0, 5, 0, 1, 0, 0, 0]); // servercmd1: jnrOwn=0,userNr=0,reason=0

  // 7) A deletes joint (command 3), command_nr=15, joint_nr_OWN=0
  A.send([0, 3, 15, 1, 0]);
  await C.expect('C sees joint deleted', [0, 4, 0, 2, 0, 0]); // servercmd2: jnrIn=0,reason=0

  // 8) keep-alive: after ~5s idle a keep-alive [0,4,0,255,0,0] should arrive
  console.log('  .. waiting ~5.5s for keep-alive ..');
  await C.expect('C keep-alive', [0, 4, 0, 255, 0, 0], 6500);

  A.close(); Bc.close(); C.close();
}

async function edgeScenario() {
  console.log('\n== edge cases: fragmentation, big chunks, errors ==');

  // Fragmented create: bytes dribble in across separate reads (tests inputLeft).
  const D = new RawClient('D');
  await D.connect(); await sleep(100);
  D.send([0, 0]); await sleep(60);   // control + command 0
  D.send([31, 2]); await sleep(60);  // command_nr=31, chunksize=2
  D.send([120]); await sleep(60);    // half the joint id "xy"
  D.send([121]);                     // the rest
  await D.expect('fragmented create ok', [0, 3, 31, 0, 0]);

  // Big chunk (>128 bytes) owner -> member, exercises the 2-byte size header.
  const E = new RawClient('E');
  await E.connect(); await sleep(100);
  E.send([0, 0, 33, 3, 0x62, 0x69, 0x67]); // create "big"
  await E.expect('E create ok', [0, 3, 33, 0, 0]);
  const F = new RawClient('F');
  await F.connect(); await sleep(100);
  F.send([0, 1, 35, 3, 0x62, 0x69, 0x67]); // enter "big"
  await F.expect('F enter ok', [0, 3, 35, 0, 0]);
  await E.expect('E sees F connect', [0, 4, 0, 0, 0, 0]);

  // E sends a 200-byte payload to member F (reciever_nr=0).
  const data = [];
  for (let i = 0; i < 200; i++) data.push(65 + (i % 26));
  const body = [128, 0, ...data];            // joint_nr=128, reciever_nr=0, data
  const size1 = (body.length >> 8) + 128, size2 = body.length & 255;
  E.send([size1, size2, ...body]);
  // F receives one big chunk: [ (201>>8)+128, 201&255, jointNrIn=0, ...200 data ]
  const relayed = [0, ...data];              // 201 bytes
  const rs1 = (relayed.length >> 8) + 128, rs2 = relayed.length & 255;
  await F.expect('F gets 200-byte big chunk', [rs1, rs2, ...relayed]);

  // Error: enter a joint that does not exist -> [cmd_nr, 1, 1]
  const G = new RawClient('G');
  await G.connect(); await sleep(100);
  const nope = [...Buffer.from('nope')];
  G.send([0, 1, 37, 4, ...nope]);
  await G.expect('enter missing joint err', [0, 3, 37, 1, 1]);

  // Error: create a duplicate joint -> [cmd_nr, 1, 2]
  const H = new RawClient('H');
  await H.connect(); await sleep(100);
  const dup = [...Buffer.from('dup')];
  H.send([0, 0, 39, 3, ...dup]);
  await H.expect('create dup ok', [0, 3, 39, 0, 0]);
  H.send([0, 0, 41, 3, ...dup]);
  await H.expect('create dup again err', [0, 3, 41, 1, 2]);

  D.close(); E.close(); F.close(); G.close(); H.close();
}

// ---- minimal WebSocket client ----
function wsMaskFrame(payload) {
  const mask = crypto.randomBytes(4);
  const n = payload.length;
  const header = Buffer.from([0x82, 0x80 | n]); // FIN+binary, masked, len<126
  const masked = Buffer.alloc(n);
  for (let i = 0; i < n; i++) masked[i] = payload[i] ^ mask[i % 4];
  return Buffer.concat([header, mask, masked]);
}

async function wsScenario() {
  console.log('\n== websocket handshake + frame smoke test ==');
  const sock = net.connect(PORT, HOST);
  await new Promise((r) => sock.once('connect', r));
  let rx = Buffer.alloc(0);
  sock.on('data', (d) => { rx = Buffer.concat([rx, d]); });

  const key = crypto.randomBytes(16).toString('base64');
  sock.write(
    'GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
    'Sec-WebSocket-Key: ' + key + '\r\nSec-WebSocket-Version: 13\r\n\r\n'
  );

  // wait for handshake response terminator
  const start = Date.now();
  while (rx.indexOf('\r\n\r\n') < 0 && Date.now() - start < 2000) await sleep(10);
  const headerEnd = rx.indexOf('\r\n\r\n');
  const header = rx.slice(0, headerEnd).toString();
  rx = rx.slice(headerEnd + 4);

  const expectAccept = crypto.createHash('sha1')
    .update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
  if (/101 Switching Protocols/.test(header) && header.includes('Sec-WebSocket-Accept: ' + expectAccept)) {
    console.log('  ok   handshake 101 + correct Sec-WebSocket-Accept');
  } else {
    failures++;
    console.log('  FAIL handshake:\n' + header);
  }

  // create joint "wsroom" via a masked binary frame; expect a binary frame back
  const wsroom = [...Buffer.from('wsroom')];
  sock.write(wsMaskFrame(Buffer.from([0, 0, 21, wsroom.length, ...wsroom])));

  while (rx.length < 2 && Date.now() - start < 2500) await sleep(10);
  // decode one unmasked server frame
  let ok = false;
  if (rx.length >= 2 && rx[0] === 0x82) {
    const len = rx[1] & 0x7f;
    const payload = rx.slice(2, 2 + len);
    // expect command chunk [0, len=3, cmd_nr=21, status=0, joint_nr=0]
    if (Buffer.compare(payload, Buffer.from([0, 3, 21, 0, 0])) === 0) ok = true;
    console.log((ok ? '  ok  ' : '  FAIL') + ' ws create ok frame: payload=[' + hex(payload) + ']');
  } else {
    console.log('  FAIL ws no binary frame, rx=[' + hex(rx) + ']');
  }
  if (!ok) failures++;
  sock.destroy();
}

async function main() {
  const server = cp.spawn('neko', ['bin/peote-server.n', 'test/test.conf'], { cwd: SERVER_CWD });
  server.stdout.on('data', (d) => process.stdout.write('  [srv] ' + d));
  server.stderr.on('data', (d) => process.stdout.write('  [srv-err] ' + d));
  await sleep(600); // let it bind

  try {
    await rawScenario();
    await edgeScenario();
    await wsScenario();
  } catch (e) {
    failures++;
    console.log('EXCEPTION: ' + (e && e.stack || e));
  } finally {
    server.kill('SIGTERM');
    await sleep(200);
  }

  console.log('\n' + (failures === 0 ? 'ALL TESTS PASSED' : failures + ' TEST(S) FAILED'));
  process.exit(failures === 0 ? 0 : 1);
}

main();
