// Tests for Milestone 14 Track A:
// - Tier-1 SurfacePayload strict validation (all 6 block kinds + invalid bounds/types)
// - Spaces.presentFromAgent for kind='surface', in-place live-patching (id), replay idempotency, and cross-kind/thread rejection
// - Messaging + WorkspaceStore 1-call stage materialization (side / focus / takeover), pinned-slot protection, and 1-click Undo

import { afterEach, describe, expect, it } from 'vitest';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { SurfacePayload } from '../shared/types.ts';
import { Db } from '../server/db.ts';
import { DriveError, type Driver } from '../server/driver.ts';
import { INSTRUCTIONS, TOOL_SPECS, type ToolAnswer } from '../server/agentTools.ts';
import { Messaging } from '../server/messaging.ts';
import {
  DEFAULT_SPACE_ID,
  MAX_AGENT_ARTIFACTS_PER_SESSION,
  MAX_AGENT_BYTES_PER_SESSION,
  Spaces,
  validateSurfacePayload,
} from '../server/spaces.ts';
import { WorkspaceStore } from '../server/workspace.ts';

const dirs: string[] = [];

function makeTempDir(prefix = 'superspace-living-surface-'): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  dirs.push(dir);
  return dir;
}

function makeSpaces(): { dir: string; db: Db; spaces: Spaces } {
  const dir = makeTempDir();
  const db = Db.in(dir);
  return { dir, db, spaces: new Spaces(db) };
}

function assertDriveError(fn: () => unknown, status: number, pattern?: RegExp): void {
  assert.throws(fn, (err: unknown) => {
    assert.ok(err instanceof DriveError, `Expected DriveError, got ${String(err)}`);
    assert.equal(err.status, status);
    if (pattern) assert.match(err.message, pattern);
    return true;
  });
}

function sampleSurface(overrides: Partial<SurfacePayload> = {}): SurfacePayload {
  return {
    subtitle: '  Live benchmark snapshot  ',
    blocks: [
      {
        kind: 'metrics',
        title: '  Core KPIs  ',
        items: [
          { label: 'P95 Latency', value: '14ms', delta: '-32%', tone: 'good' },
          { label: 'Error Rate', value: '0.02%', tone: 'neutral' },
        ],
      },
      {
        kind: 'compare',
        title: 'Model Comparison',
        columns: ['Claude', 'Codex', 'Gemini'],
        rows: [
          { label: 'Speed', cells: ['Fast', 'Fast', 'Instant'], highlight: 2 },
          { label: 'Notes', cells: ['', 'Strict sandbox', 'Multimodal'] },
        ],
      },
      {
        kind: 'bars',
        title: 'Token Share',
        items: [
          { label: 'Planning', value: 0, max: 100, display: '0%', tone: 'neutral' },
          { label: 'Build', value: 72, max: 100, display: '72%', tone: 'accent' },
        ],
      },
      {
        kind: 'steps',
        title: 'Rollout Plan',
        items: [
          { title: 'Lock contracts', status: 'done' },
          { title: 'Implement host', detail: 'Validators + live-patching', status: 'active' },
          { title: 'Browser QA', status: 'pending' },
          { title: 'Deploy', detail: 'Awaiting sign-off', status: 'blocked' },
        ],
      },
      {
        kind: 'kv',
        title: 'Build Metadata',
        items: [
          { key: 'Branch', value: 'm14/track-a', mono: true },
          { key: 'Status', value: 'Ready', mono: false },
        ],
      },
      {
        kind: 'callout',
        title: 'Operator Note',
        body: 'All surfaces inherit the quiet obsidian design tokens automatically.',
        tone: 'warn',
      },
    ],
    ...overrides,
  };
}

class FakeDriver extends EventEmitter {
  private sessions = new Set<string>();
  private waitingCalls = new Set<string>();
  public answers = new Map<string, ToolAnswer>();

  addSession(id: string): void {
    this.sessions.add(id);
  }

  has(id: string): boolean {
    return this.sessions.has(id);
  }

  ids(): string[] {
    return [...this.sessions];
  }

  meta(id: string) {
    return this.sessions.has(id)
      ? { id, cwd: '/tmp/repo', title: `Session ${id}`, createdAt: 1_000, settings: {} }
      : undefined;
  }

  live(id: string) {
    return this.sessions.has(id) ? { phase: 'working' as const, pending: [], settings: {} } : undefined;
  }

  lastTurn() {
    return { at: 1_000 };
  }

  toolCallWaiting(caller: string, callId: string): boolean {
    return this.waitingCalls.has(`${caller}:${callId}`);
  }

  async toolResult(caller: string, callId: string, answer: ToolAnswer): Promise<void> {
    const key = `${caller}:${callId}`;
    this.waitingCalls.delete(key);
    this.answers.set(key, answer);
  }

  async invokeTool(caller: string, callId: string, tool: string, args: Record<string, unknown>): Promise<ToolAnswer> {
    const key = `${caller}:${callId}`;
    this.answers.delete(key);
    this.waitingCalls.add(key);
    this.emit('tool-call', caller, { id: callId, tool, args });
    const deadline = Date.now() + 3_000;
    while (!this.answers.has(key)) {
      if (Date.now() > deadline) throw new Error(`Timed out waiting for toolResult(${key})`);
      await new Promise((r) => setTimeout(r, 5));
    }
    return this.answers.get(key)!;
  }
}

