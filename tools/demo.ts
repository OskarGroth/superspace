// Synthetic Claude Code data for demos, screenshots and manual checks.
//
//   node tools/demo.ts [dir]      default dir: $TMPDIR/superspace-demo
//
// Writes made-up transcripts under <dir>/projects. Some are Superspace's own sessions (their
// records in <dir>/state/sessions: ended, one that needs you, one working, one imported); the
// rest are Claude app conversations to import, one of them "live" in the app: it keeps
// appending transcript lines and its registry entry stays, so it can't be imported. Point
// Superspace at it, with the fake claude for sessions started or imported from the UI:
//   SUPERSPACE_CLAUDE_DIR=<dir> SUPERSPACE_STATE_DIR=<dir>/state SUPERSPACE_CLAUDE_BIN=tools/fake-claude.ts npm start
// Start the host after the demo (it reads Superspace's sessions at start). Stop with Ctrl-C;
// the live registry entry is removed on exit.

import { existsSync, mkdirSync, readdirSync, writeFileSync, appendFileSync, rmSync, utimesSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { homedir, tmpdir } from 'node:os';
import { randomUUID } from 'node:crypto';
import { RUNNER_PROTOCOL } from '../server/runner.ts';
import { Conversation, jsonl, slugOf, type Rec } from './fixtures.ts';

const dir = resolve(process.argv[2] ?? join(tmpdir(), 'superspace-demo'));
// The demo clears its folder on start: only ever touch a folder it created itself.
const MARKER = join(dir, '.superspace-demo');
const realDirs = [process.env.CLAUDE_CONFIG_DIR, join(homedir(), '.claude')].filter(Boolean).map((d) => resolve(d!));
if (realDirs.includes(dir) || (existsSync(dir) && readdirSync(dir).length > 0 && !existsSync(MARKER))) {
  console.error(`Refusing to use ${dir}: pick a new or empty folder (it is cleared on every run).`);
  process.exit(1);
}
mkdirSync(dir, { recursive: true });
writeFileSync(MARKER, 'Synthetic Superspace demo data; safe to delete.\n');
rmSync(join(dir, 'projects'), { recursive: true, force: true });
rmSync(join(dir, 'sessions'), { recursive: true, force: true });
mkdirSync(join(dir, 'sessions'), { recursive: true });
// Superspace's own sessions from earlier runs (the key and database stay).
rmSync(join(dir, 'state', 'sessions'), { recursive: true, force: true });

function writeSession(cwd: string, c: Conversation, records: Rec[], mtimeAgoMin: number): string {
  const folder = join(dir, 'projects', slugOf(cwd));
  mkdirSync(folder, { recursive: true });
  const path = join(folder, `${c.sessionId}.jsonl`);
  writeFileSync(path, jsonl(records));
  const t = new Date(Date.now() - mtimeAgoMin * 60_000);
  utimesSync(path, t, t);
  return path;
}

/**
 * Makes a transcript one of Superspace's own sessions: its record, and a runner log saying
 * how it stands. A "running" one names this process as its runner, so it shows as running
 * while the demo runs (nothing listens on its socket: it can't really be driven).
 */
function own(c: Conversation, how: 'ended' | 'needs-you' | 'working', extra: Record<string, unknown> = {}): void {
  const folder = join(dir, 'state', 'sessions', c.sessionId);
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, 'meta.json'), JSON.stringify({ id: c.sessionId, cwd: c.cwd, createdAt: Date.now() - 3 * 3600_000, backend: 'claude', ...extra }, null, 2));
  const t = Date.now();
  const started = [
    { t, dir: 'in', msg: { type: 'control_request', request_id: 'superspace-init', request: { subtype: 'initialize' } } },
    { t, dir: 'out', msg: { type: 'control_response', response: { request_id: 'superspace-init', subtype: 'success', response: {} } } },
  ];
  const lines =
    how === 'ended'
      ? [{ t, dir: 'exit', code: 0, signal: null, requested: true }]
      : how === 'working'
        ? [...started, { t, dir: 'in', msg: { type: 'user', uuid: randomUUID(), message: { role: 'user', content: 'Go on' } } }]
        : [
            ...started,
            {
              t,
              dir: 'out',
              msg: { type: 'control_request', request_id: randomUUID(), request: { subtype: 'can_use_tool', tool_name: 'Bash', input: { command: 'npm run migrate -- --apply', description: 'Apply the database migration' } } },
            },
          ];
  writeFileSync(join(folder, 'stream.jsonl'), lines.map((l) => JSON.stringify(l)).join('\n') + '\n');
  if (how !== 'ended') writeFileSync(join(folder, 'runner.json'), JSON.stringify({ pid: process.pid, socket: join(folder, 'no-runner.sock'), protocol: RUNNER_PROTOCOL, key: 'demo' }));
}

