// Host-owned Malleable Declarative Sandboxed Widget Registry (SQLite-backed)
// and strictly scope-filtered read-only projection builder.
//
// Security invariants (AGENTS.md):
// - Widgets NEVER execute in-process on the host or same-origin in the browser.
// - Agent-proposed widgets (`creatorSession` set or `proposedBy === 'agent'`) ALWAYS start
//   disabled (`enabled: false`); only Oskar can explicitly enable them.
// - Agent updates that change `html` or `scopes` automatically reset `enabled` to `false`
//   and preserve `prev_html` for 1-click rollback.
// - `buildWidgetProjection` strictly allowlists both top-level scopes (`WIDGET_SCOPES`) and
//   per-scope fields, stripping `cwd`, `origin`, `resetToken`, `pid`, `error`, `waitingFor`,
//   and all other sensitive host/session metadata.

import { randomUUID } from 'node:crypto';
import {
  WIDGET_SCOPES,
  type MissionSnapshot,
  type PreviewStatus,
  type QuotaSnapshot,
  type SessionSummary,
  type WidgetManifest,
  type WidgetProjection,
  type WidgetScope,
} from '../shared/types.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { DEFAULT_SPACE_ID } from './spaces.ts';

export const MAX_WIDGET_NAME_CHARS = 80;
export const MAX_WIDGET_DESCRIPTION_CHARS = 400;
export const MAX_WIDGET_HTML_BYTES = 128 * 1024;

const ALLOWED_SCOPE_SET = new Set<string>(WIDGET_SCOPES);

export interface WidgetRegistryOptions {
  /** Injectable clock for deterministic timestamps in tests (defaults to `Date.now`). */
  now?: () => number;
}

export interface CreateWidgetInput {
  spaceId?: string;
  name: string;
  description?: string;
  scopes: WidgetScope[];
  html: string;
  creatorSession?: string;
  enabled?: boolean;
  proposedBy?: 'human' | 'agent';
}

export interface UpdateWidgetPatch {
  name?: string;
  description?: string | null;
  scopes?: WidgetScope[];
  html?: string;
  fromAgent?: boolean;
}

export interface WidgetProjectionSource {
  sessions?: SessionSummary[];
  missions?: MissionSnapshot;
  quota?: QuotaSnapshot;
  previews?: PreviewStatus;
}

export interface BuiltinWidgetTemplate {
  id: string;
  name: string;
  description: string;
  scopes: WidgetScope[];
  html: string;
}

interface WidgetRow {
  id: string;
  space_id: string;
  name: string;
  description: string | null;
  scopes_json: string;
  html: string;
  prev_html: string | null;
  revision: number;
  enabled: number;
  creator_session: string | null;
  created_at: number;
  updated_at: number;
}

function isWidgetScope(value: unknown): value is WidgetScope {
  return typeof value === 'string' && ALLOWED_SCOPE_SET.has(value);
}

function validateName(raw: unknown): string {
  if (typeof raw !== 'string') {
    throw new DriveError(400, 'Widget name must be a non-empty string.');
  }
  const trimmed = raw.trim();
  if (!trimmed) {
    throw new DriveError(400, 'Widget name must be non-empty.');
  }
  if (trimmed.length > MAX_WIDGET_NAME_CHARS) {
    throw new DriveError(400, `Widget name must be ${MAX_WIDGET_NAME_CHARS} characters or fewer.`);
  }
  return trimmed;
}

function validateDescription(raw: unknown): string | undefined {
  if (raw === undefined || raw === null) return undefined;
  if (typeof raw !== 'string') {
    throw new DriveError(400, 'Widget description must be a string.');
  }
  const trimmed = raw.trim();
  if (!trimmed) return undefined;
  if (trimmed.length > MAX_WIDGET_DESCRIPTION_CHARS) {
    throw new DriveError(400, `Widget description must be ${MAX_WIDGET_DESCRIPTION_CHARS} characters or fewer.`);
  }
  return trimmed;
}

