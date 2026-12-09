// Live contract check against the installed `claude`. Run after every Claude Code update:
//
//   npm run contract
//
// It starts one throwaway session in a temporary folder through the real driver, whose
// runner drives the installed `claude` through the pinned Claude Agent SDK, with a fake
// ANTHROPIC_API_KEY set on purpose. It asks for one shell command, denies it, and checks
// how the SDK started claude and the parts of the stream Superspace depends on. It uses a
// few seconds of the subscription. The temporary folder and its transcript are removed.

import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { Driver } from '../server/driver.ts';
import { checkAuth } from '../server/claude.ts';
import { slugOf } from '../server/paths.ts';
import type { LiveState } from '../shared/types.ts';

// The scrub must keep this from reaching claude.
process.env.ANTHROPIC_API_KEY = 'sk-ant-superspace-contract-fake';

const failures: string[] = [];
function check(ok: unknown, what: string): void {
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${what}`);
  if (!ok) failures.push(what);
}

const cwd = realpathSync(mkdtempSync(join(tmpdir(), 'ss-contract-')));
const stateDir = join(cwd, '.state');
const driver = new Driver({ stateDir });
let id: string | undefined;

async function until(check: (l: LiveState) => boolean, ms: number): Promise<LiveState | undefined> {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const live = id ? driver.live(id) : undefined;
    if (live && check(live)) return live;
    await new Promise((r) => setTimeout(r, 100));
  }
  return undefined;
}

try {
  const auth = await checkAuth();
  check(auth.ok, `claude auth status reports a claude.ai login${auth.reason ? ` (${auth.reason})` : ''}`);
  if (!auth.ok) throw new Error('not logged in');

  await driver.init();
  id = await driver.start({ cwd, prompt: 'Run this shell command and nothing else: touch contract-check.txt' });
  const asked = await until((l) => l.pending.length > 0 || l.phase === 'idle' || l.phase === 'exited', 120_000);
  const request = asked?.pending[0];
  // The live claude process the SDK started: which program, its arguments and its own environment
  // (ps can show them for our own processes).
  try {
    const runner = JSON.parse(readFileSync(join(stateDir, 'sessions', id, 'runner.json'), 'utf8')).pid;
    const child = execFileSync('pgrep', ['-P', String(runner)], { encoding: 'utf8' }).trim().split('\n')[0];
    const installed = realpathSync(execFileSync('/bin/sh', ['-c', 'command -v claude'], { encoding: 'utf8' }).trim());
    const program = execFileSync('lsof', ['-a', '-p', child, '-d', 'txt', '-Fn'], { encoding: 'utf8' }).split('\n').find((l) => l.startsWith('n'))?.slice(1);
    check(program && realpathSync(program) === installed, `the SDK runs the installed claude (${installed}), not its bundled one (runs ${program})`);
    const command = execFileSync('ps', ['-ww', '-o', 'command=', '-p', child], { encoding: 'utf8' });
    for (const arg of ['--input-format stream-json', '--output-format stream-json', '--permission-prompt-tool=stdio', '--permission-mode=default', '--include-partial-messages', '--replay-user-messages', '--settings'])
      check(command.includes(arg), `claude runs with ${arg}`);
    check(!/--bare|--allow-dangerously-skip-permissions|--dangerously-skip-permissions|bypassPermissions|--setting-sources/.test(command), 'claude runs without --bare, with approvals on and its own settings');
    const env = execFileSync('ps', ['eww', '-o', 'command=', '-p', child], { encoding: 'utf8' });
    const leaked = ['ANTHROPIC_API_KEY=', 'CLAUDE_CODE_MESSAGING_', 'CLAUDE_CODE_SESSION_ID=', 'CLAUDE_CODE_OAUTH_TOKEN=', 'CLAUDECODE=', 'OTEL_'].filter((v) => env.includes(v));
    if (!env.includes('PATH=')) throw new Error('ps did not show the environment');
    check(leaked.length === 0, `claude's environment has no keys, tokens or parent-session wiring${leaked.length ? ` (found ${leaked.join(', ')})` : ''}`);
  } catch (err) {
    check(false, `could not inspect the claude process: ${(err as Error).message}`);
  }
  check(request?.kind === 'permission' && request.toolName === 'Bash', 'permission prompts reach Superspace through the SDK’s canUseTool');
  if (request) await driver.answer(id, request.requestId, { behavior: 'deny', message: 'Contract check: denied on purpose.' });
  check(await until((l) => l.phase === 'idle', 120_000), 'the turn finishes after the denial');

  const log = readFileSync(join(stateDir, 'sessions', id, 'stream.jsonl'), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  const out = log.filter((l) => l.dir === 'out').map((l) => l.msg);
  const initResponse = out.find((m) => m.type === 'control_response' && m.response?.request_id === 'superspace-init')?.response;
  const init = out.find((m) => m.type === 'system' && m.subtype === 'init');
  const launch = JSON.parse(readFileSync(join(stateDir, 'sessions', id, 'launch.json'), 'utf8'));

  check(initResponse?.subtype === 'success', 'initialize control request succeeds');
  check(initResponse?.response?.account?.subscriptionType, `runs on a subscription account (${initResponse?.response?.account?.subscriptionType ?? 'none'})`);
  check(init?.apiKeySource === 'none', `no API key is used even with ANTHROPIC_API_KEY set (apiKeySource: ${init?.apiKeySource})`);
  check(init?.permissionMode === 'default', `permission mode is default (${init?.permissionMode})`);
  check(Array.isArray(init?.capabilities) && init.capabilities.includes('interrupt_receipt_v1'), 'system/init lists the interrupt_receipt_v1 capability');
  check(!/bypass|dontAsk/.test(JSON.stringify(launch.options)), 'the launch never asks for a mode with approvals off');
  const sdk = JSON.parse(readFileSync(new URL('../node_modules/@anthropic-ai/claude-agent-sdk/package.json', import.meta.url), 'utf8'));
  console.log(`     Agent SDK ${sdk.version} (made for Claude Code ${sdk.claudeCodeVersion}); claude reports ${initResponse?.response?.claude_code_version ?? init?.claude_code_version ?? 'no version'}`);
  check(out.some((m) => m.type === 'stream_event' && m.event?.type === 'content_block_delta'), 'replies stream as partial deltas');
  check(out.some((m) => m.type === 'user' && m.isReplay), 'sent messages are replayed (--replay-user-messages)');
  const denied = out.find((m) => m.type === 'user' && Array.isArray(m.message?.content) && m.message.content.some((b: any) => b.type === 'tool_result' && b.is_error));
  check(denied, 'the denial reaches Claude as an error tool result');
} catch (err) {
  check(false, `contract run failed: ${(err as Error).message}`);
} finally {
  if (id) await driver.stop(id).catch(() => {});
  await new Promise((r) => setTimeout(r, 1500));
  driver.close();
  rmSync(cwd, { recursive: true, force: true });
  rmSync(join(process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude'), 'projects', slugOf(cwd)), { recursive: true, force: true });
}

console.log(failures.length ? `\n${failures.length} contract check(s) failed.` : '\nAll contract checks passed.');
process.exit(failures.length ? 1 : 0);
