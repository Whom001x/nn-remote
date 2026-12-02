import { image } from '@kit.ImageKit';
import decoder from 'libnn_decoder.so';
import { FRAME_AGE_MS, FRAME_HEADER, KEY, UNCHANGED, FrameOrder, fitVideo } from './Protocol';
import type { Pairing, Rect, VideoFrame } from './Protocol';
import { localHost, mapPoint, routes } from './Routes';
import type { Link, Route } from './Routes';
import { UdpTransport, WebSocketTransport, clock, linksOnDefaultNetwork } from './Transport';
import type { Transport, TransportEvents } from './Transport';

const JPEG_QUEUE_LIMIT = 4;
const DECODER_QUEUE_LIMIT = 5;
const VIDEO_LOSS_MS = 4200;

export interface SessionState {
  phase: string;
  path: string;
  detail: string;
  avc: boolean;
  width: number;
  height: number;
  cursor: number;
}

export function idleState(): SessionState {
  return { phase: 'idle', path: '', detail: '', avc: false, width: 0, height: 0, cursor: 0 };
}

export interface VideoSink {
  jpeg: (map: image.PixelMap, frame: VideoFrame, size: image.Size) => boolean;
  clear: () => void;
}

interface MouseMessage {
  t: string;
  ev: string;
  nx: number;
  ny: number;
  btn: string;
  display_index: number;
}

interface KeyMessage { t: string; k: number; ev: string; }
interface ButtonMessage { t: string; ev: string; btn: string; }
interface WheelMessage { t: string; dx: number; dy: number; }
interface TextMessage { t: string; s: string; }

export class Session {
  private onState: (state: SessionState) => void;
  private sink: VideoSink;
  private state: SessionState = idleState();
  private pair: Pairing | undefined;
  private plan: Route[] = [];
  private links: Link[] = [];
  private lan: string[] = [];
  private index: number = 0;
  private generation: number = 0;
  private pictureGeneration: number = 0;
  private timer: number = -1;
  private transport: Transport | undefined;
  private closing: Promise<void> = Promise.resolve();
  private deadline: number = 0;
  private lastPicture: number = 0;
  private surface: string = '';
  private viewWidth: number = 0;
  private viewHeight: number = 0;
  private order: FrameOrder = new FrameOrder();
  private pending: VideoFrame[] = [];
  private decodingJpeg: boolean = false;
  private jpegBase: boolean = false;
  private avcStarted: boolean = false;
  private avcOut: number = 0;
  private avcInFlight: number[] = [];
  private avcTime: number = 0;
  private painted: boolean = false;
  private keys: Set<number> = new Set();
  private buttons: Set<string> = new Set();

  constructor(onState: (state: SessionState) => void, sink: VideoSink) {
    this.onState = onState;
    this.sink = sink;
  }

  async connect(pair: Pairing): Promise<void> {
    this.disconnect();
    const generation = this.generation;
    this.pair = pair;
    this.publish('opening', '', '正在查找主机');
    await this.closing;
    const links = await Promise.race([linksOnDefaultNetwork(), new Promise<Link[]>(resolve => {
      setTimeout(() => resolve([]), 850);
    })]);
    if (generation !== this.generation) return;
    this.links = links;
    this.lan = localHost(pair, this.links).slice(0, 4);
    this.plan = routes(pair, this.lan);
    this.index = 0;
    this.timer = setInterval(() => this.tick(), 16);
    this.next();
  }

  disconnect(): void {
    this.stop();
    this.publish('idle', '', '');
  }

  private stop(): void {
    ++this.generation;
    this.detach();
    this.pair = undefined;
    this.plan = [];
    if (this.timer !== -1) clearInterval(this.timer);
    this.timer = -1;
    this.state = idleState();
  }

  private detach(): void {
    const transport = this.transport;
    this.releaseInput();
    this.transport = undefined;
    if (transport) {
      this.closing = transport.close().catch(() => {});
    }
    this.resetReference(false);
    this.painted = false;
    this.lastPicture = 0;
    this.sink.clear();
  }

