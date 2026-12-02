import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { registerHooks, stripTypeScriptTypes } from 'node:module';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { sdk } from './mock-sdk.mjs';

const core = new URL('../entry/src/main/ets/core/', import.meta.url);
registerHooks({
  resolve(specifier, context, nextResolve) {
    if (context.parentURL?.startsWith(core.href)) {
      if (specifier.startsWith('@kit.') || specifier === 'libnn_decoder.so') {
        return { url: new URL('./mock-sdk.mjs', import.meta.url).href, shortCircuit: true };
      }
      if (specifier.startsWith('./')) {
        const ts = new URL(`${specifier}.ts`, core);
        const url = existsSync(fileURLToPath(ts)) ? ts : new URL(`${specifier}.ets`, core);
        return { url: url.href, shortCircuit: true };
      }
    }
    return nextResolve(specifier, context);
  },
  load(url, context, nextLoad) {
    if (url.startsWith(core.href)) {
      return { format: 'module', shortCircuit: true, source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8')) };
    }
    return nextLoad(url, context);
  }
});

const {
  KEY, DELTA, UNCHANGED, FrameOrder, Reassembler, controlPacket, fitVideo, helloPacket,
  matchesControlAck, matchesPong, parseFrame, parsePairing, stunAddress, stunRequest
} = await import(new URL('Protocol.ts', core));
const { candidates, localHost, mapPoint, publicIPv6, routes } = await import(new URL('Routes.ts', core));
const { decodePairing } = await import(new URL('PairStore.ets', core));
const { Session } = await import(new URL('Session.ets', core));

const fakePair = {
  v: 1, name: '实验主机', token: 'test-only-token', lan: ['192.168.5.20'], port: 48080,
  relay: 'https://relay.example.test:34433'
};

// Equivalent to host/webrtc_stream.py _pack_nnf2 and _pack_nnf3 (network byte order).
function video(seq, flags, payload, avc = true) {
  const header = Buffer.alloc(26);
  header.write(avc ? 'NNF3' : 'NNF2');
  header.writeUInt32BE(seq, 4);
  [1920, 1080, 640, 360, 0, 0].forEach((n, i) => header.writeUInt16BE(n, 8 + 2 * i));
  header[20] = 1;
  header[21] = flags;
  header.writeUInt32BE(payload.length, 22);
  return Buffer.concat([header, payload]);
}

function parts(frame) {
  const count = Math.ceil(frame.length / 1200);
  return Array.from({ length: count }, (_, i) => {
    const header = Buffer.from('4e4e5032200000000000000000000000', 'hex');
    header[5] = frame[21];
    header.writeUInt32BE(frame.readUInt32BE(4), 8);
    header.writeUInt16BE(i, 12);
    header.writeUInt16BE(count, 14);
    return Buffer.concat([header, frame.subarray(i * 1200, (i + 1) * 1200)]);
  });
}

function parity(fragments) {
  const header = Buffer.from('4e4e503221000000000000000000000000000000', 'hex');
  header[5] = fragments[0][5];
  header.writeUInt16BE(fragments.length, 6);
  fragments[0].copy(header, 8, 8, 16);
  const data = Buffer.alloc(1200);
  let lengthXor = 0;
  for (const part of fragments) {
    lengthXor ^= part.length - 16;
    for (let i = 16; i < part.length; i++) data[i - 16] ^= part[i];
  }
  header.writeUInt16BE(lengthXor, 16);
  header.writeUInt16BE(data.length, 18);
  return Buffer.concat([header, data]);
}

const bytes = hex => Uint8Array.from(Buffer.from(hex, 'hex'));

test('pairing accepts the host’s unpadded nn1 code and rejects unsafe relay URLs', () => {
  const code = 'nn1:' + Buffer.from(JSON.stringify(fakePair)).toString('base64url');
  assert.deepEqual(decodePairing(code), fakePair);
  assert.throws(() => decodePairing(code.replace('nn1:', 'nn2:')));
  for (const relay of ['http://relay.example.test', 'https://user@relay.example.test',
    'https://relay.example.test/nn/', 'https://relay.example.test:70000']) {
    assert.throws(() => parsePairing(JSON.stringify({ ...fakePair, relay })));
  }
});

test('local routes require a matching subnet; candidate and input coordinates are checked', () => {
  const links = [{ ip: '192.168.5.10', prefix: 24 }];
  const lan = localHost({ ...fakePair, lan: ['192.168.5.20', '192.168.6.20'] }, links);
  assert.deepEqual(lan, ['192.168.5.20']);
  assert.deepEqual(routes(fakePair, lan).map(route => route.kind), ['udp', 'lan', 'relay']);
  assert.deepEqual(routes(fakePair, []).map(route => route.kind), ['udp', 'relay']);
  assert.deepEqual(routes({ ...fakePair, relay: '' }, []), []);
  const reply = JSON.stringify({ t: 'p2p_answer', sid: '1234', cands: [
    { ip: '192.168.6.20', port: 48082 }, { ip: '203.0.113.40', port: 25000 },
    { ip: '192.168.5.20', port: 48082 }, { ip: '192.168.5.20', port: 48082 }, { ip: '224.0.0.1', port: 20000 }
  ] });
  assert.deepEqual(candidates(reply, '1234', links).map(candidate => candidate.ip), ['192.168.5.20', '203.0.113.40']);
  assert.deepEqual(candidates(reply, '4321', links), []);
  const rect = fitVideo(800, 600, 1920, 1080);
  assert.deepEqual(rect, { x: 0, y: 75, width: 800, height: 450 });
  assert.deepEqual(mapPoint(rect, 400, 300, false), { x: 0.5, y: 0.5 });
  assert.equal(mapPoint(rect, 400, 10, false), undefined);
  assert.deepEqual(mapPoint(rect, 810, 10, true), { x: 1, y: 0 });
});

test('IPv6 candidates require a global address and a matching local address family', () => {
  const links = [{ ip: '2001:db8::10', prefix: 64 }];
  const hosts = ['2001:0DB8::20', '2001:db8:0:0:0:0:0:20', '2001:0db8::10', 'fe80::20', 'fd00::20',
    'ff01::20', '::ffff:c000:22', '2001:::20', '2001::20%net1'];
  const reply = JSON.stringify({ t: 'p2p_answer', sid: 'abcdef', cands: hosts.map(ip => ({ ip, port: 48083 })) });
  assert.deepEqual(candidates(reply, 'abcdef', []), []);
  assert.deepEqual(candidates(reply, 'abcdef', links), [{ ip: '2001:db8:0:0:0:0:0:20', port: 48083, kind: 'ipv6' }]);
  assert.equal(publicIPv6('2001:db8:0:0:0:0:1::'), '2001:db8:0:0:0:0:1:0');
});

test('handshake, STUN and reliable input match the Python wire layout', () => {
  const tag = bytes('a1a2a3a4a5a6a7a8');
  const sid = bytes('1011121314151617');
  const nonce = bytes('0102030405060708');
  // struct.pack('!4sBBH8sQ8sHHHH', b'NNP2', 1, 3, 0, tag, int.from_bytes(nonce, 'big'), sid, 18, 32, 3, 7)
  assert.deepEqual(helloPacket(tag, sid, nonce, true, true, 18, 32, 3, 7),
    bytes('4e4e503201030000a1a2a3a4a5a6a7a8010203040506070810111213141516170012002000030007'));
  const pong = bytes('4e4e50320201000001020304050607081011121314151617');
  assert.equal(matchesPong(pong, nonce, sid), true);
  assert.equal(matchesPong(pong, sid, sid), false);
  assert.equal(matchesPong(pong.subarray(0, 23), nonce, sid), false);
  assert.deepEqual(controlPacket(tag, sid, 0x00010203, true, bytes('7b7d')),
    bytes('4e4e503210010000a1a2a3a4a5a6a7a80001020310111213141516177b7d'));
  const ack = bytes('4e4e5032110000000001020310111213141516177b7d');
  assert.equal(matchesControlAck(ack, 0x00010203, sid), true);
  assert.equal(matchesControlAck(ack, 0x00010204, sid), false);
  const tx = bytes('0102030405060708090a0b0c');
  assert.deepEqual(stunRequest(tx), bytes('000100002112a4420102030405060708090a0b0c'));
  const stun = bytes('0101000c2112a4420102030405060708090a0b0c002000080001f552e112a66a');
  assert.deepEqual(stunAddress(stun, tx), { ip: '192.0.2.40', port: 54336, kind: 'wan' });
  assert.equal(stunAddress(stun, new Uint8Array(12)), undefined);
  assert.equal(stunAddress(stun.subarray(0, -1), tx), undefined);
});

test('invalid frames are rejected and NNP2 recovers one lost fragment after reordering', () => {
  const data = Buffer.alloc(3031);
  for (let i = 0; i < data.length; i++) data[i] = (i * 7) % 251;
  const frame = video(15, KEY, data);
  assert.equal(parseFrame(frame.subarray(0, frame.length - 1), 0), undefined);
  const invalid = Buffer.from(frame);
  invalid[21] = KEY | DELTA;
  assert.equal(parseFrame(invalid, 0), undefined);
  const block = parts(frame);
  const reassembler = new Reassembler();
  assert.equal(reassembler.accept(block[2], 10), undefined);
  assert.equal(reassembler.accept(block[0], 11), undefined);
  assert.deepEqual(reassembler.requests(24, 25), [{ seq: 15, missing: [1] }]);
  assert.equal(reassembler.requests(26, 25).length, 0);
  const recovered = reassembler.accept(parity(block), 29);
  assert.deepEqual(Buffer.from(recovered.bytes), frame);
  assert.equal(reassembler.recovered, 1);
  assert.equal(reassembler.accept(block[1], 38), undefined);
  assert.equal(reassembler.requests(128, 25).length, 0);
});

test('sequence wrap and gaps require a fresh reference after the reorder deadline', () => {
  const order = new FrameOrder();
  const frame = (seq, flags, now) => parseFrame(video(seq, flags,
    flags === UNCHANGED ? Buffer.alloc(0) : Buffer.from([1])), now);
  assert.deepEqual(order.accept(frame(0xfffffffe, DELTA, 1), 1), []);
  assert.deepEqual(order.accept(frame(0xffffffff, KEY, 2), 2).map(value => value.seq), [0xffffffff]);
  assert.deepEqual(order.accept(frame(1, DELTA, 3), 3), []);
  assert.deepEqual(order.accept(frame(0, UNCHANGED, 4), 4).map(value => value.seq), [0, 1]);
  assert.deepEqual(order.accept(frame(3, DELTA, 5), 5), []);
  assert.equal(order.expire(155), true);
  assert.equal(order.waiting, true);
  assert.deepEqual(order.accept(frame(0xffffffff, KEY, 156), 156), []);
  assert.deepEqual(order.accept(frame(4, DELTA, 157), 157), []);
  assert.deepEqual(order.accept(frame(5, KEY, 158), 158).map(value => value.seq), [5]);
});

const settled = () => new Promise(resolve => setImmediate(resolve));

function replyPong(udp, item, address = item.address.address, port = item.address.port) {
  const ping = Buffer.from(item.data);
  const pong = Buffer.concat([Buffer.from('4e4e503202010000', 'hex'), ping.subarray(16, 32)]);
  udp.receive(pong, address, port);
}

function hello(udp, active) {
  return udp.sent.findLast(item => {
    const data = Buffer.from(item.data);
    return data[4] === 1 && !!(data[5] & 1) === active && data.length === 40;
  });
}

function controls(udp) {
  return udp.sent.filter(item => Buffer.from(item.data)[4] === 0x10);
}

function input(item) { return JSON.parse(Buffer.from(item.data).subarray(28).toString()); }

function replyAck(udp, item, address = item.address.address) {
  const ack = Buffer.from('4e4e503211000000000000000000000000000000', 'hex');
  Buffer.from(item.data).copy(ack, 8, 16, 28);
  udp.receive(ack, address, item.address.port);
}

function replyStun(udp, probe, address = probe.address.address) {
  const stun = Buffer.from('0101000c2112a442000000000000000000000000002000080001f552e112a66a', 'hex');
  Buffer.from(probe.data).copy(stun, 8, 8, 20);
  udp.receive(stun, address, probe.address.port);
}

function localPong(udp, from = '192.168.5.20') {
  const probe = hello(udp, false);
  assert.ok(probe, JSON.stringify({ requests: sdk.http.map(req => req.url), sent: udp.sent }));
  replyPong(udp, probe, from, 48082);
}

test('P2P handshake alone is not live; video timeout falls back to LAN, then the HTTPS relay', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout', 'setInterval'], now: 1000 });
  let state;
  const session = new Session(value => { state = value; }, { jpeg: () => true, clear() {} });
  t.after(() => session.disconnect());
  await session.connect(fakePair);
  await settled();
  const udp = sdk.udp.at(-1);
  localPong(udp, '192.168.5.30');
  assert.equal(udp.sent.filter(item => Buffer.from(item.data)[5] === 3).length, 0);
  localPong(udp);
  assert.equal(udp.sent.filter(item => Buffer.from(item.data)[5] === 3).length, 1);
  assert.equal(state.phase, 'opening');
  assert.equal(session.key(0x41, true), false);
  t.mock.timers.tick(5100);
  await settled();
  assert.equal(udp.closed, true);
  assert.equal(state.path, '局域网直连');
  assert.match(sdk.ws.at(-1).url, /^ws:\/\/192\.168\.5\.20:48080\/ws\/stream\?/);
  sdk.ws.at(-1).emit('error', {});
  await settled();
  const [control, stream] = sdk.ws.slice(-2);
  assert.match(stream.url, /^wss:\/\/relay\.example\.test:34433\/nn\/ws-stream\?/);
  assert.equal(stream.options.header['X-NN-Token'], fakePair.token);
  assert.ok(!stream.url.includes(fakePair.token));
  assert.equal(state.phase, 'opening');
  stream.receive(video(1, KEY, Buffer.from([0xff, 0xd8, 0xff, 0xd9]), false));
  await settled();
  assert.equal(state.phase, 'live');
  session.resize(800, 600);
  stream.receive(video(2, KEY, Buffer.from([0xff, 0xd8, 0xff, 0xd9]), false));
  await settled();
  assert.equal(session.mouse(400, 10, 'down_abs', 'left'), false);
  assert.equal(session.mouse(200, 300, 'move_abs', 'left'), true);
  assert.equal(session.mouse(300, 300, 'move_abs', 'left'), true);
  await settled(); // No timer tick is required to send the first or last position.
  assert.deepEqual(control.messages.map(message => message.nx), [0.25, 0.375]);
  assert.equal(session.mouse(400, 300, 'down_abs', 'left'), true);
  assert.equal(session.key(0x41, true), true);
  session.disconnect();
  await settled();
  assert.deepEqual(control.messages.slice(2), [
    { t: 'mouse_abs', ev: 'down_abs', nx: 0.5, ny: 0.5, btn: 'left', display_index: 0 },
    { t: 'key', k: 0x41, ev: 'down' }, { t: 'key', k: 0x41, ev: 'up' }, { t: 'mouse_btn', ev: 'up', btn: 'left' }
  ]);
});

