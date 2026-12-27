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
  isSensitiveMentionFile,
  MentionCoordinator,
  redactDiffLines,
  resolveMentionModel,
  type MentionSourceContext,
} from '../server/mentions.ts';
import { mergeMentionMonotonic, SessionMentionsStore } from '../web/src/state/mentions.ts';

interface FakeSession {
  meta: DrivenMeta;
  live: LiveState;
  lastTurn: { at?: number; reply?: string; oskarAt?: number; interrupted?: boolean };
  sent: Array<{ text: string; clientId?: string; opts?: SendOptions }>;
  lostCids: Set<string>;
  unreadCids: Set<string>;
  interrupted: number;
  isTurnInterruptedFlag: boolean;
  stopped: number;
  sendFailWith?: Error;
  onBeforeSend?: () => Promise<void> | void;
  onDuringPrep?: () => Promise<void> | void;
  onAfterSend?: () => Promise<void> | void;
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
      lostCids: new Set(),
      unreadCids: new Set(),
      interrupted: 0,
      isTurnInterruptedFlag: false,
      stopped: 0,
    };
    sessions.set(id, sess);
    return sess;
  };

  let startHook: ((req: StartRequest) => Promise<void> | void) | undefined;
  let failStartForBackend: Map<BackendId, Error> = new Map();

  const driver = {
    has: (id: string) => sessions.has(id),
    meta: (id: string) => sessions.get(id)?.meta,
    live: (id: string) => sessions.get(id)?.live,
    lastTurn: (id: string) => sessions.get(id)?.lastTurn ?? {},
    isTurnInterrupted: (id: string) => Boolean(sessions.get(id)?.isTurnInterruptedFlag),
    startedBy: (clientId: string) => {
      for (const s of sessions.values()) {
        if (s.meta.clientId === clientId) return s.meta;
      }
      return undefined;
    },
    delivery: (id: string, clientId: string) => {
      const s = sessions.get(id);
      if (!s) return 'unknown' as const;
      if (s.lostCids.has(clientId)) return 'lost' as const;
      if (s.unreadCids.has(clientId)) return 'unread' as const;
      return s.sent.some((m) => m.clientId === clientId) ? ('read' as const) : ('unknown' as const);
    },
    start: vi.fn(async (req: StartRequest) => {
      startedCalls.push(req);
      if (startHook) await startHook(req);
      const b = req.backend ?? 'claude';
      const forcedErr = failStartForBackend.get(b);
      if (forcedErr) {
        failStartForBackend.delete(b);
        throw forcedErr;
      }
      req.assertBeforeWrite?.();
      const id = `child-${++seq}`;
      const s = addSession(id, {
        cwd: req.cwd,
        backend: b,
        reviewOf: req.reviewOf,
        profile: req.profile,
        model: req.settings?.model,
        phase: 'working',
      });
      s.meta.clientId = req.clientId;
      req.onRegistered?.(id);
      if (req.prompt) {
        s.sent.push({ text: req.prompt, clientId: req.clientId });
      }
      return id;
    }),
    send: vi.fn(async (id: string, text: string, _by?: string, clientId?: string, _attachments?: unknown[], opts?: SendOptions) => {
      const s = sessions.get(id);
      if (!s) throw new DriveError(404, 'Session not found');
      if (s.onBeforeSend) {
        const hook = s.onBeforeSend;
        s.onBeforeSend = undefined;
        await hook();
      }
      if (s.sendFailWith) {
        const err = s.sendFailWith;
        s.sendFailWith = undefined;
        throw err;
      }
      opts?.assertBeforeWrite?.();
      if (s.onDuringPrep) {
        const prepHook = s.onDuringPrep;
        s.onDuringPrep = undefined;
        await prepHook();
      }
      if (opts?.idleOnly && (s.live.phase === 'working' || s.live.phase === 'starting' || s.live.pending.length > 0)) {
        throw new DriveError(409, 'Session is currently working');
      }
      if (s.live.phase === 'exited' && opts?.allowResume === false) {
        throw new DriveError(409, 'Session has exited');
      }
      s.live.phase = 'working';
      s.sent.push({ text, clientId, opts });
      opts?.onWritten?.();
      if (s.onAfterSend) {
        const afterHook = s.onAfterSend;
        s.onAfterSend = undefined;
        await afterHook();
      }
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

  return {
    driver,
    sessions,
    startedCalls,
    addSession,
    setStartHook: (fn: typeof startHook) => {
      startHook = fn;
    },
    failStartForBackend,
  };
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
    expect(parent.sent[0]!.clientId).toBe(`mention-fwd:parent-1:${m1!.id}`);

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

describe('Blind Audit Hardening Regressions (P1 #1-#9 & P2 #11-#20)', () => {
  it('P1 #1 & #2: failed second turn never returns turn 1 reply, and Codex/Gemini errors without lastTurnAt fail cleanly', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_100_000_000;

    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    // Turn 1 succeeds.
    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 1_000;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Turn 1 original answer' };
    coordinator.onChildTurnEnded(m1!.childSessionId, {
      phase: 'idle',
      lastTurnAt: clock,
      reply: 'Turn 1 original answer',
    });
    expect(coordinator.listMentions('parent-1')[0]!.status).toBe('completed');

    // P1 #1: Turn 2 fails with live.error while lastTurnAt advances and reply STILL holds turn 1's answer!
    clock += 1_000;
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 2 fails' });
    clock += 500;
    child.live.phase = 'idle';
    child.live.error = 'Rate limit exceeded';
    child.lastTurn = { at: clock, reply: 'Turn 1 original answer' };
    coordinator.onChildTurnEnded(m1!.childSessionId, {
      phase: 'idle',
      error: 'Rate limit exceeded',
      lastTurnAt: clock,
      reply: 'Turn 1 original answer',
    });

    const afterM2 = coordinator.listMentions('parent-1').find((x) => x.id === m2!.id)!;
    expect(afterM2.status).toBe('failed');
    expect(afterM2.error).toBe('Rate limit exceeded');
    expect(afterM2.replyText).toBeUndefined(); // MUST NOT inherit turn 1's answer!

    // P1 #2: Turn 3 fails like Codex/ACP (`error` set, phase `idle`, `lastTurnAt` does NOT advance!).
    // Clear stale error before turn 3 starts (simulating new dispatch).
    clock += 1_000;
    const { mentions: [m3] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 3 codex error' });
    // Even if `live.error` was stale pre-dispatch, a NEW error string fails immediately without advancing `lastTurnAt`!
    child.live.phase = 'idle';
    child.live.error = 'Codex turn failed: sandbox denied';
    coordinator.onChildSessionUpdate(m1!.childSessionId);

    const afterM3 = coordinator.listMentions('parent-1').find((x) => x.id === m3!.id)!;
    expect(afterM3.status).toBe('failed');
    expect(afterM3.error).toBe('Codex turn failed: sandbox denied');

    // Sticky sidekick is unblocked — Turn 4 can now run cleanly (no permanent 409 lock!).
    child.live.error = undefined;
    clock += 1_000;
    const { mentions: [m4] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 4 recovers' });
    expect(m4!.status).toBe('running');
    expect(m4!.childSessionId).toBe(m1!.childSessionId);
  });

  it('P1 #3: interrupted or incomplete streaming output NEVER becomes completed (live or on startup reconcile)', async () => {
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

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex partial stream exit' });
    const child1 = fake.sessions.get(m1!.childSessionId)!;
    child1.live.partial = { text: 'Half-written answer before crash…', thinking: false };
    coordinator.onChildSessionUpdate(m1!.childSessionId);
    expect(coordinator.listMentions('parent-1')[0]!.replyText).toBe('Half-written answer before crash…');

    // Child exits cleanly or abnormally WITHOUT completing a definitive turn (`lastTurn.at === undefined`).
    child1.live.phase = 'exited';
    child1.live.partial = undefined;
    coordinator.onChildSessionUpdate(m1!.childSessionId);

    const settled1 = coordinator.listMentions('parent-1')[0]!;
    expect(settled1.status).toBe('failed');
    expect(settled1.replyText).toBe('Half-written answer before crash…'); // preserved for display
    // Must NOT be forwardable!
    await expect(coordinator.forwardMention('parent-1', m1!.id)).rejects.toMatchObject({ status: 409 });

    // Same invariant on startup `reconcileStaleRunning()`!
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Opus partial restart' });
    const child2 = fake.sessions.get(m2!.childSessionId)!;
    child2.live.partial = { text: 'Partial before host restart', thinking: false };
    coordinator.onChildSessionUpdate(m2!.childSessionId);
    child2.live.phase = 'exited';
    child2.live.partial = undefined;

    expect(coordinator.reconcileStaleRunning()).toBe(1);
    const settled2 = coordinator.listMentions('parent-1').find((x) => x.id === m2!.id)!;
    expect(settled2.status).toBe('failed');
    expect(settled2.replyText).toBe('Partial before host restart');
  });

  it('P1 #4: synchronous turn-ended isolates unrelated child turns, and dismiss never interrupts unrelated turns', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_200_000_000;
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex quick check' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    child.live.turnStartedAt = clock;
    coordinator.onChildTurnStarted(m1!.childSessionId, { turnStartedAt: clock });

    // Authoritative turn-ended settles m1 immediately, BEFORE user starts an unrelated direct turn on child.
    clock += 500;
    coordinator.onChildTurnEnded(m1!.childSessionId, {
      phase: 'idle',
      lastTurnAt: clock,
      reply: 'Mention answer only',
    });

    // User immediately starts a direct follow-up in the child thread within the 80ms coalescing window.
    clock += 20;
    child.live.phase = 'working';
    child.live.turnStartedAt = clock;
    child.lastTurn = { at: clock + 100, reply: 'Direct user follow-up answer' };
    coordinator.onChildSessionUpdate(m1!.childSessionId);

    // m1 keeps ONLY its own answer!
    expect(coordinator.listMentions('parent-1')[0]!.replyText).toBe('Mention answer only');

    // Also verify dismiss of a running mention does NOT interrupt if child's active turnStartedAt belongs to another turn.
    child.live.phase = 'idle';
    clock += 1_000;
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex turn with mismatch' });
    const t2Start = clock + 10;
    child.live.turnStartedAt = t2Start;
    coordinator.onChildTurnStarted(m1!.childSessionId, { turnStartedAt: t2Start });
    // Simulate a different active turnStartedAt on child.
    child.live.turnStartedAt = t2Start + 999;
    await coordinator.dismissMention('parent-1', m2!.id, 'human');
    expect(child.interrupted).toBe(0);
  });

  it('P1 #5: uncertain delivery (beforeWrite: false) NEVER spawns a duplicate fresh child; proven pre-write falls back cleanly', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_300_000_000;
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child1 = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child1.live.phase = 'idle';
    child1.lastTurn = { at: clock, reply: 'Done 1' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Done 1' });

    // Simulate uncertain delivery failure (`beforeWrite: false`): MUST NOT spawn a second child!
    child1.sendFailWith = new DriveError(502, 'Socket closed after write', { beforeWrite: false });
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex uncertain turn 2' }),
    ).rejects.toMatchObject({ status: 502 });
    expect(fake.startedCalls).toHaveLength(1); // Zero duplicate child spawned!

    // Simulate actionable non-busy 409 from driver: MUST preserve original driver error message!
    child1.sendFailWith = new DriveError(409, 'Checkout lock held by git revert', { beforeWrite: true });
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex non-busy 409' }),
    ).rejects.toMatchObject({ status: 409, message: 'Checkout lock held by git revert' });
    expect(fake.startedCalls).toHaveLength(1);

    // Simulate proven pre-write failure (e.g. broken runner 500 with beforeWrite: true): cleanly spawns fresh child!
    child1.sendFailWith = new DriveError(500, 'Runner failed before write', { beforeWrite: true });
    const recovered = await coordinator.createMentions('parent-1', { text: '@Codex fresh fallback' });
    expect(recovered.mentions[0]!.childSessionId).not.toBe(m1!.childSessionId);
    expect(fake.startedCalls).toHaveLength(2);
  });

  it('P1 #6 & P2 #13: partial multi-target failure recovers cleanly on retry with same clientId and enforces strict canonical sig', async () => {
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

    // Force Gemini to fail on attempt 1 while Codex succeeds.
    fake.failStartForBackend.set('antigravity', new DriveError(412, 'Antigravity auth expired'));
    await expect(
      coordinator.createMentions('parent-1', {
        text: '@Codex @Gemini compare these',
        clientId: 'dual-cid-1',
      }),
    ).rejects.toMatchObject({ status: 412 });

    // Codex was created once; Gemini was not.
    expect(coordinator.listMentions('parent-1')).toHaveLength(1);
    expect(coordinator.listMentions('parent-1')[0]!.handle).toBe('@Codex');

    // Conflicting retry with same clientId (`fresh: true`) MUST return 409!
    await expect(
      coordinator.createMentions('parent-1', {
        text: '@Codex @Gemini compare these',
        clientId: 'dual-cid-1',
        fresh: true,
      }),
    ).rejects.toMatchObject({ status: 409 });

    // Retry with exact same clientId launches ONLY Gemini and does NOT duplicate Codex!
    const retry = await coordinator.createMentions('parent-1', {
      text: '@Codex @Gemini compare these',
      clientId: 'dual-cid-1',
    });
    expect(retry.replayed).toBe(false);
    expect(retry.mentions.map((m) => m.handle)).toEqual(['@Codex', '@Gemini']);
    expect(fake.startedCalls.filter((c) => c.backend === 'codex')).toHaveLength(1);

    // Third retry replays both idempotently (replayed: true).
    const replay = await coordinator.createMentions('parent-1', {
      text: '@Codex @Gemini compare these',
      clientId: 'dual-cid-1',
    });
    expect(replay.replayed).toBe(true);
    expect(replay.mentions).toHaveLength(2);

    // Invalid/overlong clientId is rejected with 400 (never silently truncated).
    await expect(
      coordinator.createMentions('parent-1', {
        text: '@Codex bad cid',
        clientId: 'x'.repeat(200),
      }),
    ).rejects.toMatchObject({ status: 400 });
  });

  it('P1 #7: concurrent first mentions reserve sticky key (no duplicate children) and post-resolution dedupes @Codex @Astra', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      // Default-only Codex catalog so @Astra falls back to default Codex model!
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
    });
    openCoords.push(coordinator);

    // Post-resolution dedupe: `@Codex @Astra` when Astra resolves to default Codex launches only ONE target.
    const deduped = await coordinator.createMentions('parent-1', { text: '@Codex @Astra check' });
    expect(deduped.mentions).toHaveLength(1);
    expect(fake.startedCalls).toHaveLength(1);

    // Concurrent first mentions on a brand-new backend (`@Gemini`): second gets 409, never spawns 2 children!
    let releaseStart!: () => void;
    const gate = new Promise<void>((r) => {
      releaseStart = r;
    });
    fake.setStartHook(async (req) => {
      if (req.backend === 'antigravity') await gate;
    });

    const p1 = coordinator.createMentions('parent-1', { text: '@Gemini race 1' });
    // Yield once so p1 reaches driver.start() with its sticky reservation held.
    await Promise.resolve();
    await Promise.resolve();
    const p2 = coordinator.createMentions('parent-1', { text: '@Gemini race 2' });
    await expect(p2).rejects.toMatchObject({ status: 409 });
    releaseStart();
    await p1;
    expect(fake.startedCalls.filter((c) => c.backend === 'antigravity')).toHaveLength(1);
  });

  it('P1 #8: screens .envrc/.npmrc/.pypirc/.netrc/credentials* and redacts inline secrets in diff additions, deletions, and context lines', () => {
    expect(isSensitiveMentionFile({ path: '.envrc' })).toBe(true);
    expect(isSensitiveMentionFile({ path: '.npmrc' })).toBe(true);
    expect(isSensitiveMentionFile({ path: '.pypirc' })).toBe(true);
    expect(isSensitiveMentionFile({ path: '.netrc' })).toBe(true);
    expect(isSensitiveMentionFile({ path: 'config/gcp-credentials.json' })).toBe(true);
    expect(isSensitiveMentionFile({ path: 'safe.txt', oldPath: '.npmrc' })).toBe(true);

    const redacted = redactDiffLines(
      [
        ' const header = "Authorization: Bearer super_secret_token_1234567890";',
        '-const API_KEY = "old-secret-value-999";',
        '+const PASSWORD = "new-password-abc";',
        '+-----BEGIN RSA PRIVATE KEY-----',
        '+MIIEowIBAAKCAQEAtmpkeybodyline1',
        '+MIIEowIBAAKCAQEAtmpkeybodyline2',
        '+-----END RSA PRIVATE KEY-----',
        '+const safe = 42;',
      ],
      'BOUNDARY',
    );
    const joined = redacted.join('\n');
    expect(joined).not.toContain('super_secret_token_1234567890');
    expect(joined).not.toContain('old-secret-value-999');
    expect(joined).not.toContain('new-password-abc');
    expect(joined).not.toContain('MIIEowIBAAKCAQEAtmpkeybodyline1');
    expect(joined).toContain('[redacted private key]');
    expect(joined).toContain('+const safe = 42;');
  });

  it('P1 #9 & P2 #15: forwardMention aborts on concurrent dismiss/archive via assertBeforeWrite and retries lost delivery', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    const parent = fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex check' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    child.live.phase = 'idle';
    child.lastTurn = { at: Date.now() + 10, reply: 'Verified safe.' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: Date.now() + 10, reply: 'Verified safe.' });

    // P1 #9: Concurrent dismiss fires right before socket write -> assertBeforeWrite blocks delivery!
    parent.onBeforeSend = async () => {
      await coordinator.dismissMention('parent-1', m1!.id, 'human');
    };
    await expect(coordinator.forwardMention('parent-1', m1!.id)).rejects.toMatchObject({ status: 409 });
    expect(parent.sent).toHaveLength(0);

    // P2 #15: Lost delivery retries with bumped server-owned delivery ID, and conflicting clientId gets 409!
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex check 2' });
    child.live.phase = 'idle';
    child.lastTurn = { at: Date.now() + 50, reply: 'Second verified reply.' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: Date.now() + 50, reply: 'Second verified reply.' });

    const fwd1 = await coordinator.forwardMention('parent-1', m2!.id, { clientId: 'fwd-cid-a' });
    expect(fwd1.delivered).toBe(true);
    const firstDeliveryId = parent.sent[0]!.clientId!;
    expect(firstDeliveryId).toBe(`mention-fwd:parent-1:${m2!.id}`);

    // Conflicting clientId rejected with 409.
    await expect(
      coordinator.forwardMention('parent-1', m2!.id, { clientId: 'fwd-cid-other' }),
    ).rejects.toMatchObject({ status: 409 });

    // Simulate lost delivery: retrying with same clientId bumps delivery attempt and re-delivers!
    parent.lostCids.add(firstDeliveryId);
    parent.live.phase = 'idle';
    const fwdRetry = await coordinator.forwardMention('parent-1', m2!.id, { clientId: 'fwd-cid-a' });
    expect(fwdRetry.delivered).toBe(true);
    expect(parent.sent).toHaveLength(2);
    expect(parent.sent[1]!.clientId).toBe(`mention-fwd:parent-1:${m2!.id}:a1`);
  });

  it('P2 #11, #12, #16, #19, #20: unconsumed watermark on failed turn, live cwd/model drift revalidation, profile isolation, monotonic web merge, and parent delete cleanup', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    const parent = fake.addSession('parent-1', {
      backend: 'claude',
      profile: 'work',
      cwd: '/tmp/repo-main',
      phase: 'idle',
    });

    let clock = 1_700_400_000_000;
    const entries: Entry[] = [
      // Equal timestamps to verify entry-id cursor handles equal timestamps cleanly!
      { id: 'e1', kind: 'user', text: 'Turn 1 prompt', images: 0, ts: '2026-01-01T12:00:00.000Z' },
      { id: 'e2', kind: 'assistant', text: 'Turn 1 reply', ts: '2026-01-01T12:00:00.000Z' },
    ];

    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries, isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }, { value: 'opus', label: 'Opus' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    // P2 #16: Parent's Claude profile (`work`) is NOT leaked onto cross-backend `@Codex`,
    // while same-backend `@Opus` DOES inherit `work`.
    const { mentions: [mCodex, mOpus] } = await coordinator.createMentions('parent-1', {
      text: '@Codex @Opus check profile inheritance',
      profile: 'work',
    });
    expect(mCodex!.profile).toBeUndefined();
    expect(mOpus!.profile).toBe('work');

    const codexChild = fake.sessions.get(mCodex!.childSessionId)!;
    // Complete turn 1 on Codex.
    clock += 500;
    codexChild.live.phase = 'idle';
    codexChild.lastTurn = { at: clock, reply: 'Codex 1' };
    coordinator.onChildTurnEnded(mCodex!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Codex 1' });

    // Add Turn 2 with the EXACT SAME timestamp as Turn 1 (tests entry-id cursor!).
    entries.push({ id: 'e3', kind: 'user', text: 'Turn 2 same-ms prompt', images: 0, ts: '2026-01-01T12:00:00.000Z' });

    // P2 #11: Mention 2 FAILS -> must NOT advance consumed watermark!
    clock += 500;
    const { mentions: [mFail] } = await coordinator.createMentions('parent-1', { text: '@Codex will fail' });
    expect(codexChild.sent[1]!.text).toContain('Turn 2 same-ms prompt');
    expect(codexChild.sent[1]!.text).not.toContain('Turn 1 prompt');
    codexChild.live.phase = 'idle';
    codexChild.live.error = 'Transient failure';
    coordinator.onChildTurnEnded(mCodex!.childSessionId, { phase: 'idle', error: 'Transient failure' });
    expect(coordinator.listMentions('parent-1').find((x) => x.id === mFail!.id)?.status).toBe('failed');

    // Mention 3 after failed Mention 2 MUST STILL include `Turn 2 same-ms prompt` (because failed Mention 2 never consumed it)!
    codexChild.live.error = undefined;
    entries.push({ id: 'e4', kind: 'assistant', text: 'Turn 2 reply', ts: '2026-01-01T12:00:00.000Z' });
    clock += 500;
    await coordinator.createMentions('parent-1', { text: '@Codex retry after fail' });
    expect(codexChild.sent[2]!.text).toContain('Turn 2 same-ms prompt');
    expect(codexChild.sent[2]!.text).toContain('Turn 2 reply');
    codexChild.live.phase = 'idle';
    codexChild.lastTurn = { at: clock + 100, reply: 'Codex 3' };
    coordinator.onChildTurnEnded(mCodex!.childSessionId, { phase: 'idle', lastTurnAt: clock + 100, reply: 'Codex 3' });

    // P2 #12: Parent adopts a worktree (`cwd` changes) -> MUST NOT reuse stale child in old cwd!
    parent.meta.cwd = '/tmp/repo-worktree-2';
    clock += 500;
    const { mentions: [mDrifted] } = await coordinator.createMentions('parent-1', { text: '@Codex in new worktree' });
    expect(mDrifted!.childSessionId).not.toBe(mCodex!.childSessionId);
    expect(mDrifted!.reusedSession).toBeUndefined();

    // P2 #19: Monotonic web merge never regresses completed card back to running on delayed POST response.
    const completedCard = {
      ...mCodex!,
      status: 'completed' as const,
      replyText: 'Final',
      forwardedAt: 12345,
      updatedAt: 200,
    };
    const delayedRunning = {
      ...mCodex!,
      status: 'running' as const,
      replyText: undefined,
      forwardedAt: undefined,
      updatedAt: 100,
    };
    const merged = mergeMentionMonotonic(completedCard, delayedRunning);
    expect(merged.status).toBe('completed');
    expect(merged.replyText).toBe('Final');
    expect(merged.forwardedAt).toBe(12345);

    // P2 #20: Deleting parent cleans up DB rows and rejects subsequent mutations with 404.
    coordinator.deleteForSession('parent-1');
    expect(coordinator.listMentions('parent-1', { includeDismissed: true })).toEqual([]);
    fake.sessions.delete('parent-1');
    await expect(coordinator.dismissMention('parent-1', mCodex!.id)).rejects.toMatchObject({ status: 404 });
    await expect(coordinator.forwardMention('parent-1', mCodex!.id)).rejects.toMatchObject({ status: 404 });
  });
});

