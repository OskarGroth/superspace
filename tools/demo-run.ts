// One-command synthetic demo launcher (`npm run demo`).
// Starts `tools/demo.ts` in an isolated temp folder and launches a throwaway Superspace host
// on port 4319 (or PORT) using `tools/fake-claude.ts` — touches zero real ~/.claude or ~/.codex data.

import { spawn } from 'node:child_process';
import { rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const PORT = process.env.PORT || '4319';
const DEMO_DIR = join(tmpdir(), `superspace-demo-${PORT}`);

rmSync(DEMO_DIR, { recursive: true, force: true });

const demo = spawn(process.execPath, [join(ROOT, 'tools', 'demo.ts'), DEMO_DIR], {
  cwd: ROOT,
  stdio: ['ignore', 'pipe', 'inherit'],
});

let host: ReturnType<typeof spawn> | undefined;
let shuttingDown = false;

function cleanup(code = 0) {
  if (shuttingDown) return;
  shuttingDown = true;
  host?.kill('SIGTERM');
  demo.kill('SIGTERM');
  setTimeout(() => {
    try {
      rmSync(DEMO_DIR, { recursive: true, force: true });
    } catch {
      // Best-effort cleanup
    }
    process.exit(code);
  }, 250);
}

process.on('SIGINT', () => cleanup(0));
process.on('SIGTERM', () => cleanup(0));

let startedHost = false;
function launchHost() {
  if (startedHost || shuttingDown) return;
  startedHost = true;
  console.log(`\nStarting isolated Superspace demo on http://localhost:${PORT} (synthetic data only)…\n`);
  host = spawn(process.execPath, [join(ROOT, 'server', 'main.ts')], {
    cwd: ROOT,
    stdio: 'inherit',
    env: {
      ...process.env,
      PORT,
      SUPERSPACE_NO_TAILSCALE: '1',
      SUPERSPACE_SERVE_SOCKET: 'off',
      SUPERSPACE_CLAUDE_DIR: DEMO_DIR,
      SUPERSPACE_STATE_DIR: join(DEMO_DIR, 'state'),
      SUPERSPACE_CLAUDE_BIN: join(ROOT, 'tools', 'fake-claude.ts'),
    },
  });
  host.on('exit', (code) => cleanup(code ?? 0));
}

demo.stdout.on('data', (chunk) => {
  const text = String(chunk);
  if (text.includes('Demo data in')) launchHost();
});

// Fallback timer in case output is buffered
setTimeout(launchHost, 1200);
demo.on('exit', (code) => {
  if (!shuttingDown) cleanup(code ?? 1);
});