const ACME = '/Users/demo/acme-app';
const NOTES = '/Users/demo/field-notes';

// ---- Finished sessions -------------------------------------------------------------

{
  const c = new Conversation(randomUUID(), ACME);
  const recs: Rec[] = [...c.internal(), c.user('Why does the login form submit twice?')];
  recs.push(c.thinking('The handler is probably attached in both the form and the button.'));
  const plan = c.toolUse('TodoWrite', { todos: [
    { content: 'Find where submit is handled', activeForm: 'Finding where submit is handled', status: 'completed' },
    { content: 'Remove the duplicate handler', activeForm: 'Removing the duplicate handler', status: 'completed' },
  ] });
  recs.push(plan, c.toolResult(plan.toolUseId, 'Todos have been modified successfully.'));
  const read = c.toolUse('Read', { file_path: `${ACME}/src/LoginForm.tsx` });
  recs.push(read, c.toolResult(read.toolUseId, '1\texport function LoginForm() {\n2\t  return <form onSubmit={submit}>…</form>;\n3\t}'));
  recs.push(c.assistantText('The submit handler runs on both `onSubmit` and the button `onClick`. Removing the click handler fixes it.'));
  recs.push(...c.title('🐛 Login form double submit'));
  writeSession(ACME, c, recs, 90);
  own(c, 'ended');
}
{
  const c = new Conversation(randomUUID(), `${ACME}/.claude/worktrees/brave-fox-1a2b3c`);
  const recs: Rec[] = [c.user('Write release notes for 2.4')];
  const plan = c.toolUse('TodoWrite', { todos: [
    { content: 'Collect the changes since 2.3', activeForm: 'Collecting the changes', status: 'completed' },
    { content: 'Write CHANGELOG.md', activeForm: 'Writing CHANGELOG.md', status: 'completed' },
    { content: 'Check links and versions', activeForm: 'Checking links and versions', status: 'completed' },
  ] });
  recs.push(plan, c.toolResult(plan.toolUseId, 'Todos have been modified successfully.'));
  const w = c.toolUse('Write', { file_path: `${ACME}/.claude/worktrees/brave-fox-1a2b3c/CHANGELOG.md`, content: '## 2.4\n\n- Faster sync\n- Dark mode\n' });
  recs.push(w, c.toolResult(w.toolUseId, 'File created', { toolUseResult: { type: 'create', structuredPatch: [] } }));
  recs.push(c.assistantText('Added **2.4** release notes to `CHANGELOG.md`.'));
  recs.push(...c.title('📝 Release notes 2.4'));
  writeSession(c.cwd, c, recs, 60 * 26);
  own(c, 'ended');
}
{
  const c = new Conversation(randomUUID(), NOTES);
  const recs: Rec[] = [c.user('Summarize this week’s notes into three bullets')];
  recs.push(c.assistantText('- Shipped the sync rewrite\n- Interviewed two designers\n- Planned the offline mode spike'));
  writeSession(NOTES, c, recs, 60 * 24 * 3);
}