test('P2P is reported live only after the decoder renders its first H.264 frame', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout', 'setInterval'], now: 3000 });
  let state;
  const session = new Session(value => { state = value; }, { jpeg: () => false, clear() {} });
  t.after(() => session.disconnect());
  await session.connect({ ...fakePair, relay: '' });
  session.setSurface('1');
  await settled();
  const udp = sdk.udp.at(-1);
  localPong(udp);
  udp.receive(parts(video(1, KEY, Buffer.from([0, 0, 0, 1, 0x65])))[0], '192.168.5.20', 48082);
  assert.equal(sdk.avc.submitted, 1);
  assert.equal(state.phase, 'opening');
  sdk.avc.output = 1;
  t.mock.timers.tick(20);
  assert.equal(state.phase, 'live');
  assert.equal(state.path, 'UDP P2P · 局域网');
});


test('cross-network offer advertises the STUN mapping before attempting public UDP', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout', 'setInterval'], now: 7000 });
  const saved = { lan: sdk.lan, remote: sdk.remote, ice: sdk.ice };
  sdk.lan = [{ address: { address: '10.0.1.9' }, prefixLength: 24 }];
  sdk.remote = { ip: '203.0.113.40', port: 50082, kind: 'wan' };
  sdk.ice = [{ urls: 'stun:stun.example.test:3479' }];
  const session = new Session(() => {}, { jpeg: () => false, clear() {} });
  t.after(() => { session.disconnect(); Object.assign(sdk, saved); });
  const callsBefore = sdk.http.length;
  const linksBefore = sdk.ws.length;
  await session.connect(fakePair);
  await settled();
  const udp = sdk.udp.at(-1);
  const probe = udp.sent.find(item => item.address.port === 3479);
  assert.equal(probe.address.address, '203.0.113.8');
  replyStun(udp, probe, '203.0.113.9'); // A response from the wrong peer is ignored.
  t.mock.timers.tick(55);
  await settled();
  assert.ok(!sdk.http.slice(callsBefore).some(call => call.url.endsWith('/p2p/offer')));
  replyStun(udp, probe);
  t.mock.timers.tick(55);
  await settled();
  const [ice, offer] = sdk.http.slice(callsBefore);
  assert.equal(ice.url, `${fakePair.relay}/nn/api/ice`);
  assert.equal(offer.url, `${fakePair.relay}/nn/api/p2p/offer`);
  assert.deepEqual(JSON.parse(offer.options.extraData).cands, [{ ip: '192.0.2.40', port: 54336, kind: 'wan' }]);
  assert.ok(udp.sent.some(item => item.address.address === sdk.remote.ip && item.address.port === sdk.remote.port));
  assert.equal(sdk.ws.length, linksBefore);
});


