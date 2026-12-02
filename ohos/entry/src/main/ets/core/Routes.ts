import type { Endpoint, Pairing, Rect } from './Protocol';
import { isIPv4, isPrivateIPv4, sameSubnet, validPort } from './Protocol';

export interface Link {
  ip: string;
  prefix: number;
}

export interface Route {
  kind: string;
  url: string;
}

export function localHost(pair: Pairing, links: Link[]): string[] {
  return pair.lan.filter(ip => links.some(link => link.ip !== ip && sameSubnet(link.ip, ip, link.prefix)));
}

export function routes(pair: Pairing, lan: string[]): Route[] {
  const result: Route[] = [];
  if (lan.length > 0 || pair.relay !== '') result.push({ kind: 'udp', url: '' });
  lan.forEach(ip => result.push({ kind: 'lan', url: `http://${ip}:${pair.port}` }));
  if (pair.relay !== '') result.push({ kind: 'relay', url: pair.relay });
  return result;
}

interface Answer {
  t: string;
  sid: string;
  cands: Endpoint[];
}

// The host advertises global unicast only. Canonicalize for comparison with recvfrom.
export function publicIPv6(ip: string): string {
  if (!/^[0-9a-fA-F:]{2,39}$/.test(ip)) return '';
  const halves = ip.split('::');
  if (halves.length > 2) return '';
  const left = halves[0] ? halves[0].split(':') : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const used = left.length + right.length;
  if (halves.length === 1 ? used !== 8 : used >= 8) return '';
  const existing = left.concat(right);
  if (!existing.every(group => /^[0-9a-fA-F]{1,4}$/.test(group))) return '';
  const words = left.concat(new Array<string>(8 - used).fill('0'), right).map(group => parseInt(group, 16));
  if ((words[0] & 0xe000) !== 0x2000) return '';
  return words.map(word => word.toString(16)).join(':');
}

function availableIp(ip: string): boolean {
  if (!isIPv4(ip)) return false;
  const first = Number(ip.split('.')[0]);
  return first > 0 && first < 224 && first !== 127;
}

export function candidates(json: string, sid: string, links: Link[]): Endpoint[] {
  const answer = JSON.parse(json) as Answer;
  if (!answer || answer.t !== 'p2p_answer' || answer.sid !== sid || !Array.isArray(answer.cands)) return [];
  const result: Endpoint[] = [];
  const localV6 = links.map(link => publicIPv6(link.ip)).filter(ip => ip !== '');
  for (const remote of answer.cands.slice(0, 24)) {
    if (typeof remote?.ip !== 'string' || !validPort(remote.port)) continue;
    const global = publicIPv6(remote.ip);
    const ip = global || remote.ip;
    let kind: string;
    if (global) {
      if (localV6.length === 0 || localV6.includes(global)) continue;
      kind = 'ipv6';
    } else {
      if (!availableIp(ip)) continue;
      const onLink = links.some(link => link.ip !== ip && sameSubnet(link.ip, ip, link.prefix));
      if (isPrivateIPv4(ip) && !onLink) continue;
      kind = onLink && remote.kind !== 'wan' ? 'lan' : 'wan';
    }
    if (result.some(item => item.ip === ip && item.port === remote.port)) continue;
    result.push({ ip, port: remote.port, kind });
  }
  return result.sort((a, b) => Number(b.kind === 'lan') - Number(a.kind === 'lan'));
}

export interface Point {
  x: number;
  y: number;
}

export function mapPoint(rect: Rect, x: number, y: number, clamp: boolean): Point | undefined {
  if (rect.width <= 0 || rect.height <= 0 || !Number.isFinite(x) || !Number.isFinite(y)) return undefined;
  const nx = (x - rect.x) / rect.width;
  const ny = (y - rect.y) / rect.height;
  if (!clamp && (nx < 0 || nx > 1 || ny < 0 || ny > 1)) return undefined;
  return { x: Math.min(1, Math.max(0, nx)), y: Math.min(1, Math.max(0, ny)) };
}
