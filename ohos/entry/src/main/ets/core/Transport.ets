import { connection, http, socket, webSocket } from '@kit.NetworkKit';
import { systemDateTime } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import {
  BYE, FEC, FRAGMENT, PLI, PONG, PUNCH, Reassembler, bytesEqual, controlPacket,
  helloPacket, hex, isIPv4, matchesControlAck, matchesPong, nackPacket, packetType, parseFrame, relayAuthority, sameSubnet,
  sessionPacket, stunAddress, stunRequest, validPort
} from './Protocol';
import type { Endpoint, Pairing, VideoFrame } from './Protocol';
import { candidates, publicIPv6 } from './Routes';
import type { Link, Route } from './Routes';
import { utf8 } from './PairStore';

export function clock(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP, false);
}

export interface TransportEvents {
  frame: (frame: VideoFrame) => void;
  reset: () => void;
  failed: () => void;
}

export interface Transport {
  start(): Promise<void>;
  tick(now: number): void;
  confirmPicture(): void;
  send(message: string, reliable: boolean, release?: boolean): boolean;
  keyframe(): void;
  close(): Promise<void>;
  ready(): boolean;
  label(): string;
}

export async function linksOnDefaultNetwork(): Promise<Link[]> {
  try {
    const net = await connection.getDefaultNet();
    const props = await connection.getConnectionProperties(net);
    return props.linkAddresses.filter(link => isIPv4(link.address.address) || publicIPv6(link.address.address) !== '').map((link): Link => {
      return { ip: link.address.address, prefix: link.prefixLength };
    });
  } catch (_) {
    return [];
  }
}

export class WebSocketTransport implements Transport {
  private control: webSocket.WebSocket = webSocket.createWebSocket();
  private video: webSocket.WebSocket = webSocket.createWebSocket();
  private route: Route;
  private pair: Pairing;
  private events: TransportEvents;
  private alive: boolean = true;
  private controlOpen: boolean = false;
  private videoOpen: boolean = false;
  private lastKeyRequest: number = -Infinity;
  private commandTail: Promise<void> = Promise.resolve();
  private unsent: number = 0;
  private move: string = '';

  constructor(route: Route, pair: Pairing, events: TransportEvents) {
    this.route = route;
    this.pair = pair;
    this.events = events;
  }

  async start(): Promise<void> {
    const relay = this.route.kind === 'relay';
    const base = this.route.url.replace(/^http/, 'ws');
    const options: webSocket.WebSocketRequestOptions = { proxy: 'no-proxy', header: { 'X-NN-Token': this.pair.token } };
    const onFail = (): void => { if (this.alive) this.events.failed(); };
    this.control.on('open', error => { if (error) onFail(); else this.controlOpen = true; });
    this.video.on('open', error => { if (error) onFail(); else this.videoOpen = true; });
    this.control.on('error', onFail);
    this.control.on('close', onFail);
    this.video.on('error', onFail);
    this.video.on('close', onFail);
    this.video.on('message', (error, data) => {
      if (!this.alive || error || typeof data === 'string') return;
      const frame = parseFrame(new Uint8Array(data), clock());
      if (frame && !frame.avc) this.events.frame(frame);
    });
    const ctrlPath = relay ? '/nn/ws-control' : '/ws/control';
    const streamPath = relay ? '/nn/ws-stream' : '/ws/stream';
    const ok = await Promise.all([
      this.control.connect(`${base}${ctrlPath}?display_index=0`, options),
      this.video.connect(`${base}${streamPath}?display_index=0&max_width=1600&quality=70&fps=30`, options)
    ]);
    if (!this.alive) {
      await this.closeSockets();
      return;
    }
    if (!ok[0] || !ok[1]) throw new Error('WebSocket handshake failed');
  }

  tick(_now: number): void {}
  confirmPicture(): void {}

  private flushMove(): void {
    if (this.ready() && this.move && this.unsent === 0) {
      const message = this.move;
      this.move = '';
      this.enqueue(message);
    }
  }

  send(message: string, reliable: boolean, release: boolean = false): boolean {
    if (!this.ready()) return false;
    if (!reliable) {
      // Keep only the newest mouse position while the socket is busy.
      this.move = message;
      this.flushMove();
      return true;
    }
    if (this.unsent >= (release ? 56 : 40)) return false;
    this.move = '';
    this.enqueue(message);
    return true;
  }

