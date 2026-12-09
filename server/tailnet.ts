// Who is on the other end of a request that came through Tailscale Serve.
//
// Remote clients reach the host only through Tailscale Serve, which terminates HTTPS
// inside the tailnet and forwards to an owner-only Unix socket that nothing outside
// this Mac can reach. Serve adds the client's tailnet address to X-Forwarded-For;
// Tailscale's `whois` turns that address into a device and its owner. Only devices
// owned by the same Tailscale user as this Mac (the host owner) are let in, and every action
// records the device it came from.
//
// A connection on the local TCP port is never treated as a remote device: any
// program on this Mac can make one and claim any forwarded address.

import { execFile } from 'node:child_process';
import { existsSync } from 'node:fs';
import { isIP } from 'node:net';

export interface Device {
  /** Tailscale's stable node id. */
  id: string;
  /** Device name as Tailscale shows it, e.g. "my-laptop". */
  name: string;
  /** Owner's Tailscale login. */
  user: string;
}

export interface TailnetSelf {
  /** MagicDNS name of this Mac, without the trailing dot. */
  dnsName: string;
  /** Tailscale login of the user this Mac belongs to. */
  owner: string;
  /** This Mac's stable node id. */
  id: string;
}

/** A lookup answer, or a failure to look up (Tailscale busy or restarting). */
export type DeviceAnswer = { device: Device } | { refused: string } | { unavailable: true };

const CANDIDATES = ['/Applications/Tailscale.app/Contents/MacOS/Tailscale', '/opt/homebrew/bin/tailscale', '/usr/local/bin/tailscale'];

export function tailscaleBin(): string | undefined {
  if (process.env.SUPERSPACE_TAILSCALE_BIN) return process.env.SUPERSPACE_TAILSCALE_BIN;
  return CANDIDATES.find((p) => existsSync(p));
}

function runJson(bin: string, args: string[]): Promise<any> {
  return new Promise((resolve, reject) => {
    // macOS Tailscale.app's CLI checks TERM to distinguish CLI invocations from GUI launches;
    // under launchd TERM is unset and the binary fails with "The Tailscale GUI failed to start".
    const env = process.env.TERM ? process.env : { ...process.env, TERM: 'dumb' };
    execFile(bin, args, { env, timeout: 5000, maxBuffer: 4 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) return reject(Object.assign(err, { stderr }));
      try {
        resolve(JSON.parse(stdout));
      } catch (e) {
        reject(e);
      }
    });
  });
}

/** The client address Serve forwarded: the last X-Forwarded-For entry (Serve appends it). */
export function forwardedClient(header: string | string[] | undefined): string | undefined {
  const value = Array.isArray(header) ? header[header.length - 1] : header;
  const last = value?.split(',').pop()?.trim();
  return last && isIP(last) ? last : undefined;
}

export interface TailnetOptions {
  bin?: string;
  /** For tests. */
  run?: (args: string[]) => Promise<any>;
  cacheMs?: number;
}

export class Tailnet {
  private run: (args: string[]) => Promise<any>;
  private cacheMs: number;
  private selfInfo?: { value: TailnetSelf; at: number };
  private devices = new Map<string, { value: DeviceAnswer; at: number }>();
  private inflight = new Map<string, Promise<DeviceAnswer>>();

  constructor(opts: TailnetOptions = {}) {
    const bin = opts.bin ?? tailscaleBin();
    this.run = opts.run ?? (bin ? (args) => runJson(bin, args) : async () => Promise.reject(new Error('Tailscale is not installed')));
    this.cacheMs = opts.cacheMs ?? 60_000;
  }

  /** This Mac's tailnet name and owner, or undefined if Tailscale isn't running. */
  async self(): Promise<TailnetSelf | undefined> {
    if (this.selfInfo && Date.now() - this.selfInfo.at < this.cacheMs) return this.selfInfo.value;
    try {
      const status = await this.run(['status', '--json']);
      const dnsName = String(status?.Self?.DNSName ?? '').replace(/\.$/, '');
      const owner = status?.User?.[String(status?.Self?.UserID)]?.LoginName;
      const id = status?.Self?.ID;
      if (status?.BackendState !== 'Running' || !dnsName || typeof owner !== 'string' || typeof id !== 'string') return undefined;
      this.selfInfo = { value: { dnsName, owner, id }, at: Date.now() };
      return this.selfInfo.value;
    } catch {
      return undefined;
    }
  }

  /**
   * Who is at a tailnet address. Let in: untagged devices owned by this Mac's owner,
   * other than this Mac itself (local programs must not pass as a remote device).
   * Definite answers are cached; failed lookups are not, so a busy tailscaled never
   * turns into a lasting refusal. One lookup per address runs at a time.
   */
  async lookup(ip: string): Promise<DeviceAnswer> {
    const hit = this.devices.get(ip);
    if (hit && Date.now() - hit.at < this.cacheMs) return hit.value;
    const running = this.inflight.get(ip);
    if (running) return running;
    const p = this.resolve(ip).finally(() => this.inflight.delete(ip));
    this.inflight.set(ip, p);
    return p;
  }

  private async resolve(ip: string): Promise<DeviceAnswer> {
    const self = await this.self();
    if (!self) return { unavailable: true };
    let who: any;
    try {
      who = await this.run(['whois', '--json', ip]);
    } catch (err) {
      // whois exits non-zero for an address nobody has; anything else is a failed lookup.
      const msg = String((err as any)?.stderr ?? (err as Error)?.message ?? '');
      // The CLI's exact wording for an address no peer has (tailscale 1.102).
      if (/\bpeer not found\b/.test(msg)) return this.remember(ip, { refused: 'Not a device on this tailnet.' });
      return { unavailable: true };
    }
    const node = who?.Node;
    const user = who?.UserProfile?.LoginName;
    let answer: DeviceAnswer;
    if (!node || typeof user !== 'string') answer = { refused: 'Unknown device.' };
    else if (user !== self.owner) answer = { refused: 'This device belongs to someone else.' };
    else if (Array.isArray(node.Tags) && node.Tags.length > 0) answer = { refused: 'Tagged machines are not personal devices.' };
    else if (String(node.StableID) === self.id) answer = { refused: 'This is the host itself; use http://localhost on it.' };
    else answer = { device: { id: String(node.StableID ?? node.ID), name: String(node.ComputedName || node.Name || ip).replace(/\.$/, ''), user } };
    return this.remember(ip, answer);
  }

  private remember(ip: string, value: DeviceAnswer): DeviceAnswer {
    this.devices.set(ip, { value, at: Date.now() });
    return value;
  }
}