describe('Pass-2 Blind Audit Regressions (All 7 P1s & P2-2..P2-6)', () => {
  it('P1-1: mid-turn reply mutation WITHOUT lastTurnAt advancing NEVER marks mention completed', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_500_000_000;
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Turn 1 done' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Turn 1 done' });

    // Turn 2 starts: reducer mutates `reply` mid-turn WITHOUT advancing `lastTurnAt` (`at` stays equal to baseline!),
    // then child exits abnormally before turn 2 finishes.
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 2 partial' });
    child.lastTurn = { at: clock, reply: 'Mid-turn partial text before crash' };
    child.live.phase = 'exited';
    coordinator.onChildSessionUpdate(m1!.childSessionId);

    const settled = coordinator.listMentions('parent-1').find((x) => x.id === m2!.id)!;
    expect(settled.status).toBe('failed');
  });

  it('P1-2: fast synchronous interruption during dispatch and lastTurnInterrupted ALWAYS settle as failed', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_510_000_000;
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Turn 1 ok' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Turn 1 ok' });

    // Simulate synchronous `turn-interrupted` firing DURING `driver.send()` before DB row insert!
    child.onAfterSend = () => {
      coordinator.onChildTurnInterrupted(m1!.childSessionId);
      child.live.phase = 'idle';
    };
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex fast interrupt' });
    expect(m2!.status).toBe('failed');

    // Simulate `lastTurn().interrupted === true` (even when live `isTurnInterrupted` was cleared on result)!
    clock += 500;
    const { mentions: [m3] } = await coordinator.createMentions('parent-1', { text: '@Codex lastTurnInterrupted' });
    clock += 200;
    child.isTurnInterruptedFlag = false;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Truncated interrupted output', interrupted: true };
    coordinator.onChildSessionUpdate(m1!.childSessionId);
    expect(coordinator.listMentions('parent-1').find((x) => x.id === m3!.id)?.status).toBe('failed');
  });

  it('P1-3: retrying uncertain delivery reconciles against original child and original baseline', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_520_000_000;
    let childEntries: Entry[] = [];
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async (sid) => ({
        title: sid,
        entries: sid === 'parent-1' ? [] : childEntries,
        isArchived: () => false,
      }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Turn 1 answer' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Turn 1 answer' });

    // Turn 2 fails with uncertain delivery (`beforeWrite: false`), AND the runner actually processed & finished it!
    child.sendFailWith = new DriveError(502, 'Disconnect after write', { beforeWrite: false });
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex turn 2 uncertain', clientId: 'uncertain-cid-1' }),
    ).rejects.toMatchObject({ status: 502 });

    // Original turn 2 completes on child AND driver confirms delivery (`read`) + matching transcript entry BEFORE retry.
    const reqRow = db.sql
      .prepare('SELECT targets_json FROM inline_mention_requests WHERE client_id = ?')
      .get('uncertain-cid-1') as { targets_json: string };
    const boundary = (JSON.parse(reqRow.targets_json) as Array<{ uncertainBoundary?: string }>)[0]!.uncertainBoundary!;
    childEntries = [
      { id: 'c-u2', kind: 'user', text: `<<<${boundary}>>>\nturn 2 uncertain`, images: 0 },
      { id: 'c-a2', kind: 'assistant', text: 'Original turn 2 reply' },
    ];
    clock += 500;
    child.sent.push({ text: 'delivered-before-disconnect', clientId: 'mnt:parent-1:uncertain-cid-1:codex' });
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Original turn 2 reply' };

    // Retrying with same `clientId` reconciles against original baseline and IMMEDIATELY settles with turn 2's reply!
    const retry = await coordinator.createMentions('parent-1', {
      text: '@Codex turn 2 uncertain',
      clientId: 'uncertain-cid-1',
    });
    expect(retry.mentions).toHaveLength(1);
    expect(retry.mentions[0]!.childSessionId).toBe(m1!.childSessionId);
    expect(retry.mentions[0]!.status).toBe('completed');
    expect(retry.mentions[0]!.replyText).toBe('Original turn 2 reply');
    expect(fake.startedCalls).toHaveLength(1); // Never spawned a duplicate child!
  });

  it('P1-4: startedBy(deliveryCid) with undelivered prompt re-dispatches prompt cleanly', async () => {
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

    // Pre-create an idle child session registered under the exact deliveryCid, but with NO prompt sent (`delivery === 'unknown'`).
    const deliveryCid = 'mnt:parent-1:recover-cid-1:codex';
    const orphanChild = fake.addSession('orphan-child', {
      backend: 'codex',
      reviewOf: 'parent-1',
      phase: 'idle',
    });
    orphanChild.meta.clientId = deliveryCid;

    const res = await coordinator.createMentions('parent-1', {
      text: '@Codex recover undelivered prompt',
      clientId: 'recover-cid-1',
    });
    expect(res.mentions[0]!.childSessionId).toBe('orphan-child');
    expect(orphanChild.sent).toHaveLength(1);
    expect(orphanChild.sent[0]!.text).toContain('recover undelivered prompt');
  });

  it('P1-5: redacts YAML-indented multiline private key blocks across diff hunks', () => {
    const redacted = redactDiffLines(
      [
        ' tls:',
        '+  key: |',
        '+    -----BEGIN RSA PRIVATE KEY-----',
        '+    MIIEowIBAAKCAQEAindentedline1',
        '+    MIIEowIBAAKCAQEAindentedline2',
        '+    -----END RSA PRIVATE KEY-----',
        '+  cert: public.crt',
      ],
      'BOUNDARY',
    ).join('\n');
    expect(redacted).not.toContain('MIIEowIBAAKCAQEAindentedline1');
    expect(redacted).not.toContain('MIIEowIBAAKCAQEAindentedline2');
    expect(redacted).toContain('+[redacted private key]');
    expect(redacted).toContain('+  cert: public.crt');
  });

  it('P1-6: mixed-backend @Codex @Opus on work-profile Claude parent inherits work for @Opus and default for @Codex even when req.profile is omitted', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-work', { backend: 'claude', profile: 'work', phase: 'idle' });
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }, { value: 'opus', label: 'Opus' }],
    });
    openCoords.push(coordinator);

    const res = await coordinator.createMentions('parent-work', {
      text: '@Codex @Opus check mixed profile inheritance',
    });
    const codexMention = res.mentions.find((m) => m.handle === '@Codex')!;
    const opusMention = res.mentions.find((m) => m.handle === '@Opus')!;
    expect(codexMention.profile).toBeUndefined();
    expect(opusMention.profile).toBe('work');
  });

  it('P2-2, P2-3, P2-4: assertBeforeWrite catches sticky child drift, concurrent parent delete leaves no orphan, and lost forward delivery does not stamp forwardedAt', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    const parent = fake.addSession('parent-1', { backend: 'claude', cwd: '/tmp/repo-a', phase: 'idle' });
    let clock = 1_700_530_000_000;
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Answer 1' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Answer 1' });

    // P2-2: Sticky child's model mutates right before socket write -> assertBeforeWrite triggers fresh spawn!
    child.onBeforeSend = () => {
      child.meta.settings = { permissionMode: 'plan', model: 'some-other-model' };
    };
    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex drift before write' });
    expect(m2!.childSessionId).not.toBe(m1!.childSessionId);

    // P2-4: forwardMention whose delivery immediately reports `lost` MUST throw 409 and NOT stamp `forwardedAt`!
    parent.onAfterSend = () => {
      const lastCid = parent.sent[parent.sent.length - 1]?.clientId;
      if (lastCid) parent.lostCids.add(lastCid);
    };
    await expect(coordinator.forwardMention('parent-1', m1!.id)).rejects.toMatchObject({
      status: 409,
      code: 'forward_lost',
    });
    expect(coordinator.listMentions('parent-1').find((x) => x.id === m1!.id)?.forwardedAt).toBeUndefined();

    // P2-3: Parent deleted concurrently during child start leaves ZERO orphan row!
    const parent2 = fake.addSession('parent-del', { backend: 'claude', phase: 'idle' });
    fake.setStartHook(() => {
      fake.sessions.delete(parent2.meta.id);
    });
    await expect(
      coordinator.createMentions('parent-del', { text: '@Codex deleted parent race' }),
    ).rejects.toMatchObject({ status: 404 });
    expect(coordinator.listMentions('parent-del', { includeDismissed: true })).toEqual([]);
  });

  it('P2-5 & P2-6: SessionMentionsStore guards GET vs mutation generations and rolls back tombstone on failed dismiss', async () => {
    const origFetch = globalThis.fetch;
    try {
      const m1 = {
        id: 'mnt_1111111111111111',
        parentSessionId: 'p1',
        childSessionId: 'c1',
        handle: '@Codex',
        backend: 'codex' as const,
        prompt: 'q1',
        rawInput: '@Codex q1',
        status: 'completed' as const,
        replyText: 'r1',
        createdAt: 100,
        updatedAt: 200,
      };
      const m2 = {
        ...m1,
        id: 'mnt_2222222222222222',
        prompt: 'q2',
        rawInput: '@Codex q2',
        createdAt: 300,
        updatedAt: 300,
      };

      let resolveSlowGet!: (val: Response) => void;
      const slowGetPromise = new Promise<Response>((r) => {
        resolveSlowGet = r;
      });
      let fetchMode: 'slow-get' | 'fail-dismiss' | 'get-both' = 'slow-get';

      globalThis.fetch = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        if (init?.method === 'POST' && url.endsWith('/mentions')) {
          return new Response(JSON.stringify({ mentions: [m2] }), { status: 201 });
        }
        if (init?.method === 'POST' && url.endsWith('/dismiss')) {
          if (fetchMode === 'fail-dismiss') {
            return new Response(JSON.stringify({ error: 'Server busy' }), { status: 500 });
          }
          return new Response(JSON.stringify({ mention: { ...m1, status: 'dismissed', dismissedAt: 400 } }), {
            status: 200,
          });
        }
        if (fetchMode === 'slow-get') {
          return slowGetPromise;
        }
        return new Response(JSON.stringify({ mentions: [m1, m2] }), { status: 200 });
      }) as unknown as typeof fetch;

      const store = new SessionMentionsStore('p1');
      // Start an older GET that will return only [m1].
      const getPromise = store.refresh();
      // While GET is in flight, submit m2!
      await store.submit('@Codex q2', { clientId: 'c-2' });
      expect(store.store.get().mentions.map((x) => x.id)).toEqual([m2.id]);

      // Now older GET finishes with only [m1] -> P2-5: MUST NOT drop newly submitted m2!
      resolveSlowGet(new Response(JSON.stringify({ mentions: [m1] }), { status: 200 }));
      await getPromise;
      expect(store.store.get().mentions.map((x) => x.id)).toEqual([m1.id, m2.id]);

      // P2-6: Failed dismiss MUST roll back its local tombstone so refresh still shows m1!
      fetchMode = 'fail-dismiss';
      await expect(store.dismiss(m1.id)).rejects.toThrow();
      fetchMode = 'get-both';
      await store.refresh();
      expect(store.store.get().mentions.map((x) => x.id)).toEqual([m1.id, m2.id]);
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});

