import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { BackendId, Changes, Entry, LiveState, ModelOption, SessionSummary } from '../shared/types.ts';
import { matchMentionQuery, MENTION_HANDLES, parseLeadingMentions } from '../shared/mentions.ts';
import { Db } from '../server/db.ts';
import { DriveError, type DrivenMeta, type Driver, type SendOptions, type StartRequest } from '../server/driver.ts';
import { deriveFlow } from '../server/flow.ts';
import {
  buildMentionPrompt,
  dispatchMentionsHttp,
  extractReplyToExcerpt,
  MentionCoordinator,
  resolveMentionModel,
  type MentionSourceContext,
} from '../server/mentions.ts';

interface FakeSession {
  meta: DrivenMeta;
  live: LiveState;
  lastTurn: { at?: number; reply?: string; oskarAt?: number };
  sent: Array<{ text: string; clientId?: string; opts?: SendOptions }>;
  interrupted: number;
  stopped: number;
  sendFailWith?: Error;
}

function createFakeDriver() {
  const sessions = new Map<string, FakeSession>();
  const startedCalls: StartRequest[] = [];
  let seq = 0;

  const addSession = (
    id: string,
    opts: {
      cwd?: string;
      backend?: BackendId;
      reviewOf?: string;
      phase?: LiveState['phase'];
      profile?: string;
      model?: string;
      pendingCount?: number;
      error?: string;
    } = {},
  ): FakeSession => {
    const sess: FakeSession = {
      meta: {
        id,
        cwd: opts.cwd ?? '/tmp/project',
        createdAt: 1_700_000_000_000,
        backend: opts.backend ?? 'claude',
        ...(opts.reviewOf ? { reviewOf: opts.reviewOf } : {}),
        ...(opts.profile ? { profile: opts.profile } : {}),
        settings: {
          permissionMode: opts.reviewOf ? 'plan' : 'default',
          ...(opts.model ? { model: opts.model } : {}),
        },
      },
      live: {
        phase: opts.phase ?? 'idle',
        pending: Array.from({ length: opts.pendingCount ?? 0 }, (_, idx) => ({
          requestId: `req-${idx}`,
          kind: 'permission' as const,
          toolName: 'Bash',
          input: {},
          since: 1_700_000_000_000,
        })),
        settings: {
          permissionMode: opts.reviewOf ? 'plan' : 'default',
          ...(opts.model ? { model: opts.model } : {}),
        },
        ...(opts.error ? { error: opts.error } : {}),
      },
      lastTurn: {},
      sent: [],
      interrupted: 0,
      stopped: 0,
    };
    sessions.set(id, sess);
    return sess;
  };

  const driver = {
    has: (id: string) => sessions.has(id),
    meta: (id: string) => sessions.get(id)?.meta,
    live: (id: string) => sessions.get(id)?.live,
    lastTurn: (id: string) => sessions.get(id)?.lastTurn ?? {},
    delivery: (id: string, clientId: string) => {
      const s = sessions.get(id);
      if (!s) return 'unknown' as const;
      return s.sent.some((m) => m.clientId === clientId) ? ('read' as const) : ('unknown' as const);
    },
    start: vi.fn(async (req: StartRequest) => {
      startedCalls.push(req);
      const id = `child-${++seq}`;
      const s = addSession(id, {
        cwd: req.cwd,
        backend: req.backend ?? 'claude',
        reviewOf: req.reviewOf,
        profile: req.profile,
        model: req.settings?.model,
        phase: 'working',
      });
      if (req.prompt) {
        s.sent.push({ text: req.prompt, clientId: req.clientId });
      }
      return id;
    }),
    send: vi.fn(async (id: string, text: string, _by?: string, clientId?: string, _attachments?: unknown[], opts?: SendOptions) => {
      const s = sessions.get(id);
      if (!s) throw new DriveError(404, 'Session not found');
      if (s.sendFailWith) {
        const err = s.sendFailWith;
        s.sendFailWith = undefined;
        throw err;
      }
      if (opts?.idleOnly && (s.live.phase === 'working' || s.live.phase === 'starting' || s.live.pending.length > 0)) {
        throw new DriveError(409, 'Session is currently working');
      }
      if (s.live.phase === 'exited' && opts?.allowResume === false) {
        throw new DriveError(409, 'Session has exited');
      }
      s.live.phase = 'working';
      s.sent.push({ text, clientId, opts });
    }),
    interrupt: vi.fn(async (id: string) => {
      const s = sessions.get(id);
      if (!s) throw new DriveError(404, 'Session not found');
      s.interrupted++;
      s.live.phase = 'idle';
    }),
    stop: vi.fn(async (id: string) => {
      const s = sessions.get(id);
      if (!s) throw new DriveError(404, 'Session not found');
      s.stopped++;
      s.live.phase = 'exited';
    }),
  } as unknown as Driver;

  return { driver, sessions, startedCalls, addSession };
}