test('IPv6 can render a remote desktop while LAN signaling and STUN are still pending', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout', 'setInterval'], now: 10000 });
  const saved = { lan: sdk.lan, remote: sdk.remote, request: sdk.request };
  sdk.lan = [...sdk.lan, { address: { address: '2001:db8::10' }, prefixLength: 64 }];
  sdk.remote = [{ ip: '2001:DB8:abcd::20', port: 48083, kind: 'ipv6' }, saved.remote];
  let finishLan;
  sdk.request = url => url.startsWith('http://') ? new Promise(resolve => { finishLan = resolve; }) : undefined;
  const before = { udp: sdk.udp.length, ws: sdk.ws.length, http: sdk.http.length };
  let state;
  const session = new Session(value => { state = value; }, { jpeg: () => false, clear() {} });
  t.after(() => { session.disconnect(); finishLan?.({ responseCode: 503, result: '' }); Object.assign(sdk, saved); });
  await session.connect(fakePair);
  session.setSurface('1');
  await settled();
  const sockets = sdk.udp.slice(before.udp);
  const v4 = sockets.find(item => item.bound.family === 1);
  const v6 = sockets.find(item => item.bound.family === 2);
  assert.ok(finishLan);
  assert.equal(v6.bound.address, '::');
  const offers = sdk.http.slice(before.http).filter(call => call.url.endsWith('/p2p/offer'));
  const local = JSON.parse(offers.find(call => call.url.startsWith('http://')).options.extraData);
  const ipv6 = JSON.parse(offers.find(call => call.url.startsWith('https://')).options.extraData);
  assert.notEqual(local.sid, ipv6.sid);
  assert.deepEqual(ipv6.cands, [{ ip: '2001:db8:0:0:0:0:0:10', port: 49201, kind: 'ipv6' }]);
  assert.ok(v4.sent.some(item => item.address.port === 3478));
  const probe = hello(v6, false);
  assert.equal(probe.address.family, 2);
  replyPong(v6, probe, '2001:db8:abcd::21');
  assert.equal(hello(v6, true), undefined);
  replyPong(v6, probe, '2001:db8:abcd::20');
  assert.ok(hello(v6, true));
  assert.equal(state.phase, 'opening');
  assert.equal(session.key(0x41, true), false);
  v6.receive(parts(video(1, KEY, Buffer.from([0, 0, 0, 1, 0x65])))[0], '2001:db8:abcd::20', 48083);
  sdk.avc.output = 1;
  t.mock.timers.tick(16);
  assert.equal(state.phase, 'live');
  assert.equal(state.path, 'UDP P2P · IPv6');
  assert.equal(sdk.ws.length, before.ws);
  finishLan({ responseCode: 200, result: JSON.stringify({ t: 'p2p_answer', sid: local.sid, cands: [saved.remote] }) });
  await settled();
  assert.equal(hello(v4, false), undefined);
});

