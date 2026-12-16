#!/usr/bin/env node
/**
 * 1-command isolated live dev launcher for Superspace Voice Mode + Local Metal Fast CUA.
 *
 * Launches:
 *   1. Authenticated loopback Metal `llama-server` (Qwen3.5-4B-Q4_K_M on 127.0.0.1:18499)
 *   2. Isolated dev Superspace host (`PORT=4399`, `SUPERSPACE_STATE_DIR=/tmp/ss-cua-dev-state`,
 *      `SUPERSPACE_PREVIEW_PORT=off`) — NEVER touches live `:4317` or `~/.superspace`
 *   3. Native `superspace-metal` pointed at `http://127.0.0.1:4399` with `SUPERSPACE_LOCAL_CUA_URL`
 *      and `SUPERSPACE_LOCAL_CUA_TOKEN` wired in
 *
 * Cleanly terminates ALL child processes when `superspace-metal` exits or on SIGINT/SIGTERM.
 */
import { spawn, type ChildProcess } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

const HOST_PORT = Number(process.env.SUPERSPACE_CUA_DEV_HOST_PORT || '4399');
const MOTOR_PORT = Number(process.env.SUPERSPACE_CUA_DEV_MOTOR_PORT || '18499');
const STATE_DIR = process.env.SUPERSPACE_CUA_DEV_STATE_DIR || '/tmp/ss-cua-dev-state';
const TOKEN = randomBytes(32).toString('hex');
const REPO_ROOT = process.cwd();

function findLlamaServer(): string | null {
  const candidates = [
    process.env.LLAMA_SERVER_BIN,
    '/private/tmp/ss-cua-bench/valen-gguf/llama.cpp/build/bin/llama-server',
    '/opt/homebrew/bin/llama-server',
    '/usr/local/bin/llama-server',
  ].filter((p): p is string => Boolean(p));
  for (const p of candidates) {
    if (existsSync(p)) return p;
  }
  return null;
}

function findQwen4B(): string | null {
  if (process.env.LOCAL_CUA_MODEL && existsSync(process.env.LOCAL_CUA_MODEL)) {
    return process.env.LOCAL_CUA_MODEL;
  }
  const snapRoot = join(homedir(), '.cache', 'huggingface', 'hub', 'models--ggml-org--Qwen3.5-4B-GGUF', 'snapshots');
  if (existsSync(snapRoot)) {
    for (const rev of readdirSync(snapRoot)) {
      const candidate = join(snapRoot, rev, 'Qwen3.5-4B-Q4_K_M.gguf');
      if (existsSync(candidate)) return candidate;
    }
  }
  return null;
}

async function waitForHttp(url: string, label: string, timeoutMs = 20_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(url);
      if (res.ok || res.status === 401) return;
    } catch {
      // Retry until ready
    }
    await new Promise((r) => setTimeout(r, 150));
  }
  throw new Error(`Timed out waiting for ${label} at ${url}`);
}

const llamaBin = findLlamaServer();
const modelPath = findQwen4B();
const metalBin = join(REPO_ROOT, 'apps', 'macos', '.build', 'debug', 'superspace-metal');

if (!llamaBin) {
  console.error('Could not find llama-server binary (set LLAMA_SERVER_BIN or brew install llama.cpp).');
  process.exit(1);
}
if (!modelPath) {
  console.error('Could not find Qwen3.5-4B-Q4_K_M.gguf (set LOCAL_CUA_MODEL).');
  process.exit(1);
}
if (!existsSync(metalBin)) {
  console.error(`Could not find ${metalBin}. Run: cd apps/macos && swift build --target SuperspaceMetal`);
  process.exit(1);
}

mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });

const children: ChildProcess[] = [];
let shuttingDown = false;

function shutdown(code = 0): void {
  if (shuttingDown) return;
  shuttingDown = true;
  for (const child of children) {
    try {
      if (!child.killed && child.pid) child.kill('SIGTERM');
    } catch {
      // Ignore cleanup errors
    }
  }
  setTimeout(() => {
    for (const child of children) {
      try {
        if (!child.killed && child.pid) child.kill('SIGKILL');
      } catch {
        // Ignore
      }
    }
    process.exit(code);
  }, 800).unref();
}

process.on('SIGINT', () => shutdown(0));
process.on('SIGTERM', () => shutdown(0));

console.log(`[cua-dev] Starting Metal Qwen3.5-4B-Q4_K_M on 127.0.0.1:${MOTOR_PORT}...`);
const motor = spawn(
  llamaBin,
  [
    '-m', modelPath,
    '--host', '127.0.0.1',
    '--port', String(MOTOR_PORT),
    '--api-key', TOKEN,
    '-ngl', '99',
    '-c', '4096',
    '--parallel', '1',
    '--no-warmup',
  ],
  { stdio: 'ignore' },
);
children.push(motor);

console.log(`[cua-dev] Starting isolated dev Superspace host on 127.0.0.1:${HOST_PORT} (state=${STATE_DIR})...`);
const host = spawn(
  process.execPath,
  ['server/main.ts'],
  {
    cwd: REPO_ROOT,
    env: {
      ...process.env,
      PORT: String(HOST_PORT),
      SUPERSPACE_STATE_DIR: STATE_DIR,
      SUPERSPACE_PREVIEW_PORT: 'off',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  },
);
children.push(host);
host.stderr?.on('data', (chunk) => {
  const s = String(chunk).trim();
  if (s) console.error(`[host] ${s}`);
});

try {
  await Promise.all([
    waitForHttp(`http://127.0.0.1:${MOTOR_PORT}/health`, 'Metal llama-server'),
    waitForHttp(`http://127.0.0.1:${HOST_PORT}/`, 'dev Superspace host'),
  ]);
} catch (err) {
  console.error((err as Error).message);
  shutdown(1);
}

const motorURL = `http://127.0.0.1:${MOTOR_PORT}/v1/chat/completions`;
console.log(`[cua-dev] Ready! Launching SuperspaceMetal -> http://127.0.0.1:${HOST_PORT}`);
console.log(`[cua-dev] Local Metal motor: ${motorURL} (loopback + 256-bit Bearer auth)`);
console.log(`[cua-dev] Quit the dev Superspace window (Cmd+Q) to stop everything cleanly.`);

const app = spawn(
  metalBin,
  ['--url', `http://127.0.0.1:${HOST_PORT}`, '--state-dir', STATE_DIR],
  {
    cwd: REPO_ROOT,
    env: {
      ...process.env,
      SUPERSPACE_URL: `http://127.0.0.1:${HOST_PORT}`,
      SUPERSPACE_STATE_DIR: STATE_DIR,
      SUPERSPACE_LOCAL_CUA_URL: motorURL,
      SUPERSPACE_LOCAL_CUA_TOKEN: TOKEN,
    },
    stdio: 'inherit',
  },
);
children.push(app);
app.on('exit', (code) => {
  console.log(`[cua-dev] SuperspaceMetal exited (${code ?? 0}); shutting down dev host + Metal motor...`);
  shutdown(code ?? 0);
});
