// Tests for Milestone 5 Track C:
// - SQLite migration v7 (review_state, request_feedback, review_note)
// - Decision payload validation & presentFromAgent for decision + reviewable document
// - Human-authenticated reviewArtifact (approve / changes_requested / decide)
// - Host-owned deriveAttention (strict priority, untrusted text never hijacks attention)
// - Live deriveGlance (doing checklist priority, markdown/HTML/control stripping, 120-char cap)

import { afterEach, describe, expect, it } from 'vitest';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import type { ChecklistItem, DecisionPayload, LiveState, PendingRequest, SessionSummary } from '../shared/types.ts';
import { Db } from '../server/db.ts';
import { DEFAULT_SPACE_ID, Spaces, validateDecisionPayload } from '../server/spaces.ts';
import { deriveAttention, deriveGlance } from '../server/attention.ts';
import { TOOL_SPECS } from '../server/agentTools.ts';

const dirs: string[] = [];

function makeSpaces(): { dir: string; db: Db; spaces: Spaces } {
  const dir = mkdtempSync(join(tmpdir(), 'superspace-m5-c-'));
  dirs.push(dir);
  const db = Db.in(dir);
  return { dir, db, spaces: new Spaces(db) };
}

function fakeSession(id: string, extra: Partial<SessionSummary> = {}): SessionSummary {
  return {
    id,
    project: { key: 'superspace', name: 'superspace', path: '/Users/demo/superspace' },
    cwd: '/Users/demo/superspace',
    title: `Session ${id}`,
    lastActivity: Date.now(),
    size: 1024,
    status: 'idle',
    ...extra,
  };
}

function makeLive(extra: Partial<LiveState> = {}): LiveState {
  return {
    phase: 'idle',
    pending: [],
    settings: {},
    ...extra,
  };
}

function pendingReq(kind: PendingRequest['kind'], id = `req-${kind}`): PendingRequest {
  return {
    requestId: id,
    kind,
    toolName: kind === 'question' ? 'AskUserQuestion' : kind === 'plan' ? 'ExitPlanMode' : 'Bash',
    input: {},
    since: Date.now(),
  };
}