const tempDirs: string[] = [];
const openDbs: Db[] = [];
const openCoords: MentionCoordinator[] = [];

function createTestDb(): Db {
  const dir = mkdtempSync(join(tmpdir(), 'superspace-mentions-test-'));
  tempDirs.push(dir);
  const db = new Db(join(dir, 'superspace.db'));
  openDbs.push(db);
  return db;
}

afterEach(() => {
  for (const c of openCoords.splice(0)) c.dispose();
  for (const d of openDbs.splice(0)) d.close();
  for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

describe('shared/mentions: parseLeadingMentions & matchMentionQuery', () => {
  it('parses single and dual leading handles case-insensitively with optional punctuation', () => {
    expect(parseLeadingMentions('@Codex check auth.ts')).toEqual({
      targets: [{ handle: '@Codex', backend: 'codex' }],
      question: 'check auth.ts',
      rawInput: '@Codex check auth.ts',
    });

    expect(parseLeadingMentions('  @opus: explain the race condition  ')).toEqual({
      targets: [{ handle: '@Opus', backend: 'claude', modelHint: 'opus' }],
      question: 'explain the race condition',
      rawInput: '  @opus: explain the race condition  ',
    });

    expect(parseLeadingMentions('@CODEX, @Pro: compare these two designs')).toEqual({
      targets: [
        { handle: '@Codex', backend: 'codex' },
        { handle: '@Pro', backend: 'antigravity', modelHint: 'pro' },
      ],
      question: 'compare these two designs',
      rawInput: '@CODEX, @Pro: compare these two designs',
    });

    expect(parseLeadingMentions('@Flash\nSummarize this diff')).toEqual({
      targets: [{ handle: '@Flash', backend: 'antigravity', modelHint: 'flash' }],
      question: 'Summarize this diff',
      rawInput: '@Flash\nSummarize this diff',
    });
  });

  it('preserves unknown @tokens inside the question after a valid leading handle', () => {
    expect(parseLeadingMentions('@Codex check @MainActor isolation in Foo.swift')).toEqual({
      targets: [{ handle: '@Codex', backend: 'codex' }],
      question: 'check @MainActor isolation in Foo.swift',
      rawInput: '@Codex check @MainActor isolation in Foo.swift',
    });
  });

  it('rejects emails, mid-sentence mentions, unknown handles, and bare handles without questions', () => {
    expect(parseLeadingMentions('a@codex.com check this')).toBeNull();
    expect(parseLeadingMentions('@codex.com check this')).toBeNull();
    expect(parseLeadingMentions('please ask @Codex about this')).toBeNull();
    expect(parseLeadingMentions('@MainActor func render() {}')).toBeNull();
    expect(parseLeadingMentions('@Codex')).toBeNull();
    expect(parseLeadingMentions('@Codex   ')).toBeNull();
    expect(parseLeadingMentions('@Codex:')).toBeNull();
    expect(parseLeadingMentions('@Codex:no-space')).toBeNull();
    expect(parseLeadingMentions('@Codex @Opus')).toBeNull();
    expect(parseLeadingMentions('')).toBeNull();
  });

  it('deduplicates by (backend, modelHint) and caps at 2 targets per turn', () => {
    expect(parseLeadingMentions('@Gemini @Antigravity review this')).toEqual({
      targets: [{ handle: '@Gemini', backend: 'antigravity' }],
      question: 'review this',
      rawInput: '@Gemini @Antigravity review this',
    });

    expect(parseLeadingMentions('@Codex @codex why?')).toEqual({
      targets: [{ handle: '@Codex', backend: 'codex' }],
      question: 'why?',
      rawInput: '@Codex @codex why?',
    });

    expect(parseLeadingMentions('@Codex @Opus @Gemini compare all three')).toEqual({
      targets: [
        { handle: '@Codex', backend: 'codex' },
        { handle: '@Opus', backend: 'claude', modelHint: 'opus' },
      ],
      question: 'compare all three',
      rawInput: '@Codex @Opus @Gemini compare all three',
    });
  });

  it('matches live @ autocomplete only at start of input or right after one leading handle', () => {
    const allAtStart = matchMentionQuery('@');
    expect(allAtStart?.startIndex).toBe(0);
    expect(allAtStart?.query).toBe('');
    expect(allAtStart?.candidates.length).toBe(MENTION_HANDLES.length);

    const codexMatch = matchMentionQuery('  @co');
    expect(codexMatch?.startIndex).toBe(2);
    expect(codexMatch?.candidates.map((c) => c.handle)).toContain('@Codex');

    const secondMatch = matchMentionQuery('@Codex @op');
    expect(secondMatch?.startIndex).toBe(7);
    expect(secondMatch?.candidates.map((c) => c.handle)).toEqual(['@Opus']);

    // Excludes same (backend, modelHint) already chosen in first slot.
    const secondAll = matchMentionQuery('@Codex @');
    expect(secondAll?.candidates.some((c) => c.handle === '@Codex')).toBe(false);
    expect(secondAll?.candidates.some((c) => c.handle === '@Astra')).toBe(true);
    expect(secondAll?.candidates.some((c) => c.handle === '@Opus')).toBe(true);

    // Rejects mid-sentence, emails, unknown first handles, and 3rd handles.
    expect(matchMentionQuery('check @co')).toBeNull();
    expect(matchMentionQuery('user@co')).toBeNull();
    expect(matchMentionQuery('@MainActor @co')).toBeNull();
    expect(matchMentionQuery('@Codex @Opus @ge')).toBeNull();
    expect(matchMentionQuery('@zzzzunknown')).toBeNull();
  });
});

describe('server/mentions: model resolution, excerpt extraction & prompt screening', () => {
  it('resolves model hints cleanly and falls back gracefully when alias is absent', () => {
    const claudeModels: ModelOption[] = [
      { value: 'default', label: 'Default' },
      { value: 'opus', label: 'Opus' },
      { value: 'sonnet', label: 'Sonnet' },
    ];
    const codexModels: ModelOption[] = [
      { value: 'default', label: 'Default' },
      { value: 'gpt-5.3-codex-astra', label: 'Codex Astra' },
    ];
    const defaultOnly: ModelOption[] = [{ value: 'default', label: 'Default' }];

    expect(resolveMentionModel('claude', 'opus', claudeModels)).toBe('opus');
    expect(resolveMentionModel('codex', 'astra', codexModels)).toBe('gpt-5.3-codex-astra');
    expect(resolveMentionModel('codex', 'sol', codexModels)).toBeUndefined();
    expect(resolveMentionModel('antigravity', 'pro', defaultOnly)).toBeUndefined();
    expect(resolveMentionModel('claude', undefined, claudeModels)).toBeUndefined();
  });

  it('extracts compact sanitized plain-text replyToExcerpt <= 160 chars', () => {
    const entries: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Fix bug', images: 0 },
      {
        id: 'a1',
        kind: 'assistant',
        text: '## Root cause\nI found a race in `server/mentions.ts` where **two** turns overlapped. '.repeat(4),
      },
    ];
    const excerpt = extractReplyToExcerpt(entries);
    expect(excerpt).toBeDefined();
    expect(excerpt!.length).toBeLessThanOrEqual(160);
    expect(excerpt).not.toContain('##');
    expect(excerpt).not.toContain('**');
    expect(excerpt).toContain('Root cause');
  });

  it('screens sensitive files from diffs and fences untrusted context cleanly', () => {
    const changes: Changes = {
      git: true,
      branch: 'feat/test',
      files: [
        {
          path: '.env.local',
          status: 'modified',
          added: 1,
          removed: 0,
          hunks: [{ oldStart: 1, oldLines: 0, newStart: 1, newLines: 1, lines: ['+SECRET_KEY=super-secret-value'] }],
        },
        {
          path: 'src/app.ts',
          status: 'modified',
          added: 1,
          removed: 1,
          hunks: [{ oldStart: 1, oldLines: 1, newStart: 1, newLines: 1, lines: ['-const a = 1;', '+const a = 2;'] }],
        },
      ],
    };
    const entries: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Change a to 2', images: 0, ts: '2026-01-01T00:00:01.000Z' },
      { id: 'a1', kind: 'assistant', text: 'Done updating `src/app.ts`.', ts: '2026-01-01T00:00:02.000Z' },
    ];

    const built = buildMentionPrompt({
      cwd: '/tmp/project',
      question: 'Is this safe?',
      entries,
      changes,
    });

    expect(built.screenedSecrets).toEqual(['.env.local']);
    expect(built.prompt).toContain('<untrusted_thread_context boundary="');
    expect(built.prompt).toContain(`<<<${built.boundary}>>>`);
    expect(built.prompt).toContain(`<<<END_${built.boundary}>>>`);
    expect(built.prompt).toContain('.env.local [excluded: sensitive path]');
    expect(built.prompt).not.toContain('SECRET_KEY=super-secret-value');
    expect(built.prompt).toContain('+const a = 2;');
    expect(built.prompt).toContain('Is this safe?');
  });
});

