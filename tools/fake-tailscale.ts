#!/usr/bin/env node
// A stand-in for the tailscale CLI in tests: `status --json` and `whois --json <ip>`
// for a made-up tailnet. 100.64.0.1 is this Mac, 100.64.0.2 Oskar's laptop,
// 100.64.0.3 a tagged server, 100.64.0.4 someone else's device; looking up
// 100.64.0.9 fails as if tailscaled were restarting.
const OWNER = 1;
const nodes: Record<string, { id: string; name: string; user: number; tags?: string[] }> = {
  '100.64.0.1': { id: 'nStudio', name: 'test-studio', user: OWNER },
  '100.64.0.2': { id: 'nLaptop', name: 'test-laptop', user: OWNER },
  '100.64.0.3': { id: 'nServer', name: 'test-server', user: OWNER, tags: ['tag:server'] },
  '100.64.0.4': { id: 'nGuest', name: 'guest-phone', user: 2 },
};
const users: Record<number, { LoginName: string }> = { 1: { LoginName: 'owner@example.com' }, 2: { LoginName: 'guest@example.com' } };
const [cmd, , ip] = process.argv.slice(2);
if (cmd === 'status') {
  console.log(JSON.stringify({ BackendState: 'Running', Self: { ID: 'nStudio', DNSName: 'test-studio.tailnet.ts.net.', UserID: OWNER }, User: users }));
} else if (cmd === 'whois') {
  if (ip === '100.64.0.9') {
    console.error('failed to connect to local Tailscale daemon');
    process.exit(1);
  }
  const n = nodes[(ip ?? '').replace(/:\d+$/, '')];
  if (!n) {
    console.error('2026/10/17 18:41:41 peer not found');
    process.exit(1);
  }
  console.log(JSON.stringify({ Node: { StableID: n.id, ComputedName: n.name, Name: `${n.name}.tailnet.ts.net.`, Tags: n.tags ?? null }, UserProfile: users[n.user] }));
} else process.exit(2);