describe('Pass-3 Surgical Edge-Case Regressions (P1-2, P1-3, P1-4, P1-5, P2-6)', () => {
  it('P1-2: catch-up turn-ended arriving BEFORE writeApproved does NOT complete the new mention with an unrelated reply', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_600_000_000;
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Turn 1 answer' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Turn 1 answer' });

    // During turn 2 send, BEFORE assertBeforeWrite approves our write, an unrelated catch-up turn ends on child!
    child.onBeforeSend = () => {
      clock += 100;
      child.lastTurn = { at: clock, reply: 'Unrelated catch-up reply' };
      coordinator.onChildTurnEnded(m1!.childSessionId, {
        phase: 'idle',
        lastTurnAt: clock,
        reply: 'Unrelated catch-up reply',
      });
    };

    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 2 real' });
    // MUST stay running (NOT falsely completed with 'Unrelated catch-up reply')!
    expect(m2!.status).toBe('running');
    expect(m2!.replyText).toBeUndefined();
  });

  it('P1-3: uncertain recovery preserves original attempt context cursor AND refuses to bind an unrelated turn when delivery is unknown', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_610_000_000;
    const entries: Entry[] = [
      { id: 'e1', kind: 'user', text: 'Parent turn 1', images: 0, ts: '2026-01-01T10:00:00.000Z' },
    ];
    let childEntries: Entry[] = [];
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async (sid) => ({
        title: sid,
        entries: sid === 'parent-1' ? entries : childEntries,
        isArchived: () => false,
      }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    // Turn 1 completes.
    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'T1' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'T1' });

    // Add e2 BEFORE attempt 1 of turn 2 (uncertain failure).
    entries.push({ id: 'e2', kind: 'user', text: 'Parent turn 2 before attempt 1', images: 0, ts: '2026-01-01T10:01:00.000Z' });
    child.sendFailWith = new DriveError(502, 'Socket drop', { beforeWrite: false });
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex turn 2', clientId: 'p13-cursor-cid' }),
    ).rejects.toMatchObject({ status: 502 });

    // Now parent gets e3 AFTER attempt 1 failed, BEFORE retry!
    entries.push({ id: 'e3', kind: 'user', text: 'Parent turn 3 added during retry window', images: 0, ts: '2026-01-01T10:02:00.000Z' });
    // Delivery of attempt 1 IS confirmed (`read`) and verified in the child transcript!
    const cursorReqRow = db.sql
      .prepare('SELECT targets_json FROM inline_mention_requests WHERE client_id = ?')
      .get('p13-cursor-cid') as { targets_json: string };
    const cursorBoundary = (JSON.parse(cursorReqRow.targets_json) as Array<{ uncertainBoundary?: string }>)[0]!.uncertainBoundary!;
    childEntries = [
      { id: 'c-u2', kind: 'user', text: `<<<${cursorBoundary}>>>\nturn 2`, images: 0 },
      { id: 'c-a2', kind: 'assistant', text: 'T2 recovered' },
    ];
    clock += 500;
    child.sent.push({ text: 'attempt-1-prompt', clientId: 'mnt:parent-1:p13-cursor-cid:codex' });
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'T2 recovered' };

    const rec = await coordinator.createMentions('parent-1', { text: '@Codex turn 2', clientId: 'p13-cursor-cid' });
    expect(rec.mentions[0]!.status).toBe('completed');
    expect(rec.mentions[0]!.replyText).toBe('T2 recovered');

    // Turn 3 MUST still include `e3` (because recovered Turn 2 consumed ONLY up to `e2`, never `e3`)!
    clock += 500;
    await coordinator.createMentions('parent-1', { text: '@Codex turn 3 checks e3' });
    const turn3Prompt = child.sent[child.sent.length - 1]!.text;
    expect(turn3Prompt).toContain('Parent turn 3 added during retry window');
    expect(turn3Prompt).not.toContain('Parent turn 2 before attempt 1');

    // Now settle Turn 3, then test case (b): uncertain failure where delivery stays `'unknown'`
    // while an UNRELATED user turn advances `lastTurn` on the child!
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'T3' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'T3' });

    child.sendFailWith = new DriveError(502, 'Socket drop before delivery', { beforeWrite: false });
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex turn 4 unknown', clientId: 'p13-unknown-cid' }),
    ).rejects.toMatchObject({ status: 502 });

    // An unrelated direct user turn completes on `child` while our `deliveryCid` remains `'unknown'`.
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'UNRELATED DIRECT TURN REPLY' };

    // Retrying with same `clientId` MUST NOT bind 'UNRELATED DIRECT TURN REPLY' — must re-dispatch cleanly!
    const retry4 = await coordinator.createMentions('parent-1', {
      text: '@Codex turn 4 unknown',
      clientId: 'p13-unknown-cid',
    });
    expect(retry4.mentions[0]!.status).toBe('running');
    expect(retry4.mentions[0]!.replyText).toBeUndefined();
    expect(child.sent[child.sent.length - 1]!.clientId).toBe('mnt:parent-1:p13-unknown-cid:codex:r1');
  });

  it('P1-4: startedBy(deliveryCid) with child in starting state and unknown delivery re-dispatches and persists retry delivery ID', async () => {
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

    const origCid = 'mnt:parent-1:p14-starting-cid:codex';
    const startingChild = fake.addSession('starting-child', {
      backend: 'codex',
      reviewOf: 'parent-1',
      phase: 'starting',
    });
    startingChild.meta.clientId = origCid;
    // Note: `startingChild.sent` is empty (`delivery === 'unknown'`), and `startingChild.live.phase === 'starting'`.
    // Simulate driver transitioning child to idle right before our retry send so idleOnly allows dispatch,
    // OR test with `phase: 'starting'` only blocking if driver rejects — first verify `promptReached` is false!
    startingChild.live.phase = 'starting';
    // Even if `send` throws 409 because runner is still starting, it MUST attempt send (NOT silently skip!).
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex recover starting', clientId: 'p14-starting-cid' }),
    ).rejects.toMatchObject({ status: 409 });

    // Once runner finishes starting -> idle, retry dispatches with `:r1` and persists `:r1` on DB row!
    startingChild.live.phase = 'idle';
    const res = await coordinator.createMentions('parent-1', {
      text: '@Codex recover starting',
      clientId: 'p14-starting-cid',
    });
    expect(res.mentions[0]!.childSessionId).toBe('starting-child');
    expect(startingChild.sent).toHaveLength(1);
    expect(startingChild.sent[0]!.clientId).toBe(`${origCid}:r1`);
    const persisted = db.sql
      .prepare('SELECT delivery_client_id FROM inline_mentions WHERE id = ?')
      .get(res.mentions[0]!.id) as { delivery_client_id: string };
    expect(persisted.delivery_client_id).toBe(`${origCid}:r1`);
  });

  it('P1-5: multi-hunk indented YAML private key redacts the entire file diff so hunk 2 continuation lines cannot leak', () => {
    const changes: Changes = {
      git: true,
      branch: 'main',
      files: [
        {
          path: 'deploy/tls.yaml',
          status: 'modified',
          added: 5,
          removed: 0,
          hunks: [
            {
              oldStart: 1,
              oldLines: 1,
              newStart: 1,
              newLines: 3,
              lines: [' tls:', '+  key: |', '+    -----BEGIN RSA PRIVATE KEY-----'],
            },
            {
              oldStart: 20,
              oldLines: 1,
              newStart: 22,
              newLines: 3,
              lines: ['+    MIIEowIBAAKCAQEAleakedHunk2Body', '+    -----END RSA PRIVATE KEY-----'],
            },
          ],
        },
      ],
    };

    const built = buildMentionPrompt({
      cwd: '/tmp/repo',
      question: 'Check deploy config',
      entries: [],
      changes,
    });
    expect(built.prompt).not.toContain('MIIEowIBAAKCAQEAleakedHunk2Body');
    expect(built.prompt).toContain('[redacted: private key content]');
  });

  it('P2-6: failed dismiss with an overlapping refresh() restores the snapshotted card cleanly', async () => {
    const origFetch = globalThis.fetch;
    try {
      const m1 = {
        id: 'mnt_aaaaaaaaaaaaaaaa',
        parentSessionId: 'p1',
        childSessionId: 'c1',
        handle: '@Codex',
        backend: 'codex' as const,
        prompt: 'q1',
        rawInput: '@Codex q1',
        status: 'completed' as const,
        replyText: 'r1',
        createdAt: 100,
        updatedAt: 200,
      };

      let rejectDismiss!: (err: Error) => void;
      const dismissPending = new Promise<Response>((_res, rej) => {
        rejectDismiss = rej;
      });

      globalThis.fetch = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input);
        if (init?.method === 'POST' && url.endsWith('/dismiss')) {
          return dismissPending;
        }
        return new Response(JSON.stringify({ mentions: [m1] }), { status: 200 });
      }) as unknown as typeof fetch;

      const store = new SessionMentionsStore('p1');
      await store.refresh();
      expect(store.store.get().mentions.map((x) => x.id)).toEqual([m1.id]);

      // Start dismiss (sets local tombstone), then run an overlapping refresh() which hides m1!
      const dismissPromise = store.dismiss(m1.id);
      await store.refresh();
      expect(store.store.get().mentions).toEqual([]);

      // Now dismiss FAILS -> rollback MUST restore m1 immediately!
      rejectDismiss(new Error('Network timeout'));
      await expect(dismissPromise).rejects.toThrow('Network timeout');
      expect(store.store.get().mentions.map((x) => x.id)).toEqual([m1.id]);
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});

