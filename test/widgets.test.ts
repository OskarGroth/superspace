import { afterEach, describe, it } from 'vitest';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type {
  MissionSnapshot,
  PreviewStatus,
  QuotaSnapshot,
  SessionSummary,
  WidgetScope,
} from '../shared/types.ts';
import { Db } from '../server/db.ts';
import { DriveError } from '../server/driver.ts';
import { DEFAULT_SPACE_ID } from '../server/spaces.ts';
import {
  BUILTIN_WIDGET_TEMPLATES,
  buildWidgetProjection,
  MAX_WIDGET_DESCRIPTION_CHARS,
  MAX_WIDGET_HTML_BYTES,
  MAX_WIDGET_NAME_CHARS,
  WidgetRegistry,
  type WidgetProjectionSource,
  type WidgetRegistryOptions,
} from '../server/widgets.ts';
import { buildInteractiveDocument } from '../web/src/sandbox.ts';

const tempDirs: string[] = [];

function createTempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), 'superspace-widgets-'));
  tempDirs.push(dir);
  return dir;
}

function makeRegistry(opts: WidgetRegistryOptions = {}): { dir: string; db: Db; registry: WidgetRegistry } {
  const dir = createTempDir();
  const db = Db.in(dir);
  return { dir, db, registry: new WidgetRegistry(db, opts) };
}

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