afterEach(() => {
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

describe('validateSurfacePayload — Tier-1 native surface blocks', () => {
  it('validates and normalizes all 6 block kinds cleanly', () => {
    const validated = validateSurfacePayload(sampleSurface());
    assert.equal(validated.subtitle, 'Live benchmark snapshot');
    assert.equal(validated.blocks.length, 6);

    const metrics = validated.blocks[0]!;
    assert.equal(metrics.kind, 'metrics');
    assert.equal(metrics.title, 'Core KPIs');
    assert.equal(metrics.items.length, 2);
    assert.equal(metrics.items[0]!.delta, '-32%');
    assert.equal(metrics.items[1]!.delta, undefined);

    const compare = validated.blocks[1]!;
    assert.equal(compare.kind, 'compare');
    assert.deepEqual(compare.columns, ['Claude', 'Codex', 'Gemini']);
    assert.equal(compare.rows[0]!.highlight, 2);
    assert.equal(compare.rows[1]!.cells[0], '');
    assert.equal(compare.rows[1]!.highlight, undefined);

    const bars = validated.blocks[2]!;
    assert.equal(bars.kind, 'bars');
    assert.equal(bars.items[0]!.value, 0);
    assert.equal(bars.items[1]!.max, 100);

    const steps = validated.blocks[3]!;
    assert.equal(steps.kind, 'steps');
    assert.deepEqual(
      steps.items.map((s) => s.status),
      ['done', 'active', 'pending', 'blocked'],
    );

    const kv = validated.blocks[4]!;
    assert.equal(kv.kind, 'kv');
    assert.equal(kv.items[0]!.mono, true);
    assert.equal(kv.items[1]!.mono, undefined);

    const callout = validated.blocks[5]!;
    assert.equal(callout.kind, 'callout');
    assert.equal(callout.title, 'Operator Note');
    assert.equal(callout.tone, 'warn');
  });

  it('accepts exact upper bounds on counts and string lengths', () => {
    const maxPayload: SurfacePayload = {
      subtitle: 's'.repeat(200),
      blocks: [
        {
          kind: 'metrics',
          title: 't'.repeat(80),
          items: Array.from({ length: 8 }, (_, i) => ({
            label: `L${i}`.padEnd(60, 'x'),
            value: `V${i}`.padEnd(60, 'y'),
            delta: 'd'.repeat(40),
            tone: 'accent',
          })),
        },
        {
          kind: 'compare',
          columns: Array.from({ length: 5 }, (_, i) => `C${i}`.padEnd(48, 'c')),
          rows: Array.from({ length: 20 }, (_, i) => ({
            label: `R${i}`.padEnd(80, 'r'),
            cells: Array.from({ length: 5 }, () => 'z'.repeat(200)),
            highlight: 4,
          })),
        },
        {
          kind: 'bars',
          items: Array.from({ length: 12 }, (_, i) => ({
            label: `B${i}`.padEnd(80, 'b'),
            value: i,
            max: 12,
            display: 'm'.repeat(40),
            tone: 'good',
          })),
        },
        {
          kind: 'steps',
          items: Array.from({ length: 16 }, (_, i) => ({
            title: `S${i}`.padEnd(120, 's'),
            detail: 'q'.repeat(240),
            status: 'done',
          })),
        },
        {
          kind: 'kv',
          items: Array.from({ length: 16 }, (_, i) => ({
            key: `K${i}`.padEnd(60, 'k'),
            value: 'v'.repeat(240),
            mono: true,
          })),
        },
        {
          kind: 'callout',
          title: 'h'.repeat(100),
          body: 'b'.repeat(800),
          tone: 'bad',
        },
        ...Array.from({ length: 6 }, () => ({
          kind: 'callout' as const,
          body: 'ok',
        })),
      ],
    };

    const validated = validateSurfacePayload(maxPayload);
    assert.equal(validated.blocks.length, 12);
    assert.equal(validated.subtitle?.length, 200);
  });

  it('rejects invalid top-level shapes, block counts, unknown kinds, and overlong titles', () => {
    assertDriveError(() => validateSurfacePayload(null), 400, /must be an object/i);
    assertDriveError(() => validateSurfacePayload([]), 400, /must be an object/i);
    assertDriveError(() => validateSurfacePayload('hello'), 400, /must be an object/i);
    assertDriveError(() => validateSurfacePayload({ blocks: [] }), 400, /between 1 and 12/i);
    assertDriveError(
      () => validateSurfacePayload({ blocks: Array.from({ length: 13 }, () => ({ kind: 'callout', body: 'x' })) }),
      400,
      /between 1 and 12/i,
    );
    assertDriveError(
      () => validateSurfacePayload({ subtitle: 'a'.repeat(201), blocks: [{ kind: 'callout', body: 'x' }] }),
      400,
      /200/,
    );
    assertDriveError(
      () => validateSurfacePayload({ subtitle: 42, blocks: [{ kind: 'callout', body: 'x' }] }),
      400,
      /subtitle must be a string/i,
    );
    assertDriveError(() => validateSurfacePayload({ blocks: [null] }), 400, /must be an object/i);
    assertDriveError(() => validateSurfacePayload({ blocks: [{ kind: 'chart', items: [] }] }), 400, /unknown kind/i);
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'metrics', title: 't'.repeat(81), items: [{ label: 'a', value: '1' }] }],
        }),
      400,
      /80/,
    );
  });

  it('rejects invalid bounds and types for metrics, compare, bars, steps, kv, and callout', () => {
    // metrics
    assertDriveError(() => validateSurfacePayload({ blocks: [{ kind: 'metrics', items: [] }] }), 400, /1 and 8/);
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'metrics', items: Array.from({ length: 9 }, () => ({ label: 'a', value: '1' })) }],
        }),
      400,
      /1 and 8/,
    );
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'metrics', items: [{ label: '   ', value: '1' }] }] }),
      400,
      /label/i,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'metrics', items: [{ label: 'a'.repeat(61), value: '1' }] }],
        }),
      400,
      /60/,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'metrics', items: [{ label: 'a', value: '1', delta: 'd'.repeat(41) }] }],
        }),
      400,
      /40/,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'metrics', items: [{ label: 'a', value: '1', tone: 'neon' }] }],
        }),
      400,
      /tone/i,
    );

    // compare
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'compare', columns: ['OnlyOne'], rows: [{ label: 'r', cells: ['x'] }] }],
        }),
      400,
      /2 and 5/,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [
            {
              kind: 'compare',
              columns: ['A', 'B', 'C', 'D', 'E', 'F'],
              rows: [{ label: 'r', cells: ['1', '2', '3', '4', '5', '6'] }],
            },
          ],
        }),
      400,
      /2 and 5/,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'compare', columns: ['A', 'B'], rows: [{ label: 'r', cells: ['only-one'] }] }],
        }),
      400,
      /array of 2 strings/i,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'compare', columns: ['A', 'B'], rows: [{ label: 'r', cells: ['x', 'y'], highlight: 2 }] }],
        }),
      400,
      /highlight/i,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [
            { kind: 'compare', columns: ['A', 'B'], rows: [{ label: 'r', cells: ['x', 'y'], highlight: 0.5 }] },
          ],
        }),
      400,
      /highlight/i,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'compare', columns: ['A', 'B'], rows: [{ label: 'r', cells: ['x', 'y'.repeat(201)] }] }],
        }),
      400,
      /200/,
    );

    // bars
    assertDriveError(() => validateSurfacePayload({ blocks: [{ kind: 'bars', items: [] }] }), 400, /1 and 12/);
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'bars', items: [{ label: 'x', value: -1 }] }] }),
      400,
      /value/i,
    );
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'bars', items: [{ label: 'x', value: Number.NaN }] }] }),
      400,
      /value/i,
    );
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'bars', items: [{ label: 'x', value: 5, max: 0 }] }] }),
      400,
      /max/i,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'bars', items: [{ label: 'x', value: 5, max: Number.POSITIVE_INFINITY }] }],
        }),
      400,
      /max/i,
    );

    // steps
    assertDriveError(() => validateSurfacePayload({ blocks: [{ kind: 'steps', items: [] }] }), 400, /1 and 16/);
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'steps', items: [{ title: 'Step', status: 'in_progress' }] }],
        }),
      400,
      /status/i,
    );
    assertDriveError(
      () =>
        validateSurfacePayload({
          blocks: [{ kind: 'steps', items: [{ title: 'Step', detail: 'd'.repeat(241), status: 'done' }] }],
        }),
      400,
      /240/,
    );

    // kv
    assertDriveError(() => validateSurfacePayload({ blocks: [{ kind: 'kv', items: [] }] }), 400, /1 and 16/);
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'kv', items: [{ key: 'k', value: 'v', mono: 'yes' }] }] }),
      400,
      /mono must be a boolean/i,
    );
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'kv', items: [{ key: 'k'.repeat(61), value: 'v' }] }] }),
      400,
      /60/,
    );

    // callout
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'callout', body: '   ' }] }),
      400,
      /body/i,
    );
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'callout', body: 'b'.repeat(801) }] }),
      400,
      /800/,
    );
    assertDriveError(
      () => validateSurfacePayload({ blocks: [{ kind: 'callout', title: 't'.repeat(101), body: 'ok' }] }),
      400,
      /100/,
    );
  });
});