function validateHtml(raw: unknown): string {
  if (typeof raw !== 'string') {
    throw new DriveError(400, 'Widget HTML must be a non-empty string.');
  }
  if (!raw.trim()) {
    throw new DriveError(400, 'Widget HTML must be non-empty.');
  }
  const bytes = Buffer.byteLength(raw, 'utf8');
  if (bytes > MAX_WIDGET_HTML_BYTES) {
    throw new DriveError(
      400,
      `Widget HTML exceeds maximum size of ${MAX_WIDGET_HTML_BYTES} bytes (${Math.round(MAX_WIDGET_HTML_BYTES / 1024)} KiB).`,
    );
  }
  return raw;
}

/** Validates and deduplicates declared widget scopes against the closed `WIDGET_SCOPES` allowlist. */
export function validateWidgetScopes(raw: unknown): WidgetScope[] {
  if (!Array.isArray(raw)) {
    throw new DriveError(400, 'Widget scopes must be an array.');
  }
  const out: WidgetScope[] = [];
  const seen = new Set<WidgetScope>();
  for (const item of raw) {
    if (!isWidgetScope(item)) {
      throw new DriveError(
        400,
        `Unknown widget scope "${String(item)}". Allowed scopes: ${WIDGET_SCOPES.join(', ')}.`,
      );
    }
    if (!seen.has(item)) {
      seen.add(item);
      out.push(item);
    }
  }
  return out;
}

function normalizeSpaceId(raw: string | undefined): string {
  if (raw === undefined) return DEFAULT_SPACE_ID;
  const trimmed = raw.trim();
  if (!trimmed) {
    throw new DriveError(400, 'Widget spaceId must be non-empty when provided.');
  }
  return trimmed;
}

function normalizeOptionalSession(raw: string | undefined): string | undefined {
  if (raw === undefined) return undefined;
  const trimmed = raw.trim();
  return trimmed ? trimmed : undefined;
}

function parseStoredScopes(scopesJson: string): WidgetScope[] {
  try {
    const parsed: unknown = JSON.parse(scopesJson);
    if (!Array.isArray(parsed)) return [];
    const out: WidgetScope[] = [];
    const seen = new Set<WidgetScope>();
    for (const item of parsed) {
      if (isWidgetScope(item) && !seen.has(item)) {
        seen.add(item);
        out.push(item);
      }
    }
    return out;
  } catch {
    return [];
  }
}

function scopesDiffer(prev: readonly WidgetScope[], next: readonly WidgetScope[]): boolean {
  if (prev.length !== next.length) return true;
  const prevSet = new Set(prev);
  for (const s of next) {
    if (!prevSet.has(s)) return true;
  }
  return false;
}

function rowToManifest(row: WidgetRow): WidgetManifest {
  return {
    id: row.id,
    spaceId: row.space_id,
    name: row.name,
    ...(row.description !== null && row.description !== '' ? { description: row.description } : {}),
    scopes: parseStoredScopes(row.scopes_json),
    html: row.html,
    hasRollback: row.prev_html !== null,
    revision: Number(row.revision),
    enabled: Boolean(row.enabled),
    ...(row.creator_session !== null && row.creator_session !== '' ? { creatorSession: row.creator_session } : {}),
    createdAt: Number(row.created_at),
    updatedAt: Number(row.updated_at),
  };
}

/**
 * Pure projection builder that strictly filters host state to the widget's declared scopes
 * and strips sensitive paths, credentials, tokens, process IDs, and internal error/prompt text.
 */