  private enqueue(message: string): void {
    ++this.unsent;
    this.commandTail = this.commandTail.then(async () => {
      // Continue draining already accepted key/button events during a graceful close.
      if (this.controlOpen && !await this.control.send(message)) throw new Error('WebSocket send failed');
    }).catch(() => {
      if (this.alive) this.events.failed();
    }).finally(() => {
      --this.unsent;
      this.flushMove();
    });
  }

  keyframe(): void {
    const now = clock();
    if (this.alive && this.videoOpen && now - this.lastKeyRequest >= 250) {
      this.lastKeyRequest = now;
      this.video.send('{"t":"keyframe"}').catch(() => {});
    }
  }

  ready(): boolean { return this.alive && this.controlOpen && this.videoOpen; }
  label(): string { return this.route.kind === 'relay' ? 'HTTPS 中继' : '局域网直连'; }

  async close(): Promise<void> {
    if (!this.alive) return;
    this.alive = false;
    await Promise.race([this.commandTail, delay(240)]);
    this.controlOpen = false;
    this.videoOpen = false;
    await this.closeSockets();
  }

  private async closeSockets(): Promise<void> {
    await Promise.race([
      Promise.allSettled([Promise.resolve().then(() => this.control.close()), Promise.resolve().then(() => this.video.close())]),
      delay(300)
    ]);
  }
}

interface StunServer {
  host: string;
  port: number;
}

interface IceUrl { urls: string | string[]; }
interface IceReply { ice_servers: IceUrl[]; }
interface Offer { t: string; sid: string; cands: Endpoint[]; }
interface RequestHeaders { 'Content-Type': string; 'X-NN-Token': string; }
interface Probe { nonce: Uint8Array; sentAt: number; }

const PROBE_INTERVAL_MS = 135;
const PONG_FRESH_MS = 850;
const FIRST_PICTURE_GRACE_MS = 1250;

class Datagram {
  udp: socket.UDPSocket = socket.constructUDPSocketInstance();
  bound: boolean = false;
  family: number;

  constructor(family: number) { this.family = family; }
}

class Candidate {
  endpoint: Endpoint;
  source: string = '';
  lastPong: number = -Infinity;
  rtt: number = Infinity;
  tried: boolean = false;

  constructor(endpoint: Endpoint) { this.endpoint = endpoint; }
}

class Discovery {
  kind: string;
  sid: Uint8Array = random(8);
  remote: Candidate[] = [];
  punch: Endpoint[] = [];
  probes: Probe[] = [];
  lastHello: number = -Infinity;

  constructor(kind: string) { this.kind = kind; }
}

function random(size: number): Uint8Array {
  return cryptoFramework.createRandom().generateRandomSync(size).data;
}

function sameEndpoint(a: Endpoint, b: Endpoint): boolean {
  return a.ip === b.ip && a.port === b.port;
}

class Command {
  bytes: Uint8Array;
  sequence: number;
  attempts: number = 0;
  sentAt: number = -Infinity;

  constructor(bytes: Uint8Array, sequence: number) {
    this.bytes = bytes;
    this.sequence = sequence;
  }
}

function delay(ms: number): Promise<void> {
  return new Promise<void>(resolve => { setTimeout(() => resolve(), ms); });
}

export class UdpTransport implements Transport {
  private v4: Datagram | undefined;
  private v6: Datagram | undefined;
  private events: TransportEvents;
  private pair: Pairing;
  private link: Link[];
  private lan: string[];
  private alive: boolean = true;
  private closing: boolean = false;
  private confirmed: boolean = false;
  private tag: Uint8Array = new Uint8Array(0);
  private sid: Uint8Array = new Uint8Array(0);
  private requests: Set<http.HttpRequest> = new Set();
  private transaction: Uint8Array = new Uint8Array(0);
  private stunServers: Endpoint[] = [];
  private stunResult: Endpoint | undefined;
  private local: Discovery = new Discovery('lan');
  private ipv6: Discovery = new Discovery('ipv6');
  private wan: Discovery = new Discovery('wan');
  private groups: Discovery[] = [this.local, this.ipv6, this.wan];
  private probes: Probe[] = [];
  private active: Candidate | undefined;
  private firstPictureBy: number = 0;
  private lastHello: number = -Infinity;
  private lastPong: number = -Infinity;
  private lastKeyRequest: number = -Infinity;
  private rtt: number = 35;
  private minRtt: number = 0;
  private loss: number = 0;
  private lastQos: number = 0;
  private lost: number = 0;
  private parts: number = 0;
  private frames: Reassembler = new Reassembler();
  private sequence: number = 0;
  private commands: Command[] = [];
  private move: string = '';
  private moveSending: boolean = false;