describe('Spaces.presentFromAgent — Tier-1 surface, live-patching, replay idempotency & guards', () => {
  it('creates surface artifacts, live-patches in place preserving placement, and deduplicates callKey replays', () => {
    const { db, spaces } = makeSpaces();
    try {
      const created = spaces.presentFromAgent('sess-1', 'call-surf-1', {
        kind: 'surface',
        title: 'Release Telemetry',
        surface: sampleSurface(),
      });
      assert.equal(created.revision, 1);
      assert.equal(created.updated, false);
      assert.equal(created.replayed, false);
      assert.equal(created.space, DEFAULT_SPACE_ID);
      assert.ok(created.id.startsWith('surface:'));

      // Replay of creation callKey returns same artifact without creating a duplicate.
      const replayedCreate = spaces.presentFromAgent('sess-1', 'call-surf-1', {
        kind: 'surface',
        title: 'Release Telemetry',
        surface: sampleSurface(),
      });
      assert.deepEqual(replayedCreate, {
        id: created.id,
        title: 'Release Telemetry',
        space: DEFAULT_SPACE_ID,
        revision: 1,
        updated: false,
        replayed: true,
      });

      const snap1 = spaces.snapshot(DEFAULT_SPACE_ID, []);
      const art1 = snap1.artifacts.find((a) => a.id === created.id)!;
      const place1 = snap1.placements.find((p) => p.artifactId === created.id)!;
      assert.equal(art1.kind, 'surface');
      assert.equal(art1.sessionId, 'sess-1');
      assert.equal(art1.revision, 1);

      // Move & pin the placement to confirm live-patching preserves placement geometry & pin state.
      spaces.updatePlacement(DEFAULT_SPACE_ID, place1.id, { x: 420, y: 180, pinned: true });

      const patched = spaces.presentFromAgent('sess-1', 'call-surf-2', {
        id: created.id,
        kind: 'surface',
        title: 'Release Telemetry (Live)',
        surface: {
          subtitle: 'Updated rev 2',
          blocks: [{ kind: 'callout', body: 'All checks green.', tone: 'good' }],
        },
      });
      assert.deepEqual(patched, {
        id: created.id,
        title: 'Release Telemetry (Live)',
        space: DEFAULT_SPACE_ID,
        revision: 2,
        updated: true,
        replayed: false,
      });

      // Replay of live-patch callKey does NOT bump revision again.
      const replayedPatch = spaces.presentFromAgent('sess-1', 'call-surf-2', {
        id: created.id,
        kind: 'surface',
        title: 'Release Telemetry (Live)',
        surface: {
          subtitle: 'Updated rev 2',
          blocks: [{ kind: 'callout', body: 'All checks green.', tone: 'good' }],
        },
      });
      assert.deepEqual(replayedPatch, {
        id: created.id,
        title: 'Release Telemetry (Live)',
        space: DEFAULT_SPACE_ID,
        revision: 2,
        updated: false,
        replayed: true,
      });

      const snap2 = spaces.snapshot(DEFAULT_SPACE_ID, []);
      assert.equal(snap2.placements.filter((p) => p.artifactId === created.id).length, 1);
      const art2 = snap2.artifacts.find((a) => a.id === created.id)!;
      const place2 = snap2.placements.find((p) => p.artifactId === created.id)!;
      assert.equal(art2.revision, 2);
      assert.equal(art2.title, 'Release Telemetry (Live)');
      assert.deepEqual(JSON.parse(art2.content!), {
        subtitle: 'Updated rev 2',
        blocks: [{ kind: 'callout', body: 'All checks green.', tone: 'good' }],
      });
      assert.equal(place2.id, place1.id);
      assert.equal(place2.x, 420);
      assert.equal(place2.y, 180);
      assert.equal(place2.pinned, true);
    } finally {
      db.close();
    }
  });

  it('live-patches visual and document artifacts, preserves visual interactive flag, and creates placement if missing in target space', () => {
    const { db, spaces } = makeSpaces();
    try {
      const vis = spaces.presentFromAgent('sess-1', 'v-1', {
        kind: 'visual',
        title: 'Interactive Plot',
        content: '<div class="ss-panel">v1</div>',
        interactive: true,
      });
      const visPatched = spaces.presentFromAgent('sess-1', 'v-2', {
        id: vis.id,
        kind: 'visual',
        title: 'Interactive Plot v2',
        content: '<div class="ss-panel">v2</div>',
      });
      assert.equal(visPatched.revision, 2);
      assert.equal(visPatched.updated, true);

      const secondSpace = spaces.createSpace('Lab');
      const doc = spaces.presentFromAgent('sess-1', 'd-1', {
        kind: 'document',
        title: 'Architecture Note',
        content: '# V1',
      });
      const docPatchedInLab = spaces.presentFromAgent('sess-1', 'd-2', {
        id: doc.id,
        kind: 'document',
        title: 'Architecture Note v2',
        content: '# V2',
        space: secondSpace.id,
      });
      assert.equal(docPatchedInLab.revision, 2);
      assert.equal(docPatchedInLab.space, secondSpace.id);

      const mainSnap = spaces.snapshot(DEFAULT_SPACE_ID, []);
      const visArt = mainSnap.artifacts.find((a) => a.id === vis.id)!;
      assert.equal(visArt.interactive, true);
      assert.equal(visArt.content, '<div class="ss-panel">v2</div>');

      const labSnap = spaces.snapshot(secondSpace.id, []);
      assert.ok(labSnap.placements.some((p) => p.artifactId === doc.id));
    } finally {
      db.close();
    }
  });

  it('rejects missing ids, cross-kind live-patches, thread live-patches, and non-patchable kinds', () => {
    const { db, spaces } = makeSpaces();
    try {
      // Seed a thread artifact in default space.
      spaces.snapshot(DEFAULT_SPACE_ID, [
        {
          id: 's-thread',
          project: { key: 'repo', name: 'repo', path: '/tmp/repo' },
          cwd: '/tmp/repo',
          title: 'Main thread',
          lastActivity: Date.now(),
          size: 100,
          status: 'idle',
        },
      ]);

      const surf = spaces.presentFromAgent('s-thread', 'k-surf', {
        kind: 'surface',
        title: 'Surface',
        surface: { blocks: [{ kind: 'callout', body: 'hi' }] },
      });
      const dec = spaces.presentFromAgent('s-thread', 'k-dec', {
        kind: 'decision',
        title: 'Pick one',
        decision: { question: 'Which?', options: [{ label: 'A' }, { label: 'B' }] },
      });

      // Missing ID -> 404
      assertDriveError(
        () =>
          spaces.presentFromAgent('s-thread', 'k-404', {
            id: 'surface:does-not-exist',
            kind: 'surface',
            title: 'Nope',
            surface: { blocks: [{ kind: 'callout', body: 'hi' }] },
          }),
        404,
      );

      // Cross-kind live-patch (surface -> document) -> 400
      assertDriveError(
        () =>
          spaces.presentFromAgent('s-thread', 'k-cross', {
            id: surf.id,
            kind: 'document',
            title: 'Wrong kind',
            content: '# hijack',
          }),
        400,
        /same kind/i,
      );

      // Thread live-patch -> 400
      assertDriveError(
        () =>
          spaces.presentFromAgent('s-thread', 'k-thread', {
            id: 'thread:s-thread',
            kind: 'document',
            title: 'Overwrite thread',
            content: '# nope',
          }),
        400,
        /same kind/i,
      );

      // Decision live-patch -> 400 (even with matching kind)
      assertDriveError(
        () =>
          spaces.presentFromAgent('s-thread', 'k-dec-patch', {
            id: dec.id,
            kind: 'decision',
            title: 'Mutate decision',
            decision: { question: 'Changed?', options: [{ label: 'X' }, { label: 'Y' }] },
          }),
        400,
        /visual, document, or surface/i,
      );
    } finally {
      db.close();
    }
  });

  it('does not burn distinct-artifact count on live-patches while still enforcing total session byte quota', () => {
    const { db, spaces } = makeSpaces();
    try {
      const surf = spaces.presentFromAgent('s-quota', 'q-0', {
        kind: 'surface',
        title: 'Live Counter',
        surface: { blocks: [{ kind: 'callout', body: 'tick 0' }] },
      });
      // Live-patch more times than MAX_AGENT_ARTIFACTS_PER_SESSION (20) — must succeed!
      for (let i = 1; i <= MAX_AGENT_ARTIFACTS_PER_SESSION + 2; i++) {
        const res = spaces.presentFromAgent('s-quota', `q-patch-${i}`, {
          id: surf.id,
          kind: 'surface',
          title: `Live Counter ${i}`,
          surface: { blocks: [{ kind: 'callout', body: `tick ${i}` }] },
        });
        assert.equal(res.revision, i + 1);
      }

      // Byte quota still enforced on large live-patches (> 2 MiB total).
      const bigHtml = 'x'.repeat(240 * 1024);
      const vis = spaces.presentFromAgent('s-bytes', 'b-0', {
        kind: 'visual',
        title: 'Big visual',
        content: bigHtml,
      });
      let threwQuota = false;
      for (let i = 1; i <= Math.ceil(MAX_AGENT_BYTES_PER_SESSION / (240 * 1024)) + 2; i++) {
        try {
          spaces.presentFromAgent('s-bytes', `b-${i}`, {
            id: vis.id,
            kind: 'visual',
            title: `Big visual ${i}`,
            content: bigHtml,
          });
        } catch (err) {
          assert.ok(err instanceof DriveError);
          assert.equal(err.status, 429);
          threwQuota = true;
          break;
        }
      }
      assert.equal(threwQuota, true);
    } finally {
      db.close();
    }
  });
});