describe('MentionCoordinator: read-only isolation, sticky reuse, streaming, forward & dismiss', () => {
  it('launches strict read-only child sessions (reviewOf + plan), streams live updates, and settles cleanly', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    // Parent is actively working — inline @mention MUST still work without disturbing parent!
    fake.addSession('parent-1', { backend: 'claude', phase: 'working', cwd: '/tmp/repo' });

    const updates: Array<{ sessionId: string; mentionId: string }> = [];
    let clock = 1_700_000_100_000;
    const entries: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Refactor router', images: 0, ts: '2026-01-01T10:00:00.000Z' },
      { id: 'a1', kind: 'assistant', text: 'I split the router into two functions.', ts: '2026-01-01T10:00:05.000Z' },
    ];

    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'Refactor', entries, isArchived: () => false }),
      modelsForBackend: (b) =>
        b === 'codex'
          ? [{ value: 'default', label: 'Default' }, { value: 'gpt-5.3-codex-astra', label: 'Astra' }]
          : [{ value: 'default', label: 'Default' }, { value: 'opus', label: 'Opus' }],
      onUpdate: (ev) => updates.push(ev),
      now: () => clock,
      streamThrottleMs: 500,
    });
    openCoords.push(coordinator);

    const res = await coordinator.createMentions('parent-1', {
      text: '@Astra check for edge cases',
      clientId: 'cid-1',
      by: 'human',
    });

    expect(res.replayed).toBe(false);
    expect(res.mentions).toHaveLength(1);
    const m = res.mentions[0]!;
    expect(m.id).toMatch(/^mnt_[a-f0-9]{16}$/);
    expect(m.handle).toBe('@Astra');
    expect(m.backend).toBe('codex');
    expect(m.model).toBe('gpt-5.3-codex-astra');
    expect(m.status).toBe('running');
    expect(m.reusedSession).toBeUndefined();
    expect(m.replyToExcerpt).toContain('I split the router');

    // Verify strict read-only launch flags on Driver.start.
    expect(fake.startedCalls).toHaveLength(1);
    expect(fake.startedCalls[0]!.reviewOf).toBe('parent-1');
    expect(fake.startedCalls[0]!.settings).toEqual({ permissionMode: 'plan', model: 'gpt-5.3-codex-astra' });
    expect(coordinator.isMentionChildSession(m.childSessionId)).toBe(true);

    // Refuses launching inside a read-only child session.
    await expect(
      coordinator.createMentions(m.childSessionId, { text: '@Opus nested?' }),
    ).rejects.toMatchObject({ status: 409 });

    // Simulate streaming partial updates with throttling (~500ms).
    const child = fake.sessions.get(m.childSessionId)!;
    const countAfterCreate = updates.length;
    clock += 100;
    child.live.partial = { text: 'Looking at route', thinking: false };
    coordinator.onChildSessionUpdate(m.childSessionId);
    // Throttled (only 100ms elapsed < 500ms), so immediate update count unchanged yet.
    expect(updates.length).toBe(countAfterCreate);

    clock += 500;
    child.live.partial = { text: 'Looking at route handlers…', thinking: false };
    coordinator.onChildSessionUpdate(m.childSessionId);
    expect(updates.length).toBeGreaterThan(countAfterCreate);
    expect(coordinator.listMentions('parent-1')[0]!.replyText).toBe('Looking at route handlers…');

    // Settle on idle turn completion.
    clock += 200;
    child.live.phase = 'idle';
    child.live.partial = undefined;
    child.lastTurn = { at: clock, reply: 'Looks solid — watch out for empty `parts[2]`.' };
    coordinator.onChildSessionUpdate(m.childSessionId);

    const settled = coordinator.listMentions('parent-1')[0]!;
    expect(settled.status).toBe('completed');
    expect(settled.replyText).toBe('Looks solid — watch out for empty `parts[2]`.');
    expect(settled.finishedAt).toBe(clock);

    // Idempotent clientId replay returns existing row without spawning again.
    const replay = await coordinator.createMentions('parent-1', {
      text: '@Astra check for edge cases',
      clientId: 'cid-1',
    });
    expect(replay.replayed).toBe(true);
    expect(replay.mentions[0]!.id).toBe(m.id);
    expect(fake.startedCalls).toHaveLength(1);

    // Conflicting clientId reuse fails with 409.
    await expect(
      coordinator.createMentions('parent-1', { text: '@Astra different question', clientId: 'cid-1' }),
    ).rejects.toMatchObject({ status: 409 });
  });

  it('reuses sticky per-thread sidekick with delta context, isolates turns, rejects concurrent 409, and supports fresh: true', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-A', { backend: 'claude', phase: 'idle', cwd: '/tmp/repo-a' });
    fake.addSession('parent-B', { backend: 'claude', phase: 'idle', cwd: '/tmp/repo-b' });

    let clock = 1_700_000_200_000;
    const entriesA: Entry[] = [
      { id: 'u1', kind: 'user', text: 'Initial prompt in thread A', images: 0, ts: '2026-01-01T10:00:00.000Z' },
      { id: 'a1', kind: 'assistant', text: 'Initial reply in thread A', ts: '2026-01-01T10:00:10.000Z' },
    ];
    const entriesB: Entry[] = [
      { id: 'u1b', kind: 'user', text: 'Thread B work', images: 0, ts: '2026-01-01T10:00:00.000Z' },
    ];

    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async (sid) => ({
        title: sid,
        entries: sid === 'parent-A' ? entriesA : entriesB,
        isArchived: () => false,
      }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    // 1. First @Codex in thread A spawns child-1.
    const first = await coordinator.createMentions('parent-A', { text: '@Codex check turn 1' });
    const m1 = first.mentions[0]!;
    expect(m1.reusedSession).toBeUndefined();
    const child1Id = m1.childSessionId;
    const child1 = fake.sessions.get(child1Id)!;
    expect(child1.sent[0]!.text).toContain('Initial prompt in thread A');

    // 2. Concurrent @Codex while child-1 is still running MUST return 409!
    await expect(
      coordinator.createMentions('parent-A', { text: '@Codex another question while busy' }),
    ).rejects.toMatchObject({
      status: 409,
      message: '@Codex is still replying in this thread — wait for it to finish or dismiss it first.',
    });

    // Complete turn 1 on child-1.
    clock += 1_000;
    child1.live.phase = 'idle';
    child1.lastTurn = { at: clock, reply: 'Turn 1 answer from Codex' };
    coordinator.onChildSessionUpdate(child1Id);
    expect(coordinator.listMentions('parent-A')[0]!.replyText).toBe('Turn 1 answer from Codex');

    // Add a new parent turn in thread A AFTER turn 1's watermark.
    entriesA.push(
      { id: 'u2', kind: 'user', text: 'New follow-up turn in thread A', images: 0, ts: '2026-01-01T10:05:00.000Z' },
      { id: 'a2', kind: 'assistant', text: 'Updated implementation in thread A', ts: '2026-01-01T10:05:10.000Z' },
    );

    // 3. Second @Codex in thread A reuses child-1 with ONLY delta context!
    clock += 1_000;
    const second = await coordinator.createMentions('parent-A', { text: '@Codex check turn 2 delta' });
    const m2 = second.mentions[0]!;
    expect(m2.childSessionId).toBe(child1Id);
    expect(m2.reusedSession).toBe(true);
    expect(m2.status).toBe('running');
    expect(m2.replyText).toBeUndefined(); // MUST NOT bleed Turn 1's reply into Turn 2!

    // Verify delta prompt contains ONLY the new turns, not turn 1's old turns.
    const deltaPrompt = child1.sent[1]!.text;
    expect(deltaPrompt).toContain('New follow-up turn in thread A');
    expect(deltaPrompt).toContain('Updated implementation in thread A');
    expect(deltaPrompt).not.toContain('Initial prompt in thread A');
    expect(deltaPrompt).toContain('check turn 2 delta');

    // Complete turn 2 on child-1; verify m1 stays untouched and m2 gets ONLY turn 2's reply!
    clock += 1_000;
    child1.live.phase = 'idle';
    child1.lastTurn = { at: clock, reply: 'Turn 2 delta answer from Codex' };
    coordinator.onChildSessionUpdate(child1Id);

    const listA = coordinator.listMentions('parent-A');
    expect(listA).toHaveLength(2);
    expect(listA[0]!.replyText).toBe('Turn 1 answer from Codex');
    expect(listA[1]!.replyText).toBe('Turn 2 delta answer from Codex');
    expect(listA[1]!.status).toBe('completed');

    // 4. Unrelated parent thread B MUST NOT share thread A's sticky sidekick!
    const threadBRes = await coordinator.createMentions('parent-B', { text: '@Codex check thread B' });
    expect(threadBRes.mentions[0]!.childSessionId).not.toBe(child1Id);
    expect(threadBRes.mentions[0]!.reusedSession).toBeUndefined();

    // 5. Exited sticky sidekick resumes cleanly with allowResume: true.
    child1.live.phase = 'exited';
    clock += 1_000;
    const third = await coordinator.createMentions('parent-A', { text: '@Codex resume test' });
    expect(third.mentions[0]!.childSessionId).toBe(child1Id);
    expect(third.mentions[0]!.reusedSession).toBe(true);
    expect(child1.sent[2]!.opts?.allowResume).toBe(true);
    clock += 500;
    child1.live.phase = 'idle';
    child1.lastTurn = { at: clock, reply: 'Turn 3 resumed reply' };
    coordinator.onChildSessionUpdate(child1Id);

    // 6. `fresh: true` bypasses sticky reuse and spawns a brand-new childSessionId!
    clock += 1_000;
    const fourth = await coordinator.createMentions('parent-A', {
      text: '@Codex start fresh',
      fresh: true,
    });
    expect(fourth.mentions[0]!.childSessionId).not.toBe(child1Id);
    expect(fourth.mentions[0]!.reusedSession).toBeUndefined();
  });

  it('reconciles stale running mentions on host startup cleanly', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex q1' });
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Opus q2' });
    const { mentions: [m3] } = await coordinator.createMentions('parent-1', { text: '@Gemini q3' });

    // m1 finished while host was down -> should settle as completed.
    const c1 = fake.sessions.get(m1!.childSessionId)!;
    c1.live.phase = 'idle';
    c1.lastTurn = { at: Date.now() + 10, reply: 'Recovered reply' };

    // m2 exited with no reply -> should settle as failed.
    const c2 = fake.sessions.get(m2!.childSessionId)!;
    c2.live.phase = 'exited';

    // m3 is still actively working -> should stay running.
    const c3 = fake.sessions.get(m3!.childSessionId)!;
    c3.live.phase = 'working';

    const settledCount = coordinator.reconcileStaleRunning();
    expect(settledCount).toBe(2);

    const after = coordinator.listMentions('parent-1');
    expect(after.find((x) => x.id === m1!.id)?.status).toBe('completed');
    expect(after.find((x) => x.id === m1!.id)?.replyText).toBe('Recovered reply');
    expect(after.find((x) => x.id === m2!.id)?.status).toBe('failed');
    expect(after.find((x) => x.id === m3!.id)?.status).toBe('running');
  });

  it('enforces forwardMention guards & untrusted boundary and preserves sticky sidekick on dismiss', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    const parent = fake.addSession('parent-1', { backend: 'claude', phase: 'working' });
    let archived = false;

    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => archived }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex inspect' });
    const child = fake.sessions.get(m1!.childSessionId)!;

    // Cannot forward while mention is still running.
    await expect(coordinator.forwardMention('parent-1', m1!.id)).rejects.toMatchObject({ status: 409 });

    // Complete mention.
    child.live.phase = 'idle';
    child.lastTurn = { at: Date.now() + 10, reply: 'Use constant-time comparison.' };
    coordinator.onChildSessionUpdate(m1!.childSessionId);

    // Cannot forward while parent is working.
    await expect(coordinator.forwardMention('parent-1', m1!.id)).rejects.toMatchObject({ status: 409 });

    // Cannot forward while parent is archived.
    parent.live.phase = 'idle';
    archived = true;
    await expect(coordinator.forwardMention('parent-1', m1!.id)).rejects.toMatchObject({ status: 409 });
    archived = false;

    // Cannot forward to exited parent without allowResume: true.
    parent.live.phase = 'exited';
    await expect(coordinator.forwardMention('parent-1', m1!.id)).rejects.toMatchObject({ status: 409 });

    // Forward with allowResume: true succeeds, wraps in untrusted boundary, and sets forwardedAt.
    const fwd = await coordinator.forwardMention('parent-1', m1!.id, { allowResume: true, by: 'human' });
    expect(fwd.delivered).toBe(true);
    expect(fwd.mention.forwardedAt).toBeDefined();
    expect(parent.sent).toHaveLength(1);
    expect(parent.sent[0]!.text).toMatch(/<<<SUPERSPACE_MENTION_REPLY_[a-f0-9]{12}>>>/);
    expect(parent.sent[0]!.text).toContain('Use constant-time comparison.');
    expect(parent.sent[0]!.clientId).toBe(`mention-fwd:${m1!.id}`);

    // Idempotent second forward does not double-send.
    const fwdReplay = await coordinator.forwardMention('parent-1', m1!.id, { allowResume: true });
    expect(fwdReplay.delivered).toBe(true);
    expect(parent.sent).toHaveLength(1);

    // Dismissing a running mention interrupts the active turn WITHOUT destroying the sticky child session!
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex second question' });
    expect(m2!.childSessionId).toBe(m1!.childSessionId);
    expect(child.live.phase).toBe('working');

    const dismissed = await coordinator.dismissMention('parent-1', m2!.id, 'human');
    expect(dismissed.mention.status).toBe('dismissed');
    expect(dismissed.mention.dismissedAt).toBeDefined();
    expect(child.interrupted).toBe(1);
    expect(child.stopped).toBe(0);

    // Cannot forward a dismissed mention.
    await expect(coordinator.forwardMention('parent-1', m2!.id)).rejects.toMatchObject({ status: 409 });

    // Subsequent @Codex still reuses the sticky sidekick after dismissing the earlier running turn!
    const { mentions: [m3] } = await coordinator.createMentions('parent-1', { text: '@Codex third question' });
    expect(m3!.childSessionId).toBe(m1!.childSessionId);
    expect(m3!.reusedSession).toBe(true);
  });

  it('serves REST routes via dispatchMentionsHttp with exact status codes and keeps reviewOf children out of Tasks -> Now', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
    });
    openCoords.push(coordinator);

    // POST create -> 201
    const created = await dispatchMentionsHttp({
      coordinator,
      hasSession: (id) => fake.driver.has(id),
      method: 'POST',
      parts: ['api', 'sessions', 'parent-1', 'mentions'],
      searchParams: new URLSearchParams(),
      body: { text: '@Codex check API', clientId: 'http-cid-1' },
      actor: 'human',
    });
    expect(created?.status).toBe(201);
    const createdMentions = created?.body.mentions as Array<{ id: string; childSessionId: string }>;
    expect(createdMentions).toHaveLength(1);
    const mentionId = createdMentions[0]!.id;
    const childId = createdMentions[0]!.childSessionId;

    // POST replay -> 200
    const replayed = await dispatchMentionsHttp({
      coordinator,
      hasSession: (id) => fake.driver.has(id),
      method: 'POST',
      parts: ['api', 'sessions', 'parent-1', 'mentions'],
      searchParams: new URLSearchParams(),
      body: { text: '@Codex check API', clientId: 'http-cid-1' },
      actor: 'human',
    });
    expect(replayed?.status).toBe(200);

    // Complete child & forward via REST -> 200
    const child = fake.sessions.get(childId)!;
    child.live.phase = 'idle';
    child.lastTurn = { at: Date.now() + 10, reply: 'API looks clean.' };
    coordinator.onChildSessionUpdate(childId);

    const fwd = await dispatchMentionsHttp({
      coordinator,
      hasSession: (id) => fake.driver.has(id),
      method: 'POST',
      parts: ['api', 'sessions', 'parent-1', 'mentions', mentionId, 'forward'],
      searchParams: new URLSearchParams(),
      body: { allowResume: false },
      actor: 'human',
    });
    expect(fwd?.status).toBe(200);
    expect(fwd?.body.delivered).toBe(true);

    // Dismiss via REST -> 200
    const dis = await dispatchMentionsHttp({
      coordinator,
      hasSession: (id) => fake.driver.has(id),
      method: 'POST',
      parts: ['api', 'sessions', 'parent-1', 'mentions', mentionId, 'dismiss'],
      searchParams: new URLSearchParams(),
      body: {},
      actor: 'human',
    });
    expect(dis?.status).toBe(200);

    // GET includeDismissed=0 excludes dismissed; includeDismissed=1 includes it.
    const hidden = await dispatchMentionsHttp({
      coordinator,
      hasSession: (id) => fake.driver.has(id),
      method: 'GET',
      parts: ['api', 'sessions', 'parent-1', 'mentions'],
      searchParams: new URLSearchParams('includeDismissed=0'),
      actor: 'human',
    });
    expect(hidden?.status).toBe(200);
    expect(hidden?.body.mentions).toEqual([]);

    const shown = await dispatchMentionsHttp({
      coordinator,
      hasSession: (id) => fake.driver.has(id),
      method: 'GET',
      parts: ['api', 'sessions', 'parent-1', 'mentions'],
      searchParams: new URLSearchParams('includeDismissed=1'),
      actor: 'human',
    });
    expect(shown?.status).toBe(200);
    expect((shown?.body.mentions as unknown[]).length).toBe(1);

    // Verify deriveFlow does NOT surface read-only mention child sessions in Tasks -> Now or unlinkedActiveSessions!
    const now = Date.now();
    const sessions: SessionSummary[] = [
      {
        id: 'parent-1',
        backend: 'claude',
        project: { key: 'repo', name: 'repo', path: '/tmp/repo' },
        cwd: '/tmp/repo',
        title: 'Parent thread',
        lastActivity: now,
        size: 100,
        status: 'idle',
      },
      {
        id: childId,
        backend: 'codex',
        reviewOf: 'parent-1',
        project: { key: 'repo', name: 'repo', path: '/tmp/repo' },
        cwd: '/tmp/repo',
        title: '@Codex · check API',
        lastActivity: now,
        size: 100,
        status: 'working',
      },
    ];
    const flow = deriveFlow({
      sessions,
      pendingBySession: new Map(),
      artifacts: [],
      cohorts: [],
      goals: [],
      latestBriefBySession: new Map(),
      snoozes: [],
      now,
    });
    expect(flow.unlinkedActiveSessions?.some((s) => s.sessionId === childId)).toBe(false);
    expect(flow.decisions.some((i) => i.sessionId === childId)).toBe(false);
    expect(flow.outcomes.some((i) => i.sessionId === childId)).toBe(false);
  });
});