describe('WidgetRegistry — SQLite CRUD, persistence & security invariants', () => {
  it('creates, lists, updates, deletes, and persists widgets across DB reopen', () => {
    let clock = 1_730_000_000_000;
    const { dir, db, registry } = makeRegistry({ now: () => clock });
    let w1Id = '';
    let w2Id = '';

    try {
      const w1 = registry.createWidget({
        name: '  Build Monitor  ',
        description: '  Tracks live sessions  ',
        scopes: ['sessions', 'sessions', 'missions'],
        html: '<div id="app">v1</div>',
        enabled: true, // direct human call (no creatorSession) may enable
      });
      w1Id = w1.id;

      assert.ok(w1.id.startsWith('widget:'));
      assert.equal(w1.id.length, 'widget:'.length + 10);
      assert.equal(w1.spaceId, DEFAULT_SPACE_ID);
      assert.equal(w1.name, 'Build Monitor');
      assert.equal(w1.description, 'Tracks live sessions');
      assert.deepEqual(w1.scopes, ['sessions', 'missions']);
      assert.equal(w1.html, '<div id="app">v1</div>');
      assert.equal(w1.hasRollback, false);
      assert.equal(w1.revision, 1);
      assert.equal(w1.enabled, true);
      assert.equal(w1.creatorSession, undefined);
      assert.equal(w1.createdAt, clock);
      assert.equal(w1.updatedAt, clock);

      clock += 1000;
      const w2 = registry.createWidget({
        spaceId: 'space-design',
        name: 'Quota Card',
        scopes: ['quota'],
        html: '<p>quota</p>',
      });
      w2Id = w2.id;
      assert.equal(w2.spaceId, 'space-design');
      assert.equal(w2.enabled, false);

      assert.equal(registry.listWidgets().length, 2);
      assert.deepEqual(
        registry.listWidgets(DEFAULT_SPACE_ID).map((w) => w.id),
        [w1Id],
      );
      assert.deepEqual(
        registry.listWidgets('space-design').map((w) => w.id),
        [w2Id],
      );

      clock += 2000;
      const updated = registry.updateWidget(w1Id, {
        name: 'Build Monitor v2',
        description: null,
        html: '<div id="app">v2</div>',
      });
      assert.equal(updated.name, 'Build Monitor v2');
      assert.equal(updated.description, undefined);
      assert.equal(updated.html, '<div id="app">v2</div>');
      assert.equal(updated.hasRollback, true);
      assert.equal(updated.revision, 2);
      assert.equal(updated.enabled, true); // human update keeps enabled state
      assert.equal(updated.updatedAt, clock);

      assert.equal(registry.deleteWidget(w2Id), true);
      assert.equal(registry.deleteWidget(w2Id), false);
      assert.equal(registry.getWidget(w2Id), undefined);
    } finally {
      db.close();
    }

    // Reopen database from disk and verify durability.
    const reopened = Db.in(dir);
    try {
      const registry2 = new WidgetRegistry(reopened);
      const list = registry2.listWidgets();
      assert.equal(list.length, 1);
      const restored = registry2.getWidget(w1Id);
      assert.ok(restored);
      assert.equal(restored.name, 'Build Monitor v2');
      assert.equal(restored.html, '<div id="app">v2</div>');
      assert.equal(restored.hasRollback, true);
      assert.equal(restored.revision, 2);
      assert.equal(restored.enabled, true);
    } finally {
      reopened.close();
    }
  });

  it('forces enabled=false on agent-proposed widgets and resets enabled=false on agent html/scope updates', () => {
    let clock = 1_730_000_010_000;
    const { db, registry } = makeRegistry({ now: () => clock });
    try {
      // Even when enabled: true is passed, creatorSession forces enabled: false.
      const agentWidget = registry.createWidget({
        name: 'Agent Dashboard',
        scopes: ['sessions'],
        html: '<div>v1</div>',
        creatorSession: 'sess-agent-42',
        enabled: true,
      });
      assert.equal(agentWidget.enabled, false);
      assert.equal(agentWidget.creatorSession, 'sess-agent-42');

      // proposedBy: 'agent' also forces enabled: false even without creatorSession.
      const proposedWidget = registry.createWidget({
        name: 'Proposed Card',
        scopes: ['quota'],
        html: '<div>q</div>',
        proposedBy: 'agent',
        enabled: true,
      });
      assert.equal(proposedWidget.enabled, false);

      // Human explicitly enables the widget.
      clock += 1000;
      const enabled = registry.setEnabled(agentWidget.id, true);
      assert.equal(enabled.enabled, true);

      // Metadata-only agent update (same html & scopes) keeps enabled: true.
      clock += 1000;
      const renamed = registry.updateWidget(agentWidget.id, {
        name: 'Agent Dashboard Renamed',
        fromAgent: true,
      });
      assert.equal(renamed.enabled, true);
      assert.equal(renamed.hasRollback, false);

      // Agent HTML update saves prev_html and resets enabled to false for re-approval!
      clock += 1000;
      const htmlChanged = registry.updateWidget(agentWidget.id, {
        html: '<div>v2-from-agent</div>',
        fromAgent: true,
      });
      assert.equal(htmlChanged.enabled, false);
      assert.equal(htmlChanged.hasRollback, true);
      assert.equal(htmlChanged.revision, 3);

      // Re-enable, then agent expands scopes -> resets enabled to false!
      registry.setEnabled(agentWidget.id, true);
      clock += 1000;
      const scopesChanged = registry.updateWidget(agentWidget.id, {
        scopes: ['sessions', 'previews'],
        fromAgent: true,
      });
      assert.equal(scopesChanged.enabled, false);
      assert.deepEqual(scopesChanged.scopes, ['sessions', 'previews']);
      assert.equal(scopesChanged.revision, 4);
    } finally {
      db.close();
    }
  });

  it('supports human enable/disable and 1-click rollback, throwing 409 when no previous revision exists', () => {
    let clock = 1_730_000_020_000;
    const { db, registry } = makeRegistry({ now: () => clock });
    try {
      const w = registry.createWidget({
        name: 'Rollback Target',
        scopes: ['missions'],
        html: '<p>original</p>',
      });
      assert.equal(w.hasRollback, false);
      assert.throws(
        () => registry.rollbackWidget(w.id),
        (err) => err instanceof DriveError && err.status === 409,
      );

      registry.setEnabled(w.id, true);
      clock += 500;
      const v2 = registry.updateWidget(w.id, { html: '<p>broken-v2</p>' });
      assert.equal(v2.hasRollback, true);
      assert.equal(v2.revision, 2);

      clock += 500;
      const rolled = registry.rollbackWidget(w.id);
      assert.equal(rolled.html, '<p>original</p>');
      assert.equal(rolled.hasRollback, false);
      assert.equal(rolled.revision, 3);
      assert.equal(rolled.enabled, true);

      // Second consecutive rollback must throw DriveError(409).
      assert.throws(
        () => registry.rollbackWidget(w.id),
        (err) => err instanceof DriveError && err.status === 409,
      );

      // Disable and verify.
      const disabled = registry.setEnabled(w.id, false);
      assert.equal(disabled.enabled, false);

      // Missing widget returns 404.
      assert.throws(
        () => registry.setEnabled('widget:missing', true),
        (err) => err instanceof DriveError && err.status === 404,
      );
      assert.throws(
        () => registry.rollbackWidget('widget:missing'),
        (err) => err instanceof DriveError && err.status === 404,
      );
    } finally {
      db.close();
    }
  });

  it('validates unknown scopes, empty/long names, long descriptions, and >128 KiB HTML', () => {
    const { db, registry } = makeRegistry();
    try {
      // Unknown scope rejected with 400
      assert.throws(
        () =>
          registry.createWidget({
            name: 'Bad Scope',
            scopes: ['sessions', 'filesystem' as unknown as WidgetScope],
            html: '<div>hi</div>',
          }),
        (err) => err instanceof DriveError && err.status === 400,
      );

      // Empty name rejected with 400
      assert.throws(
        () =>
          registry.createWidget({
            name: '   ',
            scopes: ['sessions'],
            html: '<div>hi</div>',
          }),
        (err) => err instanceof DriveError && err.status === 400,
      );

      // Overlong name rejected with 400
      assert.throws(
        () =>
          registry.createWidget({
            name: 'a'.repeat(MAX_WIDGET_NAME_CHARS + 1),
            scopes: ['sessions'],
            html: '<div>hi</div>',
          }),
        (err) => err instanceof DriveError && err.status === 400,
      );

      // Overlong description rejected with 400
      assert.throws(
        () =>
          registry.createWidget({
            name: 'Valid',
            description: 'd'.repeat(MAX_WIDGET_DESCRIPTION_CHARS + 1),
            scopes: ['sessions'],
            html: '<div>hi</div>',
          }),
        (err) => err instanceof DriveError && err.status === 400,
      );

      // Empty HTML rejected with 400
      assert.throws(
        () =>
          registry.createWidget({
            name: 'Valid',
            scopes: [],
            html: '   ',
          }),
        (err) => err instanceof DriveError && err.status === 400,
      );

      // >128 KiB HTML rejected with 400 (including multi-byte UTF-8 boundary)
      const exactLimit = 'x'.repeat(MAX_WIDGET_HTML_BYTES);
      const ok = registry.createWidget({
        name: 'Exact 128 KiB',
        scopes: [],
        html: exactLimit,
      });
      assert.equal(ok.html.length, MAX_WIDGET_HTML_BYTES);

      assert.throws(
        () =>
          registry.createWidget({
            name: 'Too Large',
            scopes: [],
            html: `${exactLimit}y`,
          }),
        (err) => err instanceof DriveError && err.status === 400,
      );
    } finally {
      db.close();
    }
  });
});