describe('present_artifact tool spec & Living Generative Surface instructions', () => {
  it('exposes surface kind, id, surface, stage, pinned and Quiet Obsidian instructions', () => {
    const spec = TOOL_SPECS.find((t) => t.name === 'present_artifact');
    expect(spec).toBeDefined();
    expect(spec!.description).toMatch(/never approves actions/i);
    const props = (spec!.inputSchema as { properties: Record<string, { enum?: string[] }> }).properties;
    expect(props.kind.enum).toContain('surface');
    expect(props.id).toBeDefined();
    expect(props.surface).toBeDefined();
    expect(props.stage.enum).toEqual(['side', 'focus', 'takeover']);
    expect(props.pinned).toBeDefined();

    expect(INSTRUCTIONS).toContain('kind="surface"');
    expect(INSTRUCTIONS).toContain('ss-panel');
    expect(INSTRUCTIONS).toContain('--ss-bg');
  });
});

describe('Messaging + WorkspaceStore — 1-call stage materialization, pin protection & 1-click Undo', () => {
  async function setupStack() {
    const dir = makeTempDir('superspace-m14-stage-');
    const db = Db.in(dir);
    const spaces = new Spaces(db);
    const workspaces = new WorkspaceStore(db);
    const driver = new FakeDriver();
    driver.addSession('sess-lead');
    const workspaceChanges: string[] = [];

    const messaging = new Messaging(driver as unknown as Driver, {
      db,
      workspaces,
      onWorkspaceChange: (spaceId) => {
        if (spaceId) workspaceChanges.push(spaceId);
      },
      presentArtifact: (caller, callKey, args) => spaces.presentFromAgent(caller, callKey, args),
    });
    await messaging.load();
    messaging.start();
    return { db, spaces, workspaces, driver, messaging, workspaceChanges };
  }

  it('materializes side, live-patches in place without duplicates, supports focus/takeover, and restores via 1-click Undo', async () => {
    const { db, spaces, workspaces, driver, messaging, workspaceChanges } = await setupStack();
    try {
      // 1. stage="side" on empty stage seeds Master thread + artifact slot in split mode.
      const res1 = await driver.invokeTool('sess-lead', 'c1', 'present_artifact', {
        kind: 'surface',
        title: 'Benchmarks',
        surface: sampleSurface(),
        stage: 'side',
      });
      assert.equal(res1.error, undefined);
      assert.match(res1.text, /Presented surface .*rev 1.*stage=side/);
      assert.deepEqual(workspaceChanges, [DEFAULT_SPACE_ID]);

      const state1 = workspaces.getState(DEFAULT_SPACE_ID);
      assert.equal(state1.spec.mode, 'split');
      assert.equal(state1.spec.updatedBy, 'agent');
      assert.equal(state1.spec.updatedBySession, 'sess-lead');
      assert.equal(state1.spec.slots.length, 2);
      assert.deepEqual(state1.spec.slots[0], { id: 'main', kind: 'thread', sessionId: 'sess-lead' });
      const artId = state1.spec.slots[1]!.artifactId!;
      assert.ok(artId.startsWith('surface:'));
      assert.equal(state1.spec.slots[1]!.kind, 'artifact');
      assert.equal(state1.spec.slots[1]!.title, 'Benchmarks');
      assert.equal(state1.canUndo, true);

      // 2. Live-patch the same surface with id + stage="side" -> rev 2, deduplicated slot (still 2 slots).
      const res2 = await driver.invokeTool('sess-lead', 'c2', 'present_artifact', {
        id: artId,
        kind: 'surface',
        title: 'Benchmarks v2',
        surface: { blocks: [{ kind: 'callout', body: 'Faster now', tone: 'good' }] },
        stage: 'side',
      });
      assert.equal(res2.error, undefined);
      assert.match(res2.text, /Live-patched surface .*rev 2.*stage=side/);

      const state2 = workspaces.getState(DEFAULT_SPACE_ID);
      assert.equal(state2.spec.slots.length, 2);
      assert.equal(state2.spec.slots[1]!.artifactId, artId);
      assert.equal(state2.spec.slots[1]!.title, 'Benchmarks v2');
      const snap = spaces.snapshot(DEFAULT_SPACE_ID, []);
      assert.equal(snap.artifacts.find((a) => a.id === artId)?.revision, 2);

      // 3. stage="focus" materializes single art-0 slot in focus mode.
      const res3 = await driver.invokeTool('sess-lead', 'c3', 'present_artifact', {
        kind: 'visual',
        title: 'Interactive Topology',
        content: '<div class="ss-panel">Graph</div>',
        interactive: true,
        stage: 'focus',
      });
      assert.equal(res3.error, undefined);
      assert.match(res3.text, /stage=focus/);
      const state3 = workspaces.getState(DEFAULT_SPACE_ID);
      assert.equal(state3.spec.mode, 'focus');
      assert.equal(state3.spec.slots.length, 1);
      assert.equal(state3.spec.slots[0]!.id, 'art-0');

      // 4. stage="takeover" materializes full-stage takeover; 1-click Undo restores focus stage.
      const res4 = await driver.invokeTool('sess-lead', 'c4', 'present_artifact', {
        kind: 'surface',
        title: 'Executive Summary',
        surface: { blocks: [{ kind: 'metrics', items: [{ label: 'Done', value: '100%' }] }] },
        stage: 'takeover',
        pinned: true,
      });
      assert.equal(res4.error, undefined);
      assert.match(res4.text, /stage=takeover/);
      const state4 = workspaces.getState(DEFAULT_SPACE_ID);
      assert.equal(state4.spec.mode, 'takeover');
      assert.equal(state4.spec.slots.length, 1);
      assert.equal(state4.spec.slots[0]!.id, 'art-0');
      assert.equal(state4.spec.slots[0]!.pinned, true);

      // 1-click Undo restores state3 (focus), second Undo restores state2 (split with Benchmarks v2).
      const afterUndo1 = workspaces.undo(DEFAULT_SPACE_ID);
      assert.equal(afterUndo1.spec.mode, 'focus');
      assert.equal(afterUndo1.spec.slots[0]!.title, 'Interactive Topology');

      const afterUndo2 = workspaces.undo(DEFAULT_SPACE_ID);
      assert.equal(afterUndo2.spec.mode, 'split');
      assert.equal(afterUndo2.spec.slots.length, 2);
      assert.equal(afterUndo2.spec.slots[1]!.title, 'Benchmarks v2');
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('never evicts Master or pinned secondary slots on stage="side" (evicts only unpinned secondary slots, or skips when all secondary slots are pinned)', async () => {
    const { db, workspaces, driver, messaging } = await setupStack();
    try {
      // Seed 4 slots: Master + pinned changes + unpinned artifact + pinned terminal.
      workspaces.mutate(
        DEFAULT_SPACE_ID,
        {
          mode: 'split',
          slots: [
            { id: 'main', kind: 'thread', sessionId: 'sess-lead' },
            { id: 'pin-diff', kind: 'changes', sessionId: 'sess-lead', pinned: true },
            { id: 'temp-note', kind: 'artifact', artifactId: 'document:old-temp', title: 'Temp' },
            { id: 'pin-term', kind: 'terminal', sessionId: 'sess-lead', pinned: true },
          ],
        },
        { by: 'human' },
      );

      // Staging a new surface with pinned=true must evict ONLY temp-note, preserving Master + both pinned slots.
      const res1 = await driver.invokeTool('sess-lead', 'p1', 'present_artifact', {
        kind: 'surface',
        title: 'Pinned Telemetry',
        surface: { blocks: [{ kind: 'callout', body: 'Critical metrics' }] },
        stage: 'side',
        pinned: true,
      });
      assert.equal(res1.error, undefined);
      assert.match(res1.text, /stage=side/);

      const after1 = workspaces.getState(DEFAULT_SPACE_ID).spec;
      assert.equal(after1.mode, 'split');
      assert.equal(after1.slots.length, 4);
      assert.equal(after1.slots[0]!.id, 'main');
      assert.ok(after1.slots.some((s) => s.id === 'pin-diff' && s.pinned));
      assert.ok(after1.slots.some((s) => s.id === 'pin-term' && s.pinned));
      assert.ok(!after1.slots.some((s) => s.id === 'temp-note'), 'unpinned secondary slot should be evicted');
      const pinnedSurfSlot = after1.slots.find((s) => s.title === 'Pinned Telemetry');
      assert.ok(pinnedSurfSlot?.pinned);

      // Now ALL 3 secondary slots are pinned! Another stage="side" call MUST NOT evict Master or any pinned slot.
      const revBeforeFull = after1.revision;
      const res2 = await driver.invokeTool('sess-lead', 'p2', 'present_artifact', {
        kind: 'surface',
        title: 'Extra Surface',
        surface: { blocks: [{ kind: 'callout', body: 'Should not evict pinned slots' }] },
        stage: 'side',
      });
      assert.equal(res2.error, undefined);
      assert.match(res2.text, /pinned/i);

      const after2 = workspaces.getState(DEFAULT_SPACE_ID).spec;
      assert.equal(after2.revision, revBeforeFull);
      assert.deepEqual(
        after2.slots.map((s) => s.id),
        after1.slots.map((s) => s.id),
      );

      // Live-patching the already-staged pinned surface still succeeds in place and keeps pinned=true!
      const res3 = await driver.invokeTool('sess-lead', 'p3', 'present_artifact', {
        id: pinnedSurfSlot!.artifactId,
        kind: 'surface',
        title: 'Pinned Telemetry (Rev 2)',
        surface: { blocks: [{ kind: 'callout', body: 'Updated in place' }] },
        stage: 'side',
      });
      assert.equal(res3.error, undefined);
      assert.match(res3.text, /Live-patched surface .*rev 2.*stage=side/);
      const after3 = workspaces.getState(DEFAULT_SPACE_ID).spec;
      assert.equal(after3.slots.length, 4);
      assert.ok(after3.slots.some((s) => s.artifactId === pinnedSurfSlot!.artifactId && s.title === 'Pinned Telemetry (Rev 2)' && s.pinned));
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('caps long artifact titles to 80 chars on workspace slots and rejects invalid stage values', async () => {
    const { db, workspaces, driver, messaging } = await setupStack();
    try {
      const longTitle = 'A'.repeat(110);
      const res = await driver.invokeTool('sess-lead', 'lt-1', 'present_artifact', {
        kind: 'surface',
        title: longTitle,
        surface: { blocks: [{ kind: 'callout', body: 'ok' }] },
        stage: 'side',
      });
      assert.equal(res.error, undefined);
      const spec = workspaces.getState(DEFAULT_SPACE_ID).spec;
      assert.equal(spec.slots[1]!.title?.length, 80);

      const badStage = await driver.invokeTool('sess-lead', 'bad-stage', 'present_artifact', {
        kind: 'surface',
        title: 'Bad stage',
        surface: { blocks: [{ kind: 'callout', body: 'ok' }] },
        stage: 'floating',
      });
      assert.equal(badStage.error, true);
      assert.match(badStage.text, /stage must be one of/i);
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('enforces creator ownership on live-patching and allows draft documents to request review on patch', async () => {
    const { db, spaces, messaging } = await setupStack();
    try {
      const own = spaces.presentFromAgent('sess-a', 'own-1', {
        kind: 'document',
        title: 'Draft Spec',
        content: '# Draft v1',
      });
      // Another session cannot overwrite sess-a's artifact
      assert.throws(
        () =>
          spaces.presentFromAgent('sess-b', 'hijack-1', {
            id: own.id,
            kind: 'document',
            title: 'Hijacked',
            content: 'overwritten',
          }),
        (err: unknown) => err instanceof DriveError && err.status === 403,
      );

      // Human-created artifact cannot be live-patched by any agent session
      const humanArt = spaces.createArtifact(DEFAULT_SPACE_ID, {
        kind: 'document',
        title: 'Oskar Private Note',
        content: 'human content',
      });
      assert.throws(
        () =>
          spaces.presentFromAgent('sess-a', 'hijack-human', {
            id: humanArt.artifact.id,
            kind: 'document',
            title: 'Mutated',
            content: 'nope',
          }),
        (err: unknown) => err instanceof DriveError && err.status === 403,
      );

      // Creator patching an ordinary draft with requestFeedback: true promotes it to review
      const patched = spaces.presentFromAgent('sess-a', 'own-2', {
        id: own.id,
        kind: 'document',
        title: 'Ready for Review',
        content: '# Spec v2',
        requestFeedback: true,
      });
      assert.equal(patched.updated, true);
      const row = db.sql.prepare('SELECT request_feedback, review_state FROM artifacts WHERE id = ?').get(own.id) as {
        request_feedback: number;
        review_state: string | null;
      };
      assert.equal(row.request_feedback, 1);
      assert.equal(row.review_state, 'review');
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('preserves pinned slots during focus/takeover and prevents pinned:false from clearing an existing pin', async () => {
    const { db, workspaces, driver, messaging } = await setupStack();
    try {
      workspaces.mutate(
        DEFAULT_SPACE_ID,
        {
          mode: 'split',
          slots: [
            { id: 'main', kind: 'thread', sessionId: 'sess-lead' },
            { id: 'pin-mission', kind: 'mission', title: 'Mission Board', pinned: true },
          ],
        },
        { by: 'human' },
      );

      // focus & takeover must preserve Oskar's pinned Mission Board
      const resFocus = await driver.invokeTool('sess-lead', 'pf-1', 'present_artifact', {
        kind: 'surface',
        title: 'Pinned Check Surface',
        surface: { blocks: [{ kind: 'callout', body: 'hi' }] },
        stage: 'focus',
        pinned: true,
      });
      assert.equal(resFocus.error, undefined);
      assert.match(resFocus.text, /preserved the user’s pinned slots/i);
      const afterFocus = workspaces.getState(DEFAULT_SPACE_ID).spec;
      assert.equal(afterFocus.mode, 'split');
      assert.ok(afterFocus.slots.some((s) => s.id === 'pin-mission' && s.pinned === true));

      const surfaceSlot = afterFocus.slots.find((s) => s.kind === 'artifact')!;
      assert.equal(surfaceSlot.pinned, true);

      // takeover must ALSO preserve pinned slots
      const resTakeover = await driver.invokeTool('sess-lead', 'pf-2', 'present_artifact', {
        kind: 'surface',
        title: 'Another Surface',
        surface: { blocks: [{ kind: 'callout', body: 'hi2' }] },
        stage: 'takeover',
      });
      assert.equal(resTakeover.error, undefined);
      const afterTakeover = workspaces.getState(DEFAULT_SPACE_ID).spec;
      assert.equal(afterTakeover.mode, 'split');
      assert.ok(afterTakeover.slots.some((s) => s.id === 'pin-mission' && s.pinned === true));
      assert.ok(afterTakeover.slots.some((s) => s.artifactId === surfaceSlot.artifactId && s.pinned === true));

      // stage="side" with pinned:false must NOT unpin an already-pinned slot, and live-patch discloses layout-only Undo
      const resNoUnpin = await driver.invokeTool('sess-lead', 'pf-3', 'present_artifact', {
        id: surfaceSlot.artifactId,
        kind: 'surface',
        title: 'Still Pinned',
        surface: { blocks: [{ kind: 'callout', body: 'still pinned' }] },
        stage: 'side',
        pinned: false,
      });
      assert.equal(resNoUnpin.error, undefined);
      assert.match(resNoUnpin.text, /Stage Undo restores slot layout; artifact content remains at rev 2/i);
      const afterSide = workspaces.getState(DEFAULT_SPACE_ID).spec;
      assert.ok(afterSide.slots.some((s) => s.artifactId === surfaceSlot.artifactId && s.pinned === true));

      // When all 4 slots are pinned, focus & takeover MUST skip instead of dropping the 4th pin
      workspaces.mutate(
        DEFAULT_SPACE_ID,
        {
          mode: 'grid',
          slots: [
            { id: 'p1', kind: 'thread', sessionId: 'sess-lead', pinned: true },
            { id: 'p2', kind: 'mission', title: 'Mission', pinned: true },
            { id: 'p3', kind: 'changes', sessionId: 'sess-lead', pinned: true },
            { id: 'p4', kind: 'terminal', sessionId: 'sess-lead', pinned: true },
          ],
        },
        { by: 'human' },
      );
      const revBefore4Pins = workspaces.getState(DEFAULT_SPACE_ID).spec.revision;
      for (const mode of ['focus', 'takeover'] as const) {
        const resSkip = await driver.invokeTool('sess-lead', `pf-4-${mode}`, 'present_artifact', {
          kind: 'surface',
          title: `Blocked ${mode}`,
          surface: { blocks: [{ kind: 'callout', body: 'must not drop 4th pin' }] },
          stage: mode,
        });
        assert.equal(resSkip.error, undefined);
        assert.match(resSkip.text, /skipped because existing slots are pinned/i);
        const after4 = workspaces.getState(DEFAULT_SPACE_ID).spec;
        assert.equal(after4.revision, revBefore4Pins);
        assert.deepEqual(after4.slots.map((s) => s.id), ['p1', 'p2', 'p3', 'p4']);
      }
    } finally {
      messaging.close();
      db.close();
    }
  });

  it('supports list_artifacts, read_artifact, surgical cross-session patch_artifact, and non-destructive revision restore', async () => {
    const db = Db.in(makeTempDir('superspace-patch-'));
    const spaces = new Spaces(db);
    const driver = new FakeDriver();
    driver.addSession('sess-creator');
    driver.addSession('sess-editor');
    const messaging = new Messaging(driver as unknown as Driver, {
      db,
      presentArtifact: (caller, key, opts) => spaces.presentFromAgent(caller, key, opts),
      listArtifacts: (space) => spaces.listSpaceArtifacts(space),
      readArtifact: (artifactId, opts) => spaces.readArtifactById(artifactId, opts),
      patchArtifact: (caller, key, opts) => spaces.patchFromAgent(caller, key, opts),
    });
    await messaging.load();
    messaging.start();
    try {
      // Creator makes a visual artifact.
      const created = await driver.invokeTool('sess-creator', 'art-create-1', 'present_artifact', {
        kind: 'visual',
        title: 'Demo Card',
        content: '<div class="card"><h1>Hello</h1><p>Alpha</p><p>Alpha</p></div>',
        interactive: true,
      });
      assert.equal(created.error, undefined);
      const idMatch = created.text.match(/\((visual:[^,)]+)/);
      assert.ok(idMatch?.[1]);
      const artId = idMatch[1];

      // Another session lists & reads it cleanly.
      const listed = await driver.invokeTool('sess-editor', 'art-list-1', 'list_artifacts', {});
      assert.equal(listed.error, undefined);
      const listJson = JSON.parse(listed.text) as { artifacts: Array<{ id: string; title: string; revision: number }> };
      assert.ok(listJson.artifacts.some((a) => a.id === artId && a.title === 'Demo Card' && a.revision === 1));

      const readRes = await driver.invokeTool('sess-editor', 'art-read-1', 'read_artifact', { id: artId });
      assert.equal(readRes.error, undefined);
      const readJson = JSON.parse(readRes.text) as { id: string; content: string; revision: number };
      assert.equal(readJson.id, artId);
      assert.match(readJson.content, /<h1>Hello<\/h1>/);

      // Ambiguous edit without replaceAll fails cleanly without mutating.
      const ambiguous = await driver.invokeTool('sess-editor', 'art-patch-ambig', 'patch_artifact', {
        id: artId,
        edits: [{ old: '<p>Alpha</p>', new: '<p>Beta</p>' }],
      });
      assert.equal(ambiguous.error, true);
      assert.match(ambiguous.text, /matched multiple places/i);

      // Surgical cross-session patch succeeds and snapshots rev 1.
      const patched = await driver.invokeTool('sess-editor', 'art-patch-1', 'patch_artifact', {
        id: artId,
        edits: [
          { old: '<h1>Hello</h1>', new: '<h1>Updated</h1>' },
          { old: '<p>Alpha</p>', new: '<p>Beta</p>', replaceAll: true },
        ],
      });
      assert.equal(patched.error, undefined);
      assert.match(patched.text, /rev 2/);

      // Replay with same callKey is a no-op and does not bump revision.
      const replayed = await driver.invokeTool('sess-editor', 'art-patch-1', 'patch_artifact', {
        id: artId,
        edits: [{ old: '<h1>Hello</h1>', new: '<h1>Updated</h1>' }],
      });
      assert.equal(replayed.error, undefined);
      const afterPatch = spaces.readArtifactById(artId);
      assert.equal(afterPatch.revision, 2);
      assert.equal(afterPatch.content, '<div class="card"><h1>Updated</h1><p>Beta</p><p>Beta</p></div>');
      assert.deepEqual(afterPatch.previousRevisions, [1]);

      // Restoring rev 1 restores original HTML and snapshots rev 2 so Undo is itself reversible.
      const restored = spaces.restoreArtifactRevision(DEFAULT_SPACE_ID, artId, 1);
      assert.equal(restored.artifact.revision, 3);
      assert.equal(restored.artifact.content, '<div class="card"><h1>Hello</h1><p>Alpha</p><p>Alpha</p></div>');
      const revs = spaces.listArtifactRevisions(DEFAULT_SPACE_ID, artId);
      assert.deepEqual(
        revs.map((r) => r.revision),
        [2, 1],
      );
    } finally {
      messaging.close();
      db.close();
    }
  });
});