// A long session for scroll and load checks (about 40 MB).
{
  const c = new Conversation(randomUUID(), NOTES);
  const recs: Rec[] = [];
  const filler = 'Lorem ipsum dolor sit amet, consectetur adipiscing elit. '.repeat(40);
  for (let turn = 0; turn < 1500; turn++) {
    recs.push(c.user(`Step ${turn + 1}: continue the archive migration`));
    recs.push(c.thinking(`Planning step ${turn + 1}.`));
    for (let k = 0; k < 4; k++) {
      const t = c.toolUse('Bash', { command: `migrate --batch ${turn * 4 + k}`, description: `Migrate batch ${turn * 4 + k}` });
      recs.push(t, c.toolResult(t.toolUseId, `batch ${turn * 4 + k}: ok\n${filler}\n`.repeat(12)));
      recs.push(c.attachment());
    }
    recs.push(c.assistantText(`Finished step **${turn + 1}**. ${filler.slice(0, 200)}`));
  }
  recs.push(...c.title('⚙️ Archive migration (long)'));
  writeSession(NOTES, c, recs, 60 * 5);
  own(c, 'ended');
}

// ---- Superspace sessions that need you, are working, or were imported -------------------

{
  const c = new Conversation(randomUUID(), ACME);
  const recs: Rec[] = [c.user('Add the orders.archived column and migrate the database')];
  recs.push(c.assistantText('The migration is written. Applying it changes the local database, so I’ll ask first.'));
  recs.push(...c.title('🗄️ Archive old orders'));
  writeSession(ACME, c, recs, 4);
  own(c, 'needs-you');
}
{
  const c = new Conversation(randomUUID(), NOTES);
  const recs: Rec[] = [c.user('Tidy the reading list and group it by topic')];
  const plan = c.toolUse('TodoWrite', { todos: [
    { content: 'Read the list', activeForm: 'Reading the list', status: 'completed' },
    { content: 'Group by topic', activeForm: 'Grouping by topic', status: 'in_progress' },
  ] });
  recs.push(plan, c.toolResult(plan.toolUseId, 'Todos have been modified successfully.'));
  recs.push(...c.title('📚 Reading list by topic'));
  writeSession(NOTES, c, recs, 1);
  own(c, 'working');
}