test('a responsive IPv6 path without a rendered picture yields to IPv4 P2P', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout', 'setInterval'], now: 15000 });
  const saved = { lan: sdk.lan, remote: sdk.remote };
  sdk.lan = [{ address: { address: '10.0.1.9' }, prefixLength: 24 }, { address: { address: '2001:db8::10' }, prefixLength: 64 }];
  sdk.remote = [{ ip: '2001:DB8::20', port: 48083, kind: 'ipv6' }, { ip: '203.0.113.40', port: 50082, kind: 'wan' }];
  const before = { udp: sdk.udp.length, ws: sdk.ws.length };
  let state;
  const session = new Session(value => { state = value; }, { jpeg: () => false, clear() {} });
  t.after(() => { session.disconnect(); Object.assign(sdk, saved); });
  await session.connect(fakePair);
  session.setSurface('1');
  await settled();
  const sockets = sdk.udp.slice(before.udp);
  const v4 = sockets.find(item => item.bound.family === 1);
  const v6 = sockets.find(item => item.bound.family === 2);
  const v6probe = hello(v6, false);
  replyPong(v6, v6probe, '2001:db8::20');
  const first = hello(v6, true);
  assert.notDeepEqual(Buffer.from(first.data).subarray(24, 32), Buffer.from(v6probe.data).subarray(24, 32));
  v6.receive(parts(video(100, KEY, Buffer.from([0, 0, 0, 1, 0x65])))[0], '2001:db8::20', 48083);
  assert.equal(sdk.avc.submitted, 1);
  const stun = v4.sent.find(item => item.address.port === 3478);
  replyStun(v4, stun);
  t.mock.timers.tick(55);
  await settled();
  const v4probe = hello(v4, false);
  sdk.avc.output = 1; // The first frame is observed only after its local latency budget expires.
  // Host can use an alternate source port during symmetric NAT traversal, but only on its offered IP.
  const punch = Buffer.concat([Buffer.from('4e4e503203000000', 'hex'), Buffer.from(v4probe.data).subarray(24, 32)]);
  v4.receive(punch, '203.0.113.41', 50083);
  v4.receive(punch, '203.0.113.40', 50083);
  t.mock.timers.tick(700);
  const mapped = v4.sent.findLast(item => item.address.port === 50083);
  assert.equal(mapped.address.address, '203.0.113.40');
  assert.ok(!v4.sent.some(item => item.address.address === '203.0.113.41'));
  replyPong(v4, mapped);
  assert.equal(hello(v4, true), undefined);
  assert.equal(state.phase, 'opening');
  t.mock.timers.tick(520);
  const second = hello(v4, true);
  assert.equal(second.address.port, 50083);
  assert.notDeepEqual(Buffer.from(second.data).subarray(24, 32), Buffer.from(first.data).subarray(24, 32));
  assert.ok(v6.sent.some(item => {
    const data = Buffer.from(item.data);
    return data[4] === 0x1f && data.subarray(16, 24).equals(Buffer.from(first.data).subarray(24, 32));
  }));
  v4.receive(parts(video(1, KEY, Buffer.from([0, 0, 0, 1, 0x65])))[0], '203.0.113.40', 50083);
  assert.equal(sdk.avc.submitted, 1);
  v6.receive(parts(video(101, DELTA, Buffer.from([0, 0, 0, 1, 0x41])))[0], '2001:db8::20', 48083);
  assert.equal(sdk.avc.submitted, 1);
  sdk.avc.output = 1;
  t.mock.timers.tick(16);
  assert.equal(state.phase, 'live');
  assert.equal(state.path, 'UDP P2P · 跨网');
  assert.equal(sdk.ws.length, before.ws);
});