export function buildWidgetProjection(
  scopes: readonly WidgetScope[],
  source: WidgetProjectionSource,
): WidgetProjection {
  const allowed = new Set<WidgetScope>();
  for (const s of scopes) {
    if (isWidgetScope(s)) allowed.add(s);
  }

  const projection: WidgetProjection = {};

  if (allowed.has('sessions') && source.sessions !== undefined) {
    projection.sessions = source.sessions.map((s) => ({
      id: s.id,
      title: s.title,
      ...(s.backend !== undefined ? { backend: s.backend } : {}),
      status: s.status,
      ...(s.attention !== undefined ? { attention: s.attention } : {}),
      projectName: s.project.name,
      lastActivity: s.lastActivity,
      ...(s.glance !== undefined ? { glance: s.glance } : {}),
    }));
  }

  if (allowed.has('missions') && source.missions !== undefined) {
    const activeAlerts = source.missions.alerts.filter((a) => !a.dismissed);
    projection.missions = {
      tasks: source.missions.tasks.map((t) => ({
        id: t.id,
        title: t.title,
        status: t.status,
        ...(t.ownerSession !== undefined ? { ownerSession: t.ownerSession } : {}),
        dependsOn: [...t.dependsOn],
      })),
      alertCount: activeAlerts.length,
    };
  }

  if (allowed.has('quota') && source.quota !== undefined) {
    projection.quota = {
      updatedAt: source.quota.updatedAt,
      providers: source.quota.providers.map((p) => ({
        backend: p.backend,
        ...(p.profile !== undefined ? { profile: p.profile } : {}),
        status: p.status,
        ...(p.remainingPercent !== undefined ? { remainingPercent: p.remainingPercent } : {}),
        ...(p.resetsAt !== undefined ? { resetsAt: p.resetsAt } : {}),
        windows: p.windows.map((w) => ({
          label: w.label,
          ...(w.remainingPercent !== undefined ? { remainingPercent: w.remainingPercent } : {}),
          ...(w.resetsAt !== undefined ? { resetsAt: w.resetsAt } : {}),
          ...(w.updatedAt !== undefined ? { updatedAt: w.updatedAt } : {}),
          status: w.status,
        })),
        updatedAt: p.updatedAt,
        source: p.source,
      })),
    };
  }

  if (allowed.has('previews') && source.previews !== undefined) {
    projection.previews = {
      enabled: Boolean(source.previews.enabled),
      ...(source.previews.activePort !== undefined ? { activePort: source.previews.activePort } : {}),
      ports: source.previews.ports.map((p) => ({
        port: p.port,
        command: p.command,
        ...(p.sessionTitle !== undefined ? { sessionTitle: p.sessionTitle } : {}),
      })),
    };
  }

  return projection;
}

/** SQLite-backed CRUD, enablement gate, and 1-click rollback registry for sandboxed widgets. */
export class WidgetRegistry {
  private readonly db: Db;
  private readonly now: () => number;

  constructor(db: Db, opts: WidgetRegistryOptions = {}) {
    this.db = db;
    this.now = opts.now ?? (() => Date.now());
  }

  listWidgets(spaceId?: string): WidgetManifest[] {
    const rows = (
      spaceId !== undefined
        ? this.db.sql
            .prepare('SELECT * FROM widgets WHERE space_id = ? ORDER BY created_at ASC, id ASC')
            .all(spaceId)
        : this.db.sql.prepare('SELECT * FROM widgets ORDER BY created_at ASC, id ASC').all()
    ) as unknown as WidgetRow[];
    return rows.map(rowToManifest);
  }

  getWidget(id: string): WidgetManifest | undefined {
    const row = this.db.sql.prepare('SELECT * FROM widgets WHERE id = ?').get(id) as WidgetRow | undefined;
    return row ? rowToManifest(row) : undefined;
  }

  createWidget(input: CreateWidgetInput): WidgetManifest {
    const spaceId = normalizeSpaceId(input.spaceId);
    const name = validateName(input.name);
    const description = validateDescription(input.description);
    const scopes = validateWidgetScopes(input.scopes);
    const html = validateHtml(input.html);
    const creatorSession = normalizeOptionalSession(input.creatorSession);

    // Non-negotiable invariant: agent-proposed widgets NEVER auto-enable.
    const isAgentProposed = Boolean(creatorSession) || input.proposedBy === 'agent';
    const enabled = isAgentProposed ? false : Boolean(input.enabled);

    const id = `widget:${randomUUID().slice(0, 10)}`;
    const ts = this.now();

    this.db.sql
      .prepare(
        `INSERT INTO widgets (
          id, space_id, name, description, scopes_json, html, prev_html,
          revision, enabled, creator_session, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, NULL, 1, ?, ?, ?, ?)`,
      )
      .run(
        id,
        spaceId,
        name,
        description ?? null,
        JSON.stringify(scopes),
        html,
        enabled ? 1 : 0,
        creatorSession ?? null,
        ts,
        ts,
      );

    return this.getWidget(id)!;
  }