describe('buildWidgetProjection — strict scope isolation & field sanitization', () => {
  const fullSource: WidgetProjectionSource = {
    sessions: [
      {
        id: 'sess-1',
        backend: 'claude',
        project: { key: 'superspace', name: 'Superspace', path: '/Users/demo/superspace' },
        cwd: '/Users/demo/superspace/.worktree/secret',
        title: 'Build Track 8B',
        lastActivity: 1_730_000_500_000,
        size: 1024,
        status: 'working',
        attention: 'approval',
        waitingFor: 'Approve rm -rf /tmp/secret',
        pendingCount: 1,
        pendingVersion: 'v1',
        error: 'Internal stack trace /Users/demo/.claude/secret',
        agentNote: 'Private host agent note',
        profile: 'work',
        parent: 'sess-parent',
        glance: 'Running vitest suite',
      } satisfies SessionSummary,
    ],
    missions: {
      tasks: [
        {
          id: 'task:1',
          spaceId: 'main',
          title: 'Ship Widgets',
          description: 'Sensitive internal task description',
          status: 'in_progress',
          ownerSession: 'sess-1',
          creatorSession: 'oskar',
          cohortId: 'cohort-1',
          dependsOn: ['task:0'],
          outcomeArtifactId: 'document:1',
          outcomeNote: 'Sensitive outcome note',
          createdAt: 100,
          updatedAt: 200,
        },
      ],
      cohorts: [
        {
          cohortId: 'cohort-1',
          parentSession: 'sess-parent',
          createdAt: 100,
          members: [{ childSession: 'sess-1', settled: false }],
        },
      ],
      alerts: [
        {
          id: 'alert-1',
          kind: 'task_stalled',
          title: 'Stalled',
          detail: 'Secret alert detail',
          since: 100,
          alertCount: 1,
          dismissed: false,
        },
        {
          id: 'alert-2',
          kind: 'tool_loop',
          title: 'Dismissed alert',
          detail: 'Should not be counted',
          since: 100,
          alertCount: 1,
          dismissed: true,
        },
      ],
    } satisfies MissionSnapshot,
    quota: {
      updatedAt: 1_730_000_600_000,
      providers: [
        {
          backend: 'claude',
          status: 'ok',
          remainingPercent: 84,
          resetsAt: 1_730_010_000_000,
          windows: [{ label: '5h', remainingPercent: 84, status: 'ok' }],
          updatedAt: 1_730_000_600_000,
          source: 'claude-stream',
        },
      ],
    } satisfies QuotaSnapshot,
    previews: {
      enabled: true,
      activePort: 5173,
      activeGen: 4,
      resetToken: 'super-secret-reset-token-999',
      origin: 'https://mac-studio.tailnet.ts.net:8443',
      tailnetConfigured: true,
      setupHint: 'tailscale serve ...',
      ports: [
        {
          port: 5173,
          pid: 48123,
          command: 'vite',
          cwd: '/Users/demo/superspace',
          sessionId: 'sess-1',
          sessionTitle: 'Build Track 8B',
        },
      ],
    } satisfies PreviewStatus,
  };

  it('includes ONLY declared scopes and omits undeclared scopes completely', () => {
    const onlySessions = buildWidgetProjection(['sessions'], fullSource);
    assert.deepEqual(Object.keys(onlySessions), ['sessions']);
    assert.equal(onlySessions.missions, undefined);
    assert.equal(onlySessions.quota, undefined);
    assert.equal(onlySessions.previews, undefined);

    const none = buildWidgetProjection([], fullSource);
    assert.deepEqual(none, {});
  });

  it('strips sensitive fields from sessions, missions, and previews projections', () => {
    const all = buildWidgetProjection(['sessions', 'missions', 'quota', 'previews'], fullSource);

    // Sessions sanitization
    assert.ok(all.sessions);
    assert.equal(all.sessions.length, 1);
    const s = all.sessions[0] as Record<string, unknown>;
    assert.deepEqual(s, {
      id: 'sess-1',
      title: 'Build Track 8B',
      backend: 'claude',
      status: 'working',
      attention: 'approval',
      projectName: 'Superspace',
      lastActivity: 1_730_000_500_000,
      glance: 'Running vitest suite',
    });
    for (const forbidden of ['cwd', 'error', 'waitingFor', 'agentNote', 'project', 'profile', 'parent']) {
      assert.equal(forbidden in s, false, `session projection leaked "${forbidden}"`);
    }

    // Missions sanitization (counts only active, non-dismissed alerts)
    assert.ok(all.missions);
    assert.equal(all.missions.alertCount, 1);
    assert.equal('alerts' in all.missions, false);
    assert.equal('cohorts' in all.missions, false);
    const t = all.missions.tasks[0] as Record<string, unknown>;
    assert.deepEqual(t, {
      id: 'task:1',
      title: 'Ship Widgets',
      status: 'in_progress',
      ownerSession: 'sess-1',
      dependsOn: ['task:0'],
    });
    for (const forbidden of ['description', 'outcomeNote', 'creatorSession', 'cohortId', 'spaceId']) {
      assert.equal(forbidden in t, false, `mission task projection leaked "${forbidden}"`);
    }

    // Quota passthrough
    assert.ok(all.quota);
    assert.equal(all.quota.providers[0]?.remainingPercent, 84);

    // Previews sanitization
    assert.ok(all.previews);
    const prev = all.previews as Record<string, unknown>;
    assert.deepEqual(prev, {
      enabled: true,
      activePort: 5173,
      ports: [{ port: 5173, command: 'vite', sessionTitle: 'Build Track 8B' }],
    });
    for (const forbidden of ['origin', 'resetToken', 'activeGen', 'tailnetConfigured', 'setupHint']) {
      assert.equal(forbidden in prev, false, `previews projection leaked "${forbidden}"`);
    }
    const port0 = all.previews.ports[0] as Record<string, unknown>;
    for (const forbidden of ['pid', 'cwd', 'sessionId']) {
      assert.equal(forbidden in port0, false, `port projection leaked "${forbidden}"`);
    }
  });
});