test('IPv4 still probes a host mapping when client-side STUN is blocked', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout', 'setInterval'], now: 18000 });
  const saved = { lan: sdk.lan, remote: sdk.remote };
  sdk.lan = [{ address: { address: '10.0.1.9' }, prefixLength: 24 }];
  sdk.remote = { ip: '203.0.113.40', port: 50082, kind: 'wan' };
  const before = { ws: sdk.ws.length, http: sdk.http.length };
  let state;
  const session = new Session(value => { state = value; }, { jpeg: () => false, clear() {} });
  t.after(() => { session.disconnect(); Object.assign(sdk, saved); });
  await session.connect(fakePair);
  session.setSurface('1');
  await settled();
  const udp = sdk.udp.at(-1);
  for (let i = 0; i < 8; ++i) {
    t.mock.timers.tick(55);
    await settled();
  }
  const offer = sdk.http.slice(before.http).find(call => call.url.endsWith('/p2p/offer'));
  assert.equal(offer.url, fakePair.relay + '/nn/api/p2p/offer');
  assert.deepEqual(JSON.parse(offer.options.extraData).cands, []);
  replyPong(udp, hello(udp, false));
  udp.receive(parts(video(1, KEY, Buffer.from([0, 0, 0, 1, 0x65])))[0], sdk.remote.ip, sdk.remote.port);
  sdk.avc.output = 1;
  t.mock.timers.tick(16);
  assert.equal(state.phase, 'live');
  assert.equal(state.path, 'UDP P2P · 跨网');
  assert.equal(sdk.ws.length, before.ws);
});

