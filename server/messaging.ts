// Agents talking to each other: what Superspace's own tools (agentTools.ts) do on the host.
// A session can list Oskar's other Superspace sessions, write to one and start one with a brief,
// and hears when a session it started or wrote to finishes a turn or needs Oskar.
//
// - Only Superspace's own sessions (the Driver's) are reachable, and the caller is whichever
//   session's runner logged the call, never what the call says.
// - Messages, notices, watches, dedupe answers and budgets live in Superspace's SQLite database
//   (superspace.db) and update in atomic transactions. Persistence errors are never silently
//   swallowed: failed writes refuse the send and surface in /api/health.
// - Messages and notices go in, together, when the target's turn has ended: never into a turn in
//   progress, and never while it waits for Oskar. They are wrapped as another agent's words
//   (shared/envelope.ts).
// - Every message gets one reply: the sender hears when the turn that read it ends, with the
//   start of what the target said, or that it was never read. That notice starts no round of its
//   own, so two agents don't ping-pong. A parent hears every turn end of the sessions it started.
// - Nothing here answers a prompt, changes a mode or raises permissions: a session cannot message
//   another session with broader permissions than its own, and children inherit the parent's mode.
// - Limits keep message storms and runaway spawning from eating the subscription. A session that
//   other sessions have woken several times in a row without Oskar holds further mail until he
//   writes to it or a session it works with. Refusals and holds show to Oskar as "needs you".

import { randomUUID } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { existsSync, readFileSync, realpathSync, renameSync, statSync } from 'node:fs';
import { join } from 'node:path';
import type { WorkspaceStore } from './workspace.ts';
import {
  BACKENDS,
  EFFORTS,
  MISSION_TASK_STATUSES,
  PERMISSION_MODE_RANK,
  permissionModeRank,
  PRESENT_STAGE_MODES,
  WIDGET_SCOPES,
  type BackendId,
  type Effort,
  type LiveState,
  type MissionTaskStatus,
  type PermissionMode,
  type PresentStageMode,
  type WidgetScope,
  type WorkspaceMutationPatch,
  type WorkspaceSlot,
} from '../shared/types.ts';
import { wrapAll, type Envelope, type NoticeEvent } from '../shared/envelope.ts';
import type { Db } from './db.ts';
import { DriveError, type Driver } from './driver.ts';
import type { ToolAnswer } from './agentTools.ts';
import type { BlockedMailSignal, MissionEngine } from './missions.ts';
import type { WidgetRegistry } from './widgets.ts';
import type { ToolCall } from './streamState.ts';
import { errorCode, oplog } from './oplog.ts';
import { inGitRepo } from './paths.ts';

export interface Limits {
  /** Messages one session may send in ten minutes, to anyone. */
  sendsPer10Min: number;
  /** Messages one session may send to one other session in ten minutes. */
  pairPer10Min: number;
  /** Messages waiting for one session at once. */
  queuedPerTarget: number;
  /** Sessions one session may start in an hour. */
  spawnsPerHour: number;
  /** Sessions started by agents that may be running at once. */
  runningSpawned: number;
  /** How far down a chain of sessions starting sessions may go (Oskar's own are depth 0). */
  depth: number;
  /** Longest message or brief, in characters. */
  textChars: number;
  /** Turns other sessions may start in one session, in a row, before mail waits for Oskar. */
  wakesWithoutOskar: number;
}

export const LIMITS: Limits = { sendsPer10Min: 20, pairPer10Min: 8, queuedPerTarget: 10, spawnsPerHour: 5, runningSpawned: 8, depth: 3, textChars: 20_000, wakesWithoutOskar: 20 };

/** Monotone privilege rank: a session may only message peers at or below its own permission level. */
export const MODE_RANK: Record<PermissionMode, number> = PERMISSION_MODE_RANK;

interface MailRow {
  id: string;
  from_session: string;
  to_session: string;
  kind: 'message' | 'notice';
  event: NoticeEvent | null;
  title: string | null;
  body: string;
  at: number;
  state: 'queued' | 'sent';
  cid: string | null;
  sent_at: number | null;
}

interface WatchRow {
  watcher: string;
  target: string;
  since: number;
  cid: string | null;
}

export interface MessagingOptions {
  db: Db;
  /** Optional state dir: if a legacy agents.json exists there, load() imports and retires it once. */
  stateDir?: string;
  limits?: Partial<Limits>;
  /** Sessions left out of list_sessions (archived ones). */
  hidden?: (id: string) => boolean;
  /** Optional host handler for agents presenting surface, visual, Markdown, decision, preview, or file artifacts in a Space (replay-safe by callKey). */
  presentArtifact?: (
    caller: string,
    callKey: string,
    args: {
      id?: string;
      kind: 'surface' | 'visual' | 'document' | 'decision' | 'preview' | 'file';
      title: string;
      content?: string;
      interactive?: boolean;
      space?: string;
      requestFeedback?: boolean;
      decision?: unknown;
      preview?: unknown;
      file?: unknown;
      surface?: unknown;
    },
  ) => { id: string; title: string; space: string; revision?: number; updated?: boolean; replayed?: boolean };
  /** Optional host handler for listing Space artifacts (`list_artifacts`, read-only). */
  listArtifacts?: (space?: string) => Array<{
    id: string;
    kind: string;
    title: string;
    revision: number;
    interactive?: boolean;
    sessionId?: string;
    bytes: number;
    updatedAt: number;
  }>;
  /** Optional host handler for reading a Space artifact's full content (`read_artifact`, read-only). */
  readArtifact?: (
    artifactId: string,
    opts?: { maxChars?: number },
  ) => {
    id: string;
    kind: string;
    title: string;
    revision: number;
    interactive?: boolean;
    sessionId?: string;
    content: string;
    truncated: boolean;
    totalChars: number;
    previousRevisions: number[];
    updatedAt: number;
  };
  /** Optional host handler for surgical artifact edits (`patch_artifact`, replay-safe + revisioned). */
  patchArtifact?: (
    caller: string,
    callKey: string,
    args: {
      id: string;
      edits: Array<{ old: string; new: string; replaceAll?: boolean }>;
      title?: string;
      interactive?: boolean;
      space?: string;
    },
  ) => { id: string; title: string; kind: string; spaceIds: string[]; revision: number; applied: number; replayed: boolean };
  /** Optional host-owned Mission Reliability Engine (tasks, cohort settlement, tool-loop guard). */
  missions?: MissionEngine;
  /** Optional hook called when an agent updates mission tasks or cohorts (for SSE broadcast). */
  onMissionChange?: (spaceId?: string) => void;
  /** Optional host-owned Sandboxed Widget Registry (agent proposals always start disabled until Oskar enables). */
  widgets?: WidgetRegistry;
  /** Optional hook called when an agent proposes/updates a widget (for SSE broadcast). */
  onWidgetChange?: (spaceId?: string) => void;
  /** Optional host-owned Declarative Workspace Spec store (live agent-mutatable stage). */
  workspaces?: WorkspaceStore;
  /** Optional hook called when an agent mutates a Space's workspace spec (for SSE broadcast). */
  onWorkspaceChange?: (spaceId?: string) => void;
  /** Optional host handler for the `goal` tool (`status` | `complete` | `blocked` only). */
  handleGoalTool?: (caller: string, args: Record<string, unknown>) => ToolAnswer;
  /** Optional host handler for listing apps on connected client Mac(s) (`list_client_apps`, read-only). */
  listClientApps?: (caller: string, opts?: { query?: string }) => string;
  /** Optional host handler for presenting a live macOS app window on the user's connected client Mac (`present_client_app`). */
  presentClientApp?: (
    caller: string,
    args: { appName: string; focus?: boolean; deviceId?: string },
  ) => Promise<{ ok: boolean; message: string }>;
  /** Optional host handler for recording a turn-bound agent-authored spoken brief (`submit_brief`). */
  submitBrief?: (
    caller: string,
    callKey: string,
    text: string,
  ) => { ok: boolean; replayed: boolean; text: string; replacesRemaining: number };
}

const MIN = 60_000;
const HOUR = 60 * MIN;
const oneLine = (s: string, max: number) => {
  const t = s.replace(/\s+/g, ' ').trim();
  return t.length > max ? `${t.slice(0, max - 1)}…` : t;
};

/** Namespace tool call IDs by caller so identical provider IDs across sessions never collide. */
const callKey = (caller: string, callId: string) => `${caller}:${callId}`;

/** Emits 'attention' (sessionId) when what a session needs Oskar for here changes (see note()). */
export class Messaging extends EventEmitter {
  private db: Db;
  private legacyFile?: string;
  private limits: Limits;
  private hidden: (id: string) => boolean;
  private presentArtifact?: MessagingOptions['presentArtifact'];
  private listArtifacts?: MessagingOptions['listArtifacts'];
  private readArtifact?: MessagingOptions['readArtifact'];
  private patchArtifact?: MessagingOptions['patchArtifact'];
  private missions?: MissionEngine;
  private onMissionChange?: (spaceId?: string) => void;
  private widgets?: WidgetRegistry;
  private onWidgetChange?: (spaceId?: string) => void;
  private workspaces?: WorkspaceStore;
  private onWorkspaceChange?: (spaceId?: string) => void;
  private handleGoalTool?: (caller: string, args: Record<string, unknown>) => ToolAnswer;
  private listClientApps?: MessagingOptions['listClientApps'];
  private presentClientApp?: MessagingOptions['presentClientApp'];
  private submitBrief?: MessagingOptions['submitBrief'];
  private handling = new Set<string>();
  private pumping = new Set<string>();
  /** Per target: when to try delivering again after a failure, and since when it has been failing. */
  private retry = new Map<string, { next: number; since: number; wait: number }>();
  private timer?: NodeJS.Timeout;
  private driver: Driver;
  /** Until start(), when every session is loaded: calls wait, and nothing is observed. */
  private started = false;
  private early: [string, ToolCall][] = [];
  /** Spawns, one at a time, so concurrent calls can't slip past the limits together. */
  private spawning: Promise<unknown> = Promise.resolve();
  /** Latest SQLite persistence failure, cleared on the next successful transaction. */
  private lastPersistError?: string;
  private lastPrune = 0;
  private closed = false;