// A multi-model orchestration family (Claude lead -> Codex worker + Antigravity/Gemini auditor with inline visual).
{
  const lead = new Conversation(randomUUID(), ACME);
  const plan = lead.toolUse('TodoWrite', { todos: [
    { content: 'Delegate API benchmark to Codex', activeForm: 'Delegating API benchmark to Codex', status: 'completed' },
    { content: 'Run security & latency review on Gemini', activeForm: 'Running security & latency review on Gemini', status: 'in_progress' },
    { content: 'Synthesize final recommendation', activeForm: 'Synthesizing final recommendation', status: 'pending' },
  ] });
  writeSession(
    ACME,
    lead,
    [
      lead.user('Coordinate a cross-model latency audit across Claude, Codex, and Gemini'),
      plan,
      lead.toolResult(plan.toolUseId, 'Todos have been modified successfully.'),
      lead.assistantText('Spawned a Codex benchmark worker and a Gemini visual reviewer; waiting on both before synthesizing.'),
      ...lead.title('🧭 Cross-model latency audit'),
    ],
    2,
  );
  own(lead, 'working', { backend: 'claude' });

  const codexChildId = randomUUID();
  const codexDir = join(dir, 'state', 'sessions', codexChildId);
  mkdirSync(codexDir, { recursive: true });
  writeFileSync(
    join(codexDir, 'meta.json'),
    JSON.stringify({ id: codexChildId, cwd: ACME, createdAt: Date.now() - 8 * 60_000, backend: 'codex', parent: lead.sessionId, title: 'Benchmark SQLite mailbox throughput' }, null, 2),
  );
  writeFileSync(
    join(codexDir, 'items.jsonl'),
    [
      { t: Date.now() - 5 * 60_000, item: { type: 'userMessage', id: 'u1', content: [{ type: 'text', text: 'Benchmark SQLite WAL throughput under 50 concurrent sends.' }] } },
      { t: Date.now() - 2 * 60_000, item: { type: 'agentMessage', id: 'a1', text: 'Median commit latency is 1.4ms (p99 4.8ms). Running stress pass now.' } },
    ].map((x) => JSON.stringify(x)).join('\n') + '\n',
  );
  writeFileSync(
    join(codexDir, 'stream.jsonl'),
    [
      { t: Date.now() - 5 * 60_000, dir: 'in', msg: { type: 'codex_init', permissionMode: 'default' } },
      { t: Date.now() - 5 * 60_000, dir: 'out', msg: { type: 'codex_control_response', requestId: 'codex-init', ok: true } },
      { t: Date.now() - 1 * 60_000, dir: 'in', msg: { type: 'user', uuid: randomUUID(), message: { role: 'user', content: 'Run stress pass' } } },
    ].map((x) => JSON.stringify(x)).join('\n') + '\n',
  );
  writeFileSync(join(codexDir, 'runner.json'), JSON.stringify({ pid: process.pid, socket: join(codexDir, 'no-runner.sock'), protocol: RUNNER_PROTOCOL, key: 'demo' }));

  const agyChildId = randomUUID();
  const agyDir = join(dir, 'state', 'sessions', agyChildId);
  mkdirSync(agyDir, { recursive: true });
  writeFileSync(
    join(agyDir, 'meta.json'),
    JSON.stringify({ id: agyChildId, cwd: ACME, createdAt: Date.now() - 6 * 60_000, backend: 'antigravity', parent: lead.sessionId, title: 'Latency comparison visual & audit' }, null, 2),
  );
  const visualReply = [
    'Verified all three model backends against the benchmark numbers. Here is the latency breakdown:',
    '',
    '```superspace-ui title="Backend p50 / p99 Latency (ms)" height="248"',
    '<div style="display:flex;flex-direction:column;gap:12px">',
    '  <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:10px">',
    '    <div style="padding:10px 12px;border-radius:10px;background:var(--fill)"><div style="font-size:11px;color:var(--muted)">Claude SDK</div><div style="font-size:20px;font-weight:600">1.4 ms</div></div>',
    '    <div style="padding:10px 12px;border-radius:10px;background:var(--fill)"><div style="font-size:11px;color:var(--muted)">Codex App-Server</div><div style="font-size:20px;font-weight:600">1.8 ms</div></div>',
    '    <div style="padding:10px 12px;border-radius:10px;background:var(--fill)"><div style="font-size:11px;color:var(--muted)">Antigravity ACP</div><div style="font-size:20px;font-weight:600">1.6 ms</div></div>',
    '  </div>',
    '  <table><thead><tr><th>Backend</th><th>Transport</th><th>Guard</th><th>Status</th></tr></thead><tbody>',
    '    <tr><td>Claude Code</td><td>Agent SDK stdio</td><td>Deny rules</td><td style="color:var(--add-fg)">Pass</td></tr>',
    '    <tr><td>Codex</td><td>app-server stdio</td><td>macOS Seatbelt</td><td style="color:var(--add-fg)">Pass</td></tr>',
    '    <tr><td>Antigravity</td><td>ACP stdio + MCP bridge</td><td>macOS Seatbelt</td><td style="color:var(--add-fg)">Pass</td></tr>',
    '  </tbody></table>',
    '</div>',
    '```',
  ].join('\n');
  writeFileSync(
    join(agyDir, 'items.jsonl'),
    [
      { t: Date.now() - 6 * 60_000, item: { type: 'userMessage', id: 'u1', content: [{ type: 'text', text: 'Compare backend latency and build a calm summary table.' }] } },
      { t: Date.now() - 3 * 60_000, item: { type: 'agentMessage', id: 'a1', text: visualReply } },
    ].map((x) => JSON.stringify(x)).join('\n') + '\n',
  );
  writeFileSync(
    join(agyDir, 'stream.jsonl'),
    [
      { t: Date.now() - 6 * 60_000, dir: 'in', msg: { type: 'acp_init', permissionMode: 'default' } },
      { t: Date.now() - 6 * 60_000, dir: 'out', msg: { type: 'acp_control_response', requestId: 'acp-init', ok: true } },
      { t: Date.now() - 3 * 60_000, dir: 'out', msg: { type: 'acp_turn_done', stopReason: 'end_turn', reply: 'Verified all three model backends.' } },
    ].map((x) => JSON.stringify(x)).join('\n') + '\n',
  );
  writeFileSync(join(agyDir, 'runner.json'), JSON.stringify({ pid: process.pid, socket: join(agyDir, 'no-runner.sock'), protocol: RUNNER_PROTOCOL, key: 'demo' }));

  // Grandchild spawned by Codex worker (verifies depth-1 flattening under the root).
  const grandchild = new Conversation(randomUUID(), ACME);
  writeSession(
    ACME,
    grandchild,
    [
      grandchild.user('Capture WAL fsync histogram across 10k commits'),
      grandchild.assistantText('Recorded fsync p50 0.9ms / p99 3.2ms across 10,000 synthetic writes.'),
      ...grandchild.title('WAL fsync histogram probe'),
    ],
    3,
  );
  own(grandchild, 'ended', { backend: 'claude', parent: codexChildId });

  // Waiting child spawned by Lead (verifies waiting child promotes to Needs you & surfaces in ChildBlockers).
  const waitingChild = new Conversation(randomUUID(), ACME);
  writeSession(
    ACME,
    waitingChild,
    [
      waitingChild.user('Run load generator against staging SQLite copy'),
      waitingChild.assistantText('Ready to run the write-heavy stress script; waiting for your approval.'),
      ...waitingChild.title('Run staging WAL stress script'),
    ],
    1,
  );
  own(waitingChild, 'needs-you', { backend: 'claude', parent: lead.sessionId });

  // Completed blind read-only Second Opinion audit of Login form double submit (idle Claude session).
  const reviewAuditId = randomUUID();
  const reviewDir = join(dir, 'state', 'sessions', reviewAuditId);
  mkdirSync(reviewDir, { recursive: true });
  writeFileSync(
    join(reviewDir, 'meta.json'),
    JSON.stringify(
      {
        id: reviewAuditId,
        cwd: ACME,
        createdAt: Date.now() - 4 * 60_000,
        backend: 'codex',
        reviewOf: lead.sessionId,
        settings: { permissionMode: 'plan' },
        title: 'Second opinion (Codex) · Cross-model latency audit',
      },
      null,
      2,
    ),
  );
  const auditReply = [
    'Verdict: Changes required',
    '',
    '1. [high] server/mailbox.ts:88 — Concurrent WAL batch flush drops backpressure when queue depth exceeds 50.',
    '2. [med] server/mailbox.ts:142 — Missing retry jitter on SQLITE_BUSY can synchronize retries across workers.',
    '',
    'Unverified: Production disk fsync latency under sustained 100+ concurrent writers.',
  ].join('\n');
  writeFileSync(
    join(reviewDir, 'items.jsonl'),
    [
      {
        t: Date.now() - 4 * 60_000,
        item: { type: 'userMessage', id: 'u1', content: [{ type: 'text', text: 'Independent read-only blind second-opinion audit snapshot.' }] },
      },
      {
        t: Date.now() - 2 * 60_000,
        item: { type: 'agentMessage', id: 'a1', text: auditReply },
      },
    ]
      .map((x) => JSON.stringify(x))
      .join('\n') + '\n',
  );
  writeFileSync(
    join(reviewDir, 'stream.jsonl'),
    [
      { t: Date.now() - 4 * 60_000, dir: 'in', msg: { type: 'codex_init', permissionMode: 'plan' } },
      { t: Date.now() - 4 * 60_000, dir: 'out', msg: { type: 'codex_control_response', requestId: 'codex-init', ok: true } },
      { t: Date.now() - 2 * 60_000, dir: 'out', msg: { method: 'item/completed', params: { item: { type: 'agentMessage', id: 'a1', text: auditReply } } } },
      { t: Date.now() - 2 * 60_000, dir: 'out', msg: { method: 'turn/completed', params: { turn: { id: 't1', status: 'completed' } } } },
    ]
      .map((x) => JSON.stringify(x))
      .join('\n') + '\n',
  );
}