  private next(): void {
    this.detach();
    const generation = this.generation;
    const pair = this.pair;
    const route = this.plan[this.index++];
    if (!pair || !route) {
      const hadRoute = this.plan.length > 0;
      const hasRelay = !!pair?.relay;
      this.stop();
      this.publish('failed', '', !hadRoute ? '当前网络没有匹配的主机地址。跨网连接需要在 Windows 主机配置中继后重新配对。' :
        (hasRelay ? '未收到主机画面。请检查 Windows 主机是否在线，以及中继地址和证书。' :
          '未收到主机画面。请检查 Windows 主机是否在线，以及局域网防火墙是否放行。'));
      return;
    }
    const avc = route.kind === 'udp';
    this.state = idleState();
    this.state.avc = avc;
    const label = avc ? 'UDP P2P' : (route.kind === 'relay' ? 'HTTPS 中继' : '局域网直连');
    this.publish('opening', label, avc ? '正在尝试 P2P 穿透' : `正在通过${label}连接`);
    this.closing.then(() => {
      if (generation !== this.generation) return;
      let transport: Transport;
      const events: TransportEvents = {
        frame: frame => { if (this.transport === transport) this.onFrame(frame); },
        reset: () => { if (this.transport === transport) this.resetReference(false); },
        failed: () => { if (this.transport === transport) this.next(); }
      };
      try {
        transport = avc ? new UdpTransport(pair, this.links, this.lan, events) :
          new WebSocketTransport(route, pair, events);
      } catch (_) {
        this.next();
        return;
      }
      this.transport = transport;
      this.deadline = clock() + (avc ? 4900 : (route.kind === 'relay' ? 7500 : 2600));
      transport.start().catch(events.failed);
    });
  }

  private publish(phase: string, path: string, detail: string): void {
    this.state.phase = phase;
    this.state.path = path;
    this.state.detail = detail;
    this.emit();
  }

  private emit(): void {
    this.onState({ phase: this.state.phase, path: this.state.path, detail: this.state.detail,
      avc: this.state.avc, width: this.state.width, height: this.state.height, cursor: this.state.cursor });
  }

  private tick(): void {
    const transport = this.transport;
    if (!transport) return;
    const now = clock();
    // Observe decoder output before a route can time out or switch candidates.
    if (this.state.avc) this.decodeAvc(now);
    if (this.transport !== transport) return;
    if ((!this.painted && now >= this.deadline) || (this.painted && now - this.lastPicture >= VIDEO_LOSS_MS)) {
      this.next();
      return;
    }
    transport.tick(now);
    if (this.transport !== transport) return;
    if (this.order.expire(now)) this.resetReference();
    if (this.order.waiting) transport.keyframe();
    if (this.painted && transport.ready() && this.state.phase !== 'live') this.publish('live', transport.label(), '');
  }

  private onFrame(frame: VideoFrame): void {
    if (frame.avc !== this.state.avc) return;
    const now = clock();
    const hadReference = !this.order.waiting;
    const ordered = this.order.accept(frame, now);
    if (this.order.waiting) {
      if (hadReference) this.resetReference();
      this.transport?.keyframe();
      return;
    }
    for (const next of ordered) {
      if (next.flags === UNCHANGED) {
        if (this.painted) this.lastPicture = now;
        this.updateCursor(next.cursor);
        continue;
      }
      if (next.flags === KEY) this.pending = [];
      this.pending.push(next);
    }
    if (!frame.avc && this.pending.length > JPEG_QUEUE_LIMIT) {
      this.resetReference();
      this.transport?.keyframe();
      return;
    }
    if (frame.avc) this.decodeAvc(now);
    else this.decodeJpeg();
  }

  private resetReference(recover: boolean = true): void {
    ++this.pictureGeneration;
    this.pending = [];
    if (recover) this.order.invalidate();
    else this.order.reset();
    this.jpegBase = false;
    this.stopAvc();
    if (recover && this.painted) {
      this.releaseInput();
      this.painted = false;
      this.deadline = this.lastPicture + VIDEO_LOSS_MS;
      this.publish('opening', this.state.path, '正在恢复画面');
    }
  }