  constructor(driver: Driver, opts: MessagingOptions) {
    super();
    this.driver = driver;
    this.db = opts.db;
    this.legacyFile = opts.stateDir ? join(opts.stateDir, 'agents.json') : undefined;
    this.limits = { ...LIMITS, ...opts.limits };
    this.hidden = opts.hidden ?? (() => false);
    this.presentArtifact = opts.presentArtifact;
    this.listArtifacts = opts.listArtifacts;
    this.readArtifact = opts.readArtifact;
    this.patchArtifact = opts.patchArtifact;
    this.missions = opts.missions;
    this.onMissionChange = opts.onMissionChange;
    this.widgets = opts.widgets;
    this.onWidgetChange = opts.onWidgetChange;
    this.workspaces = opts.workspaces;
    this.onWorkspaceChange = opts.onWorkspaceChange;
    this.handleGoalTool = opts.handleGoalTool;
    this.listClientApps = opts.listClientApps;
    this.presentClientApp = opts.presentClientApp;
    this.submitBrief = opts.submitBrief;
  }

  /** Plain error code if the latest mailbox write failed, for /api/health. */
  persistError(): string | undefined {
    return this.lastPersistError;
  }

  /** Returns sessions whose queued agent mail is currently blocked on delivery failure or wake holds. */
  blockedMailSignals(): BlockedMailSignal[] {
    const out: BlockedMailSignal[] = [];
    const seen = new Set<string>();
    for (const [sessionId, r] of this.retry.entries()) {
      seen.add(sessionId);
      out.push({
        sessionId,
        title: this.title(sessionId),
        reason: 'Mail delivery retrying after error',
        since: r.since,
      });
    }
    try {
      const heldRows = this.db.sql
        .prepare(
          `SELECT n.session_id, n.text, n.at
           FROM agent_notes n
           WHERE EXISTS (
             SELECT 1 FROM agent_mail m WHERE m.to_session = n.session_id AND m.state = 'queued'
           )`,
        )
        .all() as { session_id: string; text: string; at: number }[];
      for (const row of heldRows) {
        if (seen.has(row.session_id)) continue;
        seen.add(row.session_id);
        out.push({
          sessionId: row.session_id,
          title: this.title(row.session_id),
          reason: oneLine(row.text, 140),
          since: row.at,
        });
      }
    } catch {
      // Ignore transient read error.
    }
    return out;
  }

  /** Runs a synchronous SQLite mutation atomically; logs and rethrows on failure so callers never lie. */
  private tx<T>(fn: () => T, clearsError = false): T {
    try {
      this.db.sql.exec('BEGIN IMMEDIATE');
      const result = fn();
      this.db.sql.exec('COMMIT');
      if (clearsError) this.lastPersistError = undefined;
      return result;
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {
        // Keep the original persistence error.
      }
      const code = errorCode(err);
      this.lastPersistError = code;
      oplog('agents-save-failed', { error: code });
      throw err;
    }
  }

  private prune(now = Date.now()): void {
    this.db.sql.prepare('DELETE FROM agent_sends WHERE at < ?').run(now - HOUR);
    this.db.sql.prepare('DELETE FROM agent_answers WHERE at < ?').run(now - 24 * HOUR);
    this.db.sql
      .prepare('DELETE FROM agent_answers WHERE call_key NOT IN (SELECT call_key FROM agent_answers ORDER BY at DESC LIMIT 300)')
      .run();
    this.db.sql.prepare('DELETE FROM agent_watches WHERE since < ?').run(now - 7 * 24 * HOUR);
    this.db.sql.prepare('DELETE FROM agent_wakes WHERE at < ?').run(now - 7 * 24 * HOUR);
    this.db.sql.prepare('DELETE FROM agent_wakes WHERE id NOT IN (SELECT id FROM agent_wakes ORDER BY at DESC LIMIT 500)').run();
    this.lastPrune = now;
  }