  constructor(pair: Pairing, links: Link[], lan: string[], events: TransportEvents) {
    this.pair = pair;
    this.lan = lan;
    this.link = links;
    this.events = events;
  }

  async start(): Promise<void> {
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: utf8('nnp2:' + this.pair.token) });
    this.tag = (await md.digest()).data.slice(0, 8);
    if (!this.discovering()) return;
    const relay = this.pair.relay ? this.pair.relay + '/nn/api' : '';
    await Promise.all([this.gatherIPv4(relay), this.gatherIPv6(relay)]);
    if (this.discovering() && !this.groups.some(group => group.remote.length > 0)) {
      throw new Error('No UDP P2P candidates');
    }
  }

  private discovering(): boolean { return this.alive && !this.closing && !this.confirmed; }

  private async bind(family: number): Promise<number> {
    let channel: Datagram | undefined;
    try {
      channel = new Datagram(family);
      if (family === 1) this.v4 = channel;
      else this.v6 = channel;
      channel.udp.on('message', value => this.receive(new Uint8Array(value.message), value.remoteInfo, family));
      channel.udp.on('error', () => {}); // Unreachable addresses do not cancel the other candidates.
      await channel.udp.bind({ address: family === 1 ? '0.0.0.0' : '::', family, port: 0 });
      channel.bound = true;
      if (!this.discovering()) {
        await this.closeSocket(channel);
        return 0;
      }
      await channel.udp.setExtraOptions({ receiveBufferSize: 1024 * 1024 }).catch(() => {});
      const port = (await channel.udp.getLocalAddress()).port;
      return port !== undefined && validPort(port) && this.discovering() ? port : 0;
    } catch (_) {
      await this.closeSocket(channel);
      return 0;
    }
  }

  private async gatherIPv4(relay: string): Promise<void> {
    if (!relay && this.lan.length === 0) return;
    const port = await this.bind(1);
    if (!port || !this.discovering()) return;
    const local = this.link.filter(link => this.lan.some(ip => ip !== link.ip &&
      sameSubnet(link.ip, ip, link.prefix))).slice(0, 4).map((link): Endpoint => {
      return { ip: link.ip, port, kind: 'lan' };
    });
    const signaling = this.lan.map(ip => this.offer(this.local, 'http://' + ip + ':' + this.pair.port + '/api', local));
    if (relay) signaling.push(this.gatherWan(relay));
    await Promise.all(signaling);
  }

  private async gatherWan(relay: string): Promise<void> {
    const stun = await this.probeStun(relay);
    // A client-side STUN failure does not rule out initiating UDP to the host's public mapping.
    if (this.discovering()) await this.offer(this.wan, relay, stun ? [stun] : []);
  }

  private async gatherIPv6(relay: string): Promise<void> {
    if (!relay) return;
    const addresses = Array.from(new Set(this.link.map(link => publicIPv6(link.ip)).filter(ip => ip !== ''))).slice(0, 4);
    if (addresses.length === 0) return;
    const port = await this.bind(2);
    if (!port || !this.discovering()) return;
    await this.offer(this.ipv6, relay, addresses.map((ip): Endpoint => ({ ip, port, kind: 'ipv6' })));
  }

  private async offer(group: Discovery, base: string, local: Endpoint[]): Promise<void> {
    try {
      const offer: Offer = { t: 'p2p_offer', sid: hex(group.sid), cands: local };
      const reply = await this.request(base + '/p2p/offer', JSON.stringify(offer));
      if (!this.discovering()) return;
      for (const answer of candidates(reply, offer.sid, this.link)) {
        if (answer.kind !== group.kind) continue;
        if (group.remote.length >= 12) break;
        this.addCandidate(group, answer);
      }
      this.learnPunches(group);
      if (group.lastHello === -Infinity) this.probe(group, clock());
    } catch (_) { /* The other offers can still succeed. */ }
  }

  private addCandidate(group: Discovery, ep: Endpoint): void {
    if (!group.remote.some(path => sameEndpoint(path.endpoint, ep))) group.remote.push(new Candidate(ep));
  }

  private learnPunches(group: Discovery): void {
    for (const ep of group.punch) {
      if (group.remote.length >= 16) break;
      // Only extend a port on an IP from the authenticated IPv4 WAN offer.
      if (group.remote.some(path => path.endpoint.ip === ep.ip)) this.addCandidate(group, ep);
    }
  }

  private async request(url: string, body: string = ''): Promise<string> {
    const request = http.createHttp();
    this.requests.add(request);
    const header: RequestHeaders = { 'Content-Type': 'application/json', 'X-NN-Token': this.pair.token };
    try {
      const options: http.HttpRequestOptions = {
        header, method: body ? http.RequestMethod.POST : http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING, connectTimeout: 700, readTimeout: 1050,
        maxLimit: 64 * 1024, maxRedirects: 0, usingProxy: false
      };
      if (body) options.extraData = body;
      const result = await request.request(url, options);
      if (result.responseCode !== 200 || typeof result.result !== 'string') throw new Error('Signal request failed');
      return result.result;
    } finally {
      if (this.requests.delete(request)) request.destroy();
    }
  }

  private async probeStun(relayApi: string): Promise<Endpoint | undefined> {
    const authority = relayAuthority(this.pair.relay);
    const host = authority.startsWith('[') ? '' : authority.split(':')[0];
    const target: StunServer = { host, port: 3478 };
    try {
      const json = await this.request(relayApi + '/ice');
      const reply = JSON.parse(json) as IceReply;
      if (Array.isArray(reply.ice_servers)) {
        for (const server of reply.ice_servers.slice(0, 8)) {
          if (typeof server?.urls !== 'string') continue;
          const match = /^stun:([A-Za-z0-9.-]{1,253})(?::([0-9]{1,5}))?$/.exec(server.urls);
          if (match && (!match[2] || validPort(Number(match[2])))) {
            target.host = match[1];
            target.port = match[2] ? Number(match[2]) : 3478;
            break;
          }
        }
      }
    } catch (_) { /* Use the repository's default STUN endpoint on the paired relay. */ }
    if (!target.host || !this.discovering()) return undefined;
    try {
      const addresses = await Promise.race([connection.getAddressesByName(target.host),
        new Promise<connection.NetAddress[]>(resolve => { setTimeout(() => resolve([]), 600); })]);
      if (!this.discovering()) return undefined;
      this.stunServers = addresses.filter(address => isIPv4(address.address)).slice(0, 3).map((address): Endpoint => {
        return { ip: address.address, port: target.port, kind: 'stun' };
      });
      if (this.stunServers.length === 0) return undefined;
      this.transaction = cryptoFramework.createRandom().generateRandomSync(12).data;
      const pkt = stunRequest(this.transaction);
      this.stunServers.forEach(ep => this.sendTo(pkt, ep));
      for (let i = 0; i < 8 && this.discovering() && !this.stunResult; ++i) {
        await delay(55);
        if (i === 2 && !this.stunResult) this.stunServers.forEach(ep => this.sendTo(pkt, ep));
      }
      return this.stunResult;
    } catch (_) {
      return undefined;
    } finally {
      this.stunServers = [];
    }
  }

  private receive(data: Uint8Array, from: socket.SocketRemoteInfo, family: number): void {
    if (!this.alive || !validPort(from.port)) return;
    const peer = this.active?.endpoint;
    const source = from.address;
    // A confirmed source address is usually unchanged; avoid reparsing it for each video fragment.
    const ip = family === 1 ? source : (peer && source === this.active?.source ? peer.ip : publicIPv6(source));
    if (!ip) return;
    const now = clock();
    const type = packetType(data);
    if (type === 0 && this.stunServers.some(ep => ep.ip === ip && ep.port === from.port)) {
      this.stunResult = stunAddress(data, this.transaction) ?? this.stunResult;
      return;
    }
    const samePeer = peer?.ip === ip && peer.port === from.port;
    if (type === PONG && !this.closing) {
      const i = samePeer ? this.probes.findIndex(p => now - p.sentAt < 2000 && matchesPong(data, p.nonce, this.sid)) : -1;
      if (i >= 0) {
        const sent = this.probes.splice(i, 1)[0];
        this.lastPong = now;
        const sample = Math.max(1, now - sent.sentAt);
        this.rtt = Math.round(this.rtt * 0.70 + sample * 0.30);
        this.minRtt = Math.min(this.minRtt, sample);
      } else if (this.discovering()) {
        this.receiveProbe(data, ip, from, now);
      }
    } else if (samePeer && (type === FRAGMENT || type === FEC) && !this.closing) {
      const frame = this.frames.accept(data, now);
      if (frame?.avc) this.events.frame(frame);
    } else if (samePeer && this.commands.length > 0 && matchesControlAck(data, this.commands[0].sequence, this.sid)) {
      this.commands.shift();
      this.pumpCommands(now);
      this.flushMove();
    } else if (this.discovering() && family === 1 && type === PUNCH && data.length === 16 && isIPv4(ip) &&
      bytesEqual(data.subarray(8), this.wan.sid) && this.wan.punch.length < 20 &&
      !this.wan.punch.some(ep => ep.ip === ip && ep.port === from.port)) {
      this.wan.punch.push({ ip, port: from.port, kind: 'wan' });
      this.learnPunches(this.wan);
    }
  }

  private receiveProbe(data: Uint8Array, ip: string, from: socket.SocketRemoteInfo, now: number): void {
    for (const group of this.groups) {
      const path = group.remote.find(item => !item.tried && item.endpoint.ip === ip && item.endpoint.port === from.port);
      if (!path) continue;
      const sent = group.probes.find(probe => now - probe.sentAt < PONG_FRESH_MS && matchesPong(data, probe.nonce, group.sid));
      if (!sent) continue;
      path.source = from.address;
      path.lastPong = now;
      path.rtt = Math.max(1, now - sent.sentAt);
      if (!this.active) {
        try {
          this.select(now);
        } catch (_) {
          this.events.failed();
        }
      }
      return;
    }
  }

  private probe(group: Discovery, now: number): void {
    const targets = group.remote.filter(path => !path.tried);
    if (targets.length === 0 || now - group.lastHello < PROBE_INTERVAL_MS) return;
    const nonce = random(8);
    group.lastHello = now;
    group.probes = group.probes.filter(probe => now - probe.sentAt < PONG_FRESH_MS);
    group.probes.push({ nonce, sentAt: now });
    const packet = helloPacket(this.tag, group.sid, nonce, false, true, 0, 0, 0, 0);
    targets.forEach(path => this.sendTo(packet, path.endpoint));
  }

  private select(now: number): void {
    const previous = this.active?.endpoint;
    if (previous && now < this.firstPictureBy) return;
    // After a stalled path, try another family/route before a neighboring port on the same route.
    const order = previous ? this.groups.filter(group => group.kind !== previous.kind)
      .concat(this.groups.filter(group => group.kind === previous.kind)) : this.groups;
    for (const group of order) {
      const path = group.remote.filter(item => !item.tried && now - item.lastPong < PONG_FRESH_MS)
        .sort((a, b) => a.rtt - b.rtt)[0];
      if (!path) continue;
      const sid = random(8);
      if (previous) {
        this.sendTo(sessionPacket(BYE, this.tag, this.sid), previous);
        this.frames.reset();
        this.events.reset();
      }
      path.tried = true;
      this.active = path;
      // Each streaming attempt gets its own SID. The host stores one endpoint and stream flag per SID.
      this.sid = sid;
      this.probes = [];
      this.rtt = path.rtt;
      this.minRtt = path.rtt;
      this.loss = this.lost = this.parts = 0;
      this.lastPong = now;
      this.lastQos = now;
      this.lastKeyRequest = -Infinity;
      this.firstPictureBy = now + FIRST_PICTURE_GRACE_MS;
      this.ping(now, path.endpoint);
      return;
    }
  }

  private ping(now: number, peer: Endpoint): void {
    const nonce = random(8);
    this.probes = this.probes.filter(probe => now - probe.sentAt < 2000).slice(-7);
    this.probes.push({ nonce, sentAt: now });
    const pkt = helloPacket(this.tag, this.sid, nonce, true, true, this.minRtt, this.rtt, this.loss, this.frames.recovered);
    this.sendTo(pkt, peer);
    this.lastHello = now;
  }

  tick(now: number): void {
    if (!this.alive || this.closing) return;
    try {
      if (this.discovering()) {
        this.groups.forEach(group => this.probe(group, now));
        this.select(now);
      }
      const peer = this.active?.endpoint;
      if (!peer) return;
      if (this.confirmed && now - this.lastPong >= 3600) {
        this.events.failed();
        return;
      }
      if (now - this.lastHello >= (this.confirmed ? 900 : 260)) this.ping(now, peer);
      for (const request of this.frames.requests(now, this.rtt)) {
        this.sendTo(nackPacket(this.tag, this.sid, request), peer);
      }
      if (now - this.lastQos >= 1000) {
        const lost = this.frames.lostParts - this.lost;
        const delivered = this.frames.receivedParts - this.parts;
        this.loss = lost + delivered > 0 ? Math.round(1000 * lost / (lost + delivered)) : 0;
        this.lost = this.frames.lostParts;
        this.parts = this.frames.receivedParts;
        this.lastQos = now;
      }
      this.pumpCommands(now);
    } catch (_) {
      this.events.failed();
    }
  }

  private stopDiscovery(): void {
    for (const request of this.requests) {
      try {
        request.destroy();
      } catch (_) { /* A completed request may already have closed. */ }
    }
    this.requests.clear();
    this.stunServers = [];
    for (const group of this.groups) {
      const path = group.remote.find(item => item.lastPong > -Infinity);
      if (path) this.sendTo(sessionPacket(BYE, this.tag, group.sid), path.endpoint);
      group.remote = [];
      group.punch = [];
      group.probes = [];
    }
  }

  confirmPicture(): void {
    if (!this.discovering() || !this.active) return;
    this.confirmed = true;
    this.stopDiscovery();
  }

  private nextSequence(): number {
    this.sequence = (this.sequence + 1) >>> 0;
    return this.sequence;
  }

  send(message: string, reliable: boolean, release: boolean = false): boolean {
    if (!this.ready()) return false;
    if (!reliable) {
      this.move = message;
      this.flushMove();
      return true;
    }
    const payload = utf8(message);
    if (this.commands.length >= (release ? 56 : 40) || payload.length > 1150) return false;
    this.move = '';
    const seq = this.nextSequence();
    this.commands.push(new Command(controlPacket(this.tag, this.sid, seq, true, payload), seq));
    this.pumpCommands(clock());
    return true;
  }

  private flushMove(): void {
    const peer = this.active?.endpoint;
    if (!this.ready() || !peer || !this.move || this.moveSending || this.commands.length > 0) return;
    const message = this.move;
    this.move = '';
    this.moveSending = true;
    this.sendTo(controlPacket(this.tag, this.sid, this.nextSequence(), false, utf8(message)), peer).finally(() => {
      this.moveSending = false;
      this.pumpCommands(clock());
      this.flushMove();
    });
  }

  private pumpCommands(now: number): void {
    const command = this.commands[0];
    const peer = this.active?.endpoint;
    if (!this.alive || !command || !peer || this.moveSending || now - command.sentAt < Math.max(35, this.rtt * 1.5)) return;
    if (command.attempts >= 4) {
      if (!this.closing) this.events.failed();
      return;
    }
    ++command.attempts;
    command.sentAt = now;
    this.sendTo(command.bytes, peer);
  }

  keyframe(): void {
    const now = clock();
    const peer = this.active?.endpoint;
    if (peer && now - this.lastKeyRequest >= 250) {
      this.lastKeyRequest = now;
      this.sendTo(sessionPacket(PLI, this.tag, this.sid), peer);
    }
  }

  ready(): boolean { return this.alive && !this.closing && this.confirmed; }
  label(): string {
    const kind = this.active?.endpoint.kind;
    return kind === 'lan' ? 'UDP P2P · 局域网' : (kind === 'ipv6' ? 'UDP P2P · IPv6' : 'UDP P2P · 跨网');
  }

  async close(): Promise<void> {
    if (!this.alive || this.closing) return;
    this.closing = true;
    this.move = '';
    this.stopDiscovery();
    const peer = this.active?.endpoint;
    if (peer) {
      const until = clock() + 350;
      while (this.commands.length > 0 && clock() < until) {
        this.pumpCommands(clock());
        await delay(16);
      }
      await Promise.race([this.sendTo(sessionPacket(BYE, this.tag, this.sid), peer), delay(100)]);
    }
    this.alive = false;
    this.frames.reset();
    await Promise.all([this.closeSocket(this.v4), this.closeSocket(this.v6)]);
  }

  private async closeSocket(channel: Datagram | undefined): Promise<void> {
    if (!channel?.bound) return;
    channel.bound = false;
    await Promise.race([channel.udp.close().catch(() => {}), delay(200)]);
  }

  private async sendTo(bytes: Uint8Array, ep: Endpoint): Promise<void> {
    const channel = ep.kind === 'ipv6' ? this.v6 : this.v4;
    if (!this.alive || !channel?.bound) return;
    try {
      await channel.udp.send({ data: bytes.buffer, address: { address: ep.ip, family: channel.family, port: ep.port } });
    } catch (_) { /* A dropped datagram is handled by the probe or control retry deadline. */ }
  }
}