  private stopAvc(): void {
    if (this.avcStarted) decoder.stop();
    this.avcStarted = false;
    this.avcOut = 0;
    this.avcInFlight = [];
  }

  private decodeAvc(now: number): void {
    let lateOutput = false;
    if (this.avcStarted) {
      const output = decoder.rendered();
      if (output < 0) {
        this.next();
        return;
      }
      if (output > this.avcOut) {
        // The host encodes without B frames, so output consumes input timestamps in order.
        const rendered = this.avcInFlight.splice(0, output - this.avcOut);
        this.avcOut = output;
        if (rendered.some(receivedAt => now - receivedAt < FRAME_AGE_MS)) this.notePicture();
        else if (rendered.length > 0) lateOutput = true;
      }
    }
    if (lateOutput || this.pending.length + this.avcInFlight.length > DECODER_QUEUE_LIMIT ||
      this.avcInFlight.some(receivedAt => now - receivedAt >= FRAME_AGE_MS)) {
      // Restart from the newest available reference instead of draining stale frames.
      if (this.pending[0]?.flags === KEY) this.stopAvc();
      else {
        this.resetReference();
        this.transport?.keyframe();
        return;
      }
    }
    if (!this.surface) return;
    while (this.pending.length > 0) {
      const frame = this.pending[0];
      if (now - frame.receivedAt > FRAME_AGE_MS) {
        this.resetReference();
        this.transport?.keyframe();
        return;
      }
      if (!this.avcStarted || frame.width !== this.state.width || frame.height !== this.state.height) {
        if (frame.flags !== KEY) {
          this.resetReference();
          return;
        }
        this.stopAvc();
        if (!decoder.start(this.surface, frame.width, frame.height)) {
          this.next();
          return;
        }
        this.avcStarted = true;
        this.avcTime = clock();
        this.updateSize(frame);
      }
      const status = decoder.submit(frame.bytes.buffer, frame.bytes.byteOffset + FRAME_HEADER,
        frame.bytes.length - FRAME_HEADER, frame.flags === KEY, Math.max(1, Math.round((now - this.avcTime) * 1000)));
      if (status < 0) {
        this.next();
        return;
      }
      if (status === 0) break;
      this.avcInFlight.push(frame.receivedAt);
      this.updateCursor(frame.cursor);
      this.pending.shift();
    }
  }

  private async decodeJpeg(): Promise<void> {
    if (this.decodingJpeg || this.pending.length === 0) return;
    const frame = this.pending.shift();
    if (!frame) return;
    const key = frame.flags === KEY;
    if ((!key && (!this.jpegBase || frame.width !== this.state.width || frame.height !== this.state.height)) ||
      clock() - frame.receivedAt > FRAME_AGE_MS) {
      this.resetReference();
      this.transport?.keyframe();
      return;
    }
    this.decodingJpeg = true;
    const generation = this.pictureGeneration;
    let source: image.ImageSource | undefined;
    let pixel: image.PixelMap | undefined;
    try {
      const payload = frame.bytes.buffer.slice(frame.bytes.byteOffset + FRAME_HEADER,
        frame.bytes.byteOffset + frame.bytes.length);
      if (new Uint8Array(payload)[0] !== 0xFF || new Uint8Array(payload)[1] !== 0xD8) throw new Error('Not JPEG');
      source = image.createImageSource(payload);
      const size = (await source.getImageInfo()).size;
      if (size.width < 1 || size.height < 1 || size.width + frame.x > frame.width ||
        size.height + frame.y > frame.height || (key && (size.width !== frame.width || size.height !== frame.height))) {
        throw new Error('JPEG patch outside the picture');
      }
      if (generation !== this.pictureGeneration) return;
      pixel = await source.createPixelMap();
      if (generation !== this.pictureGeneration) return;
      if (clock() - frame.receivedAt > FRAME_AGE_MS || !this.sink.jpeg(pixel, frame, size)) {
        throw new Error('JPEG is late or there is no canvas');
      }
      this.jpegBase = true;
      this.updateSize(frame);
      this.updateCursor(frame.cursor);
      this.notePicture();
    } catch (_) {
      if (generation === this.pictureGeneration) {
        this.resetReference();
        this.transport?.keyframe();
      }
    } finally {
      if (pixel) await pixel.release().catch(() => {});
      if (source) await source.release().catch(() => {});
      this.decodingJpeg = false;
      if (!this.state.avc) this.decodeJpeg();
    }
  }