  /** Imports a pre-SQLite agents.json file once if present, recording completion transactionally. */
  private migrateLegacyJson(): void {
    if (!this.legacyFile || !existsSync(this.legacyFile)) return;
    if (this.db.sql.prepare("SELECT 1 FROM agent_meta WHERE key = 'legacy_json_migrated'").get()) return;
    let raw: any;
    try {
      raw = JSON.parse(readFileSync(this.legacyFile, 'utf8'));
    } catch (err) {
      oplog('agents-legacy-corrupt', { error: errorCode(err) });
      try {
        renameSync(this.legacyFile, `${this.legacyFile}.corrupt-${Date.now()}`);
      } catch {
        // Keep moving.
      }
      return;
    }
    this.tx(() => {
      for (const m of Array.isArray(raw?.mail) ? raw.mail : []) {
        if (!m?.id || !m?.from || !m?.to || !m?.kind) continue;
        this.db.sql
          .prepare('INSERT OR IGNORE INTO agent_mail (id, from_session, to_session, kind, event, title, body, at, state, cid, sent_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
          .run(String(m.id), String(m.from), String(m.to), String(m.kind), m.event ?? null, m.title ?? null, String(m.body ?? ''), Number(m.at) || Date.now(), m.state === 'sent' ? 'sent' : 'queued', m.cid ?? null, m.sentAt ?? null);
      }
      for (const w of Array.isArray(raw?.watches) ? raw.watches : []) {
        if (!w?.watcher || !w?.target) continue;
        this.db.sql
          .prepare('INSERT OR IGNORE INTO agent_watches (watcher, target, since, cid) VALUES (?, ?, ?, ?)')
          .run(String(w.watcher), String(w.target), Number(w.since) || Date.now(), w.cid ?? null);
      }
      for (const [sid, s] of Object.entries<any>(raw?.seen ?? {})) {
        this.db.sql.prepare('INSERT OR IGNORE INTO agent_seen (session_id, turn_at, needs) VALUES (?, ?, ?)').run(sid, s?.turnAt ?? null, s?.needs ?? null);
      }
      for (const s of Array.isArray(raw?.sends) ? raw.sends : []) {
        if (!s?.from || !s?.to) continue;
        this.db.sql.prepare('INSERT INTO agent_sends (from_session, to_session, at) VALUES (?, ?, ?)').run(String(s.from), String(s.to), Number(s.at) || Date.now());
      }
      for (const a of Array.isArray(raw?.answers) ? raw.answers : []) {
        if (!a?.id || !a?.answer) continue;
        this.db.sql.prepare('INSERT OR IGNORE INTO agent_answers (call_key, answer_json, at) VALUES (?, ?, ?)').run(String(a.id), JSON.stringify(a.answer), Number(a.at) || Date.now());
      }
      for (const w of Array.isArray(raw?.wakes) ? raw.wakes : []) {
        if (!w?.to) continue;
        this.db.sql.prepare('INSERT INTO agent_wakes (to_session, at, cid) VALUES (?, ?, NULL)').run(String(w.to), Number(w.at) || Date.now());
      }
      for (const [sid, n] of Object.entries<any>(raw?.notes ?? {})) {
        if (typeof n?.text === 'string') this.db.sql.prepare('INSERT OR IGNORE INTO agent_notes (session_id, text, at) VALUES (?, ?, ?)').run(sid, n.text, Number(n.at) || Date.now());
      }
      for (const [sid, at] of Object.entries<any>(raw?.oskar ?? {})) {
        if (typeof at === 'number') this.db.sql.prepare('INSERT OR IGNORE INTO agent_oskar (session_id, at) VALUES (?, ?)').run(sid, at);
      }
      this.db.sql.prepare("INSERT OR REPLACE INTO agent_meta (key, value) VALUES ('legacy_json_migrated', ?)").run(String(Date.now()));
    });
    try {
      renameSync(this.legacyFile, `${this.legacyFile}.migrated`);
    } catch {
      // Migration marker is already committed in SQLite so next load will not reimport.
    }
  }

  /** Listens to the driver and prunes expired bookkeeping. Call before Driver.init, so replayed calls are heard. */
  async load(): Promise<void> {
    this.migrateLegacyJson();
    this.tx(() => this.prune());
    this.driver.on('tool-call', (id: string, call: ToolCall) => void this.handle(id, call));
    this.driver.on('change', (id: string) => this.observe(id));
    this.driver.on('sessions', () => this.observeAll());
  }

  /** After Driver.init: catches up on what happened while the host was away, and keeps retrying deliveries. */
  start(): void {
    if (this.started) return;
    this.started = true;
    // Calls replayed while sessions were still loading: now every session they may name is known.
    for (const [id, call] of this.early.splice(0)) void this.handle(id, call);
    this.observeAll();
    this.timer ??= setInterval(() => this.observeAll(), 2000);
    this.timer.unref();
  }

  close(): void {
    this.closed = true;
    clearInterval(this.timer);
  }

  // ---- Tool calls -----------------------------------------------------------------------

  private async handle(caller: string, call: ToolCall): Promise<void> {
    if (this.closed) return;
    if (!this.started) return void this.early.push([caller, call]);
    const key = callKey(caller, call.id);
    if (this.handling.has(key)) return;
    // Given up on meanwhile (Oskar stopped the turn, or it took too long): never carried out.
    if (!this.driver.toolCallWaiting(caller, call.id)) return;
    this.handling.add(key);
    try {
      const existing =
        (this.db.sql.prepare('SELECT answer_json FROM agent_answers WHERE call_key = ?').get(key) as { answer_json: string } | undefined) ??
        (this.db.sql.prepare('SELECT answer_json FROM agent_answers WHERE call_key = ?').get(call.id) as { answer_json: string } | undefined);
      let answer: ToolAnswer | undefined = existing ? (JSON.parse(existing.answer_json) as ToolAnswer) : undefined;
      if (!answer) {
        // Deterministic tool-loop guard: 3 consecutive identical non-repeatable calls warn; 20 interrupt + escalate.
        const loopDecision = this.missions ? this.missions.recordToolCall(caller, call.tool, call.args) : { action: 'ok' as const };
        if (loopDecision.action === 'interrupt') {
          this.onMissionChange?.();
          void this.driver.interrupt(caller, 'host:tool-loop').catch(() => {});
          answer = this.refuse(
            caller,
            call.tool,
            'tool-loop',
            `Paused: you repeated the exact same ${call.tool} call ${loopDecision.count} times in a row. Stop and wait for the user or change approach.`,
            `Paused after repeating ${call.tool} ${loopDecision.count} times with identical arguments.`,
          );
        } else {
          const prevErr = this.lastPersistError;
          answer = await this.run(caller, call, key).catch((err) => ({ text: `Superspace couldn’t do that: ${err instanceof Error ? err.message : String(err)}`, error: true }));
          if (loopDecision.action === 'warn') {
            answer = { ...answer, text: `${answer.text}\n\n[Host loop warning: ${loopDecision.message}]` };
          }
          const persistFailedNow = this.lastPersistError !== undefined && this.lastPersistError !== prevErr;
          if (!persistFailedNow && !this.closed) {
            try {
              this.tx(() => {
                this.db.sql
                  .prepare('INSERT OR REPLACE INTO agent_answers (call_key, answer_json, at) VALUES (?, ?, ?)')
                  .run(key, JSON.stringify(answer), Date.now());
              });
            } catch {
              // Persist failure already logged and surfaced in /api/health; still return the answer to the runner.
            }
          }
        }
      }
      if (!this.closed) await this.driver.toolResult(caller, call.id, answer);
    } catch (err) {
      // Gone meanwhile (ended and deleted), say: nobody waits for the answer. Never take the host down.
      if (!this.closed) oplog('agent-call-failed', { session: caller, tool: call.tool, error: errorCode(err) });
    } finally {
      this.handling.delete(key);
    }
  }

  private refuse(caller: string, tool: string, reason: string, text: string, oskar?: string): ToolAnswer {
    oplog('agent-refused', { session: caller, tool, reason });
    // A limit or authority block is something Oskar should see without opening host.log.
    if (oskar) this.setNote(caller, oskar);
    return { text, error: true };
  }

  /** What a session needs Oskar for here: a refused request or held mail, until he writes in its family. */
  note(id: string): string | undefined {
    const row = this.db.sql.prepare('SELECT text FROM agent_notes WHERE session_id = ?').get(id) as { text: string } | undefined;
    return row?.text;
  }

  private setNote(id: string, text: string): void {
    const existing = this.note(id);
    if (existing === text) return;
    try {
      this.tx(() => {
        this.db.sql.prepare('INSERT OR REPLACE INTO agent_notes (session_id, text, at) VALUES (?, ?, ?)').run(id, text, Date.now());
      });
      this.emit('attention', id);
    } catch {
      // Logged in tx(); keep the host up.
    }
  }

  /** The sessions working together with this one: everything under the same session Oskar started. */
  private family(id: string): string[] {
    const rootOf = (s: string) => {
      const seen = new Set<string>();
      let r = s;
      for (let p = this.driver.meta(r)?.parent; p && this.driver.has(p) && !seen.has(p); p = this.driver.meta(p)?.parent) seen.add((r = p));
      return r;
    };
    const root = rootOf(id);
    return this.driver.ids().filter((s) => rootOf(s) === root);
  }

  /** When Oskar last wrote to (or answered) any session in this one's family. */
  private oskarAt(id: string): number {
    let latest = 0;
    for (const s of this.family(id)) {
      const stored = (this.db.sql.prepare('SELECT at FROM agent_oskar WHERE session_id = ?').get(s) as { at: number } | undefined)?.at ?? 0;
      const live = this.driver.lastTurn(s).oskarAt ?? 0;
      latest = Math.max(latest, stored, live);
    }
    return latest;
  }

  private modeOf(id: string): PermissionMode {
    return this.driver.meta(id)?.settings?.permissionMode ?? 'default';
  }

  private async run(caller: string, call: ToolCall, key: string): Promise<ToolAnswer> {
    if (!this.driver.has(caller)) return { text: 'Only Superspace’s own sessions can use these tools.', error: true };
    // Defense-in-depth: read-only second-opinion sessions can never invoke any host tool.
    if (this.driver.meta(caller)?.reviewOf) {
      return { text: 'Superspace tools are disabled in read-only second-opinion sessions.', error: true };
    }
    const args = call.args;
    switch (call.tool) {
      case 'list_sessions':
        return { text: this.list(caller) };
      case 'send_message':
        return this.send(caller, key, call.id, String(args.to ?? ''), String(args.text ?? ''));
      case 'start_session': {
        // Waiting behind another spawn may outlast the call itself.
        const next = this.spawning.then(() =>
          this.driver.toolCallWaiting(caller, call.id) || this.driver.startedBy(key) || this.driver.startedBy(call.id)
            ? this.spawn(caller, key, call.id, args)
            : { text: 'Stopped.', error: true },
        );
        this.spawning = next.catch(() => {});
        return next;
      }
      case 'read_session':
        return this.read(caller, String(args.id ?? ''));
      case 'present_artifact': {
        if (!this.presentArtifact) return { text: 'Spaces are not enabled on this host.', error: true };
        const kind =
          args.kind === 'surface' ||
          args.kind === 'visual' ||
          args.kind === 'document' ||
          args.kind === 'decision' ||
          args.kind === 'preview' ||
          args.kind === 'file'
            ? args.kind
            : undefined;
        if (!kind) return { text: 'kind must be "surface", "visual", "document", "decision", "preview", or "file".', error: true };
        let id: string | undefined;
        if (args.id !== undefined) {
          if (typeof args.id !== 'string') return { text: 'Artifact id must be a string.', error: true };
          id = args.id.trim() || undefined;
        }
        const title = typeof args.title === 'string' ? args.title.trim().slice(0, 120) : '';
        const content = typeof args.content === 'string' ? args.content : undefined;
        if (!title) return { text: 'Provide a short title for the artifact.', error: true };
        if ((kind === 'visual' || kind === 'document') && typeof content !== 'string') {
          return { text: 'Provide content for visual or document artifacts.', error: true };
        }
        if (typeof content === 'string' && Buffer.byteLength(content, 'utf8') > 256 * 1024) {
          return { text: 'Artifact content exceeds the 256 KiB limit.', error: true };
        }
        if (kind === 'surface' && args.surface === undefined) {
          return { text: 'Provide a surface object with 1–12 blocks.', error: true };
        }
        if (kind === 'decision' && args.decision === undefined) {
          return { text: 'Provide a decision object with question and 2–3 options.', error: true };
        }
        if (kind === 'preview' && args.preview === undefined) {
          return { text: 'Provide a preview object with port (1024–65535) and optional path.', error: true };
        }
        if (kind === 'file' && args.file === undefined) {
          return { text: 'Provide a file object with a workspace-relative path.', error: true };
        }
        let stage: PresentStageMode | undefined;
        if (args.stage !== undefined) {
          if (typeof args.stage !== 'string' || !(PRESENT_STAGE_MODES as readonly string[]).includes(args.stage)) {
            return { text: `stage must be one of: ${PRESENT_STAGE_MODES.join(', ')}.`, error: true };
          }
          stage = args.stage as PresentStageMode;
        }
        const pinned = typeof args.pinned === 'boolean' ? args.pinned : undefined;
        const interactive = kind === 'visual' && typeof args.interactive === 'boolean' ? args.interactive : undefined;
        const requestFeedback = args.requestFeedback === true ? true : undefined;
        const decision = kind === 'decision' ? args.decision : undefined;
        const preview = kind === 'preview' ? args.preview : undefined;
        const file = kind === 'file' ? args.file : undefined;
        const surface = kind === 'surface' ? args.surface : undefined;
        try {
          const space = typeof args.space === 'string' && /^[\w-]{1,64}$/.test(args.space) ? args.space : undefined;
          const res = this.presentArtifact(caller, key, {
            id,
            kind,
            title,
            content,
            interactive,
            space,
            requestFeedback,
            decision,
            preview,
            file,
            surface,
          });
          const rev = res.revision ?? 1;
          const verb = res.updated ? 'Live-patched' : 'Presented';
          let stageNote = '';
          if (stage && !res.replayed && this.workspaces) {
            const staged = this.materializeArtifactOnStage(caller, res, stage, pinned);
            stageNote = staged === 'staged'
              ? ` and materialized on stage (stage=${stage})`
              : staged === 'preserved-pins'
                ? ` and materialized on stage (stage=split; preserved the user’s pinned slots)`
                : `; stage=${stage} skipped because existing slots are pinned`;
          }
          const undoNote = res.updated ? ' (Stage Undo restores slot layout; artifact content remains at rev ' + rev + '.)' : '';
          return { text: `${verb} ${kind} “${res.title}” (${res.id}, rev ${rev}) in Space ${res.space}${stageNote}.${undoNote}` };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'mission_tasks':
        return this.handleMissionTasks(caller, args);
      case 'propose_widget':
        return this.handleProposeWidget(caller, args);
      case 'get_workspace':
        return this.handleGetWorkspace(args);
      case 'mutate_workspace':
        return this.handleMutateWorkspace(caller, args);
      case 'goal':
        if (!this.handleGoalTool) return { text: 'Goals are not enabled on this host.', error: true };
        return this.handleGoalTool(caller, args);
      case 'list_artifacts': {
        if (!this.listArtifacts) return { text: 'Spaces are not enabled on this host.', error: true };
        try {
          const space = typeof args.space === 'string' && /^[\w-]{1,64}$/.test(args.space) ? args.space : undefined;
          const items = this.listArtifacts(space);
          return { text: JSON.stringify({ space: space ?? 'main', artifacts: items }, null, 2) };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'read_artifact': {
        if (!this.readArtifact) return { text: 'Spaces are not enabled on this host.', error: true };
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide an artifact id to read.', error: true };
        const maxChars = typeof args.maxChars === 'number' && Number.isFinite(args.maxChars) ? args.maxChars : undefined;
        try {
          const doc = this.readArtifact(id, { maxChars });
          return { text: JSON.stringify(doc, null, 2) };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'patch_artifact': {
        if (!this.patchArtifact) return { text: 'Spaces are not enabled on this host.', error: true };
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide an artifact id to patch.', error: true };
        if (!Array.isArray(args.edits) || args.edits.length === 0) {
          return { text: 'Provide at least one { old, new } edit.', error: true };
        }
        const edits = args.edits.map((raw) => ({
          old: typeof (raw as Record<string, unknown>)?.old === 'string' ? ((raw as Record<string, unknown>).old as string) : '',
          new: typeof (raw as Record<string, unknown>)?.new === 'string' ? ((raw as Record<string, unknown>).new as string) : '',
          replaceAll: (raw as Record<string, unknown>)?.replaceAll === true,
        }));
        const title = typeof args.title === 'string' && args.title.trim() ? args.title.trim() : undefined;
        const interactive = typeof args.interactive === 'boolean' ? args.interactive : undefined;
        const space = typeof args.space === 'string' && /^[\w-]{1,64}$/.test(args.space) ? args.space : undefined;
        try {
          const res = this.patchArtifact(caller, key, { id, edits, title, interactive, space });
          return {
            text: `Patched ${res.kind} “${res.title}” (${res.id}, rev ${res.revision}, ${res.applied} edit${res.applied === 1 ? '' : 's'} applied). Prior revision saved for 1-click Undo.`,
          };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'list_client_apps': {
        if (!this.listClientApps) {
          return { text: 'Connected client app discovery is not enabled on this host.', error: true };
        }
        const query = typeof args.query === 'string' && args.query.trim() ? args.query.trim().slice(0, 80) : undefined;
        return { text: this.listClientApps(caller, { query }) };
      }
      case 'present_client_app': {
        if (!this.presentClientApp) {
          return { text: 'Connected client app presentation is not enabled on this host.', error: true };
        }
        const appName = typeof args.appName === 'string' ? args.appName.trim().slice(0, 80) : '';
        if (!appName) {
          return { text: 'Provide an appName to present (for example "Signal", "Safari", or "Notes").', error: true };
        }
        const focus = args.focus === true;
        const deviceId = typeof args.deviceId === 'string' && /^[\w-]{1,80}$/.test(args.deviceId.trim())
          ? args.deviceId.trim()
          : undefined;
        try {
          const res = await this.presentClientApp(caller, { appName, focus, deviceId });
          return { text: res.message, ...(res.ok ? {} : { error: true }) };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'submit_brief': {
        if (!this.submitBrief) {
          return { text: 'Turn briefs are not enabled on this host.', error: true };
        }
        const text = typeof args.text === 'string' ? args.text : '';
        try {
          const res = this.submitBrief(caller, key, text);
          return {
            text: res.replayed
              ? 'Spoken brief already recorded for this call.'
              : `Recorded turn brief (${res.text.length} chars). Host will commit it when this turn finishes cleanly.`,
          };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      default:
        return { text: `Superspace has no tool called ${call.tool}.`, error: true };
    }
  }

  private handleGetWorkspace(args: Record<string, unknown>): ToolAnswer {
    if (!this.workspaces) return { text: 'Declarative workspace specs are not enabled on this host.', error: true };
    const spaceId = typeof args.space === 'string' && /^[\w-]{1,64}$/.test(args.space) ? args.space : undefined;
    try {
      const state = this.workspaces.getState(spaceId);
      return { text: JSON.stringify(state, null, 2) };
    } catch (err) {
      return { text: (err as Error).message, error: true };
    }
  }

  private handleMutateWorkspace(caller: string, args: Record<string, unknown>): ToolAnswer {
    if (!this.workspaces) return { text: 'Declarative workspace specs are not enabled on this host.', error: true };
    const spaceId = typeof args.space === 'string' && /^[\w-]{1,64}$/.test(args.space) ? args.space : undefined;
    try {
      const state = this.workspaces.mutate(spaceId, args, { by: 'agent', sessionId: caller });
      this.onWorkspaceChange?.(state.spec.spaceId);
      const label = state.spec.title ? ` “${state.spec.title}”` : '';
      return {
        text: `Mutated Space ${state.spec.spaceId} workspace${label} (rev ${state.spec.revision}, mode=${state.spec.mode}, slots=${state.spec.slots.length}). The user can Undo or Reset at any time.`,
      };
    } catch (err) {
      return { text: (err as Error).message, error: true };
    }
  }

  private materializeArtifactOnStage(
    caller: string,
    res: { id: string; title: string; space: string },
    stage: PresentStageMode,
    pinned?: boolean,
  ): 'staged' | 'preserved-pins' | 'skipped' {
    if (!this.workspaces) return 'skipped';
    const slotTitle = res.title.slice(0, 80);
    const spec = this.workspaces.getState(res.space).spec;
    let patch: WorkspaceMutationPatch;
    let outcome: 'staged' | 'preserved-pins' = 'staged';

    if (stage === 'takeover' || stage === 'focus') {
      const existingSelf = spec.slots.find((s) => s.artifactId === res.id);
      const keepSelfPinned = Boolean(existingSelf?.pinned) || pinned === true;
      const pinnedOthers = spec.slots.filter((s) => s.pinned === true && s.artifactId !== res.id).map((s) => ({ ...s }));
      const usedIds = new Set(pinnedOthers.map((s) => s.id));
      let selfId = existingSelf?.id ?? 'art-0';
      if (usedIds.has(selfId)) {
        const base = 'art-' + res.id.replace(/[^a-z0-9_-]/gi, '-').slice(0, 24);
        selfId = base;
        for (let n = 2; usedIds.has(selfId); n++) selfId = `${base.slice(0, 42)}-${n}`;
      }
      const artifactSlot: WorkspaceSlot = {
        id: selfId,
        kind: 'artifact',
        artifactId: res.id,
        title: slotTitle,
        ...(keepSelfPinned ? { pinned: true } : {}),
      };
      if (pinnedOthers.length >= 4) {
        // All 4 stage slots are already pinned by Oskar — never drop a pinned slot.
        return 'skipped';
      }
      if (pinnedOthers.length > 0) {
        // Never silently evict Oskar's pinned slots — promote artifact to Master while preserving pins.
        patch = { mode: 'split', slots: [artifactSlot, ...pinnedOthers] };
        outcome = 'preserved-pins';
      } else {
        patch = { mode: stage, slots: [artifactSlot] };
      }
    } else {
      const master: WorkspaceSlot =
        spec.slots.length > 0 ? { ...spec.slots[0]! } : { id: 'main', kind: 'thread', sessionId: caller };
      const secondary: WorkspaceSlot[] = spec.slots.slice(1).map((s) => ({ ...s }));

      if (master.kind === 'artifact' && master.artifactId === res.id) {
        // Never clear an existing pin via agent mutation.
        const keepMasterPinned = Boolean(master.pinned) || pinned === true;
        const updatedMaster: WorkspaceSlot = { ...master, title: slotTitle };
        if (keepMasterPinned) updatedMaster.pinned = true;
        const dedupedSecondary = secondary.filter((s) => s.artifactId !== res.id).slice(0, 3);
        patch = { mode: 'split', slots: [updatedMaster, ...dedupedSecondary] };
      } else {
        const existingIdx = secondary.findIndex((s) => s.artifactId === res.id);
        const existingSlot = existingIdx >= 0 ? secondary[existingIdx] : undefined;
        // Never clear an existing pin via agent mutation.
        const keepPinned = Boolean(existingSlot?.pinned) || pinned === true;
        const baseId = 'art-' + res.id.replace(/[^a-z0-9_-]/gi, '-').slice(0, 24);
        const others = secondary.filter((s) => s.artifactId !== res.id);
        const usedIds = new Set<string>([master.id, ...others.map((s) => s.id)]);
        let slotId = baseId;
        for (let n = 2; usedIds.has(slotId); n++) {
          slotId = `${baseId.slice(0, 42)}-${n}`;
        }
        const artifactSlot: WorkspaceSlot = {
          id: slotId,
          kind: 'artifact',
          artifactId: res.id,
          title: slotTitle,
          ...(keepPinned ? { pinned: true } : {}),
        };

        if (existingIdx >= 0) {
          const kept: WorkspaceSlot[] = [];
          let inserted = false;
          for (const s of secondary) {
            if (s.artifactId === res.id) {
              if (!inserted) {
                kept.push(artifactSlot);
                inserted = true;
              }
            } else {
              kept.push(s);
            }
          }
          patch = { mode: 'split', slots: [master, ...kept.slice(0, 3)] };
        } else {
          const kept = [...others];
          while (kept.length >= 3) {
            const evictIdx = kept.findIndex((s) => !s.pinned);
            if (evictIdx === -1) return 'skipped';
            kept.splice(evictIdx, 1);
          }
          kept.push(artifactSlot);
          patch = { mode: 'split', slots: [master, ...kept] };
        }
      }
    }

    this.workspaces.mutate(res.space, patch, { by: 'agent', sessionId: caller });
    this.onWorkspaceChange?.(res.space);
    return outcome;
  }

  private handleProposeWidget(caller: string, args: Record<string, unknown>): ToolAnswer {
    if (!this.widgets) return { text: 'Widgets are not enabled on this host.', error: true };
    const spaceId = typeof args.space === 'string' && /^[\w-]{1,64}$/.test(args.space) ? args.space : undefined;
    const rawScopes = Array.isArray(args.scopes) ? args.scopes : [];
    const scopes = rawScopes.filter((s): s is WidgetScope => typeof s === 'string' && (WIDGET_SCOPES as readonly string[]).includes(s));
    if (scopes.length !== rawScopes.length) {
      return { text: `Widget scopes must only be from: ${WIDGET_SCOPES.join(', ')}.`, error: true };
    }
    try {
      const existingId = typeof args.id === 'string' && args.id.trim() ? args.id.trim() : undefined;
      if (existingId) {
        const updated = this.widgets.updateWidget(existingId, {
          ...(typeof args.name === 'string' ? { name: args.name } : {}),
          ...(typeof args.description === 'string' ? { description: args.description } : {}),
          scopes,
          html: typeof args.html === 'string' ? args.html : undefined,
          fromAgent: true,
        });
        this.onWidgetChange?.(updated.spaceId);
        return {
          text: `Updated widget “${updated.name}” (${updated.id}, rev ${updated.revision}). It is paused until the user reviews and enables it in the Widgets drawer.`,
        };
      }
      const created = this.widgets.createWidget({
        spaceId,
        name: typeof args.name === 'string' ? args.name : '',
        description: typeof args.description === 'string' ? args.description : undefined,
        scopes,
        html: typeof args.html === 'string' ? args.html : '',
        creatorSession: caller,
        proposedBy: 'agent',
      });
      this.onWidgetChange?.(created.spaceId);
      return {
        text: `Proposed widget “${created.name}” (${created.id}) in Space ${created.spaceId}. It starts disabled until the user explicitly clicks Enable.`,
      };
    } catch (err) {
      return { text: (err as Error).message, error: true };
    }
  }

  private handleMissionTasks(caller: string, args: Record<string, unknown>): ToolAnswer {
    if (!this.missions) return { text: 'Mission board is not enabled on this host.', error: true };
    const action = typeof args.action === 'string' ? args.action : '';
    const spaceId = typeof args.space === 'string' && /^[\w-]{1,64}$/.test(args.space) ? args.space : undefined;
    try {
      if (action === 'list') {
        const tasks = this.missions.listTasks(spaceId);
        if (!tasks.length) return { text: 'Mission board is empty.' };
        const lines = tasks.map((t) => {
          const deps = t.dependsOn.length ? ` (depends on: ${t.dependsOn.join(', ')})` : '';
          const owner = t.ownerSession ? ` · owner: ${t.ownerSession}` : '';
          const cohort = t.cohortId ? ` · cohort: ${t.cohortId}` : '';
          const note = t.outcomeNote ? ` — ${t.outcomeNote}` : '';
          return `- [${t.status}] ${t.id}: ${t.title}${owner}${cohort}${deps}${note}`;
        });
        return { text: lines.join('\n') };
      }
      if (action === 'create') {
        const title = typeof args.title === 'string' ? args.title : '';
        const description = typeof args.description === 'string' ? args.description : undefined;
        const ownerSession = typeof args.ownerSession === 'string' ? args.ownerSession : caller;
        const cohortId = typeof args.cohortId === 'string' && args.cohortId.trim() ? args.cohortId.trim().slice(0, 64) : undefined;
        const dependsOn = Array.isArray(args.dependsOn) ? args.dependsOn.filter((d): d is string => typeof d === 'string') : undefined;
        const outcomeArtifactId = typeof args.outcomeArtifactId === 'string' ? args.outcomeArtifactId : undefined;
        const created = this.missions.createTask({
          spaceId,
          title,
          description,
          ownerSession,
          creatorSession: caller,
          cohortId,
          dependsOn,
          outcomeArtifactId,
        });
        this.onMissionChange?.(created.spaceId);
        return { text: `Created mission task ${created.id}: “${created.title}” [${created.status}].` };
      }
      if (action === 'update') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide task id to update.', error: true };
        const status =
          typeof args.status === 'string' && MISSION_TASK_STATUSES.includes(args.status as MissionTaskStatus)
            ? (args.status as MissionTaskStatus)
            : undefined;
        const updated = this.missions.updateTask(id, {
          ...(typeof args.title === 'string' ? { title: args.title } : {}),
          ...(typeof args.description === 'string' ? { description: args.description } : {}),
          ...(status ? { status } : {}),
          ...(typeof args.ownerSession === 'string' ? { ownerSession: args.ownerSession } : {}),
          ...(typeof args.cohortId === 'string' ? { cohortId: args.cohortId } : {}),
          ...(Array.isArray(args.dependsOn) ? { dependsOn: args.dependsOn.filter((d): d is string => typeof d === 'string') } : {}),
          ...(typeof args.outcomeArtifactId === 'string' ? { outcomeArtifactId: args.outcomeArtifactId } : {}),
          ...(typeof args.outcomeNote === 'string' ? { outcomeNote: args.outcomeNote } : {}),
        });
        this.onMissionChange?.(updated.spaceId);
        return { text: `Updated mission task ${updated.id}: “${updated.title}” [${updated.status}].` };
      }
      if (action === 'delete') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide task id to delete.', error: true };
        const ok = this.missions.deleteTask(id);
        if (!ok) return { text: `Mission task ${id} not found.`, error: true };
        this.onMissionChange?.(spaceId);
        return { text: `Deleted mission task ${id}.` };
      }
      return { text: 'action must be "list", "create", "update", or "delete".', error: true };
    } catch (err) {
      return { text: (err as Error).message, error: true };
    }
  }

  private title(id: string): string {
    const m = this.driver.meta(id);
    return oneLine(m?.title || m?.firstPrompt || 'New session', 80);
  }

  /** What a session is waiting for Oskar for, if anything. */
  private needsOf(live: LiveState | undefined): string | undefined {
    if (!live) return undefined;
    const p = live.pending[0];
    if (p) return p.kind === 'question' ? `a question (${p.toolName})` : p.kind === 'plan' ? 'a plan to approve' : `a permission prompt (${p.toolName})`;
    if (live.error && live.phase !== 'working') return live.limit ? 'a usage limit' : oneLine(live.error, 200);
    return undefined;
  }

  private stateOf(id: string): string {
    const live = this.driver.live(id);
    const needs = this.needsOf(live);
    if (needs) return `waiting for the user: ${needs}`;
    if (live?.outdated) return 'running on an older Superspace; the user must end it';
    return live?.phase === 'exited' ? 'ended' : live?.phase === 'working' ? 'working' : live?.phase === 'starting' ? 'starting' : 'idle';
  }

  private list(caller: string): string {
    const parent = this.driver.meta(caller)?.parent;
    const activity = (id: string) => this.driver.lastTurn(id).at ?? this.driver.meta(id)?.createdAt ?? 0;
    const ids = this.driver
      .ids()
      .filter((id) => !this.driver.meta(id)?.reviewOf && (id === caller || !this.hidden(id)))
      .sort((a, b) => activity(b) - activity(a))
      .slice(0, 40);
    const lines = [`You are ${caller} (“${this.title(caller)}”). User’s Superspace sessions, most recent first:`];
    for (const id of ids) {
      const meta = this.driver.meta(id)!;
      const backend = meta.backend ?? 'claude';
      const rel = id === caller ? 'you' : id === parent ? 'started you' : meta.parent === caller ? 'you started it' : meta.parent ? `started by ${meta.parent}` : undefined;
      const reply = this.driver.lastTurn(id).reply;
      lines.push(`- ${id} [${backend}] “${this.title(id)}”: ${this.stateOf(id)}; in ${meta.cwd}${rel ? `; ${rel}` : ''}${reply ? `\n  Latest reply: ${oneLine(reply, 200)}` : ''}`);
    }
    return lines.join('\n');
  }

  /** Another session's latest reply in full, read-only: to check a result rather than trust a summary. */
  private read(caller: string, id: string): ToolAnswer {
    const target = this.target(caller, id, true);
    if (target instanceof DriveError) return { text: target.message, error: true };
    const { reply, at } = this.driver.lastTurn(target);
    const when = at ? ` Its latest turn ended ${new Date(at).toISOString()}.` : '';
    return { text: `“${this.title(target)}” (${target}) is ${this.stateOf(target)}.${when}\n\n${reply ? `Its latest reply, in full:\n\n${reply}` : 'It hasn’t replied yet.'}` };
  }

  private target(caller: string, to: string, self = false): string | DriveError {
    const want = to.trim();
    if (!want) return new DriveError(400, 'Say which session: its id from list_sessions.');
    const ids = this.driver.ids();
    const found = ids.includes(want) ? [want] : want.length >= 8 ? ids.filter((id) => id.startsWith(want)) : [];
    if (found.length !== 1) return new DriveError(404, `There is no Superspace session “${oneLine(want, 60)}”. Only Superspace’s own sessions can be reached; list_sessions shows them.`);
    if (this.driver.meta(found[0]!)?.reviewOf) return new DriveError(403, 'Read-only second-opinion sessions are isolated from agent messaging.');
    if (found[0] === caller && !self) return new DriveError(400, 'That is you.');
    return found[0];
  }

  private async send(caller: string, key: string, legacyId: string, to: string, text: string): Promise<ToolAnswer> {
    // Sent already (this call replayed after a restart or legacy agents.json upgrade): the same message, once.
    let mail =
      (this.db.sql.prepare('SELECT * FROM agent_mail WHERE id = ?').get(key) as MailRow | undefined) ??
      (this.db.sql.prepare('SELECT * FROM agent_mail WHERE id = ?').get(legacyId) as MailRow | undefined);
    if (!mail) {
      const target = this.target(caller, to);
      if (target instanceof DriveError) return this.refuse(caller, 'send_message', 'no such session', target.message);
      if (this.hidden(target)) return this.refuse(caller, 'send_message', 'archived', `The user archived “${this.title(target)}”, so it takes no messages. Ask the user if it should.`);
      const callerMode = this.modeOf(caller);
      const targetMode = this.modeOf(target);
      if (permissionModeRank(callerMode) < permissionModeRank(targetMode)) {
        return this.refuse(
          caller,
          'send_message',
          'privilege',
          `You cannot message “${this.title(target)}” because it runs with broader permissions (${targetMode}) than yours (${callerMode}). Ask the user instead.`,
          `Superspace blocked a message to “${this.title(target)}” (${targetMode}): this session runs in ${callerMode} mode.`,
        );
      }
      if (!text.trim()) return this.refuse(caller, 'send_message', 'empty', 'The message is empty.');
      if (text.length > this.limits.textChars) return this.refuse(caller, 'send_message', 'too long', `That message is longer than ${this.limits.textChars.toLocaleString('en')} characters. Send something shorter, or point to a file.`);
      const now = Date.now();
      const windowStart = now - 10 * MIN;
      const recentCount = Number((this.db.sql.prepare('SELECT COUNT(*) AS n FROM agent_sends WHERE from_session = ? AND at >= ?').get(caller, windowStart) as { n: number }).n);
      if (recentCount >= this.limits.sendsPer10Min)
        return this.refuse(caller, 'send_message', 'rate', `You have sent ${recentCount} messages in ten minutes, Superspace’s limit. Wait, or ask the user.`, `Superspace stopped it sending more messages: ${recentCount} in ten minutes is the limit.`);
      const pairCount = Number(
        (this.db.sql.prepare('SELECT COUNT(*) AS n FROM agent_sends WHERE from_session = ? AND to_session = ? AND at >= ?').get(caller, target, windowStart) as { n: number }).n,
      );
      if (pairCount >= this.limits.pairPer10Min)
        return this.refuse(
          caller,
          'send_message',
          'pair rate',
          `You have written to “${this.title(target)}” ${this.limits.pairPer10Min} times in ten minutes, Superspace’s limit. Wait for its replies, or ask the user.`,
          `Superspace stopped it writing to “${this.title(target)}” again: ${this.limits.pairPer10Min} messages in ten minutes is the limit.`,
        );
      const queuedCount = Number(
        (this.db.sql.prepare("SELECT COUNT(*) AS n FROM agent_mail WHERE to_session = ? AND kind = 'message' AND state = 'queued'").get(target) as { n: number }).n,
      );
      if (queuedCount >= this.limits.queuedPerTarget)
        return this.refuse(
          caller,
          'send_message',
          'queue full',
          `“${this.title(target)}” already has ${this.limits.queuedPerTarget} messages waiting for it. Wait until it has read them.`,
          `Superspace stopped a message to “${this.title(target)}”: ${this.limits.queuedPerTarget} are already waiting for it.`,
        );
      const title = this.title(caller);
      try {
        this.tx(() => {
          this.db.sql.prepare('DELETE FROM agent_sends WHERE at < ?').run(now - HOUR);
          this.db.sql
            .prepare("INSERT INTO agent_mail (id, from_session, to_session, kind, event, title, body, at, state, cid, sent_at) VALUES (?, ?, ?, 'message', NULL, ?, ?, ?, 'queued', NULL, NULL)")
            .run(key, caller, target, title, text, now);
          this.db.sql.prepare('INSERT INTO agent_sends (from_session, to_session, at) VALUES (?, ?, ?)').run(caller, target, now);
        }, true);
      } catch {
        return { text: 'Superspace couldn’t save your message; nothing was sent.', error: true };
      }
      await this.pump(target);
      mail = this.db.sql.prepare('SELECT * FROM agent_mail WHERE id = ?').get(key) as MailRow | undefined;
      if (!mail) return { text: `Delivered to “${this.title(target)}”. You’ll get the start of its reply when it finishes the turn that reads it.` };
    }
    const name = `“${this.title(mail.to_session)}”`;
    if (mail.state === 'sent') return { text: `Delivered to ${name}. You’ll get the start of its reply when it finishes the turn that reads it.` };
    const live = this.driver.live(mail.to_session);
    const why = this.needsOf(live) ? 'it is waiting for the user' : live?.phase === 'working' ? 'it is in the middle of a turn' : live?.phase === 'exited' ? 'it is starting again' : 'it is busy';
    return { text: `Queued for ${name}: ${why}. It reads your message when that is over, and you’ll get the start of its reply then. Don’t send it again.` };
  }

  private depthOf(id: string): number {
    let depth = 0;
    const seen = new Set<string>();
    for (let p = this.driver.meta(id)?.parent; p && !seen.has(p); p = this.driver.meta(p)?.parent) {
      seen.add(p);
      depth++;
    }
    return depth;
  }

  /** Folders Oskar already works in: those of Superspace's own sessions (a session runs a folder's hooks and MCP servers). */
  private folders(): Set<string> {
    const out = new Set<string>();
    for (const id of this.driver.ids()) {
      const m = this.driver.meta(id)!;
      out.add(m.cwd);
      if (m.origin) out.add(m.origin);
    }
    return out;
  }

  private async spawn(caller: string, key: string, legacyId: string, args: Record<string, unknown>): Promise<ToolAnswer> {
    const done = (id: string) => {
      const m = this.driver.meta(id)!;
      return { text: `Started “${this.title(id)}” (${id}, ${m.backend ?? 'claude'}) in ${m.cwd}. It is working on your brief with the user’s approvals on; you’ll hear when it finishes a turn or needs the user.` };
    };
    // Started already (this call replayed, including legacy pre-namespaced clientId): that session, once.
    const earlier = this.driver.startedBy(key) ?? this.driver.startedBy(legacyId);
    if (earlier) {
      const cohortId = typeof args.cohortId === 'string' && /^[\w-]{1,64}$/.test(args.cohortId.trim()) ? args.cohortId.trim() : undefined;
      if (cohortId && this.missions) {
        if (typeof args.cohortSize === 'number' && Number.isFinite(args.cohortSize)) {
          this.missions.sealCohort(cohortId, caller, args.cohortSize);
        }
        this.missions.registerCohortMember(cohortId, caller, earlier.id);
      }
      const taskId = typeof args.taskId === 'string' && args.taskId.trim() ? args.taskId.trim() : undefined;
      if (taskId && this.missions) {
        try {
          this.missions.updateTask(taskId, { ownerSession: earlier.id });
        } catch {
          // Ignore unknown task id during idempotent replay.
        }
      }
      return done(earlier.id);
    }
    const parent = this.driver.meta(caller)!;
    const parentBackend: BackendId = parent.backend ?? 'claude';
    let targetBackend: BackendId = parentBackend;
    if (args.backend !== undefined) {
      if (typeof args.backend !== 'string' || !BACKENDS.includes(args.backend as BackendId)) {
        return this.refuse(caller, 'start_session', 'backend', `Unknown backend “${String(args.backend)}”. Choose one of: ${BACKENDS.join(', ')}.`);
      }
      targetBackend = args.backend as BackendId;
    }
    const brief = typeof args.brief === 'string' ? args.brief : '';
    if (!brief.trim()) return this.refuse(caller, 'start_session', 'empty', 'The brief is empty.');
    if (brief.length > this.limits.textChars) return this.refuse(caller, 'start_session', 'too long', `The brief is longer than ${this.limits.textChars.toLocaleString('en')} characters.`);
    if (this.depthOf(caller) + 1 > this.limits.depth)
      return this.refuse(
        caller,
        'start_session',
        'depth',
        `Sessions started by sessions may go only ${this.limits.depth} deep, and a new one here would be deeper. Do the work yourself, or ask the user.`,
        `Superspace didn’t let it start a session: that would be more than ${this.limits.depth} levels of sessions starting sessions.`,
      );
    let cwd = parent.cwd;
    if (typeof args.folder === 'string' && args.folder.trim()) {
      const want = args.folder.trim();
      const real = existsSync(want) && statSync(want).isDirectory() ? realpathSync(want) : undefined;
      if (!real || !this.folders().has(real)) return this.refuse(caller, 'start_session', 'folder', `A new session can work only in a folder the user already works in with Superspace (yours is ${parent.cwd}).`);
      cwd = real;
    }
    const now = Date.now();
    const ids = this.driver.ids();
    const mine = ids.filter((id) => this.driver.meta(id)!.parent === caller && now - this.driver.meta(id)!.createdAt < HOUR);
    if (mine.length >= this.limits.spawnsPerHour)
      return this.refuse(
        caller,
        'start_session',
        'spawn rate',
        `You have started ${mine.length} sessions in the last hour, Superspace’s limit. Ask the user if more are needed.`,
        `Superspace didn’t let it start another session: ${mine.length} in an hour is the limit.`,
      );
    const running = ids.filter((id) => this.driver.meta(id)!.parent && this.driver.live(id)?.phase !== 'exited');
    if (running.length >= this.limits.runningSpawned)
      return this.refuse(
        caller,
        'start_session',
        'running',
        `${running.length} sessions started by agents are running, Superspace’s limit. Wait for one to end, or ask the user.`,
        `Superspace didn’t let it start a session: ${running.length} sessions started by agents are already running.`,
      );
    if (args.worktree === true && !inGitRepo(cwd)) return this.refuse(caller, 'start_session', 'not git', `${cwd} is not in a git repository, so the new session can’t have a worktree of it.`);
    const sameBackend = targetBackend === parentBackend;
    // Never inherit a Claude model alias onto Codex (or vice versa).
    const explicitModel = typeof args.model === 'string' && /^[\w.[\]][\w.[\]-]{0,79}$/.test(args.model) ? args.model : undefined;
    const model = explicitModel ?? (sameBackend ? parent.settings?.model : undefined);
    const effort = EFFORTS.includes(args.effort as Effort) ? (args.effort as Effort) : parent.settings?.effort;
    const title = typeof args.title === 'string' && args.title.trim() ? oneLine(args.title, 80) : oneLine(brief.split('\n')[0], 60);
    const envelope: Envelope = { kind: 'message', from: caller, title: this.title(caller), body: brief };
    const cohortId = typeof args.cohortId === 'string' && /^[\w-]{1,64}$/.test(args.cohortId.trim()) ? args.cohortId.trim() : undefined;
    const taskId = typeof args.taskId === 'string' && args.taskId.trim() ? args.taskId.trim() : undefined;
    if (cohortId && this.missions) {
      try {
        // Validate cohort ownership BEFORE launching any worker (even when cohortSize is omitted).
        const desiredCount = typeof args.cohortSize === 'number' && Number.isFinite(args.cohortSize) ? args.cohortSize : 1;
        this.missions.sealCohort(cohortId, caller, desiredCount);
      } catch (err) {
        const why = err instanceof Error ? err.message : String(err);
        return this.refuse(caller, 'start_session', 'cohort-owner', why);
      }
    }
    try {
      const id = await this.driver.start({
        cwd,
        backend: targetBackend,
        prompt: wrapAll([envelope]),
        title,
        // The parent's mode: an agent never picks how much a session may do without asking.
        settings: { permissionMode: parent.settings?.permissionMode ?? 'default', ...(model ? { model } : {}), ...(effort ? { effort } : {}) },
        worktree: args.worktree === true,
        profile: targetBackend === 'claude' && sameBackend ? parent.profile : undefined,
        clientId: key,
        parent: caller,
        by: `session ${caller}`,
      });
      if (cohortId && this.missions) {
        this.missions.registerCohortMember(cohortId, caller, id);
        this.onMissionChange?.();
      }
      if (taskId && this.missions) {
        try {
          this.missions.updateTask(taskId, { ownerSession: id });
          this.onMissionChange?.();
        } catch {
          // Non-fatal if taskId does not exist.
        }
      }
      oplog('agent-started', { session: id, parent: caller, backend: targetBackend, ...(cohortId ? { cohortId } : {}), ...(taskId ? { taskId } : {}) });
      return done(id);
    } catch (err) {
      if (cohortId && this.missions) {
        try {
          this.missions.recordCohortLaunchFailed(cohortId, caller);
          this.onMissionChange?.();
        } catch {
          // Non-fatal cleanup.
        }
      }
      const why = err instanceof Error ? err.message : String(err);
      // Not logged in, say: something only Oskar can fix.
      return this.refuse(
        caller,
        'start_session',
        err instanceof DriveError ? `status ${err.status}` : errorCode(err),
        `Superspace couldn’t start it: ${why}`,
        err instanceof DriveError && err.status === 412 ? `Superspace couldn’t start the session it asked for: ${why}` : undefined,
      );
    }
  }

  // ---- Turns, notices and delivery ------------------------------------------------------

  private observeAll(): void {
    if (!this.started || this.closed) return;
    for (const id of this.driver.ids()) this.observe(id);
    const tracked = new Set<string>();
    for (const q of [
      'SELECT DISTINCT to_session AS id FROM agent_mail',
      'SELECT session_id AS id FROM agent_seen',
      'SELECT session_id AS id FROM agent_notes',
      'SELECT session_id AS id FROM agent_oskar',
    ]) {
      for (const row of this.db.sql.prepare(q).all() as { id: string }[]) tracked.add(row.id);
    }
    // Only drop bookkeeping for sessions genuinely deleted from Superspace — never ones that failed to load at boot.
    for (const id of tracked) if (!this.driver.has(id) && !this.driver.unavailable(id)) this.dropFor(id);
    if (Date.now() - this.lastPrune > 10 * MIN) {
      try {
        this.tx(() => this.prune());
      } catch {
        // Logged in tx().
      }
    }
  }

  /** A session's state changed: its turn may have ended, it may need Oskar, or it may have read (or lost) mail. */
  private observe(id: string): void {
    if (!this.started || this.closed) return;
    const live = this.driver.live(id);
    const meta = this.driver.meta(id);
    if (!live || !meta) return;
    const needs = this.needsOf(live);
    const { at, reply, oskarAt } = this.driver.lastTurn(id);
    const familyOskarAt = this.oskarAt(id);
    let noteCleared = false;
    try {
      this.tx(() => {
        const now = Date.now();
        // Reconcile any crashed post-send delivery FIRST so watches exist before turn_at advances!
        this.reconcileDelivered(id);
        let seen = this.db.sql.prepare('SELECT turn_at, needs FROM agent_seen WHERE session_id = ?').get(id) as { turn_at: number | null; needs: string | null } | undefined;
        let seenTurnAt: number | undefined = seen?.turn_at ?? undefined;
        let seenNeeds: string | undefined = seen?.needs ?? undefined;
        let seenDirty = false;
        if (!seen) {
          // First look: nothing to report about the past, except for a session an agent just started,
          // whose first turn its parent must hear about however soon it ends.
          const fresh = !!meta.parent && now - meta.createdAt < 10 * MIN;
          seenTurnAt = fresh ? undefined : at;
          seenNeeds = fresh ? undefined : needs;
          seenDirty = true;
        }
        if (oskarAt) {
          const prev = (this.db.sql.prepare('SELECT at FROM agent_oskar WHERE session_id = ?').get(id) as { at: number } | undefined)?.at ?? 0;
          if (oskarAt > prev) {
            this.db.sql.prepare('INSERT OR REPLACE INTO agent_oskar (session_id, at) VALUES (?, ?)').run(id, oskarAt);
            this.missions?.resetToolLoop(id);
          }
        }
        // A watch whose message can't be found in the logs any more (rotated away while the host was down) won't ever fire: let it go.
        const watches = this.db.sql.prepare('SELECT watcher, target, since, cid FROM agent_watches WHERE target = ?').all(id) as unknown as WatchRow[];
        for (const w of watches) {
          if (w.cid && now - w.since > HOUR && this.driver.delivery(id, w.cid) === 'unknown') {
            this.db.sql.prepare('DELETE FROM agent_watches WHERE watcher = ? AND target = ?').run(w.watcher, w.target);
          }
        }
        const notify = (to: string[], event: NoticeEvent) => {
          for (const r of new Set(to)) if (r !== id && this.driver.has(r)) this.enqueueNotice(id, r, event, reply);
        };
        if (at && at > (seenTurnAt ?? 0)) {
          seenTurnAt = at;
          seenDirty = true;
          // Whoever wrote to it hears once; the session that started it hears every time
          // (or once as a batched cohort settlement when spawned with a cohortId).
          const currentWatches = this.db.sql.prepare('SELECT watcher, target, since, cid FROM agent_watches WHERE target = ?').all(id) as unknown as WatchRow[];
          const matched = currentWatches.filter((w) => w.since < at && (!w.cid || this.driver.delivery(id, w.cid) === 'read'));
          for (const w of matched) this.db.sql.prepare('DELETE FROM agent_watches WHERE watcher = ? AND target = ?').run(w.watcher, w.target);
          const isBlocker = Boolean(needs && needs !== seenNeeds);
          const inCohort = !isBlocker && meta.parent ? this.missions?.isInActiveCohort(id) : undefined;
          let notifyParent = Boolean(meta.parent);
          if (inCohort && meta.parent && this.missions) {
            const settlement = this.missions.recordCohortChildSettled(id, oneLine(reply ?? 'Finished turn.', 400));
            this.onMissionChange?.();
            notifyParent = false;
            if (settlement.settledAll && settlement.batchedSummary && this.driver.has(meta.parent)) {
              this.enqueueNotice(id, meta.parent, 'turn', settlement.batchedSummary);
            }
          }
          const to = [...(notifyParent && meta.parent ? [meta.parent] : []), ...matched.map((w) => w.watcher)];
          notify(to, isBlocker ? 'needs-you' : 'turn');
          if (needs) seenNeeds = needs;
        }
        if (needs !== seenNeeds) {
          // Newly waiting for Oskar mid-turn (a prompt): never suppress behind cohort batching.
          if (needs && meta.parent) {
            this.missions?.releaseCohortOnBlocker(id);
            notify([meta.parent], 'needs-you');
          }
          seenNeeds = needs;
          seenDirty = true;
        }
        if (seenDirty) {
          this.db.sql
            .prepare('INSERT OR REPLACE INTO agent_seen (session_id, turn_at, needs) VALUES (?, ?, ?)')
            .run(id, seenTurnAt ?? null, seenNeeds ?? null);
        }
        // Mail it was sent: read, or never read because it ended first.
        const sentMail = this.db.sql
          .prepare("SELECT * FROM agent_mail WHERE to_session = ? AND state = 'sent' AND cid IS NOT NULL")
          .all(id) as unknown as MailRow[];
        for (const m of sentMail) {
          const d = this.driver.delivery(id, m.cid!);
          if (d === 'unread' || (d === 'unknown' && now - (m.sent_at ?? 0) < HOUR)) continue;
          this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(m.id);
          if (d === 'lost') this.db.sql.prepare('DELETE FROM agent_watches WHERE cid = ?').run(m.cid!);
          if (d === 'lost' && m.kind === 'message') this.enqueueNotice(id, m.from_session, 'not-read', m.body);
        }
        // Oskar wrote to it, or to a session it works with, since: whatever it needed him for here is seen.
        const note = this.db.sql.prepare('SELECT at FROM agent_notes WHERE session_id = ?').get(id) as { at: number } | undefined;
        const latestOskar = Math.max(familyOskarAt, oskarAt ?? 0);
        if (note && latestOskar > note.at) {
          this.db.sql.prepare('DELETE FROM agent_notes WHERE session_id = ?').run(id);
          noteCleared = true;
        }
      });
    } catch {
      // Logged in tx(); do not proceed to pump while DB writes are failing.
      return;
    }
    if (noteCleared) this.emit('attention', id);
    void this.pump(id);
  }

  /** Inserts a notice inside an active SQLite transaction. */
  private enqueueNotice(about: string, to: string, event: NoticeEvent, text?: string): void {
    const title = this.title(about);
    const body =
      event === 'turn'
        ? `“${title}” finished its turn.${text ? `\n\nIt said:\n${text.slice(0, 1500)}` : ''}`
        : event === 'needs-you'
          ? `“${title}” is waiting for the user: ${this.needsOf(this.driver.live(about)) ?? 'their answer'}. Only the user can answer it; mention it to them if it holds up your work.${text ? `\n\nIt last said:\n${text.slice(0, 1500)}` : ''}`
          : `“${title}” ended before reading your message, so it never got it: “${oneLine(text ?? '', 200)}”. Send it again if it still matters.`;
    // Only the latest word about a session matters: an older notice still waiting is replaced.
    if (event !== 'not-read') {
      this.db.sql
        .prepare("DELETE FROM agent_mail WHERE kind = 'notice' AND state = 'queued' AND from_session = ? AND to_session = ? AND (event IS NULL OR event != 'not-read')")
        .run(about, to);
    }
    this.db.sql
      .prepare("INSERT INTO agent_mail (id, from_session, to_session, kind, event, title, body, at, state, cid, sent_at) VALUES (?, ?, ?, 'notice', ?, ?, ?, ?, 'queued', NULL, NULL)")
      .run(randomUUID(), about, to, event, title, body, Date.now());
    // A session that never gets back to its notices (ended for good) keeps only the latest 20.
    const overflow = this.db.sql
      .prepare("SELECT id FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND state = 'queued' ORDER BY at DESC LIMIT -1 OFFSET 20")
      .all(to) as { id: string }[];
    for (const row of overflow) this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(row.id);
  }

  private dropFor(id: string): void {
    try {
      this.tx(() => {
        this.db.sql.prepare('DELETE FROM agent_mail WHERE to_session = ?').run(id);
        this.db.sql.prepare('DELETE FROM agent_watches WHERE target = ? OR watcher = ?').run(id, id);
        this.db.sql.prepare('DELETE FROM agent_seen WHERE session_id = ?').run(id);
        this.db.sql.prepare('DELETE FROM agent_notes WHERE session_id = ?').run(id);
        this.db.sql.prepare('DELETE FROM agent_oskar WHERE session_id = ?').run(id);
        this.db.sql.prepare('DELETE FROM agent_wakes WHERE to_session = ?').run(id);
      });
    } catch {
      // Logged in tx().
    }
  }

  /** Reconciles any queued mail that already reached the runner before a crash (inside an active tx). */
  private reconcileDelivered(id: string): boolean {
    const queued = this.db.sql
      .prepare("SELECT * FROM agent_mail WHERE to_session = ? AND state = 'queued' AND cid IS NOT NULL ORDER BY at ASC")
      .all(id) as unknown as MailRow[];
    const recovered = new Map<string, MailRow[]>();
    for (const m of queued) {
      if (m.cid && this.driver.delivery(id, m.cid) !== 'unknown') {
        const batch = recovered.get(m.cid) ?? [];
        batch.push(m);
        recovered.set(m.cid, batch);
      }
    }
    if (!recovered.size) return false;
    for (const [prevCid, batch] of recovered) this.commitDelivered(id, batch, prevCid, batch[0].sent_at ?? batch[0].at);
    return true;
  }

  /** Marks delivered mail as sent and atomically records wakes + reply watches (idempotent against concurrent reconciliation). */
  private commitDelivered(id: string, rows: MailRow[], cid: string, sentAt: number): void {
    let anyTransitioned = false;
    for (const m of rows) {
      if (m.kind === 'notice') {
        const res = this.db.sql.prepare("DELETE FROM agent_mail WHERE id = ? AND state = 'queued' AND cid = ?").run(m.id, cid);
        if (Number(res.changes) > 0) anyTransitioned = true;
      } else {
        const res = this.db.sql.prepare("UPDATE agent_mail SET state = 'sent', sent_at = ? WHERE id = ? AND state = 'queued' AND cid = ?").run(sentAt, m.id, cid);
        if (Number(res.changes) > 0) {
          anyTransitioned = true;
          this.db.sql
            .prepare('INSERT OR REPLACE INTO agent_watches (watcher, target, since, cid) VALUES (?, ?, ?, ?)')
            .run(m.from_session, id, sentAt, cid);
        }
      }
    }
    if (anyTransitioned) {
      this.db.sql.prepare('INSERT OR IGNORE INTO agent_wakes (to_session, at, cid) VALUES (?, ?, ?)').run(id, sentAt, cid);
    }
  }

  /** Delivers what waits for a session, all in one message, once its turn is over. */
  private async pump(id: string): Promise<void> {
    if (this.closed || this.pumping.has(id)) return;
    const retry = this.retry.get(id);
    if (retry && Date.now() < retry.next) return;
    let queued = this.db.sql
      .prepare("SELECT * FROM agent_mail WHERE to_session = ? AND state = 'queued' ORDER BY at ASC")
      .all(id) as unknown as MailRow[];
    if (!queued.length) return;
    this.pumping.add(id);
    let claimedIds: string[] = [];
    let cid: string | undefined;
    let sendAttempted = false;
    try {
      // Crash recovery: reconcile any prior delivery that reached the runner before commit.
      let reconciled = false;
      this.tx(() => {
        reconciled = this.reconcileDelivered(id);
      });
      if (reconciled) {
        queued = this.db.sql
          .prepare("SELECT * FROM agent_mail WHERE to_session = ? AND state = 'queued' ORDER BY at ASC")
          .all(id) as unknown as MailRow[];
        if (!queued.length) return;
      }
      // Revalidate delegation ceilings against current permission modes (fail closed if sender is unavailable or deleted).
      const targetMode = this.modeOf(id);
      const heldUnavailable: MailRow[] = [];
      const blocked: MailRow[] = [];
      for (const m of queued) {
        if (m.kind !== 'message') continue;
        if (!this.driver.has(m.from_session)) {
          if (this.driver.unavailable(m.from_session)) heldUnavailable.push(m);
          else blocked.push(m);
        } else if (permissionModeRank(this.modeOf(m.from_session)) < permissionModeRank(targetMode)) {
          blocked.push(m);
        }
      }
      if (blocked.length) {
        const blockedSenders = new Set<string>();
        this.tx(() => {
          for (const m of blocked) {
            this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(m.id);
            const senderExists = this.driver.has(m.from_session);
            const senderMode = senderExists ? this.modeOf(m.from_session) : 'unknown';
            oplog('agent-refused', { session: m.from_session, tool: 'send_message', reason: senderExists ? 'privilege-changed' : 'sender-gone' });
            if (senderExists) {
              blockedSenders.add(m.from_session);
              this.enqueueNotice(id, m.from_session, 'not-read', `${m.body} (blocked: target escalated to ${targetMode} above ${senderMode})`);
            }
          }
        });
        for (const sender of blockedSenders) {
          this.setNote(sender, `Superspace blocked a queued message to “${this.title(id)}” (${targetMode}): this session runs in ${this.modeOf(sender)} mode.`);
        }
      }
      if (blocked.length || heldUnavailable.length) {
        const skip = new Set([...blocked, ...heldUnavailable]);
        queued = queued.filter((m) => !skip.has(m));
        if (!queued.length) return;
      }
      const live = this.driver.live(id);
      if (!live || live.outdated) return;
      // Ready once its turn is over and nothing waits for Oskar (a prompt, or an error such as a usage
      // limit). An ended session is started again for a message, never for notices alone: Oskar ended
      // it, and notices can wait for him.
      if (this.needsOf(live)) return;
      const ready = live.phase === 'idle';
      const wake = live.phase === 'exited' && queued.some((m) => m.kind === 'message');
      if (!ready && !wake) return;
      // Other sessions have kept it going without Oskar for a while: mail waits until he writes.
      const since = this.oskarAt(id);
      const wakes = Number((this.db.sql.prepare('SELECT COUNT(*) AS n FROM agent_wakes WHERE to_session = ? AND at > ?').get(id, since) as { n: number }).n);
      if (wakes >= this.limits.wakesWithoutOskar) {
        if (!this.note(id)) oplog('agent-mail-held', { session: id, wakes });
        this.setNote(id, `Other sessions’ messages are waiting: they kept this session going ${wakes} times in a row without you. Write to it, or to a session it works with, to let them in.`);
        return;
      }
      // Stamp both CID and original sent_at BEFORE sending so crash recovery preserves the real send time.
      cid = `agents-${randomUUID()}`;
      const sentAt = Date.now();
      claimedIds = queued.map((m) => m.id);
      this.tx(() => {
        for (const rowId of claimedIds) this.db.sql.prepare("UPDATE agent_mail SET cid = ?, sent_at = ? WHERE id = ? AND state = 'queued'").run(cid!, sentAt, rowId);
      });
      sendAttempted = true;
      const messageSenders = queued.filter((m) => m.kind === 'message').map((m) => m.from_session);
      await this.driver.send(
        id,
        wrapAll(queued.map((m) => ({ kind: m.kind, from: m.from_session, title: m.title ?? undefined, event: m.event ?? undefined, body: m.body }))),
        'superspace',
        cid,
        undefined,
        {
          assertTargetMode: (liveTargetMode) => {
            const targetRank = permissionModeRank(liveTargetMode);
            for (const sender of messageSenders) {
              if (!this.driver.has(sender) || permissionModeRank(this.modeOf(sender)) < targetRank) {
                throw new DriveError(409, 'Target permission mode escalated above sender before delivery');
              }
            }
          },
        },
      );
      if (this.closed) return;
      this.retry.delete(id);
      this.tx(() => this.commitDelivered(id, queued, cid!, sentAt), true);
    } catch (err) {
      // If DB write failed before driver.send, or host is shutting down, just stop.
      if (this.closed || !sendAttempted || !cid || !claimedIds.length) return;
      const was = this.retry.get(id);
      const wait = Math.min((was?.wait ?? 2500) * 2, 5 * MIN);
      const since = was?.since ?? Date.now();
      this.retry.set(id, { next: Date.now() + wait, since, wait });
      if (!was) oplog('agent-delivery-failed', { session: id, error: errorCode(err) });
      try {
        this.tx(() => {
          // Only clear CID when the runner definitely never saw it; keep it if delivery is ambiguous/known.
          if (this.driver.delivery(id, cid!) === 'unknown') {
            for (const rowId of claimedIds) this.db.sql.prepare("UPDATE agent_mail SET cid = NULL, sent_at = NULL WHERE id = ? AND state = 'queued'").run(rowId);
          }
          if (Date.now() - since > HOUR) {
            this.retry.delete(id);
            const stillQueued = this.db.sql
              .prepare("SELECT * FROM agent_mail WHERE to_session = ? AND state = 'queued'")
              .all(id) as unknown as MailRow[];
            for (const m of stillQueued) {
              this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(m.id);
              if (m.kind === 'message') this.enqueueNotice(id, m.from_session, 'not-read', m.body);
            }
          }
        });
      } catch {
        // Logged in tx().
      }
    } finally {
      this.pumping.delete(id);
    }
  }

  /** For tests and health: what is waiting, by target. */
  waiting(id: string): { kind: MailRow['kind']; from: string; event?: NoticeEvent }[] {
    const rows = this.db.sql
      .prepare("SELECT kind, from_session, event FROM agent_mail WHERE to_session = ? AND state = 'queued' ORDER BY at ASC")
      .all(id) as { kind: MailRow['kind']; from_session: string; event: NoticeEvent | null }[];
    return rows.map((m) => ({ kind: m.kind, from: m.from_session, ...(m.event ? { event: m.event } : {}) }));
  }
}