// ---- Claude app conversations, to import ------------------------------------------------

function appConversation(cwd: string, prompt: string, reply: string, title: string | undefined, agoMin: number): Conversation {
  const c = new Conversation(randomUUID(), cwd);
  writeSession(cwd, c, [...c.internal(), c.user(prompt), c.assistantText(reply), ...(title ? c.title(title) : [])], agoMin);
  return c;
}
appConversation(ACME, 'Why is CI slow on main?', 'The test job installs dependencies twice; caching the second install saves about four minutes.', '🐢 Slow CI on main', 35);
appConversation(`${ACME}/.claude/worktrees/calm-owl-4d5e6f`, 'Refactor the sync engine into smaller modules', 'Split into `queue.ts`, `merge.ts` and `transport.ts`; the tests pass.', '🔧 Sync engine refactor', 60 * 7);
appConversation(NOTES, 'Plan the offline mode spike', 'Three steps: a local store, a sync queue, and conflict rules. About two days.', '✈️ Offline mode spike', 60 * 30);
appConversation('/Users/demo/website', 'Make the pricing page work on phones', 'The table now stacks into cards below 600px.', '📱 Pricing page on phones', 60 * 50);
{
  // Imported earlier: Superspace's copy is one of its own sessions.
  const original = appConversation('/Users/demo/website', 'Fix the broken links in the footer', 'Fixed four links; two pointed at the old blog.', '🔗 Footer links', 60 * 75);
  const copy = new Conversation(randomUUID(), '/Users/demo/website');
  writeSession(copy.cwd, copy, [copy.user('Fix the broken links in the footer'), copy.assistantText('Fixed four links; two pointed at the old blog.'), copy.user('Also check the header'), copy.assistantText('The header links are fine.')], 60 * 70);
  own(copy, 'ended', { forkOf: original.sessionId, source: join(dir, 'projects', slugOf(original.cwd), `${original.sessionId}.jsonl`), title: '🔗 Footer links' });
}