  private notePicture(): void {
    this.lastPicture = clock();
    this.painted = true;
    const transport = this.transport;
    transport?.confirmPicture();
    if (transport && transport.ready() && this.state.phase !== 'live') this.publish('live', transport.label(), '');
  }

  private updateSize(frame: VideoFrame): void {
    if (this.state.width !== frame.width || this.state.height !== frame.height) {
      this.state.width = frame.width;
      this.state.height = frame.height;
      this.emit();
    }
  }

  private updateCursor(cursor: number): void {
    if (this.state.cursor !== cursor) {
      this.state.cursor = cursor;
      this.emit();
    }
  }

  setSurface(id: string): void {
    if (id !== this.surface && this.avcStarted) this.resetReference();
    this.surface = id;
  }

  resize(width: number, height: number): void {
    if (width === this.viewWidth && height === this.viewHeight) return;
    this.viewWidth = width;
    this.viewHeight = height;
    if (!this.state.avc) {
      this.resetReference();
      this.sink.clear();
      this.transport?.keyframe();
    }
  }

  private viewport(): Rect {
    return fitVideo(this.viewWidth, this.viewHeight, this.state.width, this.state.height);
  }

  mouse(x: number, y: number, event: string, button: string): boolean {
    if (this.state.phase !== 'live' || (!this.painted && event !== 'up_abs')) return false;
    const held = this.buttons.has(button);
    const point = mapPoint(this.viewport(), x, y, this.buttons.size > 0);
    if (!point || (event === 'up_abs' && !held) || (event === 'down_abs' && (held || this.buttons.size >= 3))) return false;
    const msg: MouseMessage = { t: 'mouse_abs', ev: event, nx: point.x, ny: point.y, btn: button, display_index: 0 };
    if (!this.transport?.send(JSON.stringify(msg), event !== 'move_abs', event === 'up_abs')) return false;
    if (event === 'down_abs') this.buttons.add(button);
    if (event === 'up_abs') this.buttons.delete(button);
    return true;
  }

  wheel(x: number, y: number, dx: number, dy: number): boolean {
    if (this.state.phase !== 'live' || (dx === 0 && dy === 0)) return false;
    const point = mapPoint(this.viewport(), x, y, false);
    if (!point) return false;
    const position: MouseMessage = { t: 'mouse_abs', ev: 'move_abs', nx: point.x, ny: point.y, btn: 'left', display_index: 0 };
    if (!this.transport?.send(JSON.stringify(position), true)) return false;
    const msg: WheelMessage = { t: 'wheel', dx, dy };
    return this.transport?.send(JSON.stringify(msg), true) ?? false;
  }

  key(vk: number, down: boolean): boolean {
    if (vk <= 0 || this.state.phase !== 'live') return false;
    const held = this.keys.has(vk);
    if (held === down) return held;
    if (down && this.keys.size >= 12) return false;
    const msg: KeyMessage = { t: 'key', k: vk, ev: down ? 'down' : 'up' };
    if (!this.transport?.send(JSON.stringify(msg), true, !down)) return false;
    if (down) this.keys.add(vk);
    else this.keys.delete(vk);
    return true;
  }

  text(value: string): boolean {
    if (this.state.phase !== 'live' || value.length === 0 || value.length > 160) return false;
    const msg: TextMessage = { t: 'text', s: value };
    return this.transport?.send(JSON.stringify(msg), true) ?? false;
  }

  releaseInput(): void {
    for (const key of this.keys) {
      const msg: KeyMessage = { t: 'key', k: key, ev: 'up' };
      this.transport?.send(JSON.stringify(msg), true, true);
    }
    for (const button of this.buttons) {
      const msg: ButtonMessage = { t: 'mouse_btn', ev: 'up', btn: button };
      this.transport?.send(JSON.stringify(msg), true, true);
    }
    this.keys.clear();
    this.buttons.clear();
  }
}