test('UDP sends a move without the next tick, coalesces busy moves, and orders clicks and releases', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout', 'setInterval'], now: 20000 });
  const session = new Session(() => {}, { jpeg: () => false, clear() {} });
  t.after(() => session.disconnect());
  await session.connect({ ...fakePair, relay: '' });
  session.setSurface('1');
  session.resize(800, 600);
  await settled();
  const udp = sdk.udp.at(-1);
  localPong(udp);
  udp.receive(parts(video(1, KEY, Buffer.from([0, 0, 0, 1, 0x65])))[0], '192.168.5.20', 48082);
  sdk.avc.output = 1;
  t.mock.timers.tick(16);
  let resume;
  udp.onSend = item => Buffer.from(item.data)[4] === 0x10 && !resume ? new Promise(resolve => { resume = resolve; }) : undefined;
  assert.equal(session.mouse(100, 300, 'move_abs', 'left'), true);
  assert.equal(controls(udp).length, 1);
  assert.equal(session.mouse(200, 300, 'move_abs', 'left'), true);
  assert.equal(session.mouse(300, 300, 'move_abs', 'left'), true);
  assert.equal(controls(udp).length, 1);
  resume();
  await settled();
  assert.deepEqual(controls(udp).map(item => input(item).nx), [0.125, 0.375]);
  assert.equal(session.mouse(400, 300, 'down_abs', 'left'), true);
  assert.equal(session.mouse(500, 300, 'move_abs', 'left'), true);
  assert.equal(session.mouse(600, 300, 'up_abs', 'left'), true);
  assert.equal(session.key(0x41, true), true);
  let sent = controls(udp);
  assert.equal(sent.length, 3);
  assert.deepEqual(input(sent.at(-1)), { t: 'mouse_abs', ev: 'down_abs', nx: 0.5, ny: 0.5, btn: 'left', display_index: 0 });
  replyAck(udp, sent.at(-1), '192.168.5.30');
  assert.equal(controls(udp).length, 3);
  replyAck(udp, sent.at(-1));
  sent = controls(udp);
  assert.equal(sent.length, 4);
  assert.deepEqual(input(sent.at(-1)), { t: 'mouse_abs', ev: 'up_abs', nx: 0.75, ny: 0.5, btn: 'left', display_index: 0 });
  replyAck(udp, sent.at(-1));
  sent = controls(udp);
  assert.equal(sent.length, 5);
  assert.deepEqual(input(sent.at(-1)), { t: 'key', k: 0x41, ev: 'down' });
  session.disconnect();
  replyAck(udp, sent.at(-1));
  sent = controls(udp);
  assert.equal(sent.length, 6);
  assert.deepEqual(input(sent.at(-1)), { t: 'key', k: 0x41, ev: 'up' });
  replyAck(udp, sent.at(-1));
  t.mock.timers.tick(16);
  await settled();
  assert.equal(udp.closed, true);
  assert.equal(Buffer.from(udp.sent.at(-1).data)[4], 0x1f);
});