  updateWidget(id: string, patch: UpdateWidgetPatch): WidgetManifest {
    const row = this.db.sql.prepare('SELECT * FROM widgets WHERE id = ?').get(id) as WidgetRow | undefined;
    if (!row) {
      throw new DriveError(404, `Widget not found: ${id}`);
    }

    const nextName = patch.name !== undefined ? validateName(patch.name) : row.name;
    const nextDescription =
      patch.description !== undefined ? (validateDescription(patch.description) ?? null) : row.description;
    const prevScopes = parseStoredScopes(row.scopes_json);
    const nextScopes = patch.scopes !== undefined ? validateWidgetScopes(patch.scopes) : prevScopes;
    const nextHtml = patch.html !== undefined ? validateHtml(patch.html) : row.html;

    const htmlChanged = nextHtml !== row.html;
    const scopesChanged = scopesDiffer(prevScopes, nextScopes);

    // Preserve previous HTML for 1-click rollback whenever HTML changes.
    const nextPrevHtml = htmlChanged ? row.html : row.prev_html;

    // Non-negotiable invariant: agent-modified code or scopes require explicit Oskar re-approval.
    const nextEnabled = patch.fromAgent === true && (htmlChanged || scopesChanged) ? 0 : row.enabled;

    const nextRevision = Number(row.revision) + 1;
    const ts = this.now();

    this.db.sql
      .prepare(
        `UPDATE widgets
         SET name = ?, description = ?, scopes_json = ?, html = ?, prev_html = ?,
             revision = ?, enabled = ?, updated_at = ?
         WHERE id = ?`,
      )
      .run(
        nextName,
        nextDescription,
        JSON.stringify(nextScopes),
        nextHtml,
        nextPrevHtml,
        nextRevision,
        nextEnabled,
        ts,
        id,
      );

    return this.getWidget(id)!;
  }

  /** Human-only enable/disable gate. */
  setEnabled(id: string, enabled: boolean): WidgetManifest {
    const row = this.db.sql.prepare('SELECT id FROM widgets WHERE id = ?').get(id) as { id: string } | undefined;
    if (!row) {
      throw new DriveError(404, `Widget not found: ${id}`);
    }
    const ts = this.now();
    this.db.sql.prepare('UPDATE widgets SET enabled = ?, updated_at = ? WHERE id = ?').run(enabled ? 1 : 0, ts, id);
    return this.getWidget(id)!;
  }

  /** Restores the previous HTML revision, clears `prev_html`, and increments `revision`. */
  rollbackWidget(id: string): WidgetManifest {
    const row = this.db.sql.prepare('SELECT * FROM widgets WHERE id = ?').get(id) as WidgetRow | undefined;
    if (!row) {
      throw new DriveError(404, `Widget not found: ${id}`);
    }
    if (row.prev_html === null) {
      throw new DriveError(409, 'No previous widget revision is available for rollback.');
    }
    const nextRevision = Number(row.revision) + 1;
    const ts = this.now();
    this.db.sql
      .prepare('UPDATE widgets SET html = ?, prev_html = NULL, revision = ?, updated_at = ? WHERE id = ?')
      .run(row.prev_html, nextRevision, ts, id);
    return this.getWidget(id)!;
  }

  deleteWidget(id: string): boolean {
    const res = this.db.sql.prepare('DELETE FROM widgets WHERE id = ?').run(id);
    return Number(res.changes) > 0;
  }
}

// ---- Built-in declarative templates (1-click ready for Oskar) ------------------------------