afterEach(() => {
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

describe('SQLite migration v7 & artifact review persistence', () => {
  it('upgrades cleanly from v6 and persists reviewState, requestFeedback, and reviewNote across restarts', () => {
    const dir = mkdtempSync(join(tmpdir(), 'superspace-v6-upgrade-'));
    dirs.push(dir);
    const dbFile = join(dir, 'superspace.db');

    // Construct a v6 database before migration v7 existed.
    const legacy = new DatabaseSync(dbFile);
    legacy.exec(`
      CREATE TABLE archived (session_id TEXT PRIMARY KEY, at INTEGER NOT NULL, by TEXT NOT NULL);
      CREATE TABLE spaces (id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
      CREATE TABLE artifacts (
        id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        title TEXT NOT NULL,
        session_id TEXT,
        content TEXT,
        revision INTEGER NOT NULL DEFAULT 1,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE placements (
        id TEXT PRIMARY KEY,
        space_id TEXT NOT NULL,
        artifact_id TEXT NOT NULL,
        x REAL NOT NULL,
        y REAL NOT NULL,
        w REAL NOT NULL,
        h REAL NOT NULL,
        z INTEGER NOT NULL DEFAULT 0,
        pinned INTEGER NOT NULL DEFAULT 0,
        collapsed INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL,
        UNIQUE (space_id, artifact_id)
      );
      CREATE TABLE space_edges (
        id TEXT PRIMARY KEY,
        space_id TEXT NOT NULL,
        from_id TEXT NOT NULL,
        to_id TEXT NOT NULL,
        relation TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        UNIQUE (space_id, from_id, to_id, relation)
      );
      CREATE TABLE space_dismissed (space_id TEXT NOT NULL, artifact_id TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (space_id, artifact_id));
      CREATE TABLE artifact_calls (
        call_key TEXT PRIMARY KEY,
        caller TEXT NOT NULL,
        space_id TEXT NOT NULL,
        artifact_id TEXT NOT NULL,
        bytes INTEGER NOT NULL,
        created_at INTEGER NOT NULL
      );
      INSERT INTO spaces (id, name, created_at, updated_at) VALUES ('main', 'Construct', 1, 1);
      INSERT INTO artifacts (id, kind, title, session_id, content, revision, created_at, updated_at)
        VALUES ('document:legacy1', 'document', 'Legacy Note', NULL, '# Hi', 1, 1, 1);
      INSERT INTO placements (id, space_id, artifact_id, x, y, w, h, z, pinned, collapsed, updated_at)
        VALUES ('p-legacy', 'main', 'document:legacy1', 0, 0, 460, 380, 1, 0, 0, 1);
      PRAGMA user_version = 6;
    `);
    legacy.close();

    const db1 = Db.in(dir);
    try {
      const ver = db1.sql.prepare('PRAGMA user_version').get() as { user_version: number };
      expect(ver.user_version).toBeGreaterThanOrEqual(8);

      const spaces1 = new Spaces(db1);
      const snap1 = spaces1.snapshot(DEFAULT_SPACE_ID, []);
      const legacyArt = snap1.artifacts.find((a) => a.id === 'document:legacy1');
      expect(legacyArt).toBeDefined();
      expect(legacyArt?.reviewState).toBeUndefined();
      expect(legacyArt?.requestFeedback).toBeUndefined();
      expect(legacyArt?.reviewNote).toBeUndefined();

      const presented = spaces1.presentFromAgent('s1', 'call-doc-1', {
        kind: 'document',
        title: 'Migration Plan',
        content: '# Plan\n\nStep 1: migrate.',
        requestFeedback: true,
      });
      spaces1.reviewArtifact(presented.id, { action: 'changes_requested', note: 'Add rollback step' });
    } finally {
      db1.close();
    }

    // Reopen database and confirm review fields persisted cleanly.
    const db2 = Db.in(dir);
    try {
      const spaces2 = new Spaces(db2);
      const snap2 = spaces2.snapshot(DEFAULT_SPACE_ID, []);
      const plan = snap2.artifacts.find((a) => a.title === 'Migration Plan');
      expect(plan).toBeDefined();
      expect(plan?.requestFeedback).toBe(true);
      expect(plan?.reviewState).toBe('changes_requested');
      expect(plan?.reviewNote).toBe('Add rollback step');
      expect(plan?.sessionId).toBe('s1');
      expect(plan?.revision).toBe(2);
    } finally {
      db2.close();
    }
  });
});

describe('validateDecisionPayload & presentFromAgent', () => {
  it('validates 2-option and 3-option decisions, generates opt-N ids, and strips pre-resolution fields', () => {
    const two = validateDecisionPayload({
      question: '  Choose cache backend?  ',
      reason: '  Affects cold start latency  ',
      options: [
        { label: 'SQLite WAL', description: 'Local-first, zero extra daemon', recommended: true },
        { id: 'in-mem', label: 'In-memory LRU' },
      ],
      selectedOptionId: 'in-mem',
      resolvedAt: 12345,
      resolvedBy: 'attacker',
    });
    expect(two).toEqual({
      question: 'Choose cache backend?',
      reason: 'Affects cold start latency',
      options: [
        { id: 'opt-1', label: 'SQLite WAL', description: 'Local-first, zero extra daemon', recommended: true },
        { id: 'in-mem', label: 'In-memory LRU' },
      ],
    });
    expect(two.selectedOptionId).toBeUndefined();
    expect(two.resolvedAt).toBeUndefined();
    expect(two.resolvedBy).toBeUndefined();

    const three = validateDecisionPayload({
      question: 'Pick rollout strategy',
      options: [{ label: 'Canary' }, { label: 'Blue/Green' }, { label: 'Direct' }],
    });
    expect(three.options.map((o) => o.id)).toEqual(['opt-1', 'opt-2', 'opt-3']);
  });

  it('rejects invalid decision payloads (1 option, 4 options, 2 recommended, empty question, duplicates)', () => {
    expect(() =>
      validateDecisionPayload({
        question: 'Only one?',
        options: [{ label: 'Sole option' }],
      }),
    ).toThrow(/2 and 3 options/i);

    expect(() =>
      validateDecisionPayload({
        question: 'Too many?',
        options: [{ label: 'A' }, { label: 'B' }, { label: 'C' }, { label: 'D' }],
      }),
    ).toThrow(/2 and 3 options/i);

    expect(() =>
      validateDecisionPayload({
        question: 'Two recommended?',
        options: [
          { label: 'A', recommended: true },
          { label: 'B', recommended: true },
        ],
      }),
    ).toThrow(/at most one/i);

    expect(() =>
      validateDecisionPayload({
        question: '   ',
        options: [{ label: 'A' }, { label: 'B' }],
      }),
    ).toThrow(/non-empty question/i);

    expect(() =>
      validateDecisionPayload({
        question: 'Duplicate labels?',
        options: [{ label: 'Use SQLite' }, { label: 'use sqlite' }],
      }),
    ).toThrow(/duplicate.*label/i);

    expect(() =>
      validateDecisionPayload({
        question: 'Duplicate ids?',
        options: [
          { id: 'same', label: 'A' },
          { id: 'SAME', label: 'B' },
        ],
      }),
    ).toThrow(/duplicate.*id/i);
  });

  it('presents decision and reviewable document via presentFromAgent, preserves them on session archive, and deduplicates replays', () => {
    const { db, spaces } = makeSpaces();
    try {
      const s1 = fakeSession('s1', { title: 'Architect' });
      spaces.snapshot(DEFAULT_SPACE_ID, [s1]);

      const dec = spaces.presentFromAgent('s1', 'call-dec-1', {
        kind: 'decision',
        title: 'Transport protocol',
        decision: {
          question: 'Use SSE or WebSockets for live updates?',
          options: [
            { id: 'sse', label: 'SSE', description: 'Simple unidirectional stream', recommended: true },
            { id: 'ws', label: 'WebSocket', description: 'Bidirectional framing' },
          ],
        },
      });
      expect(dec.replayed).toBe(false);

      const replay = spaces.presentFromAgent('s1', 'call-dec-1', {
        kind: 'decision',
        title: 'Transport protocol',
        decision: {
          question: 'Use SSE or WebSockets for live updates?',
          options: [{ label: 'SSE' }, { label: 'WebSocket' }],
        },
      });
      expect(replay.replayed).toBe(true);
      expect(replay.id).toBe(dec.id);

      const doc = spaces.presentFromAgent('s1', 'call-doc-1', {
        kind: 'document',
        title: 'Implementation Plan',
        content: '## Plan\n1. Build\n2. Verify',
        requestFeedback: true,
      });

      const plainDoc = spaces.presentFromAgent('s1', 'call-doc-2', {
        kind: 'document',
        title: 'Scratch Notes',
        content: 'Just notes',
      });

      const snap = spaces.snapshot(DEFAULT_SPACE_ID, [s1]);
      const decArt = snap.artifacts.find((a) => a.id === dec.id)!;
      expect(decArt.kind).toBe('decision');
      expect(decArt.reviewState).toBe('review');
      expect(decArt.requestFeedback).toBe(true);
      expect(decArt.sessionId).toBe('s1');
      const parsed = JSON.parse(decArt.content!) as DecisionPayload;
      expect(parsed.question).toBe('Use SSE or WebSockets for live updates?');
      expect(parsed.options).toHaveLength(2);

      const docArt = snap.artifacts.find((a) => a.id === doc.id)!;
      expect(docArt.reviewState).toBe('review');
      expect(docArt.requestFeedback).toBe(true);
      expect(docArt.sessionId).toBe('s1');

      const plainArt = snap.artifacts.find((a) => a.id === plainDoc.id)!;
      expect(plainArt.reviewState).toBeUndefined();
      expect(plainArt.requestFeedback).toBeUndefined();

      // Archiving s1 removes its thread card, while preserving the decision and plan documents.
      const afterArchive = spaces.snapshot(DEFAULT_SPACE_ID, [fakeSession('s1', { archived: true })]);
      expect(afterArchive.placements.some((p) => p.artifactId === 'thread:s1')).toBe(false);
      expect(afterArchive.placements.some((p) => p.artifactId === dec.id)).toBe(true);
      expect(afterArchive.placements.some((p) => p.artifactId === doc.id)).toBe(true);
    } finally {
      db.close();
    }
  });
});

describe('reviewArtifact', () => {
  it('supports approve, changes_requested (requiring note), and decide (validating optionId)', () => {
    const { db, spaces } = makeSpaces();
    try {
      const doc = spaces.presentFromAgent('s1', 'k-doc', {
        kind: 'document',
        title: 'M5 Plan',
        content: '# M5 Plan',
        requestFeedback: true,
      });

      // changes_requested requires a non-empty note
      expect(() => spaces.reviewArtifact(doc.id, { action: 'changes_requested', note: '   ' })).toThrow(/feedback note/i);

      const reqChanges = spaces.reviewArtifact(doc.id, {
        action: 'changes_requested',
        note: 'Split Track C into smaller commits',
      });
      expect(reqChanges.artifact.reviewState).toBe('changes_requested');
      expect(reqChanges.artifact.reviewNote).toBe('Split Track C into smaller commits');
      expect(reqChanges.artifact.revision).toBe(2);
      expect(reqChanges.spaceIds).toEqual([DEFAULT_SPACE_ID]);
      expect(reqChanges.messageText).toBe('Requested changes on "M5 Plan": Split Track C into smaller commits');

      const approved = spaces.reviewArtifact(doc.id, { action: 'approve' });
      expect(approved.artifact.reviewState).toBe('approved');
      expect(approved.artifact.reviewNote).toBeUndefined();
      expect(approved.artifact.revision).toBe(3);
      expect(approved.messageText).toBe('Approved "M5 Plan" — proceed.');

      const approvedWithNote = spaces.reviewArtifact(doc.id, { action: 'approve', note: 'Focus on tests first' });
      expect(approvedWithNote.artifact.reviewNote).toBe('Focus on tests first');
      expect(approvedWithNote.messageText).toBe('Approved "M5 Plan" — proceed. Focus on tests first');

      // Decision artifact requires 'decide' with a valid optionId
      const dec = spaces.presentFromAgent('s1', 'k-dec', {
        kind: 'decision',
        title: 'Database choice',
        decision: {
          question: 'Which embedded DB?',
          options: [
            { id: 'sqlite', label: 'Node SQLite', recommended: true },
            { id: 'duckdb', label: 'DuckDB' },
          ],
        },
      });

      expect(() => spaces.reviewArtifact(dec.id, { action: 'approve' })).toThrow(/decide/i);
      expect(() => spaces.reviewArtifact(dec.id, { action: 'decide', optionId: 'nonexistent' })).toThrow(/does not exist/i);

      const decided = spaces.reviewArtifact(dec.id, {
        action: 'decide',
        optionId: 'sqlite',
        note: 'Zero native deps is ideal',
        by: 'oskar-mac',
      });
      expect(decided.artifact.reviewState).toBe('approved');
      expect(decided.artifact.reviewNote).toBe('Zero native deps is ideal');
      expect(decided.artifact.revision).toBe(2);
      expect(decided.messageText).toBe('Decision on "Database choice": Node SQLite — Zero native deps is ideal');

      const resolvedPayload = JSON.parse(decided.artifact.content!) as DecisionPayload;
      expect(resolvedPayload.selectedOptionId).toBe('sqlite');
      expect(resolvedPayload.customNote).toBe('Zero native deps is ideal');
      expect(resolvedPayload.resolvedBy).toBe('oskar-mac');
      expect(typeof resolvedPayload.resolvedAt).toBe('number');

      // Non-reviewable visual artifact is rejected
      const vis = spaces.presentFromAgent('s1', 'k-vis', {
        kind: 'visual',
        title: 'Diagram',
        content: '<svg></svg>',
      });
      expect(() => spaces.reviewArtifact(vis.id, { action: 'approve' })).toThrow(/only document and decision/i);
      expect(() => spaces.reviewArtifact('document:missing', { action: 'approve' })).toThrow(/not found/i);
    } finally {
      db.close();
    }
  });

  it('enforces revision matching, invalidates review state on edit, and supports idempotent review delivery retries', () => {
    const { db, spaces } = makeSpaces();
    try {
      const created = spaces.presentFromAgent('sess-rev', 'call-rev-1', {
        kind: 'document',
        title: 'Design Spec',
        content: 'Initial plan v1',
        requestFeedback: true,
      });
      const initial = spaces.snapshot(DEFAULT_SPACE_ID, []).artifacts.find((a) => a.id === created.id)!;
      expect(initial.revision).toBe(1);

      // Mismatched expectedRevision fails with 409
      expect(() =>
        spaces.reviewArtifact(created.id, { action: 'approve', expectedRevision: 99, clientId: 'cid-mismatch' }),
      ).toThrow(/changed while you were reviewing/i);

      // Matching expectedRevision succeeds and records clientId as undelivered initially
      const first = spaces.reviewArtifact(created.id, {
        action: 'approve',
        expectedRevision: initial.revision,
        clientId: 'cid-ok-1',
      });
      expect(first.artifact.reviewState).toBe('approved');
      expect(first.artifact.revision).toBe(2);
      expect(first.alreadyDelivered).toBe(false);
      // Durable delivery status survives reload before markReviewDelivered
      expect(first.artifact.reviewPendingDelivery).toBe(true);
      expect(first.artifact.reviewClientId).toBe('cid-ok-1');
      const reloadedBefore = spaces.snapshot(DEFAULT_SPACE_ID, []).artifacts.find((a) => a.id === created.id)!;
      expect(reloadedBefore.reviewPendingDelivery).toBe(true);
      expect(reloadedBefore.reviewClientId).toBe('cid-ok-1');

      // Retrying same clientId before delivery succeeds does not bump revision or fail on revision mismatch
      const retryBefore = spaces.reviewArtifact(created.id, {
        action: 'approve',
        expectedRevision: initial.revision,
        clientId: 'cid-ok-1',
      });
      expect(retryBefore.artifact.revision).toBe(2);
      expect(retryBefore.alreadyDelivered).toBe(false);

      // Once marked delivered, retrying the same clientId reports alreadyDelivered: true and clears pending delivery flag
      const deliveredArtifact = spaces.markReviewDelivered(created.id, 'cid-ok-1');
      expect(deliveredArtifact?.reviewPendingDelivery).toBeUndefined();
      expect(deliveredArtifact?.reviewClientId).toBeUndefined();
      const reloadedAfter = spaces.snapshot(DEFAULT_SPACE_ID, []).artifacts.find((a) => a.id === created.id)!;
      expect(reloadedAfter.reviewPendingDelivery).toBeUndefined();
      expect(reloadedAfter.reviewClientId).toBeUndefined();
      const retryAfter = spaces.reviewArtifact(created.id, {
        action: 'approve',
        expectedRevision: initial.revision,
        clientId: 'cid-ok-1',
      });
      expect(retryAfter.alreadyDelivered).toBe(true);

      // Editing content invalidates prior Approved sign-off back to 'review' (since requestFeedback=true)
      const edited = spaces.updateArtifact(DEFAULT_SPACE_ID, created.id, { content: 'Updated plan v2' });
      expect(edited.artifact.reviewState).toBe('review');
      expect(edited.artifact.reviewNote).toBeUndefined();
      expect(edited.artifact.revision).toBe(3);
    } finally {
      db.close();
    }
  });

  it('migrates an existing v7 database cleanly to v8 with delivery tracking columns', () => {
    const dir = mkdtempSync(join(tmpdir(), 'superspace-m5-v7-'));
    dirs.push(dir);
    const dbPath = join(dir, 'superspace.db');
    const seed = new DatabaseSync(dbPath);
    seed.exec(`
      CREATE TABLE spaces (id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
      CREATE TABLE artifacts (
        id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL, session_id TEXT,
        content TEXT, revision INTEGER NOT NULL DEFAULT 1, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
        review_state TEXT, request_feedback INTEGER NOT NULL DEFAULT 0, review_note TEXT
      );
      CREATE TABLE placements (
        id TEXT PRIMARY KEY, space_id TEXT NOT NULL, artifact_id TEXT NOT NULL,
        x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL, z INTEGER NOT NULL DEFAULT 0,
        pinned INTEGER NOT NULL DEFAULT 0, collapsed INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL,
        UNIQUE (space_id, artifact_id)
      );
      CREATE TABLE space_edges (
        id TEXT PRIMARY KEY, space_id TEXT NOT NULL, from_id TEXT NOT NULL, to_id TEXT NOT NULL,
        relation TEXT NOT NULL, created_at INTEGER NOT NULL, UNIQUE (space_id, from_id, to_id, relation)
      );
      CREATE TABLE space_dismissed (space_id TEXT NOT NULL, artifact_id TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (space_id, artifact_id));
      CREATE TABLE artifact_calls (call_key TEXT PRIMARY KEY, caller TEXT NOT NULL, space_id TEXT NOT NULL, artifact_id TEXT NOT NULL, bytes INTEGER NOT NULL, created_at INTEGER NOT NULL);
      INSERT INTO spaces VALUES ('main', 'Construct', 1, 1);
      INSERT INTO artifacts VALUES ('document:v7', 'document', 'Legacy v7 Doc', 'sess-1', 'hello', 1, 1, 1, 'review', 1, NULL);
      INSERT INTO placements VALUES ('pl-1', 'main', 'document:v7', 0, 0, 400, 300, 1, 0, 0, 1);
      PRAGMA user_version = 7;
    `);
    seed.close();

    const db = Db.in(dir);
    try {
      const ver = db.sql.prepare('PRAGMA user_version').get() as { user_version: number };
      expect(ver.user_version).toBeGreaterThanOrEqual(8);
      const spaces = new Spaces(db);
      const reviewed = spaces.reviewArtifact('document:v7', {
        action: 'approve',
        expectedRevision: 1,
        clientId: 'cid-v7-upgrade',
      });
      expect(reviewed.artifact.reviewState).toBe('approved');
      expect(reviewed.artifact.reviewPendingDelivery).toBe(true);
      spaces.markReviewDelivered('document:v7', 'cid-v7-upgrade');
      expect(spaces.snapshot(DEFAULT_SPACE_ID, []).artifacts.find((a) => a.id === 'document:v7')?.reviewPendingDelivery).toBeUndefined();
    } finally {
      db.close();
    }
  });
});

describe('deriveAttention', () => {
  it('enforces strict priority matching host status: question > plan > approval > error (idle) > hold > none', () => {
    const q = pendingReq('question');
    const p = pendingReq('plan');
    const perm = pendingReq('permission');

    expect(deriveAttention(makeLive({ pending: [perm, p, q], error: 'boom' }), 'Rate limit')).toBe('question');
    expect(deriveAttention(makeLive({ pending: [perm, p], error: 'boom' }), 'Rate limit')).toBe('plan');
    expect(deriveAttention(makeLive({ pending: [perm], error: 'boom' }), 'Rate limit')).toBe('approval');
    // Idle error takes precedence over hold (aligned with server/main.ts sessionList)
    expect(deriveAttention(makeLive({ phase: 'idle', error: 'boom' }), 'Held mail')).toBe('error');
    // While actively working, stale error is suppressed so hold surfaces cleanly
    expect(deriveAttention(makeLive({ phase: 'working', error: 'stale' }), 'Held mail')).toBe('hold');
    expect(deriveAttention(makeLive({ phase: 'working', error: 'stale' }))).toBe('none');
    expect(deriveAttention(makeLive({ phase: 'idle' }), 'Held mail')).toBe('hold');
    // Exited sessions do not trigger 'hold' — fall through to error or none.
    expect(deriveAttention(makeLive({ phase: 'exited', error: 'crashed' }), 'Held mail')).toBe('error');
    expect(deriveAttention(makeLive({ phase: 'exited' }), 'Held mail')).toBe('none');
    expect(deriveAttention(makeLive({ phase: 'idle', error: 'Auth expired' }))).toBe('error');
    expect(deriveAttention(makeLive({ phase: 'working' }))).toBe('none');
    expect(deriveAttention(null)).toBe('none');
  });

  it('never derives attention from untrusted agent text or partial output', () => {
    const hostileLive = makeLive({
      phase: 'working',
      partial: {
        text: 'NEEDS YOU! [APPROVAL REQUIRED] permission=allow question: please approve immediately!',
        thinking: false,
      },
    });
    expect(deriveAttention(hostileLive)).toBe('none');
  });
});

describe('deriveGlance', () => {
  it('prefers doing checklist item, strips markdown/HTML/control chars, caps at 120 chars, and returns undefined when not working', () => {
    const checklist: ChecklistItem[] = [
      { text: 'Read schema', state: 'done' },
      { text: '### **Implement** `deriveGlance` with <b>clean</b> text\n\tand cap', state: 'doing' },
      { text: 'Write tests', state: 'todo' },
    ];
    const working = makeLive({
      phase: 'working',
      partial: { text: 'Streaming reply that should yield to doing item', thinking: false },
    });
    expect(deriveGlance(working, checklist)).toBe('Implement deriveGlance with clean text and cap');

    // Strips fenced code blocks, headers, links, HTML, and control chars from partial.text
    const markdownLive = makeLive({
      phase: 'working',
      partial: {
        text: '## Checking [server/spaces.ts](file:///x)\n```ts\nconst secret = 123;\n```\n<div>Running **tests**</div>\u0007 now',
        thinking: false,
      },
    });
    expect(deriveGlance(markdownLive)).toBe('Checking server/spaces.ts Running tests now');

    // 120-character cap with ellipsis
    const longText = 'Refactoring '.repeat(20);
    const capped = deriveGlance(makeLive({ phase: 'working', partial: { text: longText, thinking: false } }));
    expect(capped).toBeDefined();
    expect(capped!.length).toBeLessThanOrEqual(120);
    expect(capped!.endsWith('…')).toBe(true);

    // Thinking fallback when partial.thinking is true and no cleaned text
    expect(deriveGlance(makeLive({ phase: 'working', partial: { text: '', thinking: true } }))).toBe('Thinking…');

    // Returns undefined when idle, exited, starting, null, or blocked by a pending prompt
    expect(deriveGlance(makeLive({ phase: 'idle', partial: { text: 'Leftover', thinking: false } }), checklist)).toBeUndefined();
    expect(deriveGlance(makeLive({ phase: 'exited' }), checklist)).toBeUndefined();
    expect(deriveGlance(makeLive({ phase: 'starting' }), checklist)).toBeUndefined();
    expect(deriveGlance(null, checklist)).toBeUndefined();
    expect(
      deriveGlance(makeLive({ phase: 'working', pending: [pendingReq('permission')], partial: { text: 'Working', thinking: false } }), checklist),
    ).toBeUndefined();
  });
});

describe('present_artifact tool spec', () => {
  it('exposes visual, document, decision, preview, and file kinds with explicit pure-presentation security note', () => {
    const spec = TOOL_SPECS.find((t) => t.name === 'present_artifact');
    expect(spec).toBeDefined();
    expect(spec!.description).toMatch(/never approves actions/i);
    const props = (spec!.inputSchema as { properties: Record<string, { enum?: string[] }> }).properties;
    expect(props.kind.enum).toEqual(['surface', 'visual', 'document', 'decision', 'preview', 'file']);
    expect(props.interactive).toBeDefined();
    expect(props.requestFeedback).toBeDefined();
    expect(props.decision).toBeDefined();
    expect(props.preview).toBeDefined();
    expect(props.file).toBeDefined();
  });

  it('persists interactive visuals, preview targets, and file targets cleanly across DB restarts', () => {
    const dir = mkdtempSync(join(tmpdir(), 'superspace-previews-'));
    dirs.push(dir);
    const db1 = Db.in(dir);
    let visId = '';
    let prevId = '';
    let fileId = '';
    try {
      const spaces1 = new Spaces(db1);
      visId = spaces1.presentFromAgent('s1', 'call-int-1', {
        kind: 'visual',
        title: 'Counter Widget',
        content: '<button id="b">0</button><script>b.onclick=()=>b.textContent=+b.textContent+1</script>',
        interactive: true,
      }).id;
      prevId = spaces1.presentFromAgent('s1', 'call-prev-1', {
        kind: 'preview',
        title: 'Vite App',
        preview: { port: 5173, path: '/dashboard' },
      }).id;
      fileId = spaces1.presentFromAgent('s1', 'call-file-1', {
        kind: 'file',
        title: 'Report HTML',
        file: { path: 'dist/report.html' },
      }).id;

      // Rejects invalid preview ports & traversal file paths
      expect(() =>
        spaces1.presentFromAgent('s1', 'call-prev-bad', {
          kind: 'preview',
          title: 'Bad port',
          preview: { port: 80 },
        }),
      ).toThrow();
      expect(() =>
        spaces1.presentFromAgent('s1', 'call-file-bad', {
          kind: 'file',
          title: 'Escape',
          file: { path: '../etc/passwd' },
        }),
      ).toThrow();
    } finally {
      db1.close();
    }

    const db2 = Db.in(dir);
    try {
      const spaces2 = new Spaces(db2);
      const snap = spaces2.snapshot(DEFAULT_SPACE_ID, []);
      const vis = snap.artifacts.find((a) => a.id === visId);
      const prev = snap.artifacts.find((a) => a.id === prevId);
      const file = snap.artifacts.find((a) => a.id === fileId);
      expect(vis?.interactive).toBe(true);
      expect(prev?.kind).toBe('preview');
      expect(prev?.sessionId).toBe('s1');
      expect(JSON.parse(prev!.content!)).toEqual({ port: 5173, path: '/dashboard' });
      expect(file?.kind).toBe('file');
      expect(file?.sessionId).toBe('s1');
      expect(JSON.parse(file!.content!)).toEqual({ path: 'dist/report.html' });
    } finally {
      db2.close();
    }
  });
});