describe('BUILTIN_WIDGET_TEMPLATES & sandbox bridge document', () => {
  it('validates all built-in templates cleanly through WidgetRegistry.createWidget and builds sandbox docs', () => {
    const { db, registry } = makeRegistry();
    try {
      assert.equal(BUILTIN_WIDGET_TEMPLATES.length, 2);
      assert.deepEqual(
        BUILTIN_WIDGET_TEMPLATES.map((t) => t.id),
        ['space-pulse', 'quota-radar'],
      );

      for (const tpl of BUILTIN_WIDGET_TEMPLATES) {
        const created = registry.createWidget({
          name: tpl.name,
          description: tpl.description,
          scopes: tpl.scopes,
          html: tpl.html,
          enabled: true,
        });
        assert.equal(created.enabled, true);
        assert.deepEqual(created.scopes, tpl.scopes);
        assert.ok(Buffer.byteLength(created.html, 'utf8') < MAX_WIDGET_HTML_BYTES);

        const doc = buildInteractiveDocument(created.html, { '--accent': '#0071e3' }, 'light', 'tok1234567890');
        assert.ok(doc.includes('Content-Security-Policy'));
        assert.ok(doc.includes("connect-src 'none'"));
        assert.ok(doc.includes('onSuperspaceData'));
        assert.ok(doc.includes('superspace:data'));
        assert.ok(doc.includes('tok1234567890'));
      }
    } finally {
      db.close();
    }
  });
});