const SPACE_PULSE_HTML = `<style>
  .sp-wrap { display: flex; flex-direction: column; gap: 14px; }
  .sp-head { display: flex; align-items: baseline; justify-content: space-between; gap: 8px; }
  .sp-title { font-size: 15px; font-weight: 600; letter-spacing: -0.015em; margin: 0; }
  .sp-sub { font-size: 12px; color: var(--muted, #6e6e73); }
  .sp-kpis { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 8px; }
  .sp-kpi {
    padding: 10px 12px;
    border-radius: 12px;
    background: var(--bg, rgba(128,128,128,0.05));
    border: 0.5px solid var(--line, rgba(128,128,128,0.14));
  }
  .sp-kpi-val { font-size: 20px; font-weight: 600; letter-spacing: -0.02em; font-variant-numeric: tabular-nums; }
  .sp-kpi-lbl { font-size: 11.5px; color: var(--muted, #6e6e73); margin-top: 2px; }
  .sp-kpi.attention .sp-kpi-val { color: var(--needs-you, #ff9f5a); }
  .sp-progress-wrap { display: flex; flex-direction: column; gap: 6px; }
  .sp-progress-row { display: flex; justify-content: space-between; font-size: 12px; color: var(--text-2, #424245); }
  .sp-track { height: 6px; border-radius: 999px; background: var(--fill, rgba(128,128,128,0.12)); overflow: hidden; }
  .sp-fill { height: 100%; border-radius: 999px; background: var(--accent, #0071e3); transition: width 220ms ease; }
  .sp-list { display: flex; flex-direction: column; gap: 6px; }
  .sp-item {
    display: flex; align-items: center; gap: 9px;
    padding: 8px 10px; border-radius: 10px;
    background: var(--bg, rgba(128,128,128,0.04));
    border: 0.5px solid var(--line, rgba(128,128,128,0.12));
  }
  .sp-dot { width: 8px; height: 8px; border-radius: 999px; flex: none; background: var(--faint, #c7c7cc); }
  .sp-dot.working { background: var(--accent, #0071e3); }
  .sp-dot.waiting { background: var(--needs-you, #ff9f5a); }
  .sp-item-main { min-width: 0; flex: 1; }
  .sp-item-title { font-size: 13px; font-weight: 500; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .sp-item-meta { font-size: 11.5px; color: var(--muted, #6e6e73); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .sp-empty { font-size: 12.5px; color: var(--muted, #6e6e73); padding: 10px 2px; }
</style>
<div class="sp-wrap">
  <div class="sp-head">
    <h3 class="sp-title">Space Pulse</h3>
    <span class="sp-sub" id="pulse-alerts">Calm</span>
  </div>
  <div class="sp-kpis">
    <div class="sp-kpi">
      <div class="sp-kpi-val" id="kpi-working">0</div>
      <div class="sp-kpi-lbl">Working</div>
    </div>
    <div class="sp-kpi" id="kpi-attn-card">
      <div class="sp-kpi-val" id="kpi-waiting">0</div>
      <div class="sp-kpi-lbl">Needs you</div>
    </div>
    <div class="sp-kpi">
      <div class="sp-kpi-val" id="kpi-done">0/0</div>
      <div class="sp-kpi-lbl">Tasks done</div>
    </div>
  </div>
  <div class="sp-progress-wrap">
    <div class="sp-progress-row">
      <span>Mission progress</span>
      <span id="pulse-pct">0%</span>
    </div>
    <div class="sp-track"><div class="sp-fill" id="pulse-bar" style="width:0%"></div></div>
  </div>
  <div class="sp-list" id="pulse-sessions">
    <div class="sp-empty">Waiting for live space data…</div>
  </div>
</div>
<script>
(() => {
  const elWorking = document.getElementById('kpi-working');
  const elWaiting = document.getElementById('kpi-waiting');
  const elAttnCard = document.getElementById('kpi-attn-card');
  const elDone = document.getElementById('kpi-done');
  const elAlerts = document.getElementById('pulse-alerts');
  const elPct = document.getElementById('pulse-pct');
  const elBar = document.getElementById('pulse-bar');
  const elList = document.getElementById('pulse-sessions');

  function render(data) {
    if (!data || typeof data !== 'object') return;
    const sessions = Array.isArray(data.sessions) ? data.sessions : [];
    const tasks = data.missions && Array.isArray(data.missions.tasks) ? data.missions.tasks : [];
    const alertCount = data.missions && typeof data.missions.alertCount === 'number' ? data.missions.alertCount : 0;

    const working = sessions.filter((s) => s.status === 'working').length;
    const needsYou = sessions.filter((s) => s.status === 'waiting' || (s.attention && s.attention !== 'none')).length;
    const activeTasks = tasks.filter((t) => t.status !== 'canceled');
    const doneTasks = activeTasks.filter((t) => t.status === 'done').length;
    const pct = activeTasks.length ? Math.round((doneTasks / activeTasks.length) * 100) : 0;

    elWorking.textContent = String(working);
    elWaiting.textContent = String(needsYou);
    elAttnCard.classList.toggle('attention', needsYou > 0);
    elDone.textContent = doneTasks + '/' + activeTasks.length;
    elPct.textContent = pct + '%';
    elBar.style.width = pct + '%';
    elAlerts.textContent = alertCount > 0 ? alertCount + ' alert' + (alertCount === 1 ? '' : 's') : 'Calm';

    const nodes = [];
    const sorted = [...sessions]
      .sort((a, b) => (b.lastActivity || 0) - (a.lastActivity || 0))
      .slice(0, 6);

    if (!sorted.length) {
      const empty = document.createElement('div');
      empty.className = 'sp-empty';
      empty.textContent = 'No active sessions in this space.';
      nodes.push(empty);
    } else {
      for (const s of sorted) {
        const row = document.createElement('div');
        row.className = 'sp-item';
        const dot = document.createElement('span');
        dot.className = 'sp-dot' + (s.status === 'working' ? ' working' : s.status === 'waiting' ? ' waiting' : '');
        const main = document.createElement('div');
        main.className = 'sp-item-main';
        const title = document.createElement('div');
        title.className = 'sp-item-title';
        title.textContent = s.title || s.id;
        const meta = document.createElement('div');
        meta.className = 'sp-item-meta';
        const parts = [s.projectName || 'Workspace', s.backend || 'claude'];
        if (s.glance) parts.push(s.glance);
        meta.textContent = parts.join(' · ');
        main.append(title, meta);
        row.append(dot, main);
        nodes.push(row);
      }
    }
    elList.replaceChildren(...nodes);
  }

  window.onSuperspaceData = render;
  window.addEventListener('superspace:data', (ev) => render(ev.detail));
  if (window.__superspaceData) render(window.__superspaceData);
})();
</script>`;

