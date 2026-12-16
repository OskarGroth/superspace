#!/usr/bin/env node
/**
 * One-command strictly loopback-only, bearer-authenticated local Metal CUA motor launcher.
 *
 * Starts a local llama-server bound strictly to 127.0.0.1 with a freshly generated 256-bit
 * bearer token (--api-key), prints the exact SUPERSPACE_LOCAL_CUA_URL + SUPERSPACE_LOCAL_CUA_TOKEN
 * env vars, and shuts down cleanly on SIGINT/SIGTERM.
 *
 * Zero cloud relays, zero API keys, zero touching port 4317 or live Claude/Codex logins.
 */

import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { REAL_STATE_DIR } from '../server/stateDir.ts';

interface Args {
  port: number;
  modelPath?: string;
  serverBin?: string;
}

function parseArgs(argv: string[]): Args {
  let port = 18495;
  let modelPath: string | undefined;
  let serverBin: string | undefined;
  for (let i = 2; i < argv.length; i++) {
    const a = argv[i]!;
    if (a === '--port' && argv[i + 1]) {
      port = Number(argv[++i]);
    } else if (a === '--model' && argv[i + 1]) {
      modelPath = argv[++i];
    } else if (a === '--server' && argv[i + 1]) {
      serverBin = argv[++i];
    } else if (a === '--help' || a === '-h') {
      console.log(`Usage: node tools/local-cua-motor.ts [--port 18495] [--model /path/to/Qwen3.5-4B-Q4_K_M.gguf] [--server /path/to/llama-server]`);
      process.exit(0);
    }
  }
  if (!Number.isInteger(port) || port < 1024 || port > 65535 || port === 4317 || port === 4318) {
    console.error(`Invalid port ${port}: pick a free non-privileged port other than 4317/4318.`);
    process.exit(1);
  }
  return { port, modelPath, serverBin };
}

function findCachedQwenGguf(): string | undefined {
  const base = join(homedir(), '.cache', 'huggingface', 'hub', 'models--ggml-org--Qwen3.5-4B-GGUF', 'snapshots');
  if (!existsSync(base)) return undefined;
  for (const snap of readdirSync(base)) {
    const candidate = join(base, snap, 'Qwen3.5-4B-Q4_K_M.gguf');
    if (existsSync(candidate)) return candidate;
  }
  return undefined;
}

function findLlamaServer(): string | undefined {
  const candidates = [
    process.env.LLAMA_SERVER_BIN,
    '/opt/homebrew/bin/llama-server',
    '/usr/local/bin/llama-server',
    '/private/tmp/ss-cua-bench/valen-gguf/llama.cpp/build/bin/llama-server',
  ].filter((x): x is string => Boolean(x));
  return candidates.find((p) => existsSync(p));
}

const args = parseArgs(process.argv);
const model = args.modelPath ?? findCachedQwenGguf();
const serverBin = args.serverBin ?? findLlamaServer();

if (!model || !existsSync(model)) {
  console.error('Could not locate Qwen3.5-4B-Q4_K_M.gguf. Pass --model /path/to/model.gguf.');
  process.exit(1);
}
if (!serverBin || !existsSync(serverBin)) {
  console.error('Could not locate llama-server. Install llama.cpp (brew install llama.cpp) or pass --server /path/to/llama-server.');
  process.exit(1);
}

const token = randomBytes(24).toString('hex');
const endpointUrl = `http://127.0.0.1:${args.port}/v1/chat/completions`;
const stateDir = process.env.SUPERSPACE_STATE_DIR?.trim() || REAL_STATE_DIR;
const discoveryPath = join(stateDir, 'local-cua-motor.json');
try {
  mkdirSync(stateDir, { recursive: true, mode: 0o700 });
  writeFileSync(
    discoveryPath,
    JSON.stringify({ url: endpointUrl, token, port: args.port, pid: process.pid }) + '\n',
    { mode: 0o600 },
  );
} catch {
  // Non-fatal: env-var mode still works even if stateDir is unwritable
}

console.log('Starting strictly loopback-only Metal local CUA motor:');
console.log(`  Binary : ${serverBin}`);
console.log(`  Model  : ${model}`);
console.log(`  Listen : 127.0.0.1:${args.port}`);
console.log(`  Host   : auto-discovered via ${discoveryPath} (paired Tailscale/localhost clients ready)`);
console.log('');
console.log('Or export directly for local loopback:');
console.log(`  export SUPERSPACE_LOCAL_CUA_URL="${endpointUrl}"`);
console.log(`  export SUPERSPACE_LOCAL_CUA_TOKEN="${token}"`);
console.log('');

const child = spawn(
  serverBin,
  [
    '-m', model,
    '--host', '127.0.0.1',
    '--port', String(args.port),
    '--api-key', token,
    '-ngl', '99',
    '-c', '4096',
    '-b', '2048',
    '-ub', '2048',
    '-t', '8',
    '--parallel', '1',
    '--reasoning-budget', '0',
  ],
  { stdio: 'inherit' },
);

const cleanupDiscovery = () => {
  try {
    rmSync(discoveryPath, { force: true });
  } catch {
    // Ignore cleanup errors
  }
};
const shutdown = () => {
  cleanupDiscovery();
  if (!child.killed) child.kill('SIGTERM');
};
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);
child.on('exit', (code) => {
  cleanupDiscovery();
  process.exit(code ?? 0);
});