test('an overloaded UDP decoder discards queued deltas and restarts on a fresh keyframe', async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout', 'setInterval'], now: 25000 });
  let state;
  const session = new Session(value => { state = value; }, { jpeg: () => false, clear() {} });
  t.after(() => session.disconnect());
  await session.connect({ ...fakePair, relay: '' });
  session.setSurface('1');
  await settled();
  const udp = sdk.udp.at(-1);
  const sendFrame = (seq, flags) => udp.receive(parts(video(seq, flags, Buffer.from([0, 0, 0, 1, 0x65])))[0],
    '192.168.5.20', 48082);
  localPong(udp);
  sendFrame(1, KEY);
  sdk.avc.output = 1;
  t.mock.timers.tick(16);
  assert.equal(state.phase, 'live');
  for (let seq = 2; seq <= 8; seq++) sendFrame(seq, DELTA);
  assert.equal(sdk.avc.submitted, 6); // One presented frame plus at most five in flight.
  assert.equal(state.phase, 'opening');
  assert.ok(udp.sent.some(item => Buffer.from(item.data)[4] === 0x12));
  assert.equal(session.key(0x41, true), false);
  sendFrame(9, KEY);
  assert.equal(sdk.avc.submitted, 1);
  sdk.avc.output = 1;
  t.mock.timers.tick(16);
  assert.equal(state.phase, 'live');
  assert.equal(state.path, 'UDP P2P · 局域网');
});