const QUOTA_RADAR_HTML = `<style>
  .qr-wrap { display: flex; flex-direction: column; gap: 14px; }
  .qr-section { display: flex; flex-direction: column; gap: 8px; }
  .qr-label { font-size: 11.5px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.03em; color: var(--muted, #6e6e73); }
  .qr-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(140px, 1fr)); gap: 8px; }
  .qr-card {
    padding: 10px 12px; border-radius: 12px;
    background: var(--bg, rgba(128,128,128,0.05));
    border: 0.5px solid var(--line, rgba(128,128,128,0.14));
    display: flex; flex-direction: column; gap: 6px;
  }
  .qr-top { display: flex; align-items: center; justify-content: space-between; gap: 6px; }
  .qr-name { font-size: 13px; font-weight: 600; text-transform: capitalize; }
  .qr-pct { font-size: 13px; font-weight: 600; font-variant-numeric: tabular-nums; }
  .qr-track { height: 5px; border-radius: 999px; background: var(--fill, rgba(128,128,128,0.14)); overflow: hidden; }
  .qr-bar { height: 100%; border-radius: 999px; background: var(--add-fg, #1d7a37); transition: width 220ms ease; }
  .qr-bar.warning { background: var(--needs-you, #ff9f5a); }
  .qr-bar.limited { background: var(--error, #d70015); }
  .qr-meta { font-size: 11px; color: var(--muted, #6e6e73); }
  .qr-ports { display: flex; flex-direction: column; gap: 6px; }
  .qr-port {
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
    padding: 7px 10px; border-radius: 10px;
    background: var(--bg, rgba(128,128,128,0.04));
    border: 0.5px solid var(--line, rgba(128,128,128,0.12));
    font-size: 12.5px;
  }
  .qr-port-left { display: flex; align-items: center; gap: 8px; min-width: 0; }
  .qr-port-num { font-family: ui-monospace, Menlo, monospace; font-weight: 600; color: var(--accent, #0071e3); }
  .qr-port-cmd { color: var(--text-2, #424245); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .qr-active { font-size: 11px; padding: 1px 7px; border-radius: 999px; background: var(--add-bg, rgba(52,199,89,0.14)); color: var(--add-fg, #1d7a37); font-weight: 500; }
  .qr-empty { font-size: 12.5px; color: var(--muted, #6e6e73); }
</style>
<div class="qr-wrap">
  <div class="qr-section">
    <div class="qr-label">Provider Headroom</div>
    <div class="qr-grid" id="qr-providers">
      <div class="qr-empty">Waiting for quota snapshot…</div>
    </div>
  </div>
  <div class="qr-section">
    <div class="qr-label">Local Dev Servers</div>
    <div class="qr-ports" id="qr-ports">
      <div class="qr-empty">No loopback dev servers detected.</div>
    </div>
  </div>
</div>
<script>
(() => {
  const elProviders = document.getElementById('qr-providers');
  const elPorts = document.getElementById('qr-ports');

  function formatReset(resetsAt) {
    if (typeof resetsAt !== 'number' || !Number.isFinite(resetsAt)) return '';
    const diffMin = Math.max(0, Math.round((resetsAt - Date.now()) / 60000));
    if (diffMin < 60) return 'resets in ' + diffMin + 'm';
    const h = Math.floor(diffMin / 60);
    const m = diffMin % 60;
    return 'resets in ' + h + 'h' + (m ? ' ' + m + 'm' : '');
  }

  function render(data) {
    if (!data || typeof data !== 'object') return;

    const providers = data.quota && Array.isArray(data.quota.providers) ? data.quota.providers : [];
    const provNodes = [];
    if (!providers.length) {
      const empty = document.createElement('div');
      empty.className = 'qr-empty';
      empty.textContent = 'No provider headroom observed yet.';
      provNodes.push(empty);
    } else {
      for (const p of providers) {
        const card = document.createElement('div');
        card.className = 'qr-card';
        const top = document.createElement('div');
        top.className = 'qr-top';
        const name = document.createElement('span');
        name.className = 'qr-name';
        name.textContent = p.profile ? p.backend + ' (' + p.profile + ')' : p.backend;
        const pct = document.createElement('span');
        pct.className = 'qr-pct';
        const hasNum = typeof p.remainingPercent === 'number' && Number.isFinite(p.remainingPercent);
        const clamped = hasNum ? Math.max(0, Math.min(100, Math.round(p.remainingPercent))) : 0;
        pct.textContent = hasNum ? clamped + '%' : '—';
        top.append(name, pct);

        const track = document.createElement('div');
        track.className = 'qr-track';
        const bar = document.createElement('div');
        bar.className = 'qr-bar' + (p.status === 'warning' ? ' warning' : p.status === 'limited' ? ' limited' : '');
        bar.style.width = (hasNum ? clamped : 0) + '%';
        track.append(bar);

        const meta = document.createElement('div');
        meta.className = 'qr-meta';
        const resetTxt = formatReset(p.resetsAt);
        meta.textContent = resetTxt || p.status || 'unknown';

        card.append(top, track, meta);
        provNodes.push(card);
      }
    }
    elProviders.replaceChildren(...provNodes);

    const previews = data.previews;
    const ports = previews && Array.isArray(previews.ports) ? previews.ports : [];
    const portNodes = [];
    if (!ports.length) {
      const empty = document.createElement('div');
      empty.className = 'qr-empty';
      empty.textContent = 'No local dev servers listening.';
      portNodes.push(empty);
    } else {
      for (const item of ports) {
        const row = document.createElement('div');
        row.className = 'qr-port';
        const left = document.createElement('div');
        left.className = 'qr-port-left';
        const num = document.createElement('span');
        num.className = 'qr-port-num';
        num.textContent = ':' + item.port;
        const cmd = document.createElement('span');
        cmd.className = 'qr-port-cmd';
        cmd.textContent = item.sessionTitle ? item.command + ' · ' + item.sessionTitle : item.command;
        left.append(num, cmd);
        row.append(left);
        if (previews && previews.activePort === item.port) {
          const tag = document.createElement('span');
          tag.className = 'qr-active';
          tag.textContent = 'Active';
          row.append(tag);
        }
        portNodes.push(row);
      }
    }
    elPorts.replaceChildren(...portNodes);
  }

  window.onSuperspaceData = render;
  window.addEventListener('superspace:data', (ev) => render(ev.detail));
  if (window.__superspaceData) render(window.__superspaceData);
})();
</script>`;

export const BUILTIN_WIDGET_TEMPLATES: readonly BuiltinWidgetTemplate[] = [
  {
    id: 'space-pulse',
    name: 'Space Pulse',
    description: 'Live active sessions, attention count, and mission task progress.',
    scopes: ['sessions', 'missions'],
    html: SPACE_PULSE_HTML,
  },
  {
    id: 'quota-radar',
    name: 'Quota & Port Radar',
    description: 'Live multi-provider usage headroom and detected local dev-server ports.',
    scopes: ['quota', 'previews'],
    html: QUOTA_RADAR_HTML,
  },
] as const;
