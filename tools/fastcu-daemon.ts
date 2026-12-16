#!/usr/bin/env node
/**
 * Production launcher for Superspace's 3-Stage FastCU Service (Mac Studio M5 Max Metal):
 *   1. Starts Valen's Metal `llama-server` serving our post-trained `Valen-Decision-1.5-2B` Q8_0 GGUF
 *      on 127.0.0.1:<valenPort> (`/v1/decisions`, ~30-50 ms, ZERO generated tokens).
 *   2. Starts `tools/fastcu-service.py` (trained Stage 2 `BiencWhen` 22.7M MiniLM on MPS + Stage 3
 *      WhenbigPolicy client) on 127.0.0.1:<port> with a random 256-bit Bearer token.
 *   3. Writes `~/Library/Application Support/Superspace/fastcu-service.json` with strict `0600`
 *      permissions so `server/main.ts` (`/api/desktop/fast-cu/screen` & `/step`) discovers it safely
 *      for both localhost and paired Tailscale devices (e.g. MacBook Pro).
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '..');
const STATE_DIR = path.join(os.homedir(), 'Library', 'Application Support', 'Superspace');
const MODELS_DIR = path.join(STATE_DIR, 'models', 'fastcu');
const DISCOVERY_FILE = path.join(STATE_DIR, 'fastcu-service.json');

function arg(name: string, fallback: string): string {
  const idx = process.argv.indexOf(`--${name}`);
  return idx >= 0 && idx + 1 < process.argv.length ? process.argv[idx + 1] : fallback;
}

const PORT = Number(arg('port', '18496'));
const VALEN_PORT = Number(arg('valen-port', '18497'));
const GGUF_PATH = arg('gguf', path.join(MODELS_DIR, 'superspace-fastcu-valen-2b-q8_0.gguf'));
const MMPROJ_PATH = arg('mmproj', path.join(MODELS_DIR, 'vision-native-limits-F32.gguf'));
const BIENC_DIR = arg('bienc', path.join(MODELS_DIR, 'bienc-minilm'));
const EARLYBIRD_DIR = arg('earlybird', path.join(MODELS_DIR, 'earlybird-29m'));
const CAL_PATH = arg('calibration', path.join(MODELS_DIR, 'calibration.json'));
const LLAMA_BIN = arg('llama-bin', path.join(MODELS_DIR, 'bin', 'llama-server'));
const PYTHON_BIN = arg('python', path.join(MODELS_DIR, 'venv', 'bin', 'python'));

async function waitHealthy(url: string, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const r = await fetch(url, { signal: AbortSignal.timeout(1000) });
      if (r.ok) return true;
    } catch {}
    await new Promise((r) => setTimeout(r, 400));
  }
  return false;
}

async function main() {
  for (const [label, p] of [
    ['Valen GGUF', GGUF_PATH],
    ['BiencWhen dir', BIENC_DIR],
    ['Valen llama-server', LLAMA_BIN],
    ['Python venv', PYTHON_BIN],
  ]) {
    if (!fs.existsSync(p)) {
      console.error(`[fastcu-daemon] Missing ${label}: ${p}`);
      process.exit(1);
    }
  }

  const token = crypto.randomBytes(32).toString('hex');
  fs.mkdirSync(STATE_DIR, { recursive: true });

  let pyProc: ReturnType<typeof spawn> | undefined;
  let valenProc: ReturnType<typeof spawn> | undefined;
  let shuttingDown = false;
  const cleanup = (code = 0) => {
    if (shuttingDown) return;
    shuttingDown = true;
    try { fs.unlinkSync(DISCOVERY_FILE); } catch {}
    try { pyProc?.kill('SIGTERM'); } catch {}
    try { valenProc?.kill('SIGTERM'); } catch {}
    process.exit(code);
  };
  process.on('SIGINT', () => cleanup(0));
  process.on('SIGTERM', () => cleanup(0));

  const hasVision = fs.existsSync(MMPROJ_PATH);
  const valenArgs = [
    '-m', GGUF_PATH,
    '--host', '127.0.0.1',
    '--port', String(VALEN_PORT),
    '-ngl', '99',
    '-c', hasVision ? '8192' : '4096',
    ...(hasVision ? ['--mmproj', MMPROJ_PATH, '-b', '4096', '-ub', '4096'] : []),
    '--cache-ram', '0',
  ];
  console.log(`[fastcu-daemon] Launching Valen Metal llama-server on 127.0.0.1:${VALEN_PORT} (vision=${hasVision ? 'on' : 'off'})...`);
  valenProc = spawn(
    LLAMA_BIN,
    valenArgs,
    { stdio: ['ignore', 'ignore', 'pipe'] },
  );

  valenProc.on('exit', (code) => {
    if (!shuttingDown) {
      console.error(`[fastcu-daemon] Valen exited (${code}); shutting down.`);
      cleanup(1);
    }
  });

  valenProc.stderr?.on('data', (d) => {
    const s = String(d).trim();
    if (s.includes('error') || s.includes('listening')) {
      console.log(`[valen] ${s.slice(0, 200)}`);
    }
  });

  const valenReady = await waitHealthy(`http://127.0.0.1:${VALEN_PORT}/health`, 30_000);
  if (!valenReady) {
    console.error('[fastcu-daemon] Valen llama-server failed to become healthy!');
    cleanup(1);
  }
  console.log(`[fastcu-daemon] Valen Metal /v1/decisions ready on 127.0.0.1:${VALEN_PORT}`);

  const pyArgs = [
    path.join(REPO_ROOT, 'tools', 'fastcu-service.py'),
    '--host', '127.0.0.1',
    '--port', String(PORT),
    '--bienc-dir', BIENC_DIR,
    '--valen-url', `http://127.0.0.1:${VALEN_PORT}`,
  ];
  if (fs.existsSync(EARLYBIRD_DIR)) {
    pyArgs.push('--earlybird-dir', EARLYBIRD_DIR);
  }
  if (fs.existsSync(CAL_PATH)) {
    pyArgs.push('--calibration', CAL_PATH);
  }
  if (hasVision) {
    pyArgs.push('--vision-ready');
  }

  console.log(`[fastcu-daemon] Launching FastCU 3-Stage Service on 127.0.0.1:${PORT}...`);
  pyProc = spawn(PYTHON_BIN, pyArgs, {
    stdio: ['ignore', 'inherit', 'inherit'],
    env: { ...process.env, SUPERSPACE_FASTCU_TOKEN: token },
  });

  pyProc.on('exit', (code) => {
    if (!shuttingDown) {
      console.error(`[fastcu-daemon] fastcu-service exited (${code}); shutting down.`);
      cleanup(1);
    }
  });

  const pyReady = await waitHealthy(`http://127.0.0.1:${PORT}/health`, 30_000);
  if (!pyReady) {
    console.error('[fastcu-daemon] fastcu-service.py failed to become healthy!');
    cleanup(1);
  }

  const discovery = {
    url: `http://127.0.0.1:${PORT}`,
    token,
    valenUrl: `http://127.0.0.1:${VALEN_PORT}`,
    engine: 'superspace-fastcu-3stage',
    pid: process.pid,
    startedAt: new Date().toISOString(),
  };
  fs.writeFileSync(DISCOVERY_FILE, JSON.stringify(discovery, null, 2) + '\n', { mode: 0o600 });
  fs.chmodSync(DISCOVERY_FILE, 0o600);
  console.log(`[fastcu-daemon] READY! Wrote 0600 discovery file: ${DISCOVERY_FILE}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
