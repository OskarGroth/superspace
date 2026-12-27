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
  PERMISSION_MODES,
  PERMISSION_MODE_RANK,
  permissionModeRank,
  PRESENCE_EMOTES,
  PRESENCE_PROJECTIONS,
  PRESENCE_REACTIONS,
  PRESENT_STAGE_MODES,
  sanitizeModelId,
  VISUAL_ASPECT_RATIOS,
  WIDGET_SCOPES,
  WORK_AGENT_ACTIONS,
  WORK_KINDS,
  WORK_LINK_KINDS,
  WORK_LINK_ROLES,
  type Artifact,
  type BackendId,
  type Effort,
  type LiveState,
  type MissionTaskStatus,
  type PermissionMode,
  type PresenceEmote,
  type PresenceEvent,
  type PresenceProjection,
  type PresenceReaction,
  type PresentStageMode,
  type SystemStatusSnapshot,
  type VisualAspectRatio,
  type VisualLintWarning,
  type WidgetScope,
  type WorkItem,
  type WorkKind,
  type WorkLinkKind,
  type WorkLinkRole,
  type WorkspaceMutationPatch,
  type WorkspaceSlot,
} from '../shared/types.ts';
import type { SimAgentController } from './simHost.ts';
import type { DesktopAgentController } from './desktopBridge.ts';
import { wrapAll, type Envelope, type NoticeEvent } from '../shared/envelope.ts';
import { computeReplyDigest, type BriefStore } from './briefs.ts';
import type { Db } from './db.ts';
import { DriveError, type Driver } from './driver.ts';
import { captureSystemStatus } from './flow.ts';
import { sanitizeToolAnswerImages, stripToolAnswerImagesForStorage, type ToolAnswer } from './agentTools.ts';
import { MAX_BATCHED_SUMMARY_CHARS, type BlockedMailSignal, type MissionEngine } from './missions.ts';
import { DEFAULT_SPACE_ID } from './spaces.ts';
import { resolveProjectKey } from './work.ts';
import type { WidgetRegistry } from './widgets.ts';
import type { ToolCall } from './streamState.ts';
import { errorCode, oplog } from './oplog.ts';
import { inGitRepo } from './paths.ts';
import { backendSupportsNamedProfiles } from './profiles.ts';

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
  dedupe_key?: string | null;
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
      kind: 'surface' | 'visual' | 'swiftui' | 'document' | 'decision' | 'preview' | 'file';
      title: string;
      content?: string;
      interactive?: boolean;
      appearance?: 'system' | 'custom';
      aspectRatio?: VisualAspectRatio;
      space?: string;
      requestFeedback?: boolean;
      decision?: unknown;
      preview?: unknown;
      file?: unknown;
      surface?: unknown;
    },
  ) => {
    id: string;
    title: string;
    space: string;
    revision?: number;
    updated?: boolean;
    replayed?: boolean;
    aspectRatio?: VisualAspectRatio;
    lintWarnings?: VisualLintWarning[];
  };
  /** Optional host handler for listing Space artifacts (`list_artifacts`, read-only). */
  listArtifacts?: (space?: string) => Array<{
    id: string;
    kind: string;
    title: string;
    revision: number;
    interactive?: boolean;
    appearance?: 'system' | 'custom';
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
    appearance?: 'system' | 'custom';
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
      appearance?: 'system' | 'custom';
      aspectRatio?: VisualAspectRatio;
      space?: string;
    },
  ) => {
    id: string;
    title: string;
    kind: string;
    spaceIds: string[];
    revision: number;
    applied: number;
    replayed: boolean;
    aspectRatio?: VisualAspectRatio;
    lintWarnings?: VisualLintWarning[];
  };
  /** Optional host-owned Mission Reliability Engine (tasks, cohort settlement, tool-loop guard). */
  missions?: MissionEngine;
  /** Optional hook called when an agent updates mission tasks or cohorts (for SSE broadcast). */
  onMissionChange?: (spaceId?: string) => void;
  /** Optional hook recording durable redacted choreography events for the Constellation view. */
  onOrchestrationEvent?: (ev: {
    sessionId: string;
    kind: 'spawn' | 'message' | 'cohort_settled' | 'needs_you' | 'stopped';
    fromSession?: string;
    toSession?: string;
    cohortId?: string;
    label: string;
    summary: string;
    stateHint?: 'working' | 'idle' | 'needs_you' | 'done' | 'error';
  }) => void;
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
  /** Optional host handler for the `draft_routine` tool (always disabled draft, zero checkCommand). */
  draftRoutine?: (caller: string, args: Record<string, unknown>) => Promise<ToolAnswer>;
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
  /** Optional PII-free backend readiness & model catalog provider (`list_backends`, read-only). */
  listBackends?: (caller: string) => Promise<Array<{ id: BackendId; label: string; ready: boolean; models: Array<{ value: string; label: string }> }>>;
  /** Optional ephemeral SSE relay for agent-requested Living Glass Companion presence (`set_presence`). */
  onPresenceEvent?: (event: PresenceEvent) => void;
  /** Optional host handler for withdrawing an open decision artifact created by this session (`withdraw_decision`). */
  withdrawDecision?: (
    caller: string,
    callId: string,
    args: { id: string; reason: string; expectedRevision?: number },
  ) => { artifact: Artifact; spaceIds: string[]; replayed: boolean };
  /** Optional host provider override for read-only local host capacity (`get_system_status`). */
  getSystemStatus?: () => SystemStatusSnapshot;
  /** Optional committed TurnBrief store for air-gapped worker brief handoff in turn/cohort notices. */
  briefStore?: Pick<BriefStore, 'latestForSession'>;
  /** Optional host-grant-gated embodied iOS Simulator agent controller. */
  simAgent?: SimAgentController;
  /** Optional host-grant-gated Embodied Desktop agent controller. */
  desktopAgent?: DesktopAgentController;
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
  private onOrchestrationEvent?: MessagingOptions['onOrchestrationEvent'];
  private widgets?: WidgetRegistry;
  private onWidgetChange?: (spaceId?: string) => void;
  private workspaces?: WorkspaceStore;
  private onWorkspaceChange?: (spaceId?: string) => void;
  private handleGoalTool?: (caller: string, args: Record<string, unknown>) => ToolAnswer;
  private draftRoutine?: (caller: string, args: Record<string, unknown>) => Promise<ToolAnswer>;
  private listClientApps?: MessagingOptions['listClientApps'];
  private presentClientApp?: MessagingOptions['presentClientApp'];
  private submitBrief?: MessagingOptions['submitBrief'];
  private listBackends?: MessagingOptions['listBackends'];
  private onPresenceEvent?: MessagingOptions['onPresenceEvent'];
  private withdrawDecision?: MessagingOptions['withdrawDecision'];
  private getSystemStatus?: MessagingOptions['getSystemStatus'];
  private briefStore?: MessagingOptions['briefStore'];
  private simAgent?: SimAgentController;
  private desktopAgent?: DesktopAgentController;
  private handling = new Set<string>();
  private pumping = new Set<string>();
  /** Per target: when to try delivering again after a failure, and since when it has been failing. */
  private retry = new Map<string, { next: number; since: number; wait: number }>();
  private timer?: NodeJS.Timeout;
  private driver: Driver;
  /** Until start(), when every session is loaded: calls wait, and nothing is observed. */
  private started = false;
  private early: [string, ToolCall][] = [];
  private earlyExpired: [string, ToolCall][] = [];
  /** Spawns, one at a time, so concurrent calls can't slip past the limits together. */
  private spawning: Promise<unknown> = Promise.resolve();
  /** Latest SQLite persistence failure, cleared on the next successful transaction. */
  private lastPersistError?: string;
  /** Transient SQLite rollback retries for cohort failure/release accounting, flushed on observeAll(). */
  private pendingCohortRetries = new Map<string, () => boolean>();
  /** Per-target serialization for stopChild so concurrent stops never clobber an existing dispatched stop. */
  private stopLocks = new Map<string, Promise<unknown>>();
  /** Abandoned 'preparing' stop markers keyed by target -> createdAt generation so newer stops are never erased. */
  private abandonedStopPreps = new Map<string, number>();
  /** Post-dispatch slow-stop promotions whose SQLite update failed; retried on observeAll(). */
  private pendingStopPromotions = new Set<string>();
  /** Number of startup-replayed start_session calls still settling before terminal-exit fallback runs. */
  private pendingReplaySpawns = 0;
  /** Child sessions currently awaiting initial brief delivery (must not prematurely settle on early exit). */
  private pendingInitialBriefs = new Set<string>();
  /** Child sessions stopped by their parent in this host lifetime (blocks racing initial-brief replays). */
  private stoppedByParent = new Set<string>();
  /** Per-session throttle timestamp for retrying recovery stops on live 'dispatched' stop markers. */
  private stopRecoveryAt = new Map<string, number>();
  /** Retry flag when startup cleanup of stale 'preparing' stop markers hit a transient SQLite error. */
  private needsStartupStopCleanup = false;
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
    this.onOrchestrationEvent = opts.onOrchestrationEvent;
    this.widgets = opts.widgets;
    this.onWidgetChange = opts.onWidgetChange;
    this.workspaces = opts.workspaces;
    this.onWorkspaceChange = opts.onWorkspaceChange;
    this.handleGoalTool = opts.handleGoalTool;
    this.draftRoutine = opts.draftRoutine;
    this.listClientApps = opts.listClientApps;
    this.presentClientApp = opts.presentClientApp;
    this.submitBrief = opts.submitBrief;
    this.listBackends = opts.listBackends;
    this.onPresenceEvent = opts.onPresenceEvent;
    this.withdrawDecision = opts.withdrawDecision;
    this.getSystemStatus = opts.getSystemStatus;
    this.briefStore = opts.briefStore;
    this.simAgent = opts.simAgent;
    this.desktopAgent = opts.desktopAgent;
  }

  /** Plain error code if the latest mailbox write failed, for /api/health. */
  persistError(): string | undefined {
    return this.lastPersistError;
  }

  /** True if a stop request is currently pending or dispatched for `sessionId`. */
  hasPendingStop(sessionId: string): boolean {
    if (this.pendingStopPromotions.has(sessionId) || this.stopLocks.has(sessionId)) return true;
    try {
      const row = this.db.sql
        .prepare('SELECT 1 FROM agent_stop_requests WHERE session_id = ? LIMIT 1')
        .get(sessionId);
      return Boolean(row);
    } catch {
      return false;
    }
  }

  /**
   * Reconciles abandoned unlaunched cohort slots when `parentSession` is idle or exited with
   * no waiting `start_session` tool calls and no in-flight child brief deliveries.
   */
  reconcileAbandonedCohortsForParent(parentSession: string): void {
    if (!this.missions || this.pendingReplaySpawns > 0) return;
    const live = this.driver.live(parentSession);
    if (!live || (live.phase !== 'idle' && live.phase !== 'exited')) return;
    for (const pendingChildId of this.pendingInitialBriefs) {
      if (this.driver.meta(pendingChildId)?.parent === parentSession) return;
    }
    const reconciled = this.missions.reconcileAbandonedCohorts(parentSession);
    if (!reconciled.length) return;
    this.onMissionChange?.();
    let shouldPump = false;
    try {
      this.tx(() => {
        for (const r of reconciled) {
          if (r.settledAll && r.batchedSummary && this.canPersistNoticeFor(parentSession)) {
            this.enqueueNotice(r.lastChildSession ?? parentSession, parentSession, 'turn', r.batchedSummary, {
              maxChars: MAX_BATCHED_SUMMARY_CHARS,
              dedupeKey: `cohort:${r.cohortId}`,
            });
            if (this.driver.has(parentSession)) shouldPump = true;
          }
        }
      });
    } catch {
      // Logged in tx().
    }
    if (shouldPump) void this.pump(parentSession);
  }

  /** True if `sessionId` was durably stopped by its parent (survives host restarts). */
  private wasStoppedByParent(sessionId: string): boolean {
    if (this.stoppedByParent.has(sessionId)) return true;
    try {
      const row = this.db.sql
        .prepare('SELECT 1 FROM agent_stopped_sessions WHERE session_id = ? LIMIT 1')
        .get(sessionId);
      if (row) {
        this.stoppedByParent.add(sessionId);
        return true;
      }
      return false;
    } catch {
      return false;
    }
  }

  /** Durably records a parent-stopped session inside an active SQLite transaction. */
  private recordStoppedSessionTx(sessionId: string): void {
    this.db.sql
      .prepare('INSERT OR REPLACE INTO agent_stopped_sessions (session_id, stopped_at) VALUES (?, ?)')
      .run(sessionId, Date.now());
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
    // Retain nonReplayableMutation receipts (e.g. desktop_act) for 7 days and exempt them from
    // the 300-row ordinary cap so high tool volume can never evict a crash-replay barrier.
    this.db.sql
      .prepare(
        `DELETE FROM agent_answers
         WHERE (answer_json NOT LIKE '%"nonReplayableMutation":true%' AND at < ?)
            OR (answer_json LIKE '%"nonReplayableMutation":true%' AND at < ?)`,
      )
      .run(now - 24 * HOUR, now - 7 * 24 * HOUR);
    this.db.sql
      .prepare(
        `DELETE FROM agent_answers
         WHERE answer_json NOT LIKE '%"nonReplayableMutation":true%'
           AND call_key NOT IN (
             SELECT call_key FROM agent_answers
             WHERE answer_json NOT LIKE '%"nonReplayableMutation":true%'
             ORDER BY at DESC
             LIMIT 300
           )`,
      )
      .run();
    this.db.sql.prepare('DELETE FROM agent_watches WHERE since < ?').run(now - 7 * 24 * HOUR);
    this.db.sql.prepare('DELETE FROM agent_wakes WHERE at < ?').run(now - 7 * 24 * HOUR);
    this.db.sql.prepare('DELETE FROM agent_wakes WHERE id NOT IN (SELECT id FROM agent_wakes ORDER BY at DESC LIMIT 500)').run();
    this.db.sql.prepare('DELETE FROM agent_stopped_sessions WHERE stopped_at < ?').run(now - 30 * 24 * HOUR);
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
        this.db.sql
          .prepare('INSERT OR IGNORE INTO agent_answers (call_key, answer_json, at) VALUES (?, ?, ?)')
          .run(String(a.id), JSON.stringify(stripToolAnswerImagesForStorage(a.answer as ToolAnswer)), Number(a.at) || Date.now());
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
    this.driver.on('tool-expired', (id: string, call: ToolCall) => this.handleExpired(id, call));
    this.driver.on('change', (id: string) => this.observe(id));
    this.driver.on('sessions', () => this.observeAll());
  }

  /** After Driver.init: catches up on what happened while the host was away, and keeps retrying deliveries. */
  start(): void {
    if (this.started) return;
    this.started = true;
    // Recover stale 'preparing' / 'dispatching' stop markers left by a prior host crash:
    // - 'dispatching' means the host crashed right across the stop socket write: ALWAYS promote to 'dispatched'.
    // - 'preparing' on an already-exited target: promote to 'dispatched'.
    // - 'preparing' on a temporarily unavailable target: retain until loaded (needsStartupStopCleanup = true).
    // - 'preparing' on a loaded still-running target: delete the abandoned preparation.
    try {
      const staleRows = this.db.sql
        .prepare("SELECT session_id, parent_session, state, runner_pid, call_key FROM agent_stop_requests WHERE state IN ('preparing', 'dispatching')")
        .all() as Array<{ session_id: string; parent_session: string; state: string; runner_pid: number | null; call_key: string | null }>;
      let keptUnavailable = false;
      const toReissueStop: Array<{ sid: string; parentSession: string; runnerPid: number | null; stopCallKey: string | null }> = [];
      if (staleRows.length > 0) {
        this.tx(() => {
          for (const { session_id: sid, parent_session: parentSession, state, runner_pid: runnerPid, call_key: stopCallKey } of staleRows) {
            if (state === 'dispatching' || this.driver.live(sid)?.phase === 'exited') {
              this.db.sql.prepare("UPDATE agent_stop_requests SET state = 'dispatched' WHERE session_id = ? AND state IN ('preparing', 'dispatching')").run(sid);
              this.db.sql.prepare('UPDATE goals SET allow_exited_resume = 0 WHERE session_id = ? AND allow_exited_resume = 1').run(sid);
              // Only record durable stopped marker immediately if the target has already exited;
              // for still-live targets, wait until reissueAuthorizedRecoveryStop confirms authorization & incarnation!
              if (this.driver.live(sid)?.phase === 'exited') {
                this.recordStoppedSessionTx(sid);
                this.stoppedByParent.add(sid);
              } else if (this.driver.has(sid)) {
                toReissueStop.push({ sid, parentSession, runnerPid, stopCallKey });
              }
            } else if (this.driver.unavailable(sid)) {
              keptUnavailable = true;
            } else {
              this.db.sql.prepare("DELETE FROM agent_stop_requests WHERE session_id = ? AND state = 'preparing'").run(sid);
            }
          }
        });
      }
      this.needsStartupStopCleanup = keptUnavailable;
      const reissuedSet = new Set<string>();
      for (const item of toReissueStop) {
        reissuedSet.add(item.sid);
        this.reissueAuthorizedRecoveryStop(item.sid, item.parentSession, item.runnerPid, item.stopCallKey);
      }
      // Also scan any pre-existing 'dispatched' stop markers on still-live workers so a second crash
      // or failed recovery stop never leaves a live worker permanently stranded behind a stop barrier!
      const dispatchedRows = this.db.sql
        .prepare("SELECT session_id, parent_session, runner_pid, call_key FROM agent_stop_requests WHERE state = 'dispatched'")
        .all() as Array<{ session_id: string; parent_session: string; runner_pid: number | null; call_key: string | null }>;
      for (const { session_id: sid, parent_session: parentSession, runner_pid: runnerPid, call_key: stopCallKey } of dispatchedRows) {
        if (!reissuedSet.has(sid) && this.driver.has(sid) && this.driver.live(sid)?.phase !== 'exited') {
          this.reissueAuthorizedRecoveryStop(sid, parentSession, runnerPid, stopCallKey);
        }
      }
    } catch {
      this.needsStartupStopCleanup = true;
    }
    // Backfill legacy null attempt_key rows for currently loaded child sessions so unique deduplication covers migrated cohorts.
    if (this.missions) {
      for (const sid of this.driver.ids()) {
        const cid = this.driver.meta(sid)?.clientId;
        if (cid) this.missions.backfillCohortAttemptKey(sid, cid);
      }
      // Reap orphaned pre-launch work item reservations whose `start_session` never materialized a running session.
      const activeReplayKeys = new Set<string>();
      for (const [sid, call] of this.early) {
        if (call.tool === 'start_session') activeReplayKeys.add(`${sid}:${call.id}`);
      }
      const reaped = this.missions.work.reapOrphanedReservations((attemptId, item) => {
        if (activeReplayKeys.has(attemptId)) return true;
        const materialized = this.driver.startedBy(attemptId);
        if (materialized) {
          try {
            this.missions!.work.commitLaunchReservation(item.id, attemptId, materialized.id, {
              worktreePath: materialized.worktree ? materialized.cwd : undefined,
            });
          } catch {
            return false;
          }
          return true;
        }
        return false;
      });
      if (reaped.length > 0) {
        oplog('work-reservations-reaped', { count: reaped.length, ids: reaped.join(',') });
      }
    }
    // Calls replayed while sessions were still loading: track startup spawn replays so terminal-exit
    // observation cannot prematurely settle an attached child before its replay delivers the brief.
    const replayed = this.early.splice(0);
    for (const [id, call] of replayed) {
      if (call.tool === 'start_session') {
        this.pendingReplaySpawns++;
        void this.handle(id, call).finally(() => {
          this.pendingReplaySpawns = Math.max(0, this.pendingReplaySpawns - 1);
          if (this.pendingReplaySpawns === 0 && !this.closed) this.observeAll();
        });
      } else {
        void this.handle(id, call);
      }
    }
    for (const [id, call] of this.earlyExpired.splice(0)) {
      this.handleExpired(id, call);
    }
    this.observeAll();
    this.timer ??= setInterval(() => this.observeAll(), 2000);
    this.timer.unref();
  }

  close(): void {
    this.closed = true;
    clearInterval(this.timer);
  }

  // ---- Tool calls -----------------------------------------------------------------------

  private accountExpiredOrCancelledSpawn(caller: string, rawArgs: unknown, key: string, legacyId: string): void {
    const rawEarlier = this.driver.startedBy(key) ?? this.driver.startedBy(legacyId);
    const earlier = rawEarlier && rawEarlier.parent === caller && !rawEarlier.reviewOf ? rawEarlier : undefined;
    if (!earlier && this.missions && rawArgs && typeof rawArgs === 'object' && !Array.isArray(rawArgs)) {
      const rec = rawArgs as Record<string, unknown>;
      const linkedWorkId =
        (typeof rec.workId === 'string' && rec.workId.trim()) ||
        (typeof rec.taskId === 'string' && rec.taskId.trim()) ||
        undefined;
      if (linkedWorkId) {
        this.missions.work.releaseLaunchReservation(linkedWorkId, key);
      }
    }
    if (earlier) {
      // If spawn() is actively delivering the initial brief right now, let spawn()'s own success/catch path
      // own cohort accounting so expiration never prematurely settles an in-flight worker launch!
      if (this.pendingInitialBriefs.has(earlier.id)) {
        return;
      }
      const delivKey = this.driver.delivery(earlier.id, key);
      const delivLeg = this.driver.delivery(earlier.id, legacyId);
      // Only confirmed delivery/queuing of the originating brief proves the child received it (never treat an unrelated pre-brief turn as delivery!).
      if (delivKey === 'read' || delivKey === 'unread' || delivLeg === 'read' || delivLeg === 'unread') {
        return;
      }
      // Registered child whose originating start_session expired/cancelled before brief delivery:
      // release it from its active cohort (if registered) so surviving siblings are never stranded!
      if (this.missions) {
        const activeCohort = this.missions.isInActiveCohort(earlier.id);
        if (activeCohort && activeCohort.parentSession === caller) {
          const opKey = `release:${earlier.id}`;
          const summary = 'Expired before initial brief delivery';
          // If a stop is currently pending on this child, persist the deferred release op WITHOUT executing it yet
          // so the pending stop retains settlement ownership (and if the stop rolls back, observeAll drains it!).
          const persistedOrRan = this.hasPendingStop(earlier.id)
            ? false
            : this.runPendingCohortOp({ opKey, kind: 'release_child', cohortId: activeCohort.cohortId, parentSession: caller, childSession: earlier.id, summary });
          if (!persistedOrRan) {
            try {
              this.tx(() => {
                this.db.sql
                  .prepare(
                    `INSERT OR REPLACE INTO mission_cohort_pending_ops
                     (op_key, kind, cohort_id, parent_session, child_session, attempt_key, summary, created_at)
                     VALUES (?, 'release_child', ?, ?, ?, NULL, ?, ?)`,
                  )
                  .run(opKey, activeCohort.cohortId, caller, earlier.id, summary, Date.now());
              });
            } catch {
              this.pendingCohortRetries.set(opKey, () =>
                this.runPendingCohortOp({ opKey, kind: 'release_child', cohortId: activeCohort.cohortId, parentSession: caller, childSession: earlier.id, summary }),
              );
            }
          }
          return;
        }
      }
      this.accountCancelledSpawn(caller, rawArgs, key, legacyId);
      return;
    }
    this.accountCancelledSpawn(caller, rawArgs, key, legacyId);
  }

  private handleExpired(caller: string, call: ToolCall): void {
    if (this.closed) return;
    if (!this.started) return void this.earlyExpired.push([caller, call]);
    if (call.tool !== 'start_session') return;
    const key = callKey(caller, call.id);
    if (this.handling.has(key)) return;
    this.accountExpiredOrCancelledSpawn(caller, call.args, key, call.id);
  }

  private async handle(caller: string, call: ToolCall): Promise<void> {
    if (this.closed) return;
    if (!this.started) return void this.early.push([caller, call]);
    const key = callKey(caller, call.id);
    if (this.handling.has(key)) return;
    // Given up on meanwhile (Oskar stopped the turn, or it took too long): never carried out.
    if (!this.driver.toolCallWaiting(caller, call.id)) {
      if (call.tool === 'start_session') {
        this.accountExpiredOrCancelledSpawn(caller, call.args, key, call.id);
      }
      return;
    }
    this.handling.add(key);
    const startInterruptEpoch = this.driver.interruptEpoch?.(caller) ?? 0;
    const isDesktopCallCancelled = () =>
      this.closed ||
      !this.driver.toolCallWaiting(caller, call.id) ||
      (this.driver.interruptEpoch?.(caller) ?? 0) !== startInterruptEpoch ||
      Boolean(this.driver.isTurnInterrupted?.(caller));
    try {
      const existing =
        (this.db.sql.prepare('SELECT answer_json FROM agent_answers WHERE call_key = ?').get(key) as { answer_json: string } | undefined) ??
        (this.db.sql.prepare('SELECT answer_json FROM agent_answers WHERE call_key = ?').get(call.id) as { answer_json: string } | undefined);
      let answer: ToolAnswer | undefined = existing ? (JSON.parse(existing.answer_json) as ToolAnswer) : undefined;
      if (answer?.nonReplayableMutation) {
        answer = {
          text: 'Desktop action call was interrupted by a host restart and was not re-executed; call desktop_observe to inspect current window state before continuing.',
          error: true,
        };
      } else if (answer && Array.isArray(answer.omittedImages) && answer.omittedImages.length > 0) {
        answer = {
          text: 'Ephemeral image payload is no longer available after host restart; call the tool again to capture a fresh frame.',
          error: true,
        };
      } else if (call.tool === 'desktop_request_grant' && answer && !answer.error) {
        // Grants live strictly in memory and do not survive host restarts; never replay a stale `granted: true` with a dead grantId.
        try {
          const parsed = JSON.parse(answer.text) as { granted?: boolean; grant?: { id?: string } };
          const grantId = typeof parsed?.grant?.id === 'string' ? parsed.grant.id : '';
          if (parsed?.granted === true && (!grantId || !this.desktopAgent?.grants.hasGrantAccess(grantId, caller))) {
            answer = {
              text: JSON.stringify(
                { granted: false, reason: 'host_restarted_grant_expired' },
                null,
                2,
              ),
            };
          }
        } catch {
          // Leave non-JSON cached answers untouched.
        }
      }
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
          // Crash-safety barrier: persist a durable non-replayable marker BEFORE executing external desktop mutations
          // so even a mid-flight host crash can never re-execute `desktop_act` on restart.
          if (call.tool === 'desktop_act' && !this.closed) {
            const preflight: ToolAnswer = {
              text: 'Desktop action call was interrupted by a host restart and was not re-executed; call desktop_observe to inspect current window state before continuing.',
              error: true,
              nonReplayableMutation: true,
            };
            try {
              this.tx(() => {
                this.db.sql
                  .prepare('INSERT OR REPLACE INTO agent_answers (call_key, answer_json, at) VALUES (?, ?, ?)')
                  .run(key, JSON.stringify(preflight), Date.now());
              });
            } catch {
              answer = {
                text: 'Refused desktop_act because Superspace could not persist a crash-safe non-replayable receipt before execution.',
                error: true,
              };
            }
          }
          if (!answer) {
            answer = await this.run(caller, call, key, isDesktopCallCancelled).catch((err) => ({ text: `Superspace couldn’t do that: ${err instanceof Error ? err.message : String(err)}`, error: true }));
            if (loopDecision.action === 'warn') {
              answer = { ...answer, text: `${answer.text}\n\n[Host loop warning: ${loopDecision.message}]` };
            }
            const persistFailedNow = this.lastPersistError !== undefined && this.lastPersistError !== prevErr;
            if (!persistFailedNow && !this.closed) {
              try {
                const storedAnswer = stripToolAnswerImagesForStorage(
                  call.tool === 'desktop_act' ? { ...answer, nonReplayableMutation: true } : answer,
                );
                this.tx(() => {
                  this.db.sql
                    .prepare('INSERT OR REPLACE INTO agent_answers (call_key, answer_json, at) VALUES (?, ?, ?)')
                    .run(key, JSON.stringify(storedAnswer), Date.now());
                });
              } catch {
                // Persist failure already logged and surfaced in /api/health; still return the answer to the runner.
              }
            }
          }
        }
      }
      if (!this.closed) {
        const beforeWrite =
          (call.tool === 'desktop_observe' || call.tool === 'desktop_act') &&
          Array.isArray(answer.images) &&
          answer.images.length > 0
            ? () => {
                if (isDesktopCallCancelled()) throw new Error('cancelled');
              }
            : undefined;
        await this.driver.toolResult(caller, call.id, answer, beforeWrite);
      }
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

  private livePermissionMode(id: string): PermissionMode | undefined {
    const live = this.driver.live(id);
    if (!live || live.phase === 'exited') return undefined;
    const raw = live.permissionMode;
    return typeof raw === 'string' && (PERMISSION_MODES as readonly string[]).includes(raw)
      ? (raw as PermissionMode)
      : undefined;
  }

  /** Effective authority of a caller/sender: strictly the MORE restrictive of persisted and live (when active). */
  private callerModeOf(id: string): PermissionMode {
    const persisted = this.driver.meta(id)?.settings?.permissionMode ?? 'default';
    const live = this.livePermissionMode(id);
    if (!live) return persisted;
    return permissionModeRank(live) < permissionModeRank(persisted) ? live : persisted;
  }

  /** Effective sensitivity/privilege of a target: strictly the BROADER of persisted and live (when active). */
  private targetModeOf(id: string): PermissionMode {
    const persisted = this.driver.meta(id)?.settings?.permissionMode ?? 'default';
    const live = this.livePermissionMode(id);
    if (!live) return persisted;
    return permissionModeRank(live) > permissionModeRank(persisted) ? live : persisted;
  }

  /** Display mode for list_sessions: live mode when running/idle, persisted mode when exited. */
  private displayModeOf(id: string): PermissionMode {
    return this.livePermissionMode(id) ?? this.driver.meta(id)?.settings?.permissionMode ?? 'default';
  }

  private async run(
    caller: string,
    call: ToolCall,
    key: string,
    isDesktopCancelled?: () => boolean,
  ): Promise<ToolAnswer> {
    if (!this.driver.has(caller)) return { text: 'Only Superspace’s own sessions can use these tools.', error: true };
    // Defense-in-depth: read-only second-opinion sessions can never invoke any host tool.
    if (this.driver.meta(caller)?.reviewOf) {
      return { text: 'Superspace tools are disabled in read-only second-opinion sessions.', error: true };
    }
    // Reject tool calls from surviving pre-upgrade runners (protocol < RUNNER_PROTOCOL) so older
    // SDK schemas can never silently strip strict arguments like start_session's mode downgrade.
    if (this.driver.live(caller)?.outdated) {
      return {
        text: 'This session is running an older runner protocol; wait for it to finish and restart before calling Superspace tools.',
        error: true,
      };
    }
    const rawArgs = call.args;
    const isPlainObj = typeof rawArgs === 'object' && rawArgs !== null && !Array.isArray(rawArgs);
    const args: Record<string, unknown> = isPlainObj ? (rawArgs as Record<string, unknown>) : {};
    switch (call.tool) {
      case 'list_sessions': {
        if (!isPlainObj) {
          return this.refuse(caller, 'list_sessions', 'bad arg', 'Arguments for list_sessions must be an object.');
        }
        for (const k of Object.keys(args)) {
          if (k !== 'parent' && k !== 'status' && k !== 'backend') {
            return this.refuse(caller, 'list_sessions', 'bad arg', `Unexpected argument for list_sessions: ${k}.`);
          }
        }
        return this.list(caller, args);
      }
      case 'list_backends': {
        if (!isPlainObj) {
          return this.refuse(caller, 'list_backends', 'bad arg', 'Arguments for list_backends must be an object.');
        }
        const extraKeys = Object.keys(args);
        if (extraKeys.length > 0) {
          return this.refuse(caller, 'list_backends', 'bad arg', `list_backends takes no arguments (got: ${extraKeys.join(', ')}).`);
        }
        return this.backendsList(caller);
      }
      case 'stop_session': {
        if (!isPlainObj) {
          return this.refuse(caller, 'stop_session', 'bad arg', 'Arguments for stop_session must be an object.');
        }
        for (const k of Object.keys(args)) {
          if (k !== 'id' && k !== 'reason') {
            return this.refuse(caller, 'stop_session', 'bad arg', `Unexpected argument for stop_session: ${k}.`);
          }
        }
        if (typeof args.id !== 'string') {
          return this.refuse(caller, 'stop_session', 'bad id', 'Say which direct child session to stop: its id from list_sessions.');
        }
        if (args.reason !== undefined && typeof args.reason !== 'string') {
          return this.refuse(caller, 'stop_session', 'bad reason', 'reason must be a short string.');
        }
        return this.stopChild(caller, args.id, args.reason, call.id, key);
      }
      case 'send_message':
        return this.send(caller, key, call.id, String(args.to ?? ''), String(args.text ?? ''));
      case 'start_session': {
        if (!isPlainObj) {
          return this.refuse(caller, 'start_session', 'bad arg', 'Arguments for start_session must be an object.');
        }
        // Waiting behind another spawn may outlast the call itself.
        const next = this.spawning.then(() => {
          if (this.driver.toolCallWaiting(caller, call.id) || this.driver.startedBy(key) || this.driver.startedBy(call.id)) {
            return this.spawn(caller, key, call.id, args);
          }
          this.accountExpiredOrCancelledSpawn(caller, args, key, call.id);
          return { text: 'Stopped.', error: true };
        });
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
          args.kind === 'swiftui' ||
          args.kind === 'document' ||
          args.kind === 'decision' ||
          args.kind === 'preview' ||
          args.kind === 'file'
            ? args.kind
            : undefined;
        if (!kind) return { text: 'kind must be "surface", "visual", "swiftui", "document", "decision", "preview", or "file".', error: true };
        let id: string | undefined;
        if (args.id !== undefined) {
          if (typeof args.id !== 'string') return { text: 'Artifact id must be a string.', error: true };
          id = args.id.trim() || undefined;
        }
        const title = typeof args.title === 'string' ? args.title.trim().slice(0, 120) : '';
        const content = typeof args.content === 'string' ? args.content : undefined;
        if (!title) return { text: 'Provide a short title for the artifact.', error: true };
        if ((kind === 'visual' || kind === 'swiftui' || kind === 'document') && typeof content !== 'string') {
          return { text: 'Provide content for visual, swiftui, or document artifacts.', error: true };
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
        let appearance: 'system' | 'custom' | undefined;
        if (args.appearance !== undefined) {
          if (args.appearance !== 'system' && args.appearance !== 'custom') {
            return { text: 'appearance must be "system" or "custom".', error: true };
          }
          if (kind === 'visual') appearance = args.appearance;
        }
        let aspectRatio: VisualAspectRatio | undefined;
        if (args.aspectRatio !== undefined) {
          if (typeof args.aspectRatio !== 'string' || !(VISUAL_ASPECT_RATIOS as readonly string[]).includes(args.aspectRatio)) {
            return { text: `aspectRatio must be one of: ${VISUAL_ASPECT_RATIOS.join(', ')}.`, error: true };
          }
          if (kind === 'visual') aspectRatio = args.aspectRatio as VisualAspectRatio;
        }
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
            appearance,
            aspectRatio,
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
          const lintNote =
            res.lintWarnings && res.lintWarnings.length > 0
              ? `\nSandbox lint warnings (advisory):\n${res.lintWarnings.map((w) => `- [${w.code}] ${w.message}`).join('\n')}`
              : '';
          return { text: `${verb} ${kind} “${res.title}” (${res.id}, rev ${rev}) in Space ${res.space}${stageNote}.${undoNote}${lintNote}` };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'work':
        return this.handleWork(caller, args);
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
      case 'draft_routine':
        if (!this.draftRoutine) return { text: 'Routines are not enabled on this host.', error: true };
        return await this.draftRoutine(caller, args);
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
        let appearance: 'system' | 'custom' | undefined;
        if (args.appearance !== undefined) {
          if (args.appearance !== 'system' && args.appearance !== 'custom') {
            return { text: 'appearance must be "system" or "custom".', error: true };
          }
          appearance = args.appearance;
        }
        let aspectRatio: VisualAspectRatio | undefined;
        if (args.aspectRatio !== undefined) {
          if (typeof args.aspectRatio !== 'string' || !(VISUAL_ASPECT_RATIOS as readonly string[]).includes(args.aspectRatio)) {
            return { text: `aspectRatio must be one of: ${VISUAL_ASPECT_RATIOS.join(', ')}.`, error: true };
          }
          aspectRatio = args.aspectRatio as VisualAspectRatio;
        }
        const space = typeof args.space === 'string' && /^[\w-]{1,64}$/.test(args.space) ? args.space : undefined;
        try {
          const res = this.patchArtifact(caller, key, { id, edits, title, interactive, appearance, aspectRatio, space });
          const lintNote =
            res.lintWarnings && res.lintWarnings.length > 0
              ? `\nSandbox lint warnings (advisory):\n${res.lintWarnings.map((w) => `- [${w.code}] ${w.message}`).join('\n')}`
              : '';
          return {
            text: `Patched ${res.kind} “${res.title}” (${res.id}, rev ${res.revision}, ${res.applied} edit${res.applied === 1 ? '' : 's'} applied). Prior revision saved for 1-click Undo.${lintNote}`,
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
      case 'set_presence':
        return this.handleSetPresence(caller, args);
      case 'withdraw_decision': {
        if (!this.withdrawDecision) {
          return { text: 'Spaces are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'withdraw_decision', 'bad arg', 'Arguments for withdraw_decision must be an object.');
        }
        for (const k of Object.keys(args)) {
          if (k !== 'id' && k !== 'reason' && k !== 'expectedRevision') {
            return this.refuse(caller, 'withdraw_decision', 'bad arg', `Unexpected argument for withdraw_decision: ${k}.`);
          }
        }
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) {
          return this.refuse(caller, 'withdraw_decision', 'bad id', 'Provide the decision artifact id to withdraw.');
        }
        const reason = typeof args.reason === 'string' ? args.reason.trim() : '';
        if (!reason) {
          return this.refuse(caller, 'withdraw_decision', 'bad reason', 'Provide a brief reason for withdrawing the decision.');
        }
        let expectedRevision: number | undefined;
        if (args.expectedRevision !== undefined) {
          if (typeof args.expectedRevision !== 'number' || !Number.isInteger(args.expectedRevision) || args.expectedRevision < 1) {
            return this.refuse(caller, 'withdraw_decision', 'bad revision', 'expectedRevision must be a positive integer.');
          }
          expectedRevision = args.expectedRevision;
        }
        try {
          const res = this.withdrawDecision(caller, call.id, { id, reason, expectedRevision });
          return {
            text: res.replayed
              ? `Decision “${res.artifact.title}” (${res.artifact.id}, rev ${res.artifact.revision}) was already withdrawn by this call.`
              : `Withdrew decision “${res.artifact.title}” (${res.artifact.id}, rev ${res.artifact.revision}).`,
          };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'get_system_status': {
        if (!isPlainObj) {
          return this.refuse(caller, 'get_system_status', 'bad arg', 'Arguments for get_system_status must be an object.');
        }
        const extraKeys = Object.keys(args);
        if (extraKeys.length > 0) {
          return this.refuse(caller, 'get_system_status', 'bad arg', `get_system_status takes no arguments (got: ${extraKeys.join(', ')}).`);
        }
        let activeSessions = 0;
        let workingSessions = 0;
        for (const sid of this.driver.ids()) {
          if (this.hidden(sid)) continue;
          const phase = this.driver.live(sid)?.phase;
          if (phase && phase !== 'exited') activeSessions += 1;
          if (phase === 'working') workingSessions += 1;
        }
        const status = this.getSystemStatus
          ? this.getSystemStatus()
          : captureSystemStatus({
              activeSessions,
              workingSessions,
              activeWorktrees: this.driver.worktrees().length,
            });
        return { text: JSON.stringify(status, null, 2) };
      }
      case 'ios_simulator_list': {
        if (!this.simAgent) {
          return { text: 'iOS Simulator tools are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'ios_simulator_list', 'bad arg', 'Arguments for ios_simulator_list must be an object.');
        }
        const extraKeys = Object.keys(args);
        if (extraKeys.length > 0) {
          return this.refuse(caller, 'ios_simulator_list', 'bad arg', `ios_simulator_list takes no arguments (got: ${extraKeys.join(', ')}).`);
        }
        try {
          const result = await this.simAgent.list(caller);
          return { text: JSON.stringify(result, null, 2) };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'ios_simulator_snapshot': {
        if (!this.simAgent) {
          return { text: 'iOS Simulator tools are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'ios_simulator_snapshot', 'bad arg', 'Arguments for ios_simulator_snapshot must be an object.');
        }
        const udid = typeof args.udid === 'string' ? args.udid.trim() : '';
        if (!udid) {
          return { text: 'Provide a valid iOS Simulator udid.', error: true };
        }
        try {
          const snap = await this.simAgent.snapshot(caller, udid);
          return { text: JSON.stringify(snap, null, 2) };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'ios_simulator_screenshot': {
        if (!this.simAgent) {
          return { text: 'iOS Simulator tools are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'ios_simulator_screenshot', 'bad arg', 'Arguments for ios_simulator_screenshot must be an object.');
        }
        const udid = typeof args.udid === 'string' ? args.udid.trim() : '';
        if (!udid) {
          return { text: 'Provide a valid iOS Simulator udid.', error: true };
        }
        try {
          const shot = await this.simAgent.screenshot(caller, udid);
          const meta: Record<string, unknown> = {
            udid: shot.udid,
            ...(shot.width !== undefined ? { width: shot.width } : {}),
            ...(shot.height !== undefined ? { height: shot.height } : {}),
            mimeType: shot.mimeType,
            bytes: shot.bytes,
            truncated: shot.truncated,
            ...(shot.note ? { note: shot.note } : {}),
          };
          const images = shot.screenshotBase64
            ? sanitizeToolAnswerImages([
                {
                  mimeType: shot.mimeType,
                  data: shot.screenshotBase64,
                  ...(shot.width !== undefined ? { width: shot.width } : {}),
                  ...(shot.height !== undefined ? { height: shot.height } : {}),
                },
              ])
            : [];
          return {
            text: JSON.stringify(meta, null, 2),
            ...(images.length ? { images } : {}),
          };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'ios_simulator_act': {
        if (!this.simAgent) {
          return { text: 'iOS Simulator tools are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'ios_simulator_act', 'bad arg', 'Arguments for ios_simulator_act must be an object.');
        }
        const udid = typeof args.udid === 'string' ? args.udid.trim() : '';
        const snapshotId = typeof args.snapshotId === 'string' ? args.snapshotId.trim() : undefined;
        try {
          const res = await this.simAgent.act(caller, { udid, snapshotId, actions: args.actions });
          return { text: JSON.stringify(res, null, 2) };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'desktop_targets': {
        if (!this.desktopAgent) {
          return { text: 'Embodied Desktop tools are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'desktop_targets', 'bad arg', 'Arguments for desktop_targets must be an object.');
        }
        for (const k of Object.keys(args)) {
          if (k !== 'deviceId') {
            return this.refuse(caller, 'desktop_targets', 'bad arg', `Unexpected argument for desktop_targets: ${k}.`);
          }
        }
        let deviceId: string | undefined;
        if (args.deviceId !== undefined) {
          if (typeof args.deviceId !== 'string' || !args.deviceId.trim()) {
            return this.refuse(caller, 'desktop_targets', 'bad arg', 'deviceId must be a non-empty string.');
          }
          deviceId = args.deviceId.trim();
        }
        try {
          const result = await this.desktopAgent.targets(caller, deviceId ? { deviceId } : undefined);
          return { text: JSON.stringify(result, null, 2) };
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'desktop_observe': {
        if (!this.desktopAgent) {
          return { text: 'Embodied Desktop tools are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'desktop_observe', 'bad arg', 'Arguments for desktop_observe must be an object.');
        }
        for (const k of Object.keys(args)) {
          if (
            k !== 'grantId' &&
            k !== 'deviceId' &&
            k !== 'appName' &&
            k !== 'pid' &&
            k !== 'windowId' &&
            k !== 'includeScreenshot' &&
            k !== 'includeElements' &&
            k !== 'cropRect' &&
            k !== 'displayId'
          ) {
            return this.refuse(caller, 'desktop_observe', 'bad arg', `Unexpected argument for desktop_observe: ${k}.`);
          }
        }
        if (args.grantId !== undefined && typeof args.grantId !== 'string') {
          return this.refuse(caller, 'desktop_observe', 'bad arg', 'grantId must be a string when provided.');
        }
        if (args.deviceId !== undefined && (typeof args.deviceId !== 'string' || !args.deviceId.trim())) {
          return this.refuse(caller, 'desktop_observe', 'bad arg', 'deviceId must be a non-empty string.');
        }
        if (args.appName !== undefined && typeof args.appName !== 'string') {
          return this.refuse(caller, 'desktop_observe', 'bad arg', 'appName must be a string.');
        }
        if (args.pid !== undefined && (typeof args.pid !== 'number' || !Number.isInteger(args.pid) || args.pid <= 0)) {
          return this.refuse(caller, 'desktop_observe', 'bad arg', 'pid must be a positive integer.');
        }
        if (
          args.windowId !== undefined &&
          (typeof args.windowId !== 'number' || !Number.isInteger(args.windowId) || args.windowId <= 0)
        ) {
          return this.refuse(caller, 'desktop_observe', 'bad arg', 'windowId must be a positive integer.');
        }
        const grantId = typeof args.grantId === 'string' && args.grantId.trim() ? args.grantId.trim() : undefined;
        const deviceId = typeof args.deviceId === 'string' && args.deviceId.trim() ? args.deviceId.trim() : undefined;
        const appName = typeof args.appName === 'string' && args.appName.trim() ? args.appName.trim() : undefined;
        const pid = typeof args.pid === 'number' ? args.pid : undefined;
        const windowId = typeof args.windowId === 'number' ? args.windowId : undefined;
        const includeScreenshot = typeof args.includeScreenshot === 'boolean' ? args.includeScreenshot : undefined;
        const includeElements = typeof args.includeElements === 'boolean' ? args.includeElements : undefined;
        const startInterruptEpoch = this.driver.interruptEpoch?.(caller) ?? 0;
        const isCancelled =
          isDesktopCancelled ??
          (() =>
            this.closed ||
            !this.driver.toolCallWaiting(caller, call.id) ||
            (this.driver.interruptEpoch?.(caller) ?? 0) !== startInterruptEpoch ||
            Boolean(this.driver.isTurnInterrupted?.(caller)));
        try {
          return await this.desktopAgent.observe(caller, {
            ...(grantId !== undefined ? { grantId } : {}),
            permissionMode: this.callerModeOf(caller),
            ...(deviceId !== undefined ? { deviceId } : {}),
            ...(appName !== undefined ? { appName } : {}),
            ...(pid !== undefined ? { pid } : {}),
            ...(windowId !== undefined ? { windowId } : {}),
            includeScreenshot,
            includeElements,
            ...(args.cropRect !== undefined ? { cropRect: args.cropRect } : {}),
            ...(args.displayId !== undefined ? { displayId: args.displayId } : {}),
            isCancelled,
          });
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'desktop_act': {
        if (!this.desktopAgent) {
          return { text: 'Embodied Desktop tools are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'desktop_act', 'bad arg', 'Arguments for desktop_act must be an object.');
        }
        for (const k of Object.keys(args)) {
          if (
            k !== 'grantId' &&
            k !== 'deviceId' &&
            k !== 'appName' &&
            k !== 'pid' &&
            k !== 'windowId' &&
            k !== 'frameId' &&
            k !== 'actions'
          ) {
            return this.refuse(caller, 'desktop_act', 'bad arg', `Unexpected argument for desktop_act: ${k}.`);
          }
        }
        if (args.grantId !== undefined && typeof args.grantId !== 'string') {
          return this.refuse(caller, 'desktop_act', 'bad arg', 'grantId must be a string when provided.');
        }
        if (args.deviceId !== undefined && (typeof args.deviceId !== 'string' || !args.deviceId.trim())) {
          return this.refuse(caller, 'desktop_act', 'bad arg', 'deviceId must be a non-empty string.');
        }
        if (args.appName !== undefined && typeof args.appName !== 'string') {
          return this.refuse(caller, 'desktop_act', 'bad arg', 'appName must be a string.');
        }
        if (args.pid !== undefined && (typeof args.pid !== 'number' || !Number.isInteger(args.pid) || args.pid <= 0)) {
          return this.refuse(caller, 'desktop_act', 'bad arg', 'pid must be a positive integer.');
        }
        if (
          args.windowId !== undefined &&
          (typeof args.windowId !== 'number' || !Number.isInteger(args.windowId) || args.windowId <= 0)
        ) {
          return this.refuse(caller, 'desktop_act', 'bad arg', 'windowId must be a positive integer.');
        }
        const grantId = typeof args.grantId === 'string' && args.grantId.trim() ? args.grantId.trim() : undefined;
        const deviceId = typeof args.deviceId === 'string' && args.deviceId.trim() ? args.deviceId.trim() : undefined;
        const appName = typeof args.appName === 'string' && args.appName.trim() ? args.appName.trim() : undefined;
        const pid = typeof args.pid === 'number' ? args.pid : undefined;
        const windowId = typeof args.windowId === 'number' ? args.windowId : undefined;
        const frameId = typeof args.frameId === 'string' && args.frameId.trim() ? args.frameId.trim() : undefined;
        const startInterruptEpoch = this.driver.interruptEpoch?.(caller) ?? 0;
        const isCancelled =
          isDesktopCancelled ??
          (() =>
            this.closed ||
            !this.driver.toolCallWaiting(caller, call.id) ||
            (this.driver.interruptEpoch?.(caller) ?? 0) !== startInterruptEpoch ||
            Boolean(this.driver.isTurnInterrupted?.(caller)));
        try {
          return await this.desktopAgent.act(caller, this.callerModeOf(caller), {
            ...(grantId !== undefined ? { grantId } : {}),
            ...(deviceId !== undefined ? { deviceId } : {}),
            ...(appName !== undefined ? { appName } : {}),
            ...(pid !== undefined ? { pid } : {}),
            ...(windowId !== undefined ? { windowId } : {}),
            frameId,
            actions: args.actions,
            toolUseId: call.id,
            ...(typeof this.driver.requestHostApproval === 'function'
              ? {
                  requestApproval: (req, opts) => this.driver.requestHostApproval(caller, req, opts),
                }
              : {}),
            isCancelled,
          });
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'desktop_point': {
        if (!this.desktopAgent) {
          return { text: 'Embodied Desktop tools are not enabled on this host.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'desktop_point', 'bad arg', 'Arguments for desktop_point must be an object.');
        }
        for (const k of Object.keys(args)) {
          if (
            k !== 'grantId' &&
            k !== 'deviceId' &&
            k !== 'appName' &&
            k !== 'pid' &&
            k !== 'windowId' &&
            k !== 'instruction' &&
            k !== 'frameId'
          ) {
            return this.refuse(caller, 'desktop_point', 'bad arg', `Unexpected argument for desktop_point: ${k}.`);
          }
        }
        if (args.grantId !== undefined && typeof args.grantId !== 'string') {
          return this.refuse(caller, 'desktop_point', 'bad arg', 'grantId must be a string when provided.');
        }
        if (args.deviceId !== undefined && (typeof args.deviceId !== 'string' || !args.deviceId.trim())) {
          return this.refuse(caller, 'desktop_point', 'bad arg', 'deviceId must be a non-empty string.');
        }
        if (args.appName !== undefined && typeof args.appName !== 'string') {
          return this.refuse(caller, 'desktop_point', 'bad arg', 'appName must be a string.');
        }
        if (args.pid !== undefined && (typeof args.pid !== 'number' || !Number.isInteger(args.pid) || args.pid <= 0)) {
          return this.refuse(caller, 'desktop_point', 'bad arg', 'pid must be a positive integer.');
        }
        if (
          args.windowId !== undefined &&
          (typeof args.windowId !== 'number' || !Number.isInteger(args.windowId) || args.windowId <= 0)
        ) {
          return this.refuse(caller, 'desktop_point', 'bad arg', 'windowId must be a positive integer.');
        }
        const grantId = typeof args.grantId === 'string' && args.grantId.trim() ? args.grantId.trim() : undefined;
        const deviceId = typeof args.deviceId === 'string' && args.deviceId.trim() ? args.deviceId.trim() : undefined;
        const appName = typeof args.appName === 'string' && args.appName.trim() ? args.appName.trim() : undefined;
        const pid = typeof args.pid === 'number' ? args.pid : undefined;
        const windowId = typeof args.windowId === 'number' ? args.windowId : undefined;
        const instruction = typeof args.instruction === 'string' ? args.instruction.trim() : '';
        if (!instruction) {
          return this.refuse(caller, 'desktop_point', 'bad arg', 'Provide a non-empty instruction string for desktop_point.');
        }
        const frameId = typeof args.frameId === 'string' && args.frameId.trim() ? args.frameId.trim() : undefined;
        const startInterruptEpoch = this.driver.interruptEpoch?.(caller) ?? 0;
        const isCancelled =
          isDesktopCancelled ??
          (() =>
            this.closed ||
            !this.driver.toolCallWaiting(caller, call.id) ||
            (this.driver.interruptEpoch?.(caller) ?? 0) !== startInterruptEpoch ||
            Boolean(this.driver.isTurnInterrupted?.(caller)));
        try {
          return await this.desktopAgent.point(caller, {
            ...(grantId !== undefined ? { grantId } : {}),
            permissionMode: this.callerModeOf(caller),
            ...(deviceId !== undefined ? { deviceId } : {}),
            ...(appName !== undefined ? { appName } : {}),
            ...(pid !== undefined ? { pid } : {}),
            ...(windowId !== undefined ? { windowId } : {}),
            instruction,
            frameId,
            isCancelled,
          });
        } catch (err) {
          return { text: (err as Error).message, error: true };
        }
      }
      case 'desktop_request_grant': {
        if (!this.desktopAgent) {
          return { text: 'Embodied Desktop tools are not enabled on this host.', error: true };
        }
        if (typeof this.driver.requestHostApproval !== 'function') {
          return { text: 'Host approval queue is not available for desktop grant requests.', error: true };
        }
        if (!isPlainObj) {
          return this.refuse(caller, 'desktop_request_grant', 'bad arg', 'Arguments for desktop_request_grant must be an object.');
        }
        const allowedKeys = new Set([
          'posture',
          'reason',
          'deviceId',
          'appName',
          'bundleId',
          'pid',
          'windowId',
          'ttlMinutes',
          'delegatable',
        ]);
        for (const k of Object.keys(args)) {
          if (!allowedKeys.has(k)) {
            return this.refuse(caller, 'desktop_request_grant', 'bad arg', `Unexpected argument for desktop_request_grant: ${k}.`);
          }
        }
        const callerMeta = this.driver.meta(caller);
        const startInterruptEpoch = this.driver.interruptEpoch?.(caller) ?? 0;
        const isCancelled =
          isDesktopCancelled ??
          (() =>
            this.closed ||
            !this.driver.toolCallWaiting(caller, call.id) ||
            (this.driver.interruptEpoch?.(caller) ?? 0) !== startInterruptEpoch ||
            Boolean(this.driver.isTurnInterrupted?.(caller)));
        const isSessionActive = () =>
          !this.closed &&
          this.driver.has(caller) &&
          !this.hidden(caller) &&
          this.driver.live(caller)?.phase !== 'exited' &&
          !this.driver.isStopping?.(caller);
        try {
          return await this.desktopAgent.requestGrant(
            {
              sessionId: caller,
              permissionMode: this.callerModeOf(caller),
              agentLabel: 'Ari',
              parentSessionId: callerMeta?.parent,
              isReviewSession: Boolean(callerMeta?.reviewOf),
              toolUseId: call.id,
              isSessionActive,
              isCancelled,
              resolvePermissionMode: () => this.callerModeOf(caller),
              requestApproval: (req, opts) => this.driver.requestHostApproval(caller, req, opts),
              onGrantMinted: (grant, by) => {
                oplog('desktop-grant-create', {
                  id: grant.id,
                  sessionId: grant.sessionId,
                  deviceId: grant.deviceId,
                  posture: grant.posture,
                  appName: grant.appName,
                  delegatable: grant.delegatable,
                  expiresAt: grant.expiresAt,
                  via: 'desktop_request_grant',
                  by,
                });
              },
            },
            args,
          );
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

  private handleSetPresence(caller: string, args: Record<string, unknown>): ToolAnswer {
    const allowedKeys = new Set(['projection', 'emote', 'reaction', 'progress', 'durationMs']);
    for (const k of Object.keys(args)) {
      if (!allowedKeys.has(k)) {
        return { text: `Unknown set_presence argument "${k}".`, error: true };
      }
    }

    let projection: PresenceProjection | undefined;
    if (args.projection !== undefined) {
      if (typeof args.projection !== 'string') {
        return { text: 'projection must be a string.', error: true };
      }
      const p = args.projection.trim().toLowerCase();
      if (p === 'needs_you' || p === 'needsyou') {
        return {
          text: 'The "needs_you" amber attention state is strictly host-owned and cannot be requested by agents.',
          error: true,
        };
      }
      if (!(PRESENCE_PROJECTIONS as readonly string[]).includes(p)) {
        return {
          text: `Unsupported projection "${args.projection}". Allowed: ${PRESENCE_PROJECTIONS.join(', ')}.`,
          error: true,
        };
      }
      projection = p as PresenceProjection;
    }

    let emote: PresenceEmote | undefined;
    if (args.emote !== undefined) {
      if (typeof args.emote !== 'string') {
        return { text: 'emote must be a string.', error: true };
      }
      const e = args.emote.trim().toLowerCase();
      if (!(PRESENCE_EMOTES as readonly string[]).includes(e)) {
        return {
          text: `Unsupported emote "${args.emote}". Allowed: ${PRESENCE_EMOTES.join(', ')}.`,
          error: true,
        };
      }
      emote = e as PresenceEmote;
    }

    let reaction: PresenceReaction | undefined;
    if (args.reaction !== undefined) {
      if (typeof args.reaction !== 'string') {
        return { text: 'reaction must be a string.', error: true };
      }
      const r = args.reaction.trim().toLowerCase();
      if (!(PRESENCE_REACTIONS as readonly string[]).includes(r)) {
        return {
          text: `Unsupported reaction "${args.reaction}". Allowed: ${PRESENCE_REACTIONS.join(', ')}.`,
          error: true,
        };
      }
      reaction = r as PresenceReaction;
    }

    let progress: number | undefined;
    if (args.progress !== undefined) {
      if (typeof args.progress !== 'number' || !Number.isFinite(args.progress)) {
        return { text: 'progress must be a finite number between 0 and 1.', error: true };
      }
      progress = Math.max(0, Math.min(1, args.progress));
      if (!projection) projection = 'progress';
    }

    let durationMs = reaction === 'showcase' ? 15_000 : 3500;
    if (args.durationMs !== undefined) {
      if (typeof args.durationMs !== 'number' || !Number.isFinite(args.durationMs)) {
        return { text: 'durationMs must be a finite number (500–15000).', error: true };
      }
      durationMs = Math.round(Math.max(500, Math.min(15_000, args.durationMs)));
    }

    if (!projection && !emote && !reaction && progress === undefined) {
      return {
        text: 'Provide at least one of projection, emote, reaction, or progress.',
        error: true,
      };
    }

    const event: PresenceEvent = {
      sessionId: caller,
      ...(projection ? { projection } : {}),
      ...(emote ? { emote } : {}),
      ...(reaction ? { reaction } : {}),
      ...(progress !== undefined ? { progress } : {}),
      durationMs,
      at: Date.now(),
    };
    this.onPresenceEvent?.(event);

    const parts: string[] = [];
    if (projection) parts.push(`projection=${projection}`);
    if (emote) parts.push(`emote=${emote}`);
    if (reaction) parts.push(`reaction=${reaction}`);
    if (progress !== undefined) parts.push(`progress=${Math.round(progress * 100)}%`);
    parts.push(`ttl=${durationMs}ms`);
    return { text: `Updated Living Glass Companion presence (${parts.join(', ')}).` };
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

  private callerAncestorThreads(sessionId: string): Set<string> {
    const out = new Set<string>();
    const visited = new Set<string>();
    let cur: string | undefined = sessionId;
    while (cur && !visited.has(cur)) {
      visited.add(cur);
      out.add(cur);
      if (this.missions) out.add(this.missions.work.resolveThreadId(cur));
      cur = this.driver.meta(cur)?.parent;
    }
    return out;
  }

  private callerRootSession(sessionId: string): string {
    const visited = new Set<string>();
    let cur = sessionId;
    while (!visited.has(cur)) {
      visited.add(cur);
      const p = this.driver.meta(cur)?.parent;
      if (!p || visited.has(p)) return cur;
      cur = p;
    }
    return cur;
  }

  private callerLineageThreads(caller: string): Set<string> {
    const out = this.callerAncestorThreads(caller);
    const callerThread = this.missions ? this.missions.work.resolveThreadId(caller) : caller;
    const queue = [caller, callerThread];
    const seen = new Set<string>(queue);
    const allIds = this.driver.ids();
    while (queue.length > 0) {
      const cur = queue.shift()!;
      for (const sid of allIds) {
        const meta = this.driver.meta(sid);
        if (!meta?.parent) continue;
        const parentThread = this.missions ? this.missions.work.resolveThreadId(meta.parent) : meta.parent;
        if (meta.parent === cur || parentThread === cur) {
          const childThread = this.missions ? this.missions.work.resolveThreadId(sid) : sid;
          out.add(sid);
          out.add(childThread);
          if (!seen.has(sid)) {
            seen.add(sid);
            queue.push(sid);
          }
          if (!seen.has(childThread)) {
            seen.add(childThread);
            queue.push(childThread);
          }
        }
      }
    }
    return out;
  }

  private isCallerOrAncestorOf(caller: string, targetSessionOrThread: string): boolean {
    const callerThread = this.missions ? this.missions.work.resolveThreadId(caller) : caller;
    const targetThread = this.missions ? this.missions.work.resolveThreadId(targetSessionOrThread) : targetSessionOrThread;
    if (caller === targetSessionOrThread || callerThread === targetThread) return true;
    const targetAncestors = this.callerAncestorThreads(targetSessionOrThread);
    if (targetAncestors.has(caller) || targetAncestors.has(callerThread)) return true;
    // Also check any physical session belonging to `targetThread` (e.g., after multi-model thread switch).
    for (const sid of this.driver.ids()) {
      const sidThread = this.missions ? this.missions.work.resolveThreadId(sid) : sid;
      if (sidThread === targetThread) {
        const anc = this.callerAncestorThreads(sid);
        if (anc.has(caller) || anc.has(callerThread)) return true;
      }
    }
    return false;
  }

  private canCallerMutateWork(caller: string, item: WorkItem): boolean {
    if (item.delegateThread) {
      if (this.isCallerOrAncestorOf(caller, item.delegateThread)) return true;
    } else if (item.creatorSession && item.creatorSession !== 'owner') {
      if (this.isCallerOrAncestorOf(caller, item.creatorSession)) return true;
    }
    if (item.parentId && this.missions) {
      const parentItem = this.missions.work.getWorkItem(item.parentId);
      if (parentItem && parentItem.delegateThread && this.isCallerOrAncestorOf(caller, parentItem.delegateThread)) {
        return true;
      }
    }
    return false;
  }

  private callerWorkSpaceAndProject(caller: string): { spaceId: string; projectKey?: string } {
    const meta = this.driver.meta(caller);
    const projectKey = meta?.cwd ? resolveProjectKey(meta.cwd) : undefined;
    // Check if caller already has a work item in a specific space; default to DEFAULT_SPACE_ID.
    if (this.missions) {
      const linkedIds = this.missions.work.findWorkIdsForSession(caller, { includeTerminal: true });
      if (linkedIds.length > 0) {
        const first = this.missions.work.getWorkItem(linkedIds[0]!);
        if (first?.spaceId) return { spaceId: first.spaceId, projectKey };
      }
    }
    return { spaceId: DEFAULT_SPACE_ID, projectKey };
  }

  private isWorkVisibleToCaller(
    caller: string,
    item: WorkItem,
    callerSpaceId: string,
    callerProjectKey: string | undefined,
    lineage: Set<string>,
  ): boolean {
    if (item.spaceId !== callerSpaceId) return false;
    if (item.delegateThread && lineage.has(item.delegateThread)) return true;
    if (item.creatorSession && lineage.has(item.creatorSession)) return true;
    if ((item.links ?? []).some((l) => l.kind === 'thread' && lineage.has(l.target))) return true;
    if (callerProjectKey && item.projectKey && item.projectKey === callerProjectKey) return true;
    if (!callerProjectKey && !item.projectKey) return true;
    return false;
  }

  private formatWorkItemSummary(item: WorkItem): string {
    const deps = item.dependsOn.length ? ` (depends on: ${item.dependsOn.join(', ')})` : '';
    const parent = item.parentId ? ` · parent: ${item.parentId}` : '';
    const owner = item.delegateThread ? ` · delegate: ${item.delegateThread}` : '';
    const note = item.status === 'blocked' && item.blockedNote
      ? ` — blocked: ${item.blockedNote}`
      : item.outcomeNote
        ? ` — ${item.outcomeNote}`
        : '';
    const kindTag = item.kind === 'milestone' ? ' [milestone]' : '';
    return `- [${item.status}]${kindTag} ${item.id} (rev ${item.revision}): ${item.title}${parent}${owner}${deps}${note}`;
  }

  /**
   * Canonical scoped agent `work` tool handler:
   * - Allowed ops ONLY: list, get, create_child, claim, report, attach, submit, release.
   * - Hard-forbids delete, force bypass, arbitrary owner reassignment, and cross-space listing.
   * - Enforces caller-lineage authority, mandatory expectedRevision + operationId, and strict review cap on submit.
   */
  private handleWork(caller: string, args: Record<string, unknown>): ToolAnswer {
    if (!this.missions) return { text: 'Work Ledger is not enabled on this host.', error: true };
    const action = typeof args.action === 'string' ? args.action : '';
    if (!WORK_AGENT_ACTIONS.includes(action as (typeof WORK_AGENT_ACTIONS)[number])) {
      return {
        text: `Unsupported work action "${action || '(missing)'}". Allowed agent ops: ${WORK_AGENT_ACTIONS.join(', ')}.`,
        error: true,
      };
    }
    if ('force' in args && args.force !== undefined) {
      return { text: 'Agents cannot pass force=true to bypass work dependencies.', error: true };
    }
    if ('ownerSession' in args || 'delegateThread' in args) {
      return { text: 'Agents cannot arbitrarily reassign work item ownership; use work(action: "claim") or work(action: "release").', error: true };
    }

    const { spaceId: callerSpaceId, projectKey: callerProjectKey } = this.callerWorkSpaceAndProject(caller);
    if (typeof args.space === 'string' && args.space.trim() && args.space.trim() !== callerSpaceId) {
      return { text: `Cross-space work access is not allowed (your space is "${callerSpaceId}").`, error: true };
    }
    const callerThread = this.missions.work.resolveThreadId(caller);
    const lineage = this.callerLineageThreads(caller);

    try {
      if (action === 'list') {
        const includeDone = args.includeDone === true;
        const all = this.missions.work.listWorkItems({
          spaceId: callerSpaceId,
          includeLinks: true,
        });
        const visible = all.filter((item) => {
          if (!includeDone && (item.status === 'done' || item.status === 'canceled')) return false;
          return this.isWorkVisibleToCaller(caller, item, callerSpaceId, callerProjectKey, lineage);
        });
        if (visible.length === 0) return { text: 'No work items in your current scope.' };
        return { text: visible.map((item) => this.formatWorkItemSummary(item)).join('\n') };
      }

      if (action === 'get') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide work item id for get.', error: true };
        const item = this.missions.work.getWorkItem(id, { includeLinks: true });
        if (!item || !this.isWorkVisibleToCaller(caller, item, callerSpaceId, callerProjectKey, lineage)) {
          return { text: `Work item not found in your scope: ${id}`, error: true };
        }
        const children = this.missions.work.getChildren(item.id, { includeLinks: true });
        return { text: JSON.stringify({ workItem: item, subItems: children }, null, 2) };
      }

      if (action === 'create_child') {
        const parentId =
          (typeof args.parentId === 'string' && args.parentId.trim()) ||
          (typeof args.id === 'string' && args.id.trim()) ||
          '';
        if (!parentId) return { text: 'Provide parentId for create_child.', error: true };
        const childKind: WorkKind | undefined =
          args.kind === undefined
            ? undefined
            : typeof args.kind === 'string' && WORK_KINDS.includes(args.kind as WorkKind)
              ? (args.kind as WorkKind)
              : (() => {
                  throw new DriveError(400, `Invalid work kind: ${String(args.kind)} (expected "task" or "milestone").`);
                })();
        const result = this.missions.work.agentCreateChild({
          parentId,
          ...(childKind ? { kind: childKind } : {}),
          title: typeof args.title === 'string' ? args.title : '',
          description: typeof args.description === 'string' ? args.description : undefined,
          dependsOn: Array.isArray(args.dependsOn) ? args.dependsOn.filter((d): d is string => typeof d === 'string') : undefined,
          cwd: this.driver.meta(caller)?.cwd,
          expectedRevision: args.expectedRevision as number,
          operationId: args.operationId as string,
          actor: callerThread,
          creatorSession: caller,
          assertAuthorized: (parent) => {
            if (!this.isWorkVisibleToCaller(caller, parent, callerSpaceId, callerProjectKey, lineage)) {
              throw new DriveError(404, `Parent work item not found in your scope: ${parentId}`);
            }
            if (!this.canCallerMutateWork(caller, parent)) {
              throw new DriveError(
                403,
                `Not authorized to add sub-items to ${parentId}: only the item’s delegate thread or its parent thread can mutate it.`,
              );
            }
          },
        });
        if (!result.replayed) this.onMissionChange?.(result.data.spaceId);
        return {
          text: JSON.stringify({ ok: true, replayed: result.replayed, workItem: result.data }, null, 2),
        };
      }

      if (action === 'claim') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide work item id for claim.', error: true };
        const allowedExistingDelegates = this.callerAncestorThreads(caller);
        const result = this.missions.work.agentClaim({
          id,
          expectedRevision: args.expectedRevision as number,
          operationId: args.operationId as string,
          actor: callerThread,
          callerThread,
          allowedExistingDelegates,
          assertAuthorized: (existing) => {
            if (!this.isWorkVisibleToCaller(caller, existing, callerSpaceId, callerProjectKey, lineage)) {
              throw new DriveError(404, `Work item not found in your scope: ${id}`);
            }
          },
        });
        if (!result.replayed) this.onMissionChange?.(result.data.spaceId);
        return {
          text: JSON.stringify({ ok: true, replayed: result.replayed, workItem: result.data }, null, 2),
        };
      }

      if (action === 'report') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide work item id for report.', error: true };
        if (args.status !== undefined && args.status !== 'active' && args.status !== 'blocked') {
          return {
            text: 'work.report only accepts status "active" or "blocked". Use work(action: "submit") to move work to "review" — agents cannot mark work "done".',
            error: true,
          };
        }
        const result = this.missions.work.agentReport({
          id,
          status: args.status as 'active' | 'blocked' | undefined,
          note: typeof args.note === 'string' ? args.note : undefined,
          expectedRevision: args.expectedRevision as number,
          operationId: args.operationId as string,
          actor: callerThread,
          assertAuthorized: (existing) => {
            if (!this.isWorkVisibleToCaller(caller, existing, callerSpaceId, callerProjectKey, lineage)) {
              throw new DriveError(404, `Work item not found in your scope: ${id}`);
            }
            if (!this.canCallerMutateWork(caller, existing)) {
              throw new DriveError(
                403,
                `Not authorized to report on ${id}: only the item’s delegate thread or its parent thread can mutate it.`,
              );
            }
          },
        });
        if (!result.replayed) this.onMissionChange?.(result.data.spaceId);
        return {
          text: JSON.stringify({ ok: true, replayed: result.replayed, workItem: result.data }, null, 2),
        };
      }

      if (action === 'attach') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide work item id for attach.', error: true };
        const link = args.link && typeof args.link === 'object' && !Array.isArray(args.link)
          ? (args.link as Record<string, unknown>)
          : undefined;
        if (!link) return { text: 'Provide link: { kind, target, role?, version? } for attach.', error: true };
        const kind = typeof link.kind === 'string' && WORK_LINK_KINDS.includes(link.kind as WorkLinkKind)
          ? (link.kind as WorkLinkKind)
          : undefined;
        if (!kind) return { text: 'Invalid link kind.', error: true };
        const role =
          link.role === undefined
            ? undefined
            : typeof link.role === 'string' && WORK_LINK_ROLES.includes(link.role as WorkLinkRole)
              ? (link.role as WorkLinkRole)
              : (() => {
                  throw new DriveError(400, `Invalid link role: ${String(link.role)}`);
                })();
        const result = this.missions.work.agentAttach({
          id,
          kind,
          target: typeof link.target === 'string' ? link.target : '',
          role,
          version: typeof link.version === 'string' ? link.version : undefined,
          expectedRevision: args.expectedRevision as number,
          operationId: args.operationId as string,
          actor: callerThread,
          assertAuthorized: (existing) => {
            if (!this.isWorkVisibleToCaller(caller, existing, callerSpaceId, callerProjectKey, lineage)) {
              throw new DriveError(404, `Work item not found in your scope: ${id}`);
            }
            if (!this.canCallerMutateWork(caller, existing)) {
              throw new DriveError(
                403,
                `Not authorized to attach links to ${id}: only the item’s delegate thread or its parent thread can mutate it.`,
              );
            }
          },
        });
        if (!result.replayed) this.onMissionChange?.(result.data.workItem.spaceId);
        return {
          text: JSON.stringify({ ok: true, replayed: result.replayed, ...result.data }, null, 2),
        };
      }

      if (action === 'submit') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide work item id for submit.', error: true };
        let inlineLink: { kind: WorkLinkKind; target: string; role?: WorkLinkRole; version?: string | null } | undefined;
        if (args.link !== undefined) {
          if (!args.link || typeof args.link !== 'object' || Array.isArray(args.link)) {
            return { text: 'link must be an object with kind and target.', error: true };
          }
          const rec = args.link as Record<string, unknown>;
          const kind = typeof rec.kind === 'string' && WORK_LINK_KINDS.includes(rec.kind as WorkLinkKind)
            ? (rec.kind as WorkLinkKind)
            : undefined;
          if (!kind) return { text: 'Invalid proof link kind.', error: true };
          const role =
            rec.role === undefined
              ? undefined
              : typeof rec.role === 'string' && WORK_LINK_ROLES.includes(rec.role as WorkLinkRole)
                ? (rec.role as WorkLinkRole)
                : (() => {
                    throw new DriveError(400, `Invalid proof link role: ${String(rec.role)}`);
                  })();
          inlineLink = {
            kind,
            target: typeof rec.target === 'string' ? rec.target : '',
            role,
            version: typeof rec.version === 'string' ? rec.version : undefined,
          };
        }
        const result = this.missions.work.agentSubmit({
          id,
          note: typeof args.note === 'string' ? args.note : undefined,
          link: inlineLink,
          expectedRevision: args.expectedRevision as number,
          operationId: args.operationId as string,
          actor: callerThread,
          assertAuthorized: (existing) => {
            if (!this.isWorkVisibleToCaller(caller, existing, callerSpaceId, callerProjectKey, lineage)) {
              throw new DriveError(404, `Work item not found in your scope: ${id}`);
            }
            if (!this.canCallerMutateWork(caller, existing)) {
              throw new DriveError(
                403,
                `Not authorized to submit ${id}: only the item’s delegate thread or its parent thread can mutate it.`,
              );
            }
          },
        });
        if (!result.replayed) this.onMissionChange?.(result.data.spaceId);
        return {
          text: JSON.stringify(
            {
              ok: true,
              replayed: result.replayed,
              workItem: result.data,
              note: 'Submitted for human review (status capped at "review"; only human acceptance or host-verified landing marks work "done").',
            },
            null,
            2,
          ),
        };
      }

      if (action === 'release') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide work item id for release.', error: true };
        // Check stored (actor, operationId) receipt inside withIdempotency BEFORE ownership check so
        // an identical retry after a successful release replays cleanly instead of failing authorization.
        const result = this.missions.work.agentRelease({
          id,
          note: typeof args.note === 'string' ? args.note : undefined,
          expectedRevision: args.expectedRevision as number,
          operationId: args.operationId as string,
          actor: callerThread,
          assertAuthorized: (existing) => {
            if (!this.isWorkVisibleToCaller(caller, existing, callerSpaceId, callerProjectKey, lineage)) {
              throw new DriveError(404, `Work item not found in your scope: ${id}`);
            }
            if (!this.canCallerMutateWork(caller, existing)) {
              throw new DriveError(
                403,
                `Not authorized to release ${id}: only the item’s delegate thread or its parent thread can mutate it.`,
              );
            }
          },
        });
        if (!result.replayed) this.onMissionChange?.(result.data.spaceId);
        return {
          text: JSON.stringify({ ok: true, replayed: result.replayed, workItem: result.data }, null, 2),
        };
      }

      return { text: `Unsupported work action: ${action}`, error: true };
    } catch (err) {
      return { text: (err as Error).message, error: true };
    }
  }

  /**
   * Backwards-compat alias for legacy `mission_tasks` callers routed strictly through the exact
   * same scoped guardrails as `work`: no delete, no force bypass, no arbitrary owner reassignment,
   * no cross-space listing, caller-lineage authority, and strict cap at `review` (never `done`).
   */
  private handleMissionTasks(caller: string, args: Record<string, unknown>): ToolAnswer {
    if (!this.missions) return { text: 'Mission board is not enabled on this host.', error: true };
    const action = typeof args.action === 'string' ? args.action : '';
    if (args.force === true) {
      return { text: 'Agents cannot pass force=true to bypass work dependencies.', error: true };
    }
    const { spaceId: callerSpaceId, projectKey: callerProjectKey } = this.callerWorkSpaceAndProject(caller);
    if (typeof args.space === 'string' && args.space.trim() && args.space.trim() !== callerSpaceId) {
      return { text: `Cross-space listing or mutation is not allowed (your space is "${callerSpaceId}").`, error: true };
    }
    const callerThread = this.missions.work.resolveThreadId(caller);
    const lineage = this.callerLineageThreads(caller);

    try {
      if (action === 'delete') {
        return {
          text: 'Agents cannot delete work items. Use work(action: "release") or ask the user to cancel/archive it.',
          error: true,
        };
      }
      if (action === 'list') {
        const items = this.missions.work
          .listWorkItems({ spaceId: callerSpaceId, includeLinks: true })
          .filter((item) => this.isWorkVisibleToCaller(caller, item, callerSpaceId, callerProjectKey, lineage));
        if (!items.length) return { text: 'Work ledger is empty in your scope.' };
        return { text: items.map((item) => this.formatWorkItemSummary(item)).join('\n') };
      }
      if (action === 'create') {
        if (typeof args.ownerSession === 'string' && args.ownerSession.trim()) {
          const requestedOwner = this.missions.work.resolveThreadId(args.ownerSession.trim());
          if (requestedOwner !== callerThread) {
            return {
              text: 'Agents cannot assign a new work item to another owner; omit ownerSession or use start_session(workId).',
              error: true,
            };
          }
        }
        const title = typeof args.title === 'string' ? args.title : '';
        const description = typeof args.description === 'string' ? args.description : undefined;
        const cohortId = typeof args.cohortId === 'string' && args.cohortId.trim() ? args.cohortId.trim().slice(0, 64) : undefined;
        const dependsOn = Array.isArray(args.dependsOn) ? args.dependsOn.filter((d): d is string => typeof d === 'string') : undefined;
        const outcomeArtifactId = typeof args.outcomeArtifactId === 'string' ? args.outcomeArtifactId.trim() || undefined : undefined;
        const { data: created } = this.missions.work.createWorkItem({
          spaceId: callerSpaceId,
          projectKey: callerProjectKey,
          title,
          description,
          delegateThread: callerThread,
          creatorSession: caller,
          cohortId,
          dependsOn,
          actor: callerThread,
        });
        if (outcomeArtifactId) {
          this.missions.work.addLink({
            workId: created.id,
            kind: 'artifact',
            target: outcomeArtifactId,
            role: 'outcome',
            createdBy: callerThread,
            actor: callerThread,
          });
        }
        this.onMissionChange?.(created.spaceId);
        return { text: `Created work item ${created.id} (rev ${created.revision}): “${created.title}” [${created.status}].` };
      }
      if (action === 'update') {
        const id = typeof args.id === 'string' ? args.id.trim() : '';
        if (!id) return { text: 'Provide work item id to update.', error: true };
        const existing = this.missions.work.getWorkItem(id, { includeLinks: true });
        if (!existing || !this.isWorkVisibleToCaller(caller, existing, callerSpaceId, callerProjectKey, lineage)) {
          return { text: `Work item not found in your scope: ${id}`, error: true };
        }
        if (!this.canCallerMutateWork(caller, existing)) {
          return {
            text: `Not authorized to update ${id}: only the item’s delegate thread or its parent thread can mutate it.`,
            error: true,
          };
        }
        if (typeof args.ownerSession === 'string' && args.ownerSession.trim()) {
          const requestedOwner = this.missions.work.resolveThreadId(args.ownerSession.trim());
          if (requestedOwner !== existing.delegateThread && requestedOwner !== callerThread) {
            return {
              text: 'Agents cannot arbitrarily reassign work item ownership; use work(action: "release") or start_session(workId).',
              error: true,
            };
          }
        }
        const rawStatus =
          typeof args.status === 'string' && MISSION_TASK_STATUSES.includes(args.status as MissionTaskStatus)
            ? (args.status as MissionTaskStatus)
            : undefined;
        if (rawStatus === 'canceled') {
          return { text: 'Agents cannot cancel work items; use work(action: "release") or report blocked.', error: true };
        }
        // Strict cap: legacy status='done' routes through work.submit -> 'review' (NEVER 'done'!).
        const outcomeArtifactId = typeof args.outcomeArtifactId === 'string' ? args.outcomeArtifactId.trim() || undefined : undefined;
        const outcomeNote = typeof args.outcomeNote === 'string' ? args.outcomeNote : undefined;
        if (rawStatus === 'done') {
          const { data: submitted } = this.missions.work.agentSubmit({
            id,
            note: outcomeNote,
            ...(outcomeArtifactId ? { link: { kind: 'artifact', target: outcomeArtifactId, role: 'outcome' } } : {}),
            expectedRevision: existing.revision,
            operationId: `legacy-submit:${caller}:${id}:${existing.revision}:${Date.now()}`,
            actor: callerThread,
          });
          this.onMissionChange?.(submitted.spaceId);
          return {
            text: `Submitted work item ${submitted.id} (rev ${submitted.revision}) for human review [${submitted.status}] (agents cannot mark work "done").`,
          };
        }

        const nextWorkStatus =
          rawStatus === 'in_progress'
            ? 'active'
            : rawStatus === 'failed' || rawStatus === 'blocked'
              ? 'blocked'
              : rawStatus === 'pending'
                ? 'pending'
                : undefined;

        const { data: updated } = this.missions.work.updateWorkItem(id, {
          ...(typeof args.title === 'string' ? { title: args.title } : {}),
          ...(typeof args.description === 'string' ? { description: args.description } : {}),
          ...(nextWorkStatus ? { status: nextWorkStatus } : {}),
          ...(typeof args.cohortId === 'string' ? { cohortId: args.cohortId } : {}),
          ...(Array.isArray(args.dependsOn) ? { dependsOn: args.dependsOn.filter((d): d is string => typeof d === 'string') } : {}),
          ...(outcomeNote !== undefined
            ? nextWorkStatus === 'blocked'
              ? { blockedNote: outcomeNote }
              : { outcomeNote }
            : {}),
          expectedRevision: existing.revision,
          force: false,
          actor: callerThread,
        });
        if (outcomeArtifactId) {
          this.missions.work.addLink({
            workId: id,
            kind: 'artifact',
            target: outcomeArtifactId,
            role: 'outcome',
            createdBy: callerThread,
            actor: callerThread,
          });
        }
        this.onMissionChange?.(updated.spaceId);
        return { text: `Updated work item ${updated.id} (rev ${updated.revision}): “${updated.title}” [${updated.status}].` };
      }
      return { text: 'action must be "list", "create", or "update" (prefer the canonical "work" tool).', error: true };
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

  private statusCategoryOf(id: string): 'working' | 'idle' | 'waiting' | 'ended' {
    const live = this.driver.live(id);
    if (this.needsOf(live)) return 'waiting';
    if (live?.phase === 'exited') return 'ended';
    if (live?.phase === 'working' || live?.phase === 'starting') return 'working';
    return 'idle';
  }

  private list(caller: string, args: Record<string, unknown> = {}): ToolAnswer {
    const parentFilterRaw = args.parent;
    let parentFilter: string | undefined;
    if (parentFilterRaw !== undefined) {
      if (typeof parentFilterRaw !== 'string' || !parentFilterRaw.trim()) {
        return { text: 'parent filter must be "mine" or a non-empty session id.', error: true };
      }
      const trimmed = parentFilterRaw.trim();
      parentFilter = trimmed === 'mine' ? caller : trimmed;
    }
    const statusFilterRaw = args.status;
    let statusFilter: 'working' | 'idle' | 'waiting' | 'ended' | undefined;
    if (statusFilterRaw !== undefined) {
      if (statusFilterRaw !== 'working' && statusFilterRaw !== 'idle' && statusFilterRaw !== 'waiting' && statusFilterRaw !== 'ended') {
        return { text: 'status filter must be one of: working, idle, waiting, ended.', error: true };
      }
      statusFilter = statusFilterRaw;
    }
    const backendFilterRaw = args.backend;
    let backendFilter: BackendId | undefined;
    if (backendFilterRaw !== undefined) {
      if (typeof backendFilterRaw !== 'string' || !BACKENDS.includes(backendFilterRaw as BackendId)) {
        return { text: `backend filter must be one of: ${BACKENDS.join(', ')}.`, error: true };
      }
      backendFilter = backendFilterRaw as BackendId;
    }

    const isVisibleParent = (pid: string | undefined): pid is string =>
      Boolean(pid && !this.hidden(pid) && !this.driver.meta(pid)?.reviewOf);
    const rawCallerParent = this.driver.meta(caller)?.parent;
    const callerParent = isVisibleParent(rawCallerParent) ? rawCallerParent : undefined;
    const activity = (id: string) => this.driver.lastTurn(id).at ?? this.driver.meta(id)?.createdAt ?? 0;
    const ids = this.driver
      .ids()
      .filter((id) => {
        const meta = this.driver.meta(id);
        if (!meta || meta.reviewOf) return false;
        if (this.hidden(id)) return false;
        if (parentFilter !== undefined) {
          if (!isVisibleParent(meta.parent)) return false;
          if (meta.parent !== parentFilter && !(parentFilter.length >= 8 && meta.parent.startsWith(parentFilter))) return false;
        }
        if (statusFilter !== undefined && this.statusCategoryOf(id) !== statusFilter) return false;
        if (backendFilter !== undefined && (meta.backend ?? 'claude') !== backendFilter) return false;
        return true;
      })
      .sort((a, b) => activity(b) - activity(a))
      .slice(0, 40);

    const lines = [`You are ${caller} (“${this.title(caller)}”). User’s Superspace sessions, most recent first:`];
    if (ids.length === 0) {
      lines.push('(No matching Superspace sessions.)');
      return { text: lines.join('\n') };
    }
    for (const id of ids) {
      const meta = this.driver.meta(id)!;
      const live = this.driver.live(id);
      const backend = meta.backend ?? 'claude';
      const model = sanitizeModelId(live?.model ?? meta.settings?.model, backend);
      const mode = this.displayModeOf(id);
      const extras = [
        `mode ${mode}`,
        ...(model ? [`model ${model}`] : []),
        ...(meta.worktree ? ['worktree'] : []),
      ].join('; ');
      const visibleParent = isVisibleParent(meta.parent) ? meta.parent : undefined;
      const rel =
        id === caller
          ? 'you'
          : id === callerParent
            ? 'started you'
            : visibleParent === caller
              ? 'you started it'
              : visibleParent
                ? `started by ${visibleParent}`
                : undefined;
      const reply = this.driver.lastTurn(id).reply;
      lines.push(`- ${id} [${backend}] “${this.title(id)}”: ${this.stateOf(id)}; in ${meta.cwd}${rel ? `; ${rel}` : ''}; ${extras}${reply ? `\n  Latest reply: ${oneLine(reply, 200)}` : ''}`);
    }
    return { text: lines.join('\n') };
  }

  /** Read-only, strictly PII-free listing of host backends, readiness, and available model IDs. */
  private async backendsList(caller: string): Promise<ToolAnswer> {
    if (!this.listBackends) {
      return { text: `Available backends: ${BACKENDS.join(', ')}. (Detailed readiness is unavailable on this host.)` };
    }
    try {
      const rows = await this.listBackends(caller);
      const lines = ['Available Superspace backends:'];
      for (const b of rows) {
        const models = (b.models ?? [])
          .slice(0, 16)
          .map((m) => sanitizeModelId(m.value, b.id))
          .filter((v): v is string => Boolean(v));
        lines.push(`- ${b.id} (${oneLine(b.label, 40)}): ${b.ready ? 'ready' : 'not ready'}${models.length ? `; models: ${models.join(', ')}` : ''}`);
      }
      return { text: lines.join('\n') };
    } catch {
      return { text: 'Could not check backend readiness right now.', error: true };
    }
  }

  /** True if a session is live in the driver or temporarily unavailable at boot (still recoverable). */
  private canPersistNoticeFor(sessionId: string): boolean {
    return this.driver.has(sessionId) || this.driver.unavailable(sessionId);
  }

  /** Cancels queued messages to a stopped/stopping target inside an active SQLite transaction so they never restart it. */
  private drainQueuedMessagesForStopped(target: string, reason: string, toPump: Set<string>): void {
    const queuedMsgs = this.db.sql
      .prepare("SELECT * FROM agent_mail WHERE to_session = ? AND kind = 'message' AND state = 'queued'")
      .all(target) as unknown as MailRow[];
    for (const m of queuedMsgs) {
      this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(m.id);
      if (this.canPersistNoticeFor(m.from_session)) {
        this.enqueueNotice(target, m.from_session, 'not-read', `${m.body} (${reason})`);
        if (this.driver.has(m.from_session)) toPump.add(m.from_session);
      }
    }
  }

  /**
   * Shared transactional reconciliation of final shutdown turn & independent reply watches
   * on a confirmed stop (fast OR slow): suppresses duplicate parent wake while delivering replies to independent watchers.
   */
  private reconcileFinalTurnOnConfirmedStop(target: string, toPump: Set<string>): void {
    const { at, reply } = this.driver.lastTurn(target);
    if (!at) return;
    const parentId = this.driver.meta(target)?.parent;
    this.db.sql
      .prepare(
        `INSERT INTO agent_seen (session_id, turn_at, needs) VALUES (?, ?, NULL)
         ON CONFLICT(session_id) DO UPDATE SET turn_at = MAX(COALESCE(turn_at, 0), excluded.turn_at)`,
      )
      .run(target, at);
    const currentWatches = this.db.sql
      .prepare('SELECT watcher, target, since, cid FROM agent_watches WHERE target = ?')
      .all(target) as unknown as WatchRow[];
    for (const w of currentWatches) {
      if (w.since < at && (!w.cid || this.driver.delivery(target, w.cid) === 'read')) {
        this.db.sql.prepare('DELETE FROM agent_watches WHERE watcher = ? AND target = ?').run(w.watcher, w.target);
        if (w.watcher !== target && w.watcher !== parentId && this.canPersistNoticeFor(w.watcher)) {
          const turnSummary = this.resolveWorkerTurnSummary(target, at, reply);
          this.enqueueNotice(target, w.watcher, 'turn', turnSummary);
          if (this.driver.has(w.watcher)) toPump.add(w.watcher);
        }
      }
    }
  }

  /** Re-issues a persisted recovery stop ONLY if parent authorization, privilege ceiling, and runner incarnation still hold. */
  private reissueAuthorizedRecoveryStop(
    sid: string,
    parentSession: string,
    runnerPid: number | null,
    stopCallKey: string | null = null,
  ): void {
    this.stopRecoveryAt.set(sid, Date.now());
    const clearStaleStop = (reasonText?: string) => {
      try {
        this.tx(() => {
          this.db.sql.prepare('DELETE FROM agent_stop_requests WHERE session_id = ?').run(sid);
          this.db.sql.prepare('DELETE FROM agent_stopped_sessions WHERE session_id = ?').run(sid);
          // Cache refusal for the originating stop_session call_key so replaying that unanswered tool call
          // can NEVER bypass incarnation/privilege rejection and stop a replacement runner!
          if (stopCallKey && reasonText) {
            this.db.sql
              .prepare('INSERT OR REPLACE INTO agent_answers (call_key, answer_json, at) VALUES (?, ?, ?)')
              .run(stopCallKey, JSON.stringify(stripToolAnswerImagesForStorage({ text: reasonText, error: true })), Date.now());
          }
        });
        this.stoppedByParent.delete(sid);
        this.pendingStopPromotions.delete(sid);
        this.observe(sid);
      } catch {
        // Retry next tick.
      }
    };
    const assertRecoveryAuthorized = () => {
      if (!this.driver.has(parentSession) || this.driver.meta(parentSession)?.reviewOf || this.hidden(parentSession)) {
        throw new DriveError(403, 'Parent session is no longer authorized for stop recovery.', { beforeWrite: true });
      }
      const targetMeta = this.driver.meta(sid);
      if (!targetMeta || targetMeta.reviewOf || targetMeta.parent !== parentSession || this.hidden(sid)) {
        throw new DriveError(403, 'Target session is no longer an authorized direct child.', { beforeWrite: true });
      }
      if (permissionModeRank(this.targetModeOf(sid)) > permissionModeRank(this.callerModeOf(parentSession))) {
        throw new DriveError(403, 'Target permission mode escalated above parent ceiling.', { beforeWrite: true });
      }
    };
    try {
      assertRecoveryAuthorized();
    } catch {
      clearStaleStop('You can only stop direct child sessions that you started.');
      return;
    }
    void this.driver
      .stop(sid, 'host:recover-stop', {
        strict: false,
        expectedPid: runnerPid ?? undefined,
        assertBeforeWrite: assertRecoveryAuthorized,
        onDispatched: () => {
          try {
            this.tx(() => this.recordStoppedSessionTx(sid));
            this.stoppedByParent.add(sid);
          } catch {
            // Non-fatal; confirmed exit will record it too.
          }
        },
      })
      .catch((err) => {
        // If authorization or runner incarnation failed (403/409 pre-write), clear the stale stop request
        // (and durable stopped marker + originating call_key) so an authorized replacement runner is never blocked or stopped!
        if (err instanceof DriveError && (err.status === 403 || (err.status === 409 && err.beforeWrite === true))) {
          clearStaleStop(
            err.status === 403
              ? 'You can only stop direct child sessions that you started.'
              : 'Superspace couldn’t stop it: runner incarnation changed before stop dispatch.',
          );
        }
      });
  }

  /** Stops a direct child session started by `caller`, enforcing privilege ceiling and settling any cohort atomically. */
  private async stopChild(caller: string, rawId: string, reason?: string, callId?: string, stopCallKey?: string): Promise<ToolAnswer> {
    const want = rawId.trim();
    if (!want) return this.refuse(caller, 'stop_session', 'missing id', 'Say which direct child session to stop: its id from list_sessions.');
    // Resolve exact or prefix matches EXCLUSIVELY within the caller's authorized direct children
    // (including effective privilege ceiling) so hidden, unrelated, or higher-privilege sessions
    // sharing an 8-character prefix can never act as an existence oracle!
    const callerRankNow = permissionModeRank(this.callerModeOf(caller));
    const authorizedChildren = this.driver.ids().filter((id) => {
      if (id === caller || this.hidden(id)) return false;
      const m = this.driver.meta(id);
      if (!m || m.reviewOf || m.parent !== caller) return false;
      return permissionModeRank(this.targetModeOf(id)) <= callerRankNow;
    });
    const found = authorizedChildren.includes(want)
      ? [want]
      : want.length >= 8
        ? authorizedChildren.filter((id) => id.startsWith(want))
        : [];
    const target = found.length === 1 ? found[0] : undefined;
    const meta = target ? this.driver.meta(target) : undefined;
    const genericRefusal = 'You can only stop direct child sessions that you started.';
    if (!target || !meta) {
      return this.refuse(caller, 'stop_session', 'not direct child', genericRefusal);
    }
    const assertStopAuthorized = () => {
      if (callId && !this.driver.toolCallWaiting(caller, callId)) {
        throw new DriveError(409, 'Stopped.');
      }
      const latestMeta = this.driver.meta(target);
      if (!this.driver.has(caller) || !latestMeta || target === caller || latestMeta.reviewOf || latestMeta.parent !== caller || this.hidden(target)) {
        throw new DriveError(403, genericRefusal);
      }
      const latestCallerMode = this.callerModeOf(caller);
      const latestTargetMode = this.targetModeOf(target);
      if (permissionModeRank(latestCallerMode) < permissionModeRank(latestTargetMode)) {
        oplog('agent-refused', { session: caller, tool: 'stop_session', reason: 'privilege' });
        throw new DriveError(403, genericRefusal);
      }
    };
    const callerMode = this.callerModeOf(caller);
    const targetMode = this.targetModeOf(target);
    if (permissionModeRank(callerMode) < permissionModeRank(targetMode)) {
      return this.refuse(caller, 'stop_session', 'privilege', genericRefusal);
    }
    const stopSummary = reason && reason.trim() ? `Stopped by parent: ${oneLine(reason, 200)}` : 'Stopped by parent';
    // Serialize stopChild per target so concurrent stops never overwrite or clear an existing dispatched stop.
    const prevLock = this.stopLocks.get(target) ?? Promise.resolve();
    const runStop = prevLock.catch(() => {}).then(() => this.stopChildSerial(caller, target, stopSummary, genericRefusal, assertStopAuthorized, callId, stopCallKey));
    const tail = runStop.then(
      () => {},
      () => {},
    );
    this.stopLocks.set(target, tail);
    void tail.finally(() => {
      if (this.stopLocks.get(target) === tail) this.stopLocks.delete(target);
    });
    return runStop;
  }

  private async stopChildSerial(
    caller: string,
    target: string,
    stopSummary: string,
    genericRefusal: string,
    assertStopAuthorized: () => void,
    callId?: string,
    stopCallKey?: string,
  ): Promise<ToolAnswer> {
    // Re-check cancellation & authorization inside the serialized stop slot before touching any state.
    if (callId && !this.driver.toolCallWaiting(caller, callId)) {
      return { text: 'Stopped.', error: true };
    }
    try {
      assertStopAuthorized();
    } catch (err) {
      if (err instanceof DriveError && err.status === 409) return { text: 'Stopped.', error: true };
      return { text: genericRefusal, error: true };
    }
    const existingStop = this.db.sql
      .prepare('SELECT parent_session, summary, state, runner_pid, call_key FROM agent_stop_requests WHERE session_id = ?')
      .get(target) as { parent_session: string; summary: string; state: string; runner_pid: number | null; call_key: string | null } | undefined;
    const hadDispatchedStop = existingStop?.state === 'dispatched' || this.pendingStopPromotions.has(target);
    const effectiveSummary = hadDispatchedStop && existingStop ? existingStop.summary : stopSummary;
    const pinnedExpectedPid =
      existingStop?.runner_pid != null && (!stopCallKey || !existingStop.call_key || existingStop.call_key === stopCallKey)
        ? existingStop.runner_pid
        : undefined;

    const settleConfirmedStoppedAtomically = () => {
      const toPump = new Set<string>();
      let cohortChanged = false;
      this.tx(() => {
        this.db.sql.prepare('DELETE FROM agent_stop_requests WHERE session_id = ?').run(target);
        this.recordStoppedSessionTx(target);
        this.db.sql.prepare('UPDATE goals SET allow_exited_resume = 0 WHERE session_id = ? AND allow_exited_resume = 1').run(target);
        this.drainQueuedMessagesForStopped(target, 'stopped by parent', toPump);
        // Invalidate any previously-claimed notice-only batches so they can never resume this stopped worker.
        this.db.sql.prepare("UPDATE agent_mail SET cid = NULL, sent_at = NULL WHERE to_session = ? AND state = 'queued'").run(target);
        // Reconcile any final shutdown turn & independent watches atomically (zero duplicate parent wake, zero lost watches).
        this.reconcileFinalTurnOnConfirmedStop(target, toPump);
        if (this.missions) {
          const released = this.missions.releaseCohortOnBlocker(target, effectiveSummary);
          if (released) {
            cohortChanged = true;
            if (released.settledAll && released.batchedSummary && this.canPersistNoticeFor(caller)) {
              this.enqueueNotice(target, caller, 'turn', released.batchedSummary, {
                maxChars: MAX_BATCHED_SUMMARY_CHARS,
                dedupeKey: `cohort:${released.cohortId}`,
              });
              if (this.driver.has(caller)) toPump.add(caller);
            }
          }
        }
      });
      // Clear in-memory pending promotion ONLY AFTER SQLite transaction commits!
      this.stoppedByParent.add(target);
      this.pendingStopPromotions.delete(target);
      this.abandonedStopPreps.delete(target);
      if (cohortChanged) this.onMissionChange?.();
      for (const sid of toPump) void this.pump(sid);
    };

    const wasAlreadyExited = this.driver.live(target)?.phase === 'exited';
    const prepGeneration = Date.now();

    // Hold queued messages via durable stop marker BEFORE dispatching stop, preserving any already-dispatched stop!
    if (!hadDispatchedStop) {
      try {
        this.tx(() => {
          this.db.sql
            .prepare("INSERT OR REPLACE INTO agent_stop_requests (session_id, parent_session, summary, state, runner_pid, call_key, created_at) VALUES (?, ?, ?, 'preparing', NULL, ?, ?)")
            .run(target, caller, stopSummary, stopCallKey ?? null, prepGeneration);
        });
        // Invalidate any older abandoned cleanup once our replacement marker commits!
        this.abandonedStopPreps.delete(target);
      } catch (err) {
        const why = err instanceof Error ? err.message : String(err);
        return this.refuse(caller, 'stop_session', errorCode(err), `Superspace couldn’t prepare the stop: ${why}`);
      }
    }

    let stopDispatched = hadDispatchedStop;
    const promoteDispatchedAndDrain = () => {
      stopDispatched = true;
      this.stoppedByParent.add(target);
      const postDispatchPump = new Set<string>();
      try {
        this.tx(() => {
          this.db.sql.prepare("UPDATE agent_stop_requests SET state = 'dispatched' WHERE session_id = ?").run(target);
          this.recordStoppedSessionTx(target);
          this.db.sql.prepare('UPDATE goals SET allow_exited_resume = 0 WHERE session_id = ? AND allow_exited_resume = 1').run(target);
          this.drainQueuedMessagesForStopped(target, 'stopped by parent', postDispatchPump);
          this.db.sql.prepare("UPDATE agent_mail SET cid = NULL, sent_at = NULL WHERE to_session = ? AND state = 'queued'").run(target);
        });
        this.pendingStopPromotions.delete(target);
        for (const sid of postDispatchPump) void this.pump(sid);
        this.onOrchestrationEvent?.({
          sessionId: caller,
          kind: 'stopped',
          fromSession: caller,
          toSession: target,
          label: 'Worker stopped',
          summary: `Stopped “${this.title(target)}”.`,
          stateHint: 'idle',
        });
      } catch {
        // Transient SQLite failure promoting to 'dispatched': queue automatic promotion retry in observeAll()!
        this.pendingStopPromotions.add(target);
      }
    };

    let dispatchingPersisted = false;
    let dispatchingPid: number | null = null;
    const markDispatchingBeforeSocketWrite = (pid?: number) => {
      if (hadDispatchedStop) return;
      try {
        this.tx(() => {
          this.db.sql
            .prepare("UPDATE agent_stop_requests SET state = 'dispatching', runner_pid = COALESCE(?, runner_pid) WHERE session_id = ? AND state = 'preparing' AND created_at = ?")
            .run(pid ?? null, target, prepGeneration);
        });
        dispatchingPersisted = true;
        dispatchingPid = pid ?? null;
      } catch {
        // If SQLite fails right before socket write, do not allow an untracked stop write that could be lost on crash.
        throw new DriveError(503, 'Could not persist stop dispatch marker before stopping worker.', { beforeWrite: true });
      }
    };

    // Always enter serialized strict stop verification (even if cached live.phase === 'exited') so indeterminate
    // runner metadata can never bypass verification or trigger premature settlement.
    let stopResult: boolean | undefined;
    try {
      stopResult = await this.driver.stop(target, `session ${caller}`, {
        strict: true,
        expectedPid: pinnedExpectedPid,
        assertBeforeWrite: assertStopAuthorized,
        onDispatching: markDispatchingBeforeSocketWrite,
        onDispatched: promoteDispatchedAndDrain,
      });
    } catch (err) {
      const provenPreWrite = !dispatchingPersisted || (err instanceof DriveError && err.beforeWrite === true);
      if (!stopDispatched && provenPreWrite) {
        // Proven failure before any bytes hit the socket: clean up our preparation marker.
        try {
          this.tx(() => {
            this.db.sql
              .prepare("DELETE FROM agent_stop_requests WHERE session_id = ? AND state IN ('preparing', 'dispatching') AND created_at = ?")
              .run(target, prepGeneration);
          });
          this.abandonedStopPreps.delete(target);
          // Immediately re-evaluate any deferred cohort release ops that were waiting on this now-rolled-back stop!
          this.observeAll();
          this.observe(target);
          void this.pump(target);
        } catch {
          // Transient SQLite failure: record exact generation so observeAll() never deletes a newer replacement marker!
          this.abandonedStopPreps.set(target, prepGeneration);
        }
      } else if (!stopDispatched && dispatchingPersisted) {
        // Uncertain post-write transport error (e.g. ECONNRESET after write): NEVER erase the stop marker!
        // Promote conservatively and trigger an authorized, incarnation-bound recovery stop.
        promoteDispatchedAndDrain();
        this.reissueAuthorizedRecoveryStop(target, caller, dispatchingPid, stopCallKey ?? existingStop?.call_key ?? null);
      }
      if (err instanceof DriveError && err.status === 409 && err.message === 'Stopped.') {
        return { text: 'Stopped.', error: true };
      }
      if (err instanceof DriveError && err.status === 403 && err.message === genericRefusal) {
        return { text: genericRefusal, error: true };
      }
      const why = err instanceof Error ? err.message : String(err);
      return this.refuse(caller, 'stop_session', errorCode(err), `Superspace couldn’t stop it: ${why}`);
    }

    const confirmedExited =
      stopResult === true || (stopResult === undefined && this.driver.live(target)?.phase === 'exited');
    if (confirmedExited) {
      try {
        settleConfirmedStoppedAtomically();
      } catch (err) {
        // Mark as dispatched (with retryable promotion fallback) so observeAll() recovers settlement once SQLite recovers!
        try {
          this.tx(() => {
            this.db.sql.prepare("UPDATE agent_stop_requests SET state = 'dispatched' WHERE session_id = ?").run(target);
          });
        } catch {
          this.pendingStopPromotions.add(target);
        }
        const why = err instanceof Error ? err.message : String(err);
        return this.refuse(caller, 'stop_session', errorCode(err), `Stopped “${this.title(target)}”, but Superspace couldn’t commit settlement yet (${why}); it will retry automatically.`);
      }
      if (wasAlreadyExited) {
        return { text: `“${this.title(target)}” (${target}) has already ended.` };
      }
      oplog('agent-stopped', { session: target, by: caller });
      return { text: `Stopped “${this.title(target)}” (${target}).` };
    }

    // Stop command delivered and worker is shutting down: ensure 'dispatched' state & drain are committed
    // (covers mock drivers that do not invoke onDispatched).
    if (!stopDispatched) {
      promoteDispatchedAndDrain();
    }
    oplog('agent-stop-requested', { session: target, by: caller });
    return { text: `Stop requested for “${this.title(target)}” (${target}); it is shutting down.` };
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
      const callerMode = this.callerModeOf(caller);
      const targetMode = this.targetModeOf(target);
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
      this.onOrchestrationEvent?.({
        sessionId: caller,
        kind: 'message',
        fromSession: caller,
        toSession: target,
        label: `Message to ${this.title(target)}`,
        summary: text,
        stateHint: 'working',
      });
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

  /** True when `(cohortId, key/legacyId)` is already durably registered or blocked by an unavailable legacy null-attempt member. */
  private isCohortAttemptRegisteredOrAmbiguous(cohortId: string, caller: string, key: string, legacyId?: string): boolean {
    if (!this.missions) return false;
    if (this.missions.findCohortChildByAttempt(cohortId, key)) return true;
    if (legacyId && this.missions.findCohortChildByAttempt(cohortId, legacyId)) return true;
    return this.missions.listNullAttemptCohortMembers(cohortId, caller).some((childId) => !this.driver.has(childId));
  }

  /** Parses a strictly valid integer cohortSize in [1, 8]; returns undefined for any malformed value. */
  private static parseValidCohortSize(raw: unknown): number | undefined {
    return typeof raw === 'number' && Number.isInteger(raw) && raw >= 1 && raw <= 8 ? raw : undefined;
  }

  /** Formats an untrusted argument value safely for error text without invoking arbitrary `.toString()`. */
  private static safeArgLabel(raw: unknown): string {
    if (typeof raw === 'string') return oneLine(raw, 60);
    if (typeof raw === 'number' || typeof raw === 'boolean') return String(raw);
    if (raw === null) return 'null';
    if (raw === undefined) return 'undefined';
    if (Array.isArray(raw)) return '[array]';
    return '[object]';
  }

  /** Accounts for a cancelled start_session attempt (even if first in queue or expired during startup) cleanly. */
  private accountCancelledSpawn(caller: string, rawArgs: unknown, key: string, legacyId?: string): void {
    if (!this.missions || !this.driver.has(caller) || this.driver.meta(caller)?.reviewOf) return;
    if (!rawArgs || typeof rawArgs !== 'object' || Array.isArray(rawArgs)) return;
    const args = rawArgs as Record<string, unknown>;
    const cid = typeof args.cohortId === 'string' && /^[\w-]{1,64}$/.test(args.cohortId.trim()) ? args.cohortId.trim() : undefined;
    if (!cid) return;
    // Apply equivalent durable-attempt (both namespaced & legacy) and legacy-cohort ambiguity protection as spawn()!
    if (this.isCohortAttemptRegisteredOrAmbiguous(cid, caller, key, legacyId)) return;
    let owned = this.missions.ownsUnsettledCohort(cid, caller);
    if (!owned) {
      try {
        const desiredCount = Messaging.parseValidCohortSize(args.cohortSize) ?? 1;
        this.missions.sealCohort(cid, caller, desiredCount);
        owned = this.missions.ownsUnsettledCohort(cid, caller);
      } catch {
        // Belongs to another parent or already settled: never touch it.
      }
    }
    if (!owned) return;
    const opKey = `fail:${cid}:${key}`;
    if (!this.runPendingCohortOp({ opKey, kind: 'launch_failed', cohortId: cid, parentSession: caller, attemptKey: key })) {
      try {
        this.tx(() => {
          this.db.sql
            .prepare(
              `INSERT OR REPLACE INTO mission_cohort_pending_ops
               (op_key, kind, cohort_id, parent_session, child_session, attempt_key, summary, created_at)
               VALUES (?, 'launch_failed', ?, ?, NULL, ?, NULL, ?)`,
            )
            .run(opKey, cid, caller, key, Date.now());
        });
      } catch {
        this.pendingCohortRetries.set(opKey, () =>
          this.runPendingCohortOp({ opKey, kind: 'launch_failed', cohortId: cid, parentSession: caller, attemptKey: key }),
        );
      }
    }
  }

  private async spawn(caller: string, key: string, legacyId: string, args: Record<string, unknown>): Promise<ToolAnswer> {
    const done = (id: string) => {
      const m = this.driver.meta(id)!;
      return { text: `Started “${this.title(id)}” (${id}, ${m.backend ?? 'claude'}) in ${m.cwd}. It is working on your brief with the user’s approvals on; you’ll hear when it finishes a turn or needs the user.` };
    };
    const cohortId = typeof args.cohortId === 'string' && /^[\w-]{1,64}$/.test(args.cohortId.trim()) ? args.cohortId.trim() : undefined;
    const explicitWorkId = typeof args.workId === 'string' && args.workId.trim() ? args.workId.trim() : undefined;
    const taskId = typeof args.taskId === 'string' && args.taskId.trim() ? args.taskId.trim() : undefined;
    const linkedWorkId = explicitWorkId ?? taskId;
    const persistPendingCohortOp = (op: {
      opKey: string;
      kind: 'launch_failed' | 'release_child';
      cohortId?: string;
      parentSession: string;
      childSession?: string;
      attemptKey?: string;
      summary?: string;
    }) => {
      try {
        this.tx(() => {
          this.db.sql
            .prepare(
              `INSERT OR REPLACE INTO mission_cohort_pending_ops
               (op_key, kind, cohort_id, parent_session, child_session, attempt_key, summary, created_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
            )
            .run(
              op.opKey,
              op.kind,
              op.cohortId ?? null,
              op.parentSession,
              op.childSession ?? null,
              op.attemptKey ?? null,
              op.summary ?? null,
              Date.now(),
            );
        });
        return true;
      } catch {
        return false;
      }
    };
    const accountCohortFailureAtomically = () => {
      if (!cohortId || !this.missions || !this.missions.ownsUnsettledCohort(cohortId, caller)) return;
      const opKey = `fail:${cohortId}:${key}`;
      if (!this.runPendingCohortOp({ opKey, kind: 'launch_failed', cohortId, parentSession: caller, attemptKey: key })) {
        if (!persistPendingCohortOp({ opKey, kind: 'launch_failed', cohortId, parentSession: caller, attemptKey: key })) {
          this.pendingCohortRetries.set(opKey, () =>
            this.runPendingCohortOp({ opKey, kind: 'launch_failed', cohortId, parentSession: caller, attemptKey: key }),
          );
        }
      }
    };
    const releaseRegisteredChildOnFailure = (childId: string, why: string) => {
      if (!cohortId || !this.missions) return;
      const summary = `Launch failed: ${oneLine(why, 160)}`;
      const opKey = `release:${childId}`;
      if (!this.runPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: childId, summary })) {
        if (!persistPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: childId, summary })) {
          this.pendingCohortRetries.set(opKey, () =>
            this.runPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: childId, summary }),
          );
        }
      }
    };
    const reconcileSpawnedCohort = (childId: string, preBriefWatermark?: number) => {
      if (!cohortId || !this.missions) return;
      let shouldPump = false;
      this.tx(() => {
        this.missions!.registerCohortMember(cohortId, caller, childId, key);
        // Reconcile ONLY when the originating brief was causally read, the worker is no longer actively working,
        // AND a turn completed strictly AFTER any pre-brief watermark!
        const childPhase = this.driver.live(childId)?.phase;
        const turnFinished = childPhase === 'idle' || childPhase === 'exited';
        const briefRead =
          this.driver.delivery(childId, key) === 'read' || this.driver.delivery(childId, legacyId) === 'read';
        const lastTurn = this.driver.lastTurn(childId);
        const seen = this.db.sql.prepare('SELECT turn_at FROM agent_seen WHERE session_id = ?').get(childId) as { turn_at: number | null } | undefined;
        const isCausalTurn = Boolean(lastTurn.at && (!preBriefWatermark || lastTurn.at > preBriefWatermark));
        if (briefRead && turnFinished && isCausalTurn && seen?.turn_at && seen.turn_at >= lastTurn.at! && this.missions!.isInActiveCohort(childId)) {
          const turnSummary = this.resolveWorkerTurnSummary(childId, lastTurn.at, lastTurn.reply);
          const settlement = this.missions!.recordCohortChildSettled(childId, oneLine(turnSummary ?? 'Finished turn.', 400));
          if (settlement.settledAll && settlement.batchedSummary && this.canPersistNoticeFor(caller)) {
            this.enqueueNotice(childId, caller, 'turn', settlement.batchedSummary, {
              maxChars: MAX_BATCHED_SUMMARY_CHARS,
              dedupeKey: `cohort:${cohortId}`,
            });
            if (this.driver.has(caller)) shouldPump = true;
          }
        }
      });
      this.onMissionChange?.();
      if (shouldPump) void this.pump(caller);
    };
    let workReserved = false;
    let workCommitted = false;
    const bindLinkedTask = (childId: string) => {
      if (!this.missions) return;
      const childMeta = this.driver.meta(childId);
      const wtPath = childMeta?.worktree ? childMeta.cwd : undefined;
      if (linkedWorkId) {
        const committed = this.missions.work.commitLaunchReservation(linkedWorkId, key, childId, {
          worktreePath: wtPath,
          cohortId,
          actor: caller,
        });
        if (committed) {
          workCommitted = true;
          this.onMissionChange?.(committed.spaceId);
        }
        return;
      }
      // Zero-ceremony auto-creation: create/link a Work Ledger item ONLY for isolated worktrees
      // or parallel cohort fan-out (>= 2 workers); casual single-thread chats stay unlinked.
      let isParallelCohort = false;
      if (cohortId) {
        const metaRow = this.db.sql
          .prepare('SELECT expected_count FROM mission_cohort_meta WHERE cohort_id = ?')
          .get(cohortId) as { expected_count?: number } | undefined;
        const memberCountRow = this.db.sql
          .prepare('SELECT COUNT(*) AS n FROM mission_cohorts WHERE cohort_id = ?')
          .get(cohortId) as { n?: number } | undefined;
        isParallelCohort = Number(metaRow?.expected_count ?? 0) >= 2 || Number(memberCountRow?.n ?? 0) >= 2;
      }
      if (args.worktree === true || childMeta?.worktree === true || isParallelCohort) {
        const rootId = this.callerRootSession(caller);
        const rootMeta = this.driver.meta(rootId);
        const ensured = this.missions.work.ensureAutoWorkForThread({
          rootSessionId: rootId,
          title: this.title(rootId),
          cwd: rootMeta?.cwd ?? parent.cwd,
          cohortId,
          worktreePath: wtPath,
          childSessionId: childId,
          actor: caller,
        });
        this.onMissionChange?.(ensured.spaceId);
      }
    };
    const refuseStart = (reason: string, text: string, oskar?: string): ToolAnswer => {
      if (workReserved && !workCommitted && linkedWorkId && this.missions) {
        this.missions.work.releaseLaunchReservation(linkedWorkId, key);
        workReserved = false;
      }
      accountCohortFailureAtomically();
      return this.refuse(caller, 'start_session', reason, text, oskar);
    };

    // Strict start_session argument schema enforcement BEFORE either replay or fresh launch paths
    // (additionalProperties: false + typed optionals so malformed keys like permissionMode: "plan" are never silently stripped).
    const rawEarlierPre = this.driver.startedBy(key) ?? this.driver.startedBy(legacyId);
    const earlier = rawEarlierPre && rawEarlierPre.parent === caller && !rawEarlierPre.reviewOf ? rawEarlierPre : undefined;
    const parent = this.driver.meta(caller)!;
    const parentBackend: BackendId = parent.backend ?? 'claude';
    const refuseInvalidStart = (reason: string, text: string): ToolAnswer => {
      if (!earlier && cohortId && this.missions && !this.isCohortAttemptRegisteredOrAmbiguous(cohortId, caller, key, legacyId)) {
        const validCohortSize = Messaging.parseValidCohortSize(args.cohortSize) ?? 1;
        try {
          this.missions.sealCohort(cohortId, caller, validCohortSize);
        } catch {
          // Belongs to another parent or already settled.
        }
        accountCohortFailureAtomically();
      }
      return this.refuse(caller, 'start_session', reason, text);
    };
    const allowedStartKeys = new Set([
      'brief',
      'title',
      'folder',
      'worktree',
      'backend',
      'model',
      'effort',
      'mode',
      'workId',
      'taskId',
      'cohortId',
      'cohortSize',
    ]);
    for (const k of Object.keys(args)) {
      if (!allowedStartKeys.has(k)) {
        return refuseInvalidStart('bad arg', `Unexpected argument for start_session: ${k}.`);
      }
    }
    if (args.cohortId !== undefined && (typeof args.cohortId !== 'string' || !/^[\w-]{1,64}$/.test(args.cohortId.trim()))) {
      return refuseInvalidStart('bad arg', 'cohortId must be a 1–64 character alphanumeric/underscore/hyphen string.');
    }
    if (args.cohortSize !== undefined && (typeof args.cohortSize !== 'number' || !Number.isInteger(args.cohortSize) || args.cohortSize < 1 || args.cohortSize > 8)) {
      return refuseInvalidStart('bad arg', 'cohortSize must be an integer between 1 and 8.');
    }
    if (args.title !== undefined && typeof args.title !== 'string') {
      return refuseInvalidStart('bad arg', 'title must be a string.');
    }
    if (args.folder !== undefined && typeof args.folder !== 'string') {
      return refuseInvalidStart('bad arg', 'folder must be a string.');
    }
    if (args.worktree !== undefined && typeof args.worktree !== 'boolean') {
      return refuseInvalidStart('bad arg', 'worktree must be a boolean.');
    }
    if (args.workId !== undefined && typeof args.workId !== 'string') {
      return refuseInvalidStart('bad arg', 'workId must be a string.');
    }
    if (args.taskId !== undefined && typeof args.taskId !== 'string') {
      return refuseInvalidStart('bad arg', 'taskId must be a string.');
    }
    if (explicitWorkId && taskId && explicitWorkId !== taskId) {
      return refuseInvalidStart('bad arg', 'Provide either workId or taskId (or matching values), not conflicting IDs.');
    }
    if (args.effort !== undefined && (typeof args.effort !== 'string' || !EFFORTS.includes(args.effort as Effort))) {
      return refuseInvalidStart('bad arg', `Unknown effort “${Messaging.safeArgLabel(args.effort)}”. Choose one of: ${EFFORTS.join(', ')}.`);
    }
    let targetBackend: BackendId = parentBackend;
    if (args.backend !== undefined) {
      if (typeof args.backend !== 'string' || !BACKENDS.includes(args.backend as BackendId)) {
        return refuseInvalidStart('backend', `Unknown backend “${Messaging.safeArgLabel(args.backend)}”. Choose one of: ${BACKENDS.join(', ')}.`);
      }
      targetBackend = args.backend as BackendId;
    }
    if (args.model !== undefined) {
      if (typeof args.model !== 'string' || !sanitizeModelId(args.model, targetBackend)) {
        return refuseInvalidStart('model', `Unknown or invalid model “${Messaging.safeArgLabel(args.model)}” for backend ${targetBackend}.`);
      }
    }
    if (args.mode !== undefined) {
      if (typeof args.mode !== 'string' || !(PERMISSION_MODES as readonly string[]).includes(args.mode)) {
        return refuseInvalidStart('mode', `Unknown mode “${Messaging.safeArgLabel(args.mode)}”. Choose one of: ${PERMISSION_MODES.join(', ')}.`);
      }
    }
    if (typeof args.brief !== 'string' || !args.brief.trim()) {
      return refuseInvalidStart('empty', 'The brief is empty.');
    }
    if (args.brief.length > this.limits.textChars) {
      return refuseInvalidStart('too long', `The brief is longer than ${this.limits.textChars.toLocaleString('en')} characters.`);
    }
    const brief = args.brief;

    // Started already (this call replayed, including legacy pre-namespaced clientId): verify exact caller ownership!
    if (earlier) {
      const releaseReplayReservation = () => {
        if (linkedWorkId && this.missions) {
          this.missions.work.releaseLaunchReservation(linkedWorkId, key);
        }
      };
      if (this.hasPendingStop(earlier.id) || this.wasStoppedByParent(earlier.id)) {
        releaseReplayReservation();
        // If a stop is still PENDING (not yet confirmed) and the child is in an active cohort without a delivered brief,
        // persist a deferred release_child op so if the pending stop later rolls back pre-write, the cohort is never stranded!
        if (this.hasPendingStop(earlier.id) && cohortId && this.missions) {
          const delivK = this.driver.delivery(earlier.id, key);
          const delivL = this.driver.delivery(earlier.id, legacyId);
          if (delivK !== 'read' && delivK !== 'unread' && delivL !== 'read' && delivL !== 'unread') {
            try {
              this.missions.registerCohortMember(cohortId, caller, earlier.id, key);
            } catch {
              // Already settled or owned elsewhere.
            }
            const opKey = `release:${earlier.id}`;
            const summary = 'Replay refused while stop pending';
            if (!persistPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: earlier.id, summary })) {
              this.pendingCohortRetries.set(opKey, () =>
                this.runPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: earlier.id, summary }),
              );
            }
          }
        }
        return this.refuse(
          caller,
          'start_session',
          'stopped',
          `“${this.title(earlier.id)}” (${earlier.id}) was stopped by its parent; not replaying its initial brief.`,
        );
      }
      if (cohortId && this.missions) {
        // Require exact confirmed membership & ownership before brief delivery or task binding (never swallow 409!).
        const alreadyMember = this.db.sql
          .prepare('SELECT parent_session FROM mission_cohorts WHERE cohort_id = ? AND child_session = ?')
          .get(cohortId, earlier.id) as { parent_session: string } | undefined;
        if (alreadyMember && alreadyMember.parent_session !== caller) {
          releaseReplayReservation();
          return this.refuse(caller, 'start_session', 'cohort-owner', `Cohort ${cohortId} belongs to another parent session.`);
        }
        if (!alreadyMember) {
          const validReplaySize = Messaging.parseValidCohortSize(args.cohortSize);
          if (validReplaySize !== undefined) {
            try {
              this.missions.sealCohort(cohortId, caller, validReplaySize);
            } catch (err) {
              releaseReplayReservation();
              const why = err instanceof Error ? err.message : String(err);
              return this.refuse(caller, 'start_session', errorCode(err), `Superspace couldn’t seal cohort “${cohortId}”: ${why}`);
            }
          }
        }
        try {
          this.missions.registerCohortMember(cohortId, caller, earlier.id, key);
        } catch (err) {
          releaseReplayReservation();
          const why = err instanceof Error ? err.message : String(err);
          return this.refuse(caller, 'start_session', errorCode(err), `Superspace couldn’t confirm cohort membership for “${this.title(earlier.id)}”: ${why}`);
        }
      }
      const replayBrief = brief;
      const preBriefWatermark = this.driver.lastTurn(earlier.id).at;
      const delivKey = this.driver.delivery(earlier.id, key);
      const delivLeg = this.driver.delivery(earlier.id, legacyId);
      // Explicit handling when the initial brief was lost before reaching the child: release reservation cleanly!
      if (delivKey === 'lost' || delivLeg === 'lost') {
        releaseReplayReservation();
        releaseRegisteredChildOnFailure(earlier.id, 'Initial brief was lost before delivery');
        return this.refuse(
          caller,
          'start_session',
          'lost',
          `“${this.title(earlier.id)}” (${earlier.id}) ended before reading its initial brief.`,
        );
      }
      // If an unrelated pre-brief turn existed while the originating brief was still unknown/unread,
      // record its watermark BEFORE delivery so observe() can never mistake that earlier reply for brief completion!
      if (preBriefWatermark && (delivKey === 'unknown' || delivKey === 'unread') && (delivLeg === 'unknown' || delivLeg === 'unread')) {
        try {
          this.tx(() => {
            this.db.sql
              .prepare(
                `INSERT INTO agent_seen (session_id, turn_at, needs) VALUES (?, ?, NULL)
                 ON CONFLICT(session_id) DO UPDATE SET turn_at = MAX(COALESCE(turn_at, 0), excluded.turn_at)`,
              )
              .run(earlier.id, preBriefWatermark);
          });
        } catch {
          // Non-fatal.
        }
      }
      // If the initial brief has never been delivered (`unknown` for both keys), deliver it idempotently
      // even if an unrelated pre-brief turn existed — ONLY if the originating call is still waiting and
      // (when in a cohort) membership is still unsettled!
      let deliveredPreBriefWatermark: number | undefined;
      if (replayBrief.trim() && delivKey === 'unknown' && delivLeg === 'unknown') {
        deliveredPreBriefWatermark = preBriefWatermark;
        if (!this.driver.toolCallWaiting(caller, legacyId)) {
          releaseReplayReservation();
          releaseRegisteredChildOnFailure(earlier.id, 'Cancelled before initial brief delivery');
          return { text: 'Stopped.', error: true };
        }
        if (cohortId && this.missions && this.missions.isInActiveCohort(earlier.id)?.cohortId !== cohortId) {
          releaseReplayReservation();
          return this.refuse(
            caller,
            'start_session',
            'cohort-settled',
            `Cohort “${cohortId}” has already settled for “${this.title(earlier.id)}”; not delivering a stale brief.`,
          );
        }
        const callerMode = this.callerModeOf(caller);
        const childMode = this.targetModeOf(earlier.id);
        const requestedReplayMode: PermissionMode | undefined =
          typeof args.mode === 'string' ? (args.mode as PermissionMode) : undefined;
        const maxReplayRank = requestedReplayMode
          ? Math.min(permissionModeRank(callerMode), permissionModeRank(requestedReplayMode))
          : permissionModeRank(callerMode);
        if (permissionModeRank(childMode) > maxReplayRank) {
          releaseReplayReservation();
          releaseRegisteredChildOnFailure(
            earlier.id,
            `Child mode (${childMode}) exceeds allowed ceiling (${requestedReplayMode ?? callerMode})`,
          );
          return this.refuse(
            caller,
            'start_session',
            'privilege',
            `You cannot deliver the initial brief to “${this.title(earlier.id)}” because it runs with broader permissions (${childMode}) than allowed (${requestedReplayMode ?? callerMode}).`,
          );
        }
        const replayEnvelope: Envelope = { kind: 'message', from: caller, title: this.title(caller), body: replayBrief };
        // Seed agent_seen with any pre-brief turn watermark so an unrelated earlier turn can never settle this cohort!
        const preBriefTurnAt = this.driver.lastTurn(earlier.id).at;
        if (preBriefTurnAt) {
          try {
            this.tx(() => {
              this.db.sql
                .prepare(
                  `INSERT INTO agent_seen (session_id, turn_at, needs) VALUES (?, ?, NULL)
                   ON CONFLICT(session_id) DO UPDATE SET turn_at = MAX(COALESCE(turn_at, 0), excluded.turn_at)`,
                )
                .run(earlier.id, preBriefTurnAt);
            });
          } catch {
            // Non-fatal; unread-delivery guard in observe() also blocks pre-brief settlement.
          }
        }
        this.pendingInitialBriefs.add(earlier.id);
        try {
          await this.driver.send(earlier.id, wrapAll([replayEnvelope]), `session ${caller}`, key, undefined, {
            assertTargetMode: (liveTargetMode) => {
              if (this.hasPendingStop(earlier.id) || this.wasStoppedByParent(earlier.id)) {
                throw new DriveError(409, 'Child session was stopped before initial brief delivery');
              }
              if (cohortId && this.missions && this.missions.isInActiveCohort(earlier.id)?.cohortId !== cohortId) {
                throw new DriveError(409, 'Cohort settled before initial brief delivery');
              }
              const latestCaller = this.callerModeOf(caller);
              const ceiling = requestedReplayMode
                ? Math.min(permissionModeRank(latestCaller), permissionModeRank(requestedReplayMode))
                : permissionModeRank(latestCaller);
              const targetRank = Math.max(permissionModeRank(liveTargetMode), permissionModeRank(this.targetModeOf(earlier.id)));
              if (!this.driver.has(caller) || this.driver.meta(caller)?.reviewOf || targetRank > ceiling) {
                throw new DriveError(403, 'Child permission mode exceeds allowed ceiling before brief delivery');
              }
            },
            assertBeforeWrite: () => {
              if (!this.driver.toolCallWaiting(caller, legacyId)) {
                throw new DriveError(409, 'Tool call is no longer waiting.');
              }
              if (this.hasPendingStop(earlier.id) || this.wasStoppedByParent(earlier.id)) {
                throw new DriveError(409, 'Child session was stopped before initial brief delivery');
              }
              if (cohortId && this.missions && this.missions.isInActiveCohort(earlier.id)?.cohortId !== cohortId) {
                throw new DriveError(409, 'Cohort settled before initial brief delivery');
              }
              if (!this.driver.has(caller) || this.driver.meta(caller)?.reviewOf) {
                throw new DriveError(403, 'Caller session is no longer authorized');
              }
              const latestCaller = this.callerModeOf(caller);
              const ceiling = requestedReplayMode
                ? Math.min(permissionModeRank(latestCaller), permissionModeRank(requestedReplayMode))
                : permissionModeRank(latestCaller);
              if (permissionModeRank(this.targetModeOf(earlier.id)) > ceiling) {
                throw new DriveError(403, 'Child permission mode exceeds allowed ceiling before brief delivery');
              }
            },
          });
        } catch (err) {
          const why = err instanceof Error ? err.message : String(err);
          const uncertainPostWrite = err instanceof DriveError && err.beforeWrite === false;
          if (uncertainPostWrite) {
            // Post-write socket reset/timeout: worker may already be running this brief — commit ownership
            // instead of releasing the reservation, and enqueue durable CID-pinned retry!
            try {
              bindLinkedTask(earlier.id);
            } catch {
              // Non-fatal.
            }
            try {
              this.tx(() => {
                this.db.sql
                  .prepare(
                    `INSERT OR IGNORE INTO agent_mail
                     (id, from_session, to_session, kind, event, title, body, at, state, cid, sent_at, dedupe_key)
                     VALUES (?, ?, ?, 'message', NULL, ?, ?, ?, 'queued', ?, ?, ?)`,
                  )
                  .run(`brief:${earlier.id}`, caller, earlier.id, this.title(caller), replayBrief, Date.now(), key, Date.now(), `brief-cid:${key}`);
              });
            } catch {
              // Non-fatal.
            }
          } else if (this.hasPendingStop(earlier.id)) {
            releaseReplayReservation();
            // Persist deferred release op: runPendingCohortOp defers while stop is pending, and drains automatically if stop rolls back!
            if (cohortId && this.missions) {
              const summary = `Launch failed: ${oneLine(why, 160)}`;
              const opKey = `release:${earlier.id}`;
              if (!persistPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: earlier.id, summary })) {
                this.pendingCohortRetries.set(opKey, () =>
                  this.runPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: earlier.id, summary }),
                );
              }
            }
          } else {
            releaseReplayReservation();
            releaseRegisteredChildOnFailure(earlier.id, why);
          }
          return this.refuse(caller, 'start_session', errorCode(err), `Superspace couldn’t deliver the initial brief to “${this.title(earlier.id)}”: ${why}`);
        } finally {
          this.pendingInitialBriefs.delete(earlier.id);
        }
        this.observe(earlier.id);
      }
      try {
        // Always pass preBriefWatermark (even when delivery already reported 'read') so an earlier unrelated turn
        // can NEVER settle the cohort while the child is still working on its brief!
        reconcileSpawnedCohort(earlier.id, deliveredPreBriefWatermark ?? preBriefWatermark);
      } catch {
        // Non-fatal on idempotent replay.
      }
      try {
        bindLinkedTask(earlier.id);
      } catch {
        // Non-fatal on idempotent replay.
      }
      return done(earlier.id);
    }

    // Durable attempt deduplication across restarts: even if a previously registered child is no longer loaded
    // in the driver, NEVER launch a second worker for the same (cohortId, attemptKey), and refuse ambiguous
    // replay into a migrated cohort that has unavailable null-attempt_key legacy members.
    if (cohortId && this.missions) {
      const durableMember =
        this.missions.findCohortChildByAttempt(cohortId, key) ??
        this.missions.findCohortChildByAttempt(cohortId, legacyId);
      if (durableMember) {
        if (durableMember.parentSession !== caller) {
          return this.refuse(caller, 'start_session', 'cohort-owner', `Cohort ${cohortId} belongs to another parent session.`);
        }
        const existingMeta = this.driver.meta(durableMember.childSession);
        if (existingMeta && existingMeta.parent === caller && !existingMeta.reviewOf) {
          return done(durableMember.childSession);
        }
        return this.refuse(
          caller,
          'start_session',
          'duplicate-attempt',
          `This start_session attempt already registered child session ${durableMember.childSession} in cohort “${cohortId}”.`,
        );
      }
      const nullAttemptMembers = this.missions.listNullAttemptCohortMembers(cohortId, caller);
      const unavailableLegacy = nullAttemptMembers.find((cid) => !this.driver.has(cid));
      if (unavailableLegacy) {
        return this.refuse(
          caller,
          'start_session',
          'legacy-cohort-ambiguous',
          `Cannot safely launch into legacy cohort “${cohortId}” while migrated member ${unavailableLegacy} is unavailable.`,
        );
      }
    }

    // Establish and validate cohort ownership BEFORE pre-launch validations so even a refused first member
    // is accounted for cleanly in `failed_count` and never strands surviving siblings.
    if (cohortId && this.missions) {
      const rawSize = args.cohortSize;
      const validCohortSize =
        typeof rawSize === 'number' && Number.isInteger(rawSize) && rawSize >= 1 && rawSize <= 8 ? rawSize : 1;
      try {
        this.missions.sealCohort(cohortId, caller, validCohortSize);
      } catch (err) {
        const why = err instanceof Error ? err.message : String(err);
        return this.refuse(caller, 'start_session', 'cohort-owner', why);
      }
    }
    if (this.depthOf(caller) + 1 > this.limits.depth)
      return refuseStart(
        'depth',
        `Sessions started by sessions may go only ${this.limits.depth} deep, and a new one here would be deeper. Do the work yourself, or ask the user.`,
        `Superspace didn’t let it start a session: that would be more than ${this.limits.depth} levels of sessions starting sessions.`,
      );
    let cwd = parent.cwd;
    if (typeof args.folder === 'string' && args.folder.trim()) {
      const want = args.folder.trim();
      const real = existsSync(want) && statSync(want).isDirectory() ? realpathSync(want) : undefined;
      if (!real || !this.folders().has(real)) return refuseStart('folder', `A new session can work only in a folder the user already works in with Superspace (yours is ${parent.cwd}).`);
      cwd = real;
    }
    const now = Date.now();
    const ids = this.driver.ids();
    const mine = ids.filter((id) => this.driver.meta(id)!.parent === caller && now - this.driver.meta(id)!.createdAt < HOUR);
    if (mine.length >= this.limits.spawnsPerHour)
      return refuseStart(
        'spawn rate',
        `You have started ${mine.length} sessions in the last hour, Superspace’s limit. Ask the user if more are needed.`,
        `Superspace didn’t let it start another session: ${mine.length} in an hour is the limit.`,
      );
    const running = ids.filter((id) => this.driver.meta(id)!.parent && this.driver.live(id)?.phase !== 'exited');
    if (running.length >= this.limits.runningSpawned)
      return refuseStart(
        'running',
        `${running.length} sessions started by agents are running, Superspace’s limit. Wait for one to end, or ask the user.`,
        `Superspace didn’t let it start a session: ${running.length} sessions started by agents are already running.`,
      );
    if (args.worktree === true && !inGitRepo(cwd)) return refuseStart('not git', `${cwd} is not in a git repository, so the new session can’t have a worktree of it.`);
    const sameBackend = targetBackend === parentBackend;
    // Never inherit a Claude model alias onto Codex (or vice versa).
    const explicitModel = sanitizeModelId(args.model, targetBackend);
    const model = explicitModel ?? (sameBackend ? sanitizeModelId(parent.settings?.model, targetBackend) : undefined);
    const effort = EFFORTS.includes(args.effort as Effort) ? (args.effort as Effort) : parent.settings?.effort;
    const title = typeof args.title === 'string' && args.title.trim() ? oneLine(args.title, 80) : oneLine(brief.split('\n')[0], 60);
    const callerMode = this.callerModeOf(caller);
    let targetMode: PermissionMode = callerMode;
    if (args.mode !== undefined) {
      if (typeof args.mode !== 'string' || !(PERMISSION_MODES as readonly string[]).includes(args.mode)) {
        return refuseStart(
          'mode',
          `Unknown mode “${String(args.mode)}”. Choose one of: ${PERMISSION_MODES.join(', ')}.`,
        );
      }
      const requestedMode = args.mode as PermissionMode;
      if (permissionModeRank(requestedMode) > permissionModeRank(callerMode)) {
        return refuseStart(
          'privilege',
          `You cannot start a session with broader permissions (${requestedMode}) than yours (${callerMode}).`,
          `Superspace blocked starting a ${requestedMode} child session: this session runs in ${callerMode} mode.`,
        );
      }
      targetMode = requestedMode;
    }
    // Acquire durable pre-launch atomic reservation BEFORE `driver.start()` creates a worktree or runner,
    // preventing two concurrent workers from ever claiming the same work item.
    if (linkedWorkId && this.missions) {
      try {
        this.missions.work.reserveForLaunch(linkedWorkId, key, {
          callerThread: this.missions.work.resolveThreadId(caller),
        });
        workReserved = true;
      } catch (err) {
        const why = err instanceof Error ? err.message : String(err);
        return refuseStart(errorCode(err), why);
      }
    }
    const envelope: Envelope = { kind: 'message', from: caller, title: this.title(caller), body: brief };
    let registeredChildId: string | undefined;
    let freshPreBriefWatermark: number | undefined;
    let cohortMemberRegistered = false;
    const assertSpawnStillAuthorized = () => {
      if (!this.driver.has(caller) || this.driver.meta(caller)?.reviewOf) {
        throw new DriveError(403, 'Caller session is no longer authorized to start child sessions.');
      }
      if (!this.driver.toolCallWaiting(caller, legacyId)) {
        throw new DriveError(409, 'Tool call is no longer waiting.');
      }
      if (registeredChildId && (this.hasPendingStop(registeredChildId) || this.wasStoppedByParent(registeredChildId))) {
        throw new DriveError(409, 'Child session was stopped before initial brief delivery.');
      }
      if (registeredChildId && cohortMemberRegistered && cohortId && this.missions && this.missions.isInActiveCohort(registeredChildId)?.cohortId !== cohortId) {
        throw new DriveError(409, 'Cohort settled before initial brief delivery.');
      }
      const latestCallerMode = this.callerModeOf(caller);
      const maxAllowedRank = Math.min(permissionModeRank(latestCallerMode), permissionModeRank(targetMode));
      const effectiveChildMode =
        registeredChildId && permissionModeRank(this.targetModeOf(registeredChildId)) > permissionModeRank(targetMode)
          ? this.targetModeOf(registeredChildId)
          : targetMode;
      if (permissionModeRank(effectiveChildMode) > maxAllowedRank) {
        throw new DriveError(
          403,
          `You cannot start a session with broader permissions (${effectiveChildMode}) than allowed (${permissionModeRank(latestCallerMode) < permissionModeRank(targetMode) ? latestCallerMode : targetMode}).`,
        );
      }
    };
    const assertSpawnTargetMode = (liveTargetMode: PermissionMode) => {
      const latestCallerMode = this.callerModeOf(caller);
      const maxAllowedRank = Math.min(permissionModeRank(latestCallerMode), permissionModeRank(targetMode));
      const childRank = Math.max(
        permissionModeRank(liveTargetMode),
        registeredChildId ? permissionModeRank(this.targetModeOf(registeredChildId)) : 0,
      );
      if (!this.driver.has(caller) || this.driver.meta(caller)?.reviewOf || childRank > maxAllowedRank) {
        throw new DriveError(
          403,
          `You cannot deliver the initial brief to a session with broader permissions (${liveTargetMode}) than allowed (${permissionModeRank(latestCallerMode) < permissionModeRank(targetMode) ? latestCallerMode : targetMode}).`,
        );
      }
    };
    let id: string;
    try {
      id = await this.driver.start({
        cwd,
        backend: targetBackend,
        prompt: wrapAll([envelope]),
        title,
        // Monotone privilege ceiling: inherits caller's effective mode or an explicit strictly-narrower downgrade.
        settings: { permissionMode: targetMode, ...(model ? { model } : {}), ...(effort ? { effort } : {}) },
        worktree: args.worktree === true,
        profile: sameBackend && backendSupportsNamedProfiles(targetBackend) ? parent.profile : undefined,
        clientId: key,
        parent: caller,
        by: `session ${caller}`,
        assertBeforeWrite: assertSpawnStillAuthorized,
        assertTargetMode: assertSpawnTargetMode,
        onRegistered: (childId) => {
          registeredChildId = childId;
          this.pendingInitialBriefs.add(childId);
          // Seed agent_seen with any pre-brief turn watermark so an unrelated pre-brief turn can never settle this cohort!
          const preBriefTurnAt = this.driver.lastTurn(childId).at;
          freshPreBriefWatermark = preBriefTurnAt;
          if (preBriefTurnAt) {
            try {
              this.tx(() => {
                this.db.sql
                  .prepare(
                    `INSERT INTO agent_seen (session_id, turn_at, needs) VALUES (?, ?, NULL)
                     ON CONFLICT(session_id) DO UPDATE SET turn_at = MAX(COALESCE(turn_at, 0), excluded.turn_at)`,
                  )
                  .run(childId, preBriefTurnAt);
              });
            } catch {
              // Non-fatal; unread-delivery guard in observe() also blocks pre-brief settlement.
            }
          }
          if (cohortId && this.missions) {
            this.missions.registerCohortMember(cohortId, caller, childId, key);
            cohortMemberRegistered = true;
            this.onMissionChange?.();
          }
        },
      });
    } catch (err) {
      if (registeredChildId) this.pendingInitialBriefs.delete(registeredChildId);
      const why = err instanceof Error ? err.message : String(err);
      const uncertainPostWrite = err instanceof DriveError && err.beforeWrite === false;
      const childMayBeRunning = Boolean(
        registeredChildId &&
          (uncertainPostWrite ||
            (this.driver.has(registeredChildId) && this.driver.live(registeredChildId)?.phase === 'working')),
      );
      if (childMayBeRunning && registeredChildId) {
        // Child session was materialized and may already be running: commit the reservation to it
        // instead of releasing (releasing would allow a second worker to double-claim the work item!).
        try {
          bindLinkedTask(registeredChildId);
        } catch (bindErr) {
          oplog('agent-task-bind-failed', { session: registeredChildId, taskId: linkedWorkId, error: errorCode(bindErr) });
        }
      } else if (workReserved && !workCommitted && linkedWorkId && this.missions) {
        this.missions.work.releaseLaunchReservation(linkedWorkId, key);
        workReserved = false;
      }
      if (cohortMemberRegistered && registeredChildId) {
        if (uncertainPostWrite) {
          // Uncertain post-write reset/timeout: enqueue durable CID-pinned brief retry (deduplicated by `cid = key`)
          // so reconcileDelivered resolves confirmed writes and pump() wakes idle workers without stranding the cohort!
          const retryChildId = registeredChildId;
          try {
            this.tx(() => {
              this.db.sql
                .prepare(
                  `INSERT OR IGNORE INTO agent_mail
                   (id, from_session, to_session, kind, event, title, body, at, state, cid, sent_at, dedupe_key)
                   VALUES (?, ?, ?, 'message', NULL, ?, ?, ?, 'queued', ?, ?, ?)`,
                )
                .run(`brief:${retryChildId}`, caller, retryChildId, this.title(caller), brief, Date.now(), key, Date.now(), `brief-cid:${key}`);
            });
          } catch {
            // Non-fatal.
          }
        } else if (this.hasPendingStop(registeredChildId)) {
          // Pending stop owns settlement; persist deferred release op in case the pending stop later rolls back!
          if (cohortId && this.missions) {
            const summary = `Launch failed: ${oneLine(why, 160)}`;
            const opKey = `release:${registeredChildId}`;
            if (!persistPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: registeredChildId, summary })) {
              this.pendingCohortRetries.set(opKey, () =>
                this.runPendingCohortOp({ opKey, kind: 'release_child', cohortId, parentSession: caller, childSession: registeredChildId, summary }),
              );
            }
          }
        } else {
          // Child was registered in the cohort before initial prompt delivery threw:
          // release it cleanly so the cohort is never stranded behind an unstarted idle worker.
          releaseRegisteredChildOnFailure(registeredChildId, why);
        }
      } else {
        accountCohortFailureAtomically();
      }
      // Not logged in, say: something only Oskar can fix.
      return this.refuse(
        caller,
        'start_session',
        err instanceof DriveError ? `status ${err.status}` : errorCode(err),
        `Superspace couldn’t start it: ${why}`,
        err instanceof DriveError && err.status === 412 ? `Superspace couldn’t start the session it asked for: ${why}` : undefined,
      );
    } finally {
      if (registeredChildId) this.pendingInitialBriefs.delete(registeredChildId);
    }

    // Session launched & initial brief delivered cleanly; reconcile cohort membership & optional task link
    // separately so a transient task-binding error never falsely marks a working child as launch-failed!
    try {
      reconcileSpawnedCohort(id, freshPreBriefWatermark);
    } catch (err) {
      oplog('agent-cohort-reconcile-failed', { session: id, error: errorCode(err) });
    }
    try {
      bindLinkedTask(id);
    } catch (err) {
      oplog('agent-task-bind-failed', { session: id, taskId: linkedWorkId, error: errorCode(err) });
    } finally {
      if (workReserved && !workCommitted && linkedWorkId && this.missions) {
        this.missions.work.releaseLaunchReservation(linkedWorkId, key);
        workReserved = false;
      }
    }
    this.observe(id);
    this.onOrchestrationEvent?.({
      sessionId: caller,
      kind: 'spawn',
      fromSession: caller,
      toSession: id,
      label: cohortId ? `Spawned worker (${targetBackend})` : `Delegated to ${targetBackend}`,
      summary: brief,
      stateHint: 'working',
    });
    oplog('agent-started', { session: id, parent: caller, backend: targetBackend, ...(cohortId ? { cohortId } : {}), ...(linkedWorkId ? { workId: linkedWorkId, taskId: linkedWorkId } : {}) });
    return done(id);
  }

  /** Executes a durable or retried cohort failure/release operation atomically inside one SQLite tx. */
  private runPendingCohortOp(op: {
    opKey: string;
    kind: 'launch_failed' | 'release_child';
    cohortId?: string;
    parentSession: string;
    childSession?: string;
    attemptKey?: string;
    summary?: string;
  }): boolean {
    if (!this.missions) return true;
    // Pending stops retain settlement ownership: defer release_child ops until the stop either confirms or rolls back!
    if (op.kind === 'release_child' && op.childSession && this.hasPendingStop(op.childSession)) {
      return false;
    }
    let shouldPump = false;
    let changed = false;
    try {
      this.tx(() => {
        if (op.kind === 'launch_failed' && op.cohortId) {
          if (this.missions!.ownsUnsettledCohort(op.cohortId, op.parentSession)) {
            const settlement = this.missions!.recordCohortLaunchFailed(op.cohortId, op.parentSession, op.attemptKey);
            if (settlement.cohort) changed = true;
            const aboutChild = settlement.cohort?.members[settlement.cohort.members.length - 1]?.childSession;
            if (settlement.settledAll && settlement.batchedSummary && aboutChild && this.canPersistNoticeFor(op.parentSession)) {
              this.enqueueNotice(aboutChild, op.parentSession, 'turn', settlement.batchedSummary, {
                maxChars: MAX_BATCHED_SUMMARY_CHARS,
                dedupeKey: `cohort:${op.cohortId}`,
              });
              if (this.driver.has(op.parentSession)) shouldPump = true;
            }
          }
        } else if (op.kind === 'release_child' && op.childSession) {
          const released = this.missions!.releaseCohortOnBlocker(op.childSession, op.summary ?? 'Launch failed');
          if (released) {
            changed = true;
            if (released.settledAll && released.batchedSummary && this.canPersistNoticeFor(op.parentSession)) {
              this.enqueueNotice(op.childSession, op.parentSession, 'turn', released.batchedSummary, {
                maxChars: MAX_BATCHED_SUMMARY_CHARS,
                dedupeKey: `cohort:${released.cohortId}`,
              });
              if (this.driver.has(op.parentSession)) shouldPump = true;
            }
          } else if (op.cohortId && this.missions!.ownsUnsettledCohort(op.cohortId, op.parentSession)) {
            // Only fall back to failed-slot accounting if NO membership row exists for (cohortId, childSession)
            // so an already-settled member is never double-counted as an additional failed launch!
            const hasMember = this.db.sql
              .prepare('SELECT 1 AS ok FROM mission_cohorts WHERE cohort_id = ? AND child_session = ?')
              .get(op.cohortId, op.childSession) as { ok?: number } | undefined;
            if (hasMember?.ok !== 1) {
              const settlement = this.missions!.recordCohortLaunchFailed(
                op.cohortId,
                op.parentSession,
                op.attemptKey ?? `release:${op.childSession}`,
              );
              if (settlement.cohort) changed = true;
              const aboutChild = settlement.cohort?.members[settlement.cohort.members.length - 1]?.childSession;
              if (settlement.settledAll && settlement.batchedSummary && aboutChild && this.canPersistNoticeFor(op.parentSession)) {
                this.enqueueNotice(aboutChild, op.parentSession, 'turn', settlement.batchedSummary, {
                  maxChars: MAX_BATCHED_SUMMARY_CHARS,
                  dedupeKey: `cohort:${op.cohortId}`,
                });
                if (this.driver.has(op.parentSession)) shouldPump = true;
              }
            }
          }
        }
        this.db.sql.prepare('DELETE FROM mission_cohort_pending_ops WHERE op_key = ?').run(op.opKey);
      });
    } catch {
      return false;
    }
    if (changed) this.onMissionChange?.();
    if (shouldPump) void this.pump(op.parentSession);
    return true;
  }

  // ---- Turns, notices and delivery ------------------------------------------------------

  private observeAll(): void {
    if (!this.started || this.closed) return;
    // Drain durable SQLite pending cohort ops first (survives restarts across transient DB errors).
    try {
      const pendingRows = this.db.sql
        .prepare('SELECT op_key, kind, cohort_id, parent_session, child_session, attempt_key, summary FROM mission_cohort_pending_ops ORDER BY created_at ASC')
        .all() as Array<{
          op_key: string;
          kind: 'launch_failed' | 'release_child';
          cohort_id: string | null;
          parent_session: string;
          child_session: string | null;
          attempt_key: string | null;
          summary: string | null;
        }>;
      for (const r of pendingRows) {
        this.runPendingCohortOp({
          opKey: r.op_key,
          kind: r.kind,
          cohortId: r.cohort_id ?? undefined,
          parentSession: r.parent_session,
          childSession: r.child_session ?? undefined,
          attemptKey: r.attempt_key ?? undefined,
          summary: r.summary ?? undefined,
        });
      }
    } catch {
      // Retry next tick.
    }
    if (this.needsStartupStopCleanup) {
      try {
        const staleRows = this.db.sql
          .prepare("SELECT session_id, parent_session, state, runner_pid, call_key FROM agent_stop_requests WHERE state IN ('preparing', 'dispatching')")
          .all() as Array<{ session_id: string; parent_session: string; state: string; runner_pid: number | null; call_key: string | null }>;
        const toRecover = staleRows.filter((r) => !this.stopLocks.has(r.session_id) && !this.pendingStopPromotions.has(r.session_id));
        let keptUnavailable = false;
        const toReissueStop: Array<{ sid: string; parentSession: string; runnerPid: number | null; stopCallKey: string | null }> = [];
        if (toRecover.length > 0) {
          this.tx(() => {
            for (const { session_id: sid, parent_session: parentSession, state, runner_pid: runnerPid, call_key: stopCallKey } of toRecover) {
              if (state === 'dispatching' || this.driver.live(sid)?.phase === 'exited') {
                this.db.sql.prepare("UPDATE agent_stop_requests SET state = 'dispatched' WHERE session_id = ? AND state IN ('preparing', 'dispatching')").run(sid);
                this.db.sql.prepare('UPDATE goals SET allow_exited_resume = 0 WHERE session_id = ? AND allow_exited_resume = 1').run(sid);
                if (this.driver.live(sid)?.phase === 'exited') {
                  this.recordStoppedSessionTx(sid);
                  this.stoppedByParent.add(sid);
                } else if (this.driver.has(sid)) {
                  toReissueStop.push({ sid, parentSession, runnerPid, stopCallKey });
                }
              } else if (this.driver.unavailable(sid)) {
                keptUnavailable = true;
              } else {
                this.db.sql.prepare("DELETE FROM agent_stop_requests WHERE session_id = ? AND state = 'preparing'").run(sid);
              }
            }
          });
        }
        if (toRecover.length === staleRows.length && !keptUnavailable) this.needsStartupStopCleanup = false;
        for (const item of toReissueStop) {
          this.reissueAuthorizedRecoveryStop(item.sid, item.parentSession, item.runnerPid, item.stopCallKey);
        }
      } catch {
        // Retry next tick.
      }
    }
    if (this.pendingStopPromotions.size > 0) {
      for (const sid of [...this.pendingStopPromotions]) {
        const promoPump = new Set<string>();
        try {
          this.tx(() => {
            this.db.sql.prepare("UPDATE agent_stop_requests SET state = 'dispatched' WHERE session_id = ?").run(sid);
            this.drainQueuedMessagesForStopped(sid, 'stopped by parent', promoPump);
            this.db.sql.prepare("UPDATE agent_mail SET cid = NULL, sent_at = NULL WHERE to_session = ? AND state = 'queued'").run(sid);
          });
          this.pendingStopPromotions.delete(sid);
          for (const targetId of promoPump) void this.pump(targetId);
        } catch {
          // Retry next tick.
        }
      }
    }
    // Continuously reconcile any 'dispatched' stop markers whose target runner is STILL live (e.g. after
    // a crash or failed recovery stop write) so no worker can ever remain stranded behind a stop barrier!
    try {
      const dispatchedLive = this.db.sql
        .prepare("SELECT session_id, parent_session, runner_pid, call_key FROM agent_stop_requests WHERE state = 'dispatched'")
        .all() as Array<{ session_id: string; parent_session: string; runner_pid: number | null; call_key: string | null }>;
      const nowMs = Date.now();
      for (const { session_id: sid, parent_session: parentSession, runner_pid: runnerPid, call_key: stopCallKey } of dispatchedLive) {
        if (this.stopLocks.has(sid) || !this.driver.has(sid) || this.driver.live(sid)?.phase === 'exited') continue;
        const lastTry = this.stopRecoveryAt.get(sid) ?? 0;
        if (nowMs - lastTry >= 3000) {
          this.reissueAuthorizedRecoveryStop(sid, parentSession, runnerPid, stopCallKey);
        }
      }
    } catch {
      // Retry next tick.
    }
    if (this.abandonedStopPreps.size > 0) {
      for (const [sid, gen] of [...this.abandonedStopPreps.entries()]) {
        try {
          this.tx(() => {
            this.db.sql
              .prepare("DELETE FROM agent_stop_requests WHERE session_id = ? AND state IN ('preparing', 'dispatching') AND created_at = ?")
              .run(sid, gen);
          });
          this.abandonedStopPreps.delete(sid);
        } catch {
          // Retry next tick.
        }
      }
    }
    if (this.pendingCohortRetries.size > 0) {
      for (const [retryKey, fn] of [...this.pendingCohortRetries.entries()]) {
        if (fn()) this.pendingCohortRetries.delete(retryKey);
      }
    }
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
    let committedStopCleanup = false;
    const toPump = new Set<string>([id]);
    try {
      this.tx(() => {
        const now = Date.now();
        // Reconcile any crashed post-send delivery FIRST so watches exist before turn_at advances!
        this.reconcileDelivered(id);
        let seen = this.db.sql
          .prepare('SELECT turn_at, needs, brief_confirmed FROM agent_seen WHERE session_id = ?')
          .get(id) as { turn_at: number | null; needs: string | null; brief_confirmed?: number } | undefined;
        let seenTurnAt: number | undefined = seen?.turn_at ?? undefined;
        let seenNeeds: string | undefined = seen?.needs ?? undefined;
        let seenBriefConfirmed = Number(seen?.brief_confirmed ?? 0) === 1;
        let seenDirty = false;
        if (!seen) {
          // First look: nothing to report about the past, except for a session an agent just started,
          // whose first turn its parent must hear about however soon it ends.
          const fresh = !!meta.parent && now - meta.createdAt < 10 * MIN;
          seenTurnAt = fresh ? undefined : at;
          seenNeeds = fresh ? undefined : needs;
          seenBriefConfirmed = !fresh;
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
        const turnSummary = this.resolveWorkerTurnSummary(id, at, reply);
        const notify = (to: string[], event: NoticeEvent) => {
          const text = event === 'turn' ? turnSummary : reply;
          for (const r of new Set(to)) {
            if (r !== id && this.driver.has(r)) {
              this.enqueueNotice(id, r, event, text);
              toPump.add(r);
            }
          }
        };
        const stopReq = this.db.sql
          .prepare('SELECT parent_session, summary, state FROM agent_stop_requests WHERE session_id = ?')
          .get(id) as { parent_session: string; summary: string; state: string } | undefined;
        const isStopDispatched = Boolean(stopReq && (stopReq.state === 'dispatched' || this.pendingStopPromotions.has(id)));
        // Treat BOTH a live session with any stopReq AND an exited session still in 'preparing' as stopPending,
        // so observe() NEVER commits an unverified 'preparing' stop before Driver.stop verifies exit!
        const stopPending = Boolean(stopReq && (live.phase !== 'exited' || !isStopDispatched));
        let settledByStop = false;
        // Prioritize confirmed dispatched stop settlement BEFORE turn processing when exit and a final turn arrive together!
        if (live.phase === 'exited' && stopReq && isStopDispatched) {
          this.db.sql.prepare('DELETE FROM agent_stop_requests WHERE session_id = ?').run(id);
          this.recordStoppedSessionTx(id);
          this.db.sql.prepare('UPDATE goals SET allow_exited_resume = 0 WHERE session_id = ? AND allow_exited_resume = 1').run(id);
          committedStopCleanup = true;
          this.drainQueuedMessagesForStopped(id, 'stopped by parent', toPump);
          this.db.sql.prepare("UPDATE agent_mail SET cid = NULL, sent_at = NULL WHERE to_session = ? AND state = 'queued'").run(id);
          this.reconcileFinalTurnOnConfirmedStop(id, toPump);
          if (at && at > (seenTurnAt ?? 0)) {
            seenTurnAt = at;
            seenDirty = true;
          }
          const released = this.missions?.releaseCohortOnBlocker(id, stopReq.summary);
          if (released) {
            settledByStop = true;
            this.onMissionChange?.();
            if (released.settledAll && released.batchedSummary && this.canPersistNoticeFor(stopReq.parent_session)) {
              this.enqueueNotice(id, stopReq.parent_session, 'turn', released.batchedSummary, {
                maxChars: MAX_BATCHED_SUMMARY_CHARS,
                dedupeKey: `cohort:${released.cohortId}`,
              });
              if (this.driver.has(stopReq.parent_session)) toPump.add(stopReq.parent_session);
            }
          }
        }
        if (at && at > (seenTurnAt ?? 0)) {
          const isBlocker = Boolean(needs && needs !== seenNeeds);
          const inActiveCohort = meta.parent ? this.missions?.isInActiveCohort(id) : undefined;
          const childPhaseSettled = live.phase === 'idle' || live.phase === 'exited';
          // While a stop, initial brief delivery, or active working turn is in flight on an active cohort child,
          // defer advancing seenTurnAt so neither a failed stop nor an unrelated pre-brief turn can prematurely settle it!
          if (!((stopPending || this.pendingInitialBriefs.has(id) || !childPhaseSettled) && inActiveCohort)) {
            seenTurnAt = at;
            seenDirty = true;
            // Whoever wrote to it hears once; the session that started it hears every time
            // (or once as a batched cohort settlement when spawned with a cohortId).
            const currentWatches = this.db.sql.prepare('SELECT watcher, target, since, cid FROM agent_watches WHERE target = ?').all(id) as unknown as WatchRow[];
            const matched = currentWatches.filter((w) => w.since < at && (!w.cid || this.driver.delivery(id, w.cid) === 'read'));
            for (const w of matched) this.db.sql.prepare('DELETE FROM agent_watches WHERE watcher = ? AND target = ?').run(w.watcher, w.target);
            // For children started via start_session (meta.clientId set), require confirmed 'read' of the
            // originating brief once — then persist `brief_confirmed = 1` in `agent_seen` so later log
            // compaction never suppresses subsequent parent turn notifications!
            const initialBriefRead =
              !meta.clientId ||
              seenBriefConfirmed ||
              this.driver.delivery(id, meta.clientId) === 'read' ||
              Boolean(meta.parent && this.driver.delivery(id, callKey(meta.parent, meta.clientId)) === 'read');
            if (initialBriefRead && !seenBriefConfirmed && meta.clientId) {
              seenBriefConfirmed = true;
              seenDirty = true;
            }
            const inCohort = !isBlocker && !settledByStop && initialBriefRead ? inActiveCohort : undefined;
            let notifyParent = Boolean(meta.parent) && !settledByStop && initialBriefRead;
            if (inCohort && meta.parent && this.missions) {
              const settlement = this.missions.recordCohortChildSettled(id, oneLine(turnSummary ?? 'Finished turn.', 400));
              this.db.sql.prepare('DELETE FROM agent_mail WHERE to_session = ? AND id = ?').run(id, `brief:${id}`);
              this.onMissionChange?.();
              notifyParent = false;
              if (settlement.settledAll && settlement.batchedSummary && this.canPersistNoticeFor(meta.parent)) {
                this.enqueueNotice(id, meta.parent, 'turn', settlement.batchedSummary, {
                  maxChars: MAX_BATCHED_SUMMARY_CHARS,
                  dedupeKey: `cohort:${inCohort.cohortId}`,
                });
                if (this.driver.has(meta.parent)) toPump.add(meta.parent);
              }
            } else if (isBlocker && meta.parent && this.missions && !stopPending && !settledByStop) {
              // A cohort child hitting a blocker on turn end must ALSO release from cohort batching
              // so earlier settled siblings are never stranded waiting for it.
              const released = this.missions.releaseCohortOnBlocker(id);
              if (released) {
                this.db.sql.prepare('DELETE FROM agent_mail WHERE to_session = ? AND id = ?').run(id, `brief:${id}`);
                this.onMissionChange?.();
                if (released.settledAll && released.batchedSummary && this.canPersistNoticeFor(meta.parent)) {
                  this.enqueueNotice(id, meta.parent, 'turn', released.batchedSummary, {
                    maxChars: MAX_BATCHED_SUMMARY_CHARS,
                    dedupeKey: `cohort:${released.cohortId}`,
                  });
                  if (this.driver.has(meta.parent)) toPump.add(meta.parent);
                }
              }
            }
            const to = [...(notifyParent && meta.parent ? [meta.parent] : []), ...matched.map((w) => w.watcher)];
            notify(to, isBlocker ? 'needs-you' : 'turn');
            if (needs) seenNeeds = needs;
          }
        }
        if (needs !== seenNeeds) {
          const inActiveCohortForBlocker = Boolean(needs && meta.parent && this.missions?.isInActiveCohort(id));
          // While a stop is pending OR initial brief delivery / startup spawn replays are in flight, defer blocker cohort
          // accounting (and seenNeeds) so neither a failed stop nor an in-flight launch can prematurely settle/strand it.
          if (!((stopPending || this.pendingReplaySpawns > 0 || this.pendingInitialBriefs.has(id)) && inActiveCohortForBlocker)) {
            // Newly waiting for Oskar mid-turn (a prompt): never suppress behind cohort batching,
            // and flush the cohort summary if releasing this child settles the rest of the cohort.
            if (needs && meta.parent) {
              if (!stopPending && !settledByStop) {
                const released = this.missions?.releaseCohortOnBlocker(id);
                if (released) {
                  this.onMissionChange?.();
                  if (released.settledAll && released.batchedSummary && this.canPersistNoticeFor(meta.parent)) {
                    this.enqueueNotice(id, meta.parent, 'turn', released.batchedSummary, {
                      maxChars: MAX_BATCHED_SUMMARY_CHARS,
                      dedupeKey: `cohort:${released.cohortId}`,
                    });
                    if (this.driver.has(meta.parent)) toPump.add(meta.parent);
                  }
                }
              }
              notify([meta.parent], 'needs-you');
            }
            seenNeeds = needs;
            seenDirty = true;
          }
        }
        // Any confirmed terminal exit of an active cohort child (user stop, crash, runner loss) without a turn
        // must still release and settle its cohort so siblings are never stranded indefinitely
        // (skipped while stopPending or while startup spawn replays are still delivering initial briefs).
        if (
          live.phase === 'exited' &&
          meta.parent &&
          !settledByStop &&
          !stopPending &&
          this.pendingReplaySpawns === 0 &&
          !this.pendingInitialBriefs.has(id) &&
          this.missions?.isInActiveCohort(id)
        ) {
          // Atomically discard any unresolved brief retry alongside terminal settlement so pump()
          // can NEVER restart a worker that has already been terminally settled!
          this.db.sql.prepare('DELETE FROM agent_mail WHERE to_session = ? AND id = ?').run(id, `brief:${id}`);
          const released = this.missions.releaseCohortOnBlocker(id, 'Ended without a reply');
          if (released) {
            this.onMissionChange?.();
            if (released.settledAll && released.batchedSummary && this.canPersistNoticeFor(meta.parent)) {
              this.enqueueNotice(id, meta.parent, 'turn', released.batchedSummary, {
                maxChars: MAX_BATCHED_SUMMARY_CHARS,
                dedupeKey: `cohort:${released.cohortId}`,
              });
              if (this.driver.has(meta.parent)) toPump.add(meta.parent);
            }
          }
        }
        if (seenDirty) {
          this.db.sql
            .prepare('INSERT OR REPLACE INTO agent_seen (session_id, turn_at, needs, brief_confirmed) VALUES (?, ?, ?, ?)')
            .run(id, seenTurnAt ?? null, seenNeeds ?? null, seenBriefConfirmed ? 1 : 0);
        }
        // Mail it was sent: read, or never read because it ended first.
        const sentMail = this.db.sql
          .prepare("SELECT * FROM agent_mail WHERE to_session = ? AND state = 'sent' AND cid IS NOT NULL")
          .all(id) as unknown as MailRow[];
        for (const m of sentMail) {
          const d = this.driver.delivery(id, m.cid!);
          const isCohortNotice = m.kind === 'notice' && Boolean(m.dedupe_key);
          if (d === 'unread' || (d === 'unknown' && (isCohortNotice || now - (m.sent_at ?? 0) < HOUR))) continue;
          if (d === 'lost' && isCohortNotice) {
            // Restore lost cohort summary to queued without auto-resuming an exited parent!
            this.db.sql
              .prepare("UPDATE agent_mail SET state = 'queued', cid = NULL, sent_at = NULL WHERE id = ?")
              .run(m.id);
            continue;
          }
          this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(m.id);
          if (d === 'lost') this.db.sql.prepare('DELETE FROM agent_watches WHERE cid = ?').run(m.cid!);
          if (d === 'lost' && m.kind === 'message') {
            if (m.id.startsWith('brief:') && this.missions?.isInActiveCohort(id)) {
              const released = this.missions.releaseCohortOnBlocker(id, 'Launch failed: initial brief was not read');
              if (released) {
                this.onMissionChange?.();
                if (released.settledAll && released.batchedSummary && this.canPersistNoticeFor(m.from_session)) {
                  this.enqueueNotice(id, m.from_session, 'turn', released.batchedSummary, {
                    maxChars: MAX_BATCHED_SUMMARY_CHARS,
                    dedupeKey: `cohort:${released.cohortId}`,
                  });
                  if (this.driver.has(m.from_session)) toPump.add(m.from_session);
                }
              }
            } else {
              this.enqueueNotice(id, m.from_session, 'not-read', m.body);
              toPump.add(m.from_session);
            }
          }
        }
        // Oskar wrote to it, or to a session it works with, since: whatever it needed him for here is seen.
        const note = this.db.sql.prepare('SELECT at FROM agent_notes WHERE session_id = ?').get(id) as { at: number } | undefined;
        const latestOskar = Math.max(familyOskarAt, oskarAt ?? 0);
        if (note && latestOskar > note.at) {
          this.db.sql.prepare('DELETE FROM agent_notes WHERE session_id = ?').run(id);
          noteCleared = true;
        }
      });
      // Remove in-memory promotion ONLY AFTER SQLite commit succeeds!
      if (committedStopCleanup) {
        this.stoppedByParent.add(id);
        this.pendingStopPromotions.delete(id);
        this.abandonedStopPreps.delete(id);
      }
    } catch {
      // Logged in tx(); do not proceed to pump while DB writes are failing.
      return;
    }
    if (noteCleared) this.emit('attention', id);
    if ((live.phase === 'idle' || live.phase === 'exited') && this.missions?.hasUnsettledCohortForParent(id)) {
      this.reconcileAbandonedCohortsForParent(id);
    }
    for (const targetId of toPump) void this.pump(targetId);
  }

  /**
   * Air-gapped worker brief handoff: when a child session has a committed TurnBrief matching or
   * since its latest turn, prefer that concise executive brief over raw verbose reply output.
   * Falls back cleanly to raw reply when no matching committed brief exists.
   */
  private resolveWorkerTurnSummary(
    sessionId: string,
    turnAt: number | undefined,
    rawReply: string | undefined,
  ): string | undefined {
    const brief = this.briefStore?.latestForSession(sessionId);
    if (brief?.text) {
      const briefAt = brief.turnAt ?? brief.createdAt;
      const rawDigest = rawReply ? computeReplyDigest(rawReply) : undefined;
      const matchesDigest = Boolean(brief.replyDigest && rawDigest && brief.replyDigest === rawDigest);
      if (turnAt !== undefined) {
        // Require the committed brief to belong to this turn (never let an older turn's identical "Done" digest override turnAt).
        const matchesTime = briefAt !== undefined && briefAt >= turnAt;
        if (matchesTime && (!brief.replyDigest || !rawDigest || matchesDigest)) {
          return brief.text;
        }
      } else if (matchesDigest) {
        return brief.text;
      }
    }
    return rawReply;
  }

  /** Inserts a notice inside an active SQLite transaction. */
  private enqueueNotice(about: string, to: string, event: NoticeEvent, text?: string, opts?: { maxChars?: number; dedupeKey?: string }): void {
    const cap = opts?.maxChars ?? 1500;
    const dedupeKey = opts?.dedupeKey ?? null;
    const title = this.title(about);
    const body =
      event === 'turn'
        ? `“${title}” finished its turn.${text ? `\n\nIt said:\n${text.slice(0, cap)}` : ''}`
        : event === 'needs-you'
          ? `“${title}” is waiting for the user: ${this.needsOf(this.driver.live(about)) ?? 'their answer'}. Only the user can answer it; mention it to them if it holds up your work.${text ? `\n\nIt last said:\n${text.slice(0, cap)}` : ''}`
          : `“${title}” ended before reading your message, so it never got it: “${oneLine(text ?? '', 200)}”. Send it again if it still matters.`;
    // Ordinary notices only replace queued notices of the SAME event with dedupe_key IS NULL;
    // cohort notices carry a distinct dedupe_key so ordinary turns/watches never erase a cohort summary.
    if (dedupeKey) {
      this.db.sql
        .prepare("DELETE FROM agent_mail WHERE kind = 'notice' AND state = 'queued' AND to_session = ? AND dedupe_key = ?")
        .run(to, dedupeKey);
    } else if (event !== 'not-read') {
      this.db.sql
        .prepare("DELETE FROM agent_mail WHERE kind = 'notice' AND state = 'queued' AND from_session = ? AND to_session = ? AND event = ? AND dedupe_key IS NULL")
        .run(about, to, event);
    }
    this.db.sql
      .prepare("INSERT INTO agent_mail (id, from_session, to_session, kind, event, title, body, at, state, cid, sent_at, dedupe_key) VALUES (?, ?, ?, 'notice', ?, ?, ?, ?, 'queued', NULL, NULL, ?)")
      .run(randomUUID(), about, to, event, title, body, Date.now(), dedupeKey);
    // Keep separate 20-notice retention pools for ordinary notices vs cohort settlement summaries
    // so high-volume ordinary notices can never evict a queued cohort summary.
    const overflowQuery = dedupeKey
      ? "SELECT id FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND state = 'queued' AND dedupe_key IS NOT NULL ORDER BY at DESC LIMIT -1 OFFSET 20"
      : "SELECT id FROM agent_mail WHERE to_session = ? AND kind = 'notice' AND state = 'queued' AND dedupe_key IS NULL ORDER BY at DESC LIMIT -1 OFFSET 20";
    const overflow = this.db.sql.prepare(overflowQuery).all(to) as { id: string }[];
    for (const row of overflow) this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(row.id);
    if (event === 'needs-you') {
      this.onOrchestrationEvent?.({
        sessionId: to,
        kind: 'needs_you',
        fromSession: about,
        toSession: to,
        label: `${title} needs you`,
        summary: this.needsOf(this.driver.live(about)) ?? text ?? 'Waiting for user decision.',
        stateHint: 'needs_you',
      });
    } else if (dedupeKey?.startsWith('cohort:')) {
      const cohortId = dedupeKey.slice('cohort:'.length).trim() || undefined;
      this.onOrchestrationEvent?.({
        sessionId: to,
        kind: 'cohort_settled',
        fromSession: about,
        toSession: to,
        cohortId,
        label: 'Cohort settled',
        summary: text ?? body,
        stateHint: 'done',
      });
    }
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
        this.db.sql.prepare('DELETE FROM agent_stop_requests WHERE session_id = ?').run(id);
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
      if (m.kind === 'notice' && !m.dedupe_key) {
        const res = this.db.sql.prepare("DELETE FROM agent_mail WHERE id = ? AND state = 'queued' AND cid = ?").run(m.id, cid);
        if (Number(res.changes) > 0) anyTransitioned = true;
      } else {
        // Retain both messages AND cohort notices (dedupe_key IS NOT NULL) in 'sent' state until confirmed read!
        const res = this.db.sql.prepare("UPDATE agent_mail SET state = 'sent', sent_at = ? WHERE id = ? AND state = 'queued' AND cid = ?").run(sentAt, m.id, cid);
        if (Number(res.changes) > 0) {
          anyTransitioned = true;
          if (m.kind === 'message') {
            // Initial cohort brief recovery is settled via cohort batching, never via an ordinary parent watch.
            const isCohortBriefRetry = m.id.startsWith('brief:') && Boolean(this.missions?.isInActiveCohort(id));
            if (!isCohortBriefRetry) {
              this.db.sql
                .prepare('INSERT OR REPLACE INTO agent_watches (watcher, target, since, cid) VALUES (?, ?, ?, ?)')
                .run(m.from_session, id, sentAt, cid);
            }
          }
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
      // Never deliver or restart a session while a parent stop request is pending.
      const stopping = this.db.sql.prepare('SELECT 1 AS ok FROM agent_stop_requests WHERE session_id = ?').get(id) as { ok?: number } | undefined;
      if (stopping?.ok === 1) return;
      // Revalidate delegation ceilings against current permission modes (fail closed if sender is unavailable or deleted).
      const targetMode = this.targetModeOf(id);
      const heldUnavailable: MailRow[] = [];
      const blocked: MailRow[] = [];
      for (const m of queued) {
        if (m.kind !== 'message') continue;
        if (!this.driver.has(m.from_session)) {
          if (this.driver.unavailable(m.from_session)) heldUnavailable.push(m);
          else blocked.push(m);
        } else if (permissionModeRank(this.callerModeOf(m.from_session)) < permissionModeRank(targetMode)) {
          blocked.push(m);
        }
      }
      if (blocked.length) {
        const blockedSenders = new Set<string>();
        this.tx(() => {
          for (const m of blocked) {
            this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(m.id);
            const senderExists = this.driver.has(m.from_session);
            const senderMode = senderExists ? this.callerModeOf(m.from_session) : 'unknown';
            oplog('agent-refused', { session: m.from_session, tool: 'send_message', reason: senderExists ? 'privilege-changed' : 'sender-gone' });
            if (senderExists) {
              blockedSenders.add(m.from_session);
              this.enqueueNotice(id, m.from_session, 'not-read', `${m.body} (blocked: target escalated to ${targetMode} above ${senderMode})`);
            }
          }
        });
        for (const sender of blockedSenders) {
          this.setNote(sender, `Superspace blocked a queued message to “${this.title(id)}” (${targetMode}): this session runs in ${this.callerModeOf(sender)} mode.`);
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
      // Drop stale initial-brief retries for children already stopped or settled outside an active cohort
      // so pump() can NEVER restart a worker after terminal cohort settlement!
      const staleBriefs = queued.filter(
        (m) => m.id.startsWith('brief:') && (this.wasStoppedByParent(id) || !this.missions?.isInActiveCohort(id)),
      );
      if (staleBriefs.length) {
        this.tx(() => {
          for (const sb of staleBriefs) {
            this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(sb.id);
          }
        });
        const drop = new Set(staleBriefs.map((m) => m.id));
        queued = queued.filter((m) => !drop.has(m.id));
        if (!queued.length) return;
      }
      // Stamp both CID and original sent_at BEFORE sending so crash recovery preserves the real send time.
      // Initial brief retries (`brief:<child>`) are always claimed alone under their originating `brief-cid:<key>`
      // (preserved in `dedupe_key` across pre-write failures so cohort settlement always matches the original brief).
      // Otherwise, if a prior uncertain post-write attempt already stamped a CID on queued rows, retry ONLY that
      // exact previously-claimed subset under its original CID so newly arrived mail is NEVER absorbed into a
      // deduplicated batch and silently dropped!
      const briefRetryRow = queued.find((m) => m.id.startsWith('brief:'));
      let existingPendingCid: string | undefined;
      let isBriefRetryBatch = false;
      if (briefRetryRow) {
        isBriefRetryBatch = true;
        queued = [briefRetryRow];
        const originKey = briefRetryRow.dedupe_key?.startsWith('brief-cid:')
          ? briefRetryRow.dedupe_key.slice('brief-cid:'.length)
          : undefined;
        cid = originKey ?? briefRetryRow.cid ?? `agents-${randomUUID()}`;
        existingPendingCid = briefRetryRow.cid === cid ? cid : undefined;
      } else {
        existingPendingCid = queued.find((m) => m.cid !== null)?.cid ?? undefined;
        if (existingPendingCid) {
          queued = queued.filter((m) => m.cid === existingPendingCid);
        }
        cid = existingPendingCid ?? `agents-${randomUUID()}`;
      }
      const sentAt = queued.find((m) => m.cid === cid)?.sent_at ?? Date.now();
      claimedIds = queued.map((m) => m.id);
      if (!existingPendingCid) {
        this.tx(() => {
          for (const rowId of claimedIds) this.db.sql.prepare("UPDATE agent_mail SET cid = ?, sent_at = ? WHERE id = ? AND state = 'queued'").run(cid!, sentAt, rowId);
        });
      }
      sendAttempted = true;
      const messageSenders = queued.filter((m) => m.kind === 'message').map((m) => m.from_session);
      const hasMessage = messageSenders.length > 0;
      await this.driver.send(
        id,
        wrapAll(queued.map((m) => ({ kind: m.kind, from: m.from_session, title: m.title ?? undefined, event: m.event ?? undefined, body: m.body }))),
        'superspace',
        cid,
        undefined,
        {
          allowResume: hasMessage,
          assertTargetMode: (liveTargetMode) => {
            const targetRank = Math.max(permissionModeRank(liveTargetMode), permissionModeRank(this.targetModeOf(id)));
            for (const sender of messageSenders) {
              if (!this.driver.has(sender) || permissionModeRank(this.callerModeOf(sender)) < targetRank) {
                throw new DriveError(409, 'Target permission mode escalated above sender before delivery');
              }
            }
          },
          assertBeforeWrite: () => {
            const stopRow = this.db.sql
              .prepare('SELECT 1 AS ok FROM agent_stop_requests WHERE session_id = ?')
              .get(id) as { ok?: number } | undefined;
            if (stopRow?.ok === 1) {
              throw new DriveError(409, 'Target session is being stopped by its parent');
            }
            if (isBriefRetryBatch && (this.wasStoppedByParent(id) || !this.missions?.isInActiveCohort(id))) {
              throw new DriveError(409, 'Cohort worker already settled before initial brief retry', { beforeWrite: true });
            }
            // Also fail closed if ANY row in our claimed batch was drained/deleted while stop was running
            // (e.g., mixed message + notice batch where stop removed the message).
            if (claimedIds.length > 0) {
              const stillClaimed = Number(
                (
                  this.db.sql
                    .prepare("SELECT COUNT(*) AS n FROM agent_mail WHERE to_session = ? AND state = 'queued' AND cid = ?")
                    .get(id, cid!) as { n: number }
                ).n,
              );
              if (stillClaimed !== claimedIds.length) {
                throw new DriveError(409, 'Queued mail batch changed before delivery');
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
        const uncertainPostWrite = err instanceof DriveError && err.beforeWrite === false;
        const expiredParentsToPump = new Set<string>();
        this.tx(() => {
          // Only clear CID when the runner definitely never saw it (NEVER after an uncertain post-write reset!).
          if (!uncertainPostWrite && this.driver.delivery(id, cid!) === 'unknown') {
            for (const rowId of claimedIds) this.db.sql.prepare("UPDATE agent_mail SET cid = NULL, sent_at = NULL WHERE id = ? AND state = 'queued'").run(rowId);
          }
          if (Date.now() - since > HOUR) {
            this.retry.delete(id);
            // Scope 1-hour expiry strictly to the failed claimed batch (and never purge queued cohort summaries),
            // so newly arrived mail outside claimedIds is NEVER silently deleted!
            const claimedSet = new Set(claimedIds);
            const stillQueued = this.db.sql
              .prepare("SELECT * FROM agent_mail WHERE to_session = ? AND state = 'queued' AND (kind != 'notice' OR dedupe_key IS NULL)")
              .all(id) as unknown as MailRow[];
            for (const m of stillQueued) {
              if (!claimedSet.has(m.id)) continue;
              this.db.sql.prepare('DELETE FROM agent_mail WHERE id = ?').run(m.id);
              if (m.id.startsWith('brief:') && this.missions?.isInActiveCohort(id)) {
                const released = this.missions.releaseCohortOnBlocker(id, 'Launch failed: initial brief delivery timed out');
                if (released) {
                  this.onMissionChange?.();
                  if (released.settledAll && released.batchedSummary && this.canPersistNoticeFor(m.from_session)) {
                    this.enqueueNotice(id, m.from_session, 'turn', released.batchedSummary, {
                      maxChars: MAX_BATCHED_SUMMARY_CHARS,
                      dedupeKey: `cohort:${released.cohortId}`,
                    });
                    if (this.driver.has(m.from_session)) expiredParentsToPump.add(m.from_session);
                  }
                }
              } else if (m.kind === 'message') {
                this.enqueueNotice(id, m.from_session, 'not-read', m.body);
              }
            }
          }
        });
        for (const p of expiredParentsToPump) void this.pump(p);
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
