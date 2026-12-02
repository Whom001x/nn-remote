import { createHash, randomBytes } from 'node:crypto';
import { EventEmitter } from 'node:events';

// No test opens a real socket or touches the platform's input or asset services.
export const sdk = {
  lan: [{ address: { address: '192.168.5.10' }, prefixLength: 24 }],
  udp: [], ws: [], http: [],
  remote: { ip: '192.168.5.20', port: 48082, kind: 'lan' },
  ice: [], request: undefined,
  avc: { output: 0, submitted: 0 },
  jpegSize: { width: 640, height: 360 }
};

class UDP extends EventEmitter {
  sent = [];
  async bind(address) { this.bound = address; }
  async setExtraOptions() {}
  async getLocalAddress() { return { port: 49199 + this.bound.family }; }
  async send(value) { this.sent.push(value); await this.onSend?.(value); }
  async close() { this.closed = true; }
  receive(bytes, address, port) {
    this.emit('message', { message: Uint8Array.from(bytes).buffer, remoteInfo: { address, port } });
  }
}

class WS extends EventEmitter {
  messages = [];
  async connect(url, options) {
    this.url = url;
    this.options = options;
    this.emit('open', undefined, {});
    return true;
  }
  async send(message) { this.messages.push(JSON.parse(message)); return true; }
  async close() { this.closed = true; return true; }
  receive(bytes) { this.emit('message', undefined, Uint8Array.from(bytes).buffer); }
}

export const socket = { constructUDPSocketInstance() { const udp = new UDP(); sdk.udp.push(udp); return udp; } };
export const webSocket = { createWebSocket() { const ws = new WS(); sdk.ws.push(ws); return ws; } };
export const connection = {
  async getDefaultNet() { return {}; },
  async getConnectionProperties() { return { linkAddresses: sdk.lan }; },
  async getAddressesByName() { return [{ address: '203.0.113.8' }]; }
};
export const http = {
  RequestMethod: { GET: 'GET', POST: 'POST' }, HttpDataType: { STRING: 'string' },
  createHttp() {
    return {
      destroy() {},
      async request(url, options) {
        sdk.http.push({ url, options });
        const overridden = sdk.request?.(url, options);
        if (overridden !== undefined) return overridden;
        if (url.endsWith('/ice')) return { responseCode: 200, result: JSON.stringify({ ice_servers: sdk.ice }) };
        if (!url.endsWith('/p2p/offer')) return { responseCode: 503, result: '' };
        const offer = JSON.parse(options.extraData);
        return { responseCode: 200, result: JSON.stringify({
          t: 'p2p_answer', sid: offer.sid, cands: Array.isArray(sdk.remote) ? sdk.remote : [sdk.remote]
        }) };
      }
    };
  }
};
export const util = {
  TextEncoder: class extends TextEncoder { encodeInto(value) { return this.encode(value); } },
  TextDecoder: class extends TextDecoder { decodeToString(bytes) { return this.decode(bytes); } },
  Base64Helper: class { decodeSync(value) { return Uint8Array.from(Buffer.from(value, 'base64url')); } },
  Type: { BASIC_URL_SAFE: 0 }
};
export const systemDateTime = { TimeType: { STARTUP: 0 }, getUptime() { return Date.now(); } };
export const cryptoFramework = {
  createRandom() { return { generateRandomSync(n) { return { data: Uint8Array.from(randomBytes(n)) }; } }; },
  createMd() {
    const hash = createHash('sha256');
    return { async update(input) { hash.update(input.data); }, async digest() { return { data: Uint8Array.from(hash.digest()) }; } };
  }
};
export const asset = {};
export const image = {
  createImageSource() {
    return {
      async getImageInfo() { return { size: sdk.jpegSize }; },
      async createPixelMap() { return { async release() {} }; },
      async release() {}
    };
  }
};
export default {
  start() { sdk.avc.output = 0; sdk.avc.submitted = 0; return true; },
  submit() { ++sdk.avc.submitted; return 1; },
  rendered() { return sdk.avc.output; },
  stop() { sdk.avc.output = 0; }
};