describe('Pass-4 Final Surgical Regressions (P1-2 onWritten, P1-3 transcript match, P1-4 strict delivery)', () => {
  it('P1-2: stale runner exit during replaceRunnerIfStale (after assertBeforeWrite, before onWritten) does NOT fail the new mention', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_700_000_000;
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Turn 1 answer' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Turn 1 answer' });

    // Simulate old runner exiting with error AFTER assertBeforeWrite ran (during replaceRunnerIfStale)
    // and BEFORE onWritten commits our prompt to the fresh runner!
    child.onDuringPrep = () => {
      coordinator.onChildTurnEnded(m1!.childSessionId, {
        phase: 'exited',
        error: 'Old runner stopped for replacement',
      });
    };

    const { mentions: [m2] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 2 after runner swap' });
    // Mention MUST remain `running` (the pre-write runner swap exit was ignored)!
    expect(m2!.status).toBe('running');
    expect(m2!.error).toBeUndefined();
  });

  it('P1-3: uncertain delivery recovery matches OUR prompt in child transcript and NEVER returns a later unrelated direct turn reply', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_710_000_000;
    let childEntries: Entry[] = [];

    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async (sid) => ({
        title: sid,
        entries: sid === 'parent-1' ? [] : childEntries,
        isArchived: () => false,
      }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Turn 1 answer' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Turn 1 answer' });

    // Attempt 1 of Turn 2 fails with uncertain delivery (`beforeWrite: false`), persisting `uncertainBoundary`.
    child.sendFailWith = new DriveError(502, 'Disconnect after write', { beforeWrite: false });
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex check memory leak', clientId: 'p13-transcript-cid' }),
    ).rejects.toMatchObject({ status: 502 });

    // Extract the exact persisted `uncertainBoundary` to simulate the child's actual transcript:
    // 1) Our mention prompt + its real answer
    // 2) Followed by a LATER direct user turn + unrelated reply now sitting in `driver.lastTurn`!
    const reqRow = db.sql
      .prepare('SELECT targets_json FROM inline_mention_requests WHERE client_id = ?')
      .get('p13-transcript-cid') as { targets_json: string };
    const savedBoundary = (JSON.parse(reqRow.targets_json) as Array<{ uncertainBoundary?: string }>)[0]!.uncertainBoundary!;
    expect(savedBoundary).toMatch(/^SUPERSPACE_MENTION_CTX_[a-f0-9]{12}$/);

    child.sent.push({ text: 'attempt-1', clientId: 'mnt:parent-1:p13-transcript-cid:codex' });
    childEntries = [
      { id: 'c-u1', kind: 'user', text: `<<<${savedBoundary}>>>\ncheck memory leak`, images: 0 },
      { id: 'c-a1', kind: 'assistant', text: 'REAL MENTION REPLY FOR MEMORY LEAK' },
      { id: 'c-u2', kind: 'user', text: 'Direct unrelated follow-up by user in child thread', images: 0 },
      { id: 'c-a2', kind: 'assistant', text: 'UNRELATED LATER TURN REPLY' },
    ];
    clock += 1_000;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'UNRELATED LATER TURN REPLY' };

    // Retrying with same clientId MUST return ONLY 'REAL MENTION REPLY FOR MEMORY LEAK', never 'UNRELATED LATER TURN REPLY'!
    const recovered = await coordinator.createMentions('parent-1', {
      text: '@Codex check memory leak',
      clientId: 'p13-transcript-cid',
    });
    expect(recovered.mentions[0]!.status).toBe('completed');
    expect(recovered.mentions[0]!.replyText).toBe('REAL MENTION REPLY FOR MEMORY LEAK');
  });

  it('P1-3b: uncertain delivery recovery when child is idle and transcript is empty/unavailable fails instead of adopting an unrelated lastTurn', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_715_000_000;

    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async (sid) => {
        if (sid === 'parent-1') return { title: sid, entries: [], isArchived: () => false };
        // Child transcript is empty / unavailable on disk!
        return { title: sid, entries: [], isArchived: () => false };
      },
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const { mentions: [m1] } = await coordinator.createMentions('parent-1', { text: '@Codex turn 1' });
    const child = fake.sessions.get(m1!.childSessionId)!;
    clock += 500;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'Turn 1 answer' };
    coordinator.onChildTurnEnded(m1!.childSessionId, { phase: 'idle', lastTurnAt: clock, reply: 'Turn 1 answer' });

    // Uncertain failure on turn 2.
    child.sendFailWith = new DriveError(502, 'Disconnect after write', { beforeWrite: false });
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex inspect race', clientId: 'p13-empty-transcript-cid' }),
    ).rejects.toMatchObject({ status: 502 });

    // Delivery is `'read'` and child is ALREADY idle with an unrelated `lastTurn`, while transcript is empty!
    child.sent.push({ text: 'attempt-1', clientId: 'mnt:parent-1:p13-empty-transcript-cid:codex' });
    clock += 1_000;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'UNVERIFIED UNRELATED REPLY' };

    const recovered = await coordinator.createMentions('parent-1', {
      text: '@Codex inspect race',
      clientId: 'p13-empty-transcript-cid',
    });
    expect(recovered.mentions[0]!.status).toBe('failed');
    expect(recovered.mentions[0]!.replyText).toBeUndefined();
    expect(recovered.mentions[0]!.error).toBe('Could not verify reply attribution after uncertain delivery');

    // Same guard for `'unread'` delivery when child is ALREADY idle with an unrelated `lastTurn`!
    child.sendFailWith = new DriveError(502, 'Disconnect after write', { beforeWrite: false });
    await expect(
      coordinator.createMentions('parent-1', { text: '@Codex inspect unread race', clientId: 'p13-unread-idle-cid' }),
    ).rejects.toMatchObject({ status: 502 });

    child.unreadCids.add('mnt:parent-1:p13-unread-idle-cid:codex');
    clock += 1_000;
    child.live.phase = 'idle';
    child.lastTurn = { at: clock, reply: 'UNVERIFIED UNRELATED REPLY ON UNREAD' };

    const recoveredUnread = await coordinator.createMentions('parent-1', {
      text: '@Codex inspect unread race',
      clientId: 'p13-unread-idle-cid',
    });
    expect(recoveredUnread.mentions[0]!.status).toBe('failed');
    expect(recoveredUnread.mentions[0]!.replyText).toBeUndefined();
    expect(recoveredUnread.mentions[0]!.error).toBe('Could not verify reply attribution after uncertain delivery');
  });

  it('P1-4: startedBy(deliveryCid) with unknown delivery AND a pre-existing unrelated turn ALWAYS re-dispatches with :r1 and does not steal the unrelated reply', async () => {
    const db = createTestDb();
    const fake = createFakeDriver();
    fake.addSession('parent-1', { backend: 'claude', phase: 'idle' });
    let clock = 1_700_720_000_000;
    const coordinator = new MentionCoordinator({
      driver: fake.driver,
      db,
      loadSource: async () => ({ title: 'P', entries: [], isArchived: () => false }),
      modelsForBackend: () => [{ value: 'default', label: 'Default' }],
      now: () => clock,
    });
    openCoords.push(coordinator);

    const origCid = 'mnt:parent-1:p14-unrelated-turn-cid:codex';
    const existingChild = fake.addSession('existing-child', {
      backend: 'codex',
      reviewOf: 'parent-1',
      phase: 'idle',
    });
    existingChild.meta.clientId = origCid;
    // Child already has an unrelated turn completed (`lastTurn.at !== undefined`), while `origCid` is `'unknown'`!
    existingChild.lastTurn = { at: clock, reply: 'PRE-EXISTING UNRELATED REPLY' };

    const res = await coordinator.createMentions('parent-1', {
      text: '@Codex my actual question',
      clientId: 'p14-unrelated-turn-cid',
    });
    // MUST have re-dispatched with `:r1` and stay `running` (NOT completed with 'PRE-EXISTING UNRELATED REPLY')!
    expect(existingChild.sent).toHaveLength(1);
    expect(existingChild.sent[0]!.clientId).toBe(`${origCid}:r1`);
    expect(res.mentions[0]!.status).toBe('running');
    expect(res.mentions[0]!.replyText).toBeUndefined();
    const persisted = db.sql
      .prepare('SELECT delivery_client_id FROM inline_mentions WHERE id = ?')
      .get(res.mentions[0]!.id) as { delivery_client_id: string };
    expect(persisted.delivery_client_id).toBe(`${origCid}:r1`);
  });
});