// ---- The live session ----------------------------------------------------------------

const live = new Conversation(randomUUID(), ACME, Date.now() - 60_000);
const livePath = writeSession(ACME, live, [...live.internal(), ...live.title('✨ Dark mode toggle')], 0);
const registry = join(dir, 'sessions', `${process.pid}.json`);

function setStatus(status: 'busy' | 'waiting' | 'idle', waitingFor?: string): void {
  writeFileSync(
    registry,
    JSON.stringify({ pid: process.pid, sessionId: live.sessionId, cwd: ACME, name: '✨ Dark mode toggle', status, waitingFor, updatedAt: Date.now() }),
  );
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const emit = async (...recs: Rec[]) => {
  appendFileSync(livePath, jsonl(recs));
  await sleep(1400);
};

process.on('SIGINT', () => {
  rmSync(registry, { force: true });
  process.exit(0);
});
process.on('SIGTERM', () => {
  rmSync(registry, { force: true });
  process.exit(0);
});

// A real folder the demo can start sessions in (with tools/fake-claude.ts as claude).
const workspace = join(dir, 'workspace', 'acme-app');
mkdirSync(workspace, { recursive: true });
writeFileSync(join(dir, '.claude.json'), JSON.stringify({ projects: { [workspace]: { hasTrustDialogAccepted: true } } }));
// One conversation there can really be imported (and continued with the fake claude).
appConversation(workspace, 'Add a README for new contributors', 'Added README.md with setup steps and how to run the tests.', '📘 README for contributors', 20);

console.log(`Demo data in ${dir}\nRun: SUPERSPACE_CLAUDE_DIR=${dir} SUPERSPACE_STATE_DIR=${dir}/state SUPERSPACE_CLAUDE_BIN=tools/fake-claude.ts npm start`);
setStatus('idle');

for (let round = 1; ; round++) {
  await sleep(2500);
  setStatus('busy');
  await emit(live.user(round === 1 ? 'Add a dark mode toggle to the settings page' : `Round ${round}: also remember the choice across reloads`));
  await emit(live.thinking('I should look at how settings are stored, then add a toggle bound to a theme preference.'));
  await emit(live.assistantText('I’ll look at the settings page and the theme setup first.'));
  const plan = live.toolUse('TodoWrite', { todos: [
    { content: 'Find how settings and the theme are stored', activeForm: 'Finding how settings and the theme are stored', status: 'completed' },
    { content: 'Add the toggle to the settings page', activeForm: 'Adding the toggle to the settings page', status: 'in_progress' },
    { content: 'Remember the choice across reloads', activeForm: 'Remembering the choice across reloads', status: 'pending' },
    { content: 'Run the settings tests', activeForm: 'Running the settings tests', status: 'pending' },
  ] });
  await emit(plan, live.toolResult(plan.toolUseId, 'Todos have been modified successfully.'));

  // Two searches in parallel: the second result hangs off the first call, as in real transcripts.
  const g1 = live.toolUse('Grep', { pattern: 'useTheme', path: 'src' });
  const g2 = live.toolUse('Glob', { pattern: 'src/settings/**/*.tsx' });
  await emit(g1, g2);
  await emit(
    live.toolResult(g2.toolUseId, 'src/settings/SettingsPage.tsx\nsrc/settings/Row.tsx'),
    live.toolResult(g1.toolUseId, 'src/theme.ts:4:export function useTheme() {', { parent: g1.uuid, advance: false }),
  );

  const edit = live.toolUse('Edit', {
    file_path: `${ACME}/src/settings/SettingsPage.tsx`,
    old_string: '      <Row label="Language" />',
    new_string: '      <Row label="Language" />\n      <Row label="Dark mode">\n        <Toggle checked={theme === "dark"} onChange={toggleTheme} />\n      </Row>',
  });
  await emit(edit);
  await emit(
    live.toolResult(edit.toolUseId, 'The file has been updated.', {
      toolUseResult: {
        filePath: `${ACME}/src/settings/SettingsPage.tsx`,
        structuredPatch: [
          {
            oldStart: 18,
            oldLines: 3,
            newStart: 18,
            newLines: 6,
            lines: ['   return (', '     <Page title="Settings">', '       <Row label="Language" />', '+      <Row label="Dark mode">', '+        <Toggle checked={theme === "dark"} onChange={toggleTheme} />', '+      </Row>'],
          },
        ],
      },
    }),
  );

  const test = live.toolUse('Bash', { command: 'npm test -- settings', description: 'Run settings tests' });
  await emit(test);
  await emit(live.toolResult(test.toolUseId, ' ✓ settings/SettingsPage.test.tsx (4 tests) 212ms\n\n Test Files  1 passed (1)\n      Tests  4 passed (4)'));
  await emit(
    live.assistantText(
      'Added a **Dark mode** row to the settings page:\n\n```tsx\n<Row label="Dark mode">\n  <Toggle checked={theme === "dark"} onChange={toggleTheme} />\n</Row>\n```\n\nThe settings tests pass. Should the choice also follow the system setting by default?',
    ),
  );
  setStatus('waiting', 'your reply');
  await sleep(8000);
  setStatus('idle');
  await sleep(6000);
}
