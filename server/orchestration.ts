// Host-owned multi-agent orchestration telemetry & Constellation projection.
//
// Records compact, redacted cross-agent choreography events (spawns, messages, cohort settlements,
// blind audits, goal status transitions, needs-you blockers, stops) into SQLite and projects a
// lineage-scoped `OrchestrationSnapshot` for the native Constellation canvas + replay scrubber.

import { randomUUID } from 'node:crypto';
import type {
  GoalRecord,
  MissionCohort,
  OrchestrationEdge,
  OrchestrationEvent,
  OrchestrationEventKind,
  OrchestrationNode,
  OrchestrationNodeRole,
  OrchestrationNodeStatus,
  OrchestrationSnapshot,
  SessionSummary,
} from '../shared/types.ts';
import type { Db } from './db.ts';

const MAX_SUMMARY_CHARS = 220;
const MAX_LABEL_CHARS = 72;
const MAX_EVENTS_PER_ROOT = 200;
const MAX_SNAPSHOT_EVENTS = 120;
const MAX_LINEAGE_DEPTH = 16;

const SECRET_PATTERNS: ReadonlyArray<[RegExp, string]> = [
  [/\bBearer\s+[A-Za-z0-9._~+/=-]{8,}\b/gi, 'Bearer [redacted]'],
  [/\b(?:sk|pk|rk)-[A-Za-z0-9_-]{12,}\b/g, '[redacted-key]'],
  [/\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{16,}\b/g, '[redacted-token]'],
  [/\bAIza[0-9A-Za-z_-]{20,}\b/g, '[redacted-key]'],
  [/\bxox[baprs]-[A-Za-z0-9-]{10,}\b/g, '[redacted-token]'],
  [/\b(api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|secret|password)\s*[:=]\s*(['"]?)[^\s,'"]{6,}\2/gi, '$1=[redacted]'],
];

/** Redacts common secret patterns, collapses whitespace, and bounds text for safe timeline storage. */
export function sanitizeOrchestrationText(raw: string, maxChars = MAX_SUMMARY_CHARS): string {
  let out = raw.replace(/\s+/g, ' ').trim();
  if (!out) return '';
  for (const [pattern, replacement] of SECRET_PATTERNS) {
    out = out.replace(pattern, replacement);
  }
  if (out.length > maxChars) {
    return `${out.slice(0, Math.max(1, maxChars - 1))}…`;
  }
  return out;
}

/** Walks `parent` / `reviewOf` links up to the root session with a strict cycle and depth guard. */
export function resolveRootSessionId(
  sessionId: string,
  lookupLink: (id: string) => { parent?: string; reviewOf?: string } | undefined,
): string {
  let cur = sessionId;
  const seen = new Set<string>([cur]);
  for (let i = 0; i < MAX_LINEAGE_DEPTH; i++) {
    const link = lookupLink(cur);
    const next = link?.parent || link?.reviewOf;
    if (!next || seen.has(next)) break;
    seen.add(next);
    cur = next;
  }
  return cur;
}

export interface RecordOrchestrationEventInput {
  id?: string;
  rootSessionId: string;
  at?: number;
  kind: OrchestrationEventKind;
  fromSession?: string;
  toSession?: string;
  cohortId?: string;
  label: string;
  summary: string;
  stateHint?: OrchestrationNodeStatus;
}

interface EventRow {
  id: string;
  root_session: string;
  at: number;
  kind: string;
  from_session: string | null;
  to_session: string | null;
  cohort_id: string | null;
  label: string;
  summary: string;
  state_hint: string | null;
}

export class OrchestrationStore {
  private readonly db: Db;
  private readonly onChange?: (rootSessionId: string) => void;
  private readonly now: () => number;

  constructor(db: Db, opts?: { onChange?: (rootSessionId: string) => void; now?: () => number }) {
    this.db = db;
    this.onChange = opts?.onChange;
    this.now = opts?.now ?? (() => Date.now());
  }

  record(input: RecordOrchestrationEventInput): OrchestrationEvent | null {
    const rootSessionId = input.rootSessionId.trim();
    if (!rootSessionId) return null;
    const id = input.id?.trim() || randomUUID();
    const at = typeof input.at === 'number' && Number.isFinite(input.at) ? Math.floor(input.at) : this.now();
    const label = sanitizeOrchestrationText(input.label, MAX_LABEL_CHARS) || input.kind;
    const summary = sanitizeOrchestrationText(input.summary, MAX_SUMMARY_CHARS);
    const fromSession = input.fromSession?.trim() || null;
    const toSession = input.toSession?.trim() || null;
    const cohortId = input.cohortId?.trim() || null;
    const stateHint = input.stateHint ?? null;

    try {
      const res = this.db.sql
        .prepare(
          `INSERT OR IGNORE INTO orchestration_events
           (id, root_session, at, kind, from_session, to_session, cohort_id, label, summary, state_hint)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        )
        .run(id, rootSessionId, at, input.kind, fromSession, toSession, cohortId, label, summary, stateHint);
      if (Number(res.changes) === 0) return null;

      // Bound retention per lineage root so long-lived hosts stay compact.
      this.db.sql
        .prepare(
          `DELETE FROM orchestration_events
           WHERE root_session = ?
             AND id IN (
               SELECT id FROM orchestration_events
               WHERE root_session = ?
               ORDER BY at DESC, id DESC
               LIMIT -1 OFFSET ?
             )`,
        )
        .run(rootSessionId, rootSessionId, MAX_EVENTS_PER_ROOT);

      this.onChange?.(rootSessionId);
      return {
        id,
        rootSessionId,
        at,
        kind: input.kind,
        ...(fromSession ? { fromSession } : {}),
        ...(toSession ? { toSession } : {}),
        ...(cohortId ? { cohortId } : {}),
        label,
        summary,
        ...(stateHint ? { stateHint } : {}),
      };
    } catch {
      return null;
    }
  }

  deleteForSession(sessionId: string): void {
    const sid = sessionId.trim();
    if (!sid) return;
    try {
      this.db.sql
        .prepare('DELETE FROM orchestration_events WHERE root_session = ? OR from_session = ? OR to_session = ?')
        .run(sid, sid, sid);
    } catch {
      // Non-fatal
    }
  }

  listEvents(rootSessionId: string, limit = MAX_SNAPSHOT_EVENTS): OrchestrationEvent[] {
    const safeLimit = Math.max(1, Math.min(MAX_EVENTS_PER_ROOT, Math.floor(limit)));
    try {
      const rows = this.db.sql
        .prepare(
          `SELECT id, root_session, at, kind, from_session, to_session, cohort_id, label, summary, state_hint
           FROM orchestration_events
           WHERE root_session = ?
           ORDER BY at DESC, id DESC
           LIMIT ?`,
        )
        .all(rootSessionId, safeLimit) as unknown as EventRow[];
      return rows.reverse().map((r) => ({
        id: r.id,
        rootSessionId: r.root_session,
        at: r.at,
        kind: r.kind as OrchestrationEventKind,
        ...(r.from_session ? { fromSession: r.from_session } : {}),
        ...(r.to_session ? { toSession: r.to_session } : {}),
        ...(r.cohort_id ? { cohortId: r.cohort_id } : {}),
        label: r.label,
        summary: r.summary,
        ...(r.state_hint ? { stateHint: r.state_hint as OrchestrationNodeStatus } : {}),
      }));
    } catch {
      return [];
    }
  }
}

export interface BuildOrchestrationSnapshotInput {
  sessionId: string;
  sessions: readonly SessionSummary[];
  cohorts?: readonly MissionCohort[];
  goal?: GoalRecord | null;
  recordedEvents?: readonly OrchestrationEvent[];
  sessionDetails?: (id: string) => { model?: string; createdAt?: number } | undefined;
}

function mapNodeStatus(s: SessionSummary, settledChild: boolean): OrchestrationNodeStatus {
  if (s.attention === 'approval' || s.attention === 'question' || s.attention === 'plan' || s.attention === 'hold') return 'needs_you';
  if (s.attention === 'error' || Boolean(s.error)) return 'error';
  if (s.status === 'waiting') return 'needs_you';
  if (s.status === 'working') return 'working';
  if (s.status === 'not-running') return settledChild ? 'done' : 'exited';
  if (settledChild) return 'done';
  return 'idle';
}

function statusNoteFor(s: SessionSummary, cohortSummary?: string): string | undefined {
  if (s.waitingFor) return sanitizeOrchestrationText(s.waitingFor, 140);
  if (s.agentNote) return sanitizeOrchestrationText(s.agentNote, 140);
  if (s.error) return sanitizeOrchestrationText(s.error, 140);
  if (s.status === 'working' && s.glance) return sanitizeOrchestrationText(s.glance, 140);
  if (cohortSummary) return sanitizeOrchestrationText(cohortSummary, 140);
  if (s.outcome) return sanitizeOrchestrationText(s.outcome, 140);
  if (s.status === 'working') return 'Working';
  if (s.status === 'not-running') return 'Ended';
  return undefined;
}

/** Projects a lineage-scoped `OrchestrationSnapshot` combining live sessions, cohorts, goals, and durable events. */
export function buildOrchestrationSnapshot(input: BuildOrchestrationSnapshotInput): OrchestrationSnapshot {
  const byId = new Map<string, SessionSummary>();
  for (const s of input.sessions) byId.set(s.id, s);

  const rootSessionId = resolveRootSessionId(input.sessionId, (id) => {
    const s = byId.get(id);
    return s ? { parent: s.parent, reviewOf: s.reviewOf } : undefined;
  });

  // Collect every session whose lineage root matches `rootSessionId`.
  const lineageSessions: SessionSummary[] = [];
  const rootOf = new Map<string, string>();
  for (const s of input.sessions) {
    const root = resolveRootSessionId(s.id, (id) => {
      const m = byId.get(id);
      return m ? { parent: m.parent, reviewOf: m.reviewOf } : undefined;
    });
    rootOf.set(s.id, root);
    if (root === rootSessionId) {
      lineageSessions.push(s);
    }
  }
  const lineageIds = new Set(lineageSessions.map((s) => s.id));

  // Map cohort membership per child session.
  const cohortByChild = new Map<string, { cohortId: string; settled: boolean; summary?: string }>();
  const relevantCohorts: MissionCohort[] = [];
  for (const c of input.cohorts ?? []) {
    if (!lineageIds.has(c.parentSession)) continue;
    relevantCohorts.push(c);
    for (const m of c.members) {
      cohortByChild.set(m.childSession, {
        cohortId: c.cohortId,
        settled: m.settled,
        summary: m.summary,
      });
    }
  }

  // Build sorted nodes: orchestrator first, then workers, then auditors, ordered by creation time.
  const roleOrder: Record<OrchestrationNodeRole, number> = { orchestrator: 0, worker: 1, auditor: 2 };
  const nodes: OrchestrationNode[] = lineageSessions
    .map((s): OrchestrationNode => {
      const role: OrchestrationNodeRole =
        s.id === rootSessionId ? 'orchestrator' : s.reviewOf ? 'auditor' : 'worker';
      const cohortInfo = cohortByChild.get(s.id);
      const details = input.sessionDetails?.(s.id);
      const status = mapNodeStatus(s, Boolean(cohortInfo?.settled));
      const statusNote = statusNoteFor(s, cohortInfo?.summary);
      const safeTitle = sanitizeOrchestrationText(s.title || s.id.slice(0, 8), 80) || s.id.slice(0, 8);
      return {
        id: s.id,
        title: safeTitle,
        backend: s.backend ?? 'claude',
        ...(details?.model ? { model: details.model } : {}),
        role,
        ...(s.parent ? { parentId: s.parent } : {}),
        ...(s.reviewOf ? { reviewOf: s.reviewOf } : {}),
        status,
        ...(statusNote ? { statusNote } : {}),
        ...(cohortInfo?.cohortId ? { cohortId: cohortInfo.cohortId } : {}),
        createdAt: details?.createdAt ?? s.lastActivity,
        lastActivity: s.lastActivity,
      };
    })
    .sort((a, b) => {
      const rd = roleOrder[a.role] - roleOrder[b.role];
      if (rd !== 0) return rd;
      if (a.createdAt !== b.createdAt) return a.createdAt - b.createdAt;
      return a.id.localeCompare(b.id);
    });

  // Merge durable recorded events with synthetic backfill milestones for pre-existing threads.
  const eventsById = new Map<string, OrchestrationEvent>();
  const recordedPairKeys = new Set<string>();
  const recordedCohortIds = new Set<string>();
  for (const ev of input.recordedEvents ?? []) {
    if (ev.rootSessionId !== rootSessionId) continue;
    eventsById.set(ev.id, ev);
    if (ev.kind === 'spawn' || ev.kind === 'audit_started') {
      recordedPairKeys.add(`${ev.kind}:${ev.fromSession ?? ''}:${ev.toSession ?? ''}`);
    }
    if (ev.kind === 'cohort_settled' && ev.cohortId) {
      recordedCohortIds.add(ev.cohortId);
    }
  }

  const addSynthetic = (ev: OrchestrationEvent) => {
    if (eventsById.has(ev.id)) return;
    if ((ev.kind === 'spawn' || ev.kind === 'audit_started') && recordedPairKeys.has(`${ev.kind}:${ev.fromSession ?? ''}:${ev.toSession ?? ''}`)) {
      return;
    }
    if (ev.kind === 'cohort_settled' && ev.cohortId && recordedCohortIds.has(ev.cohortId)) {
      return;
    }
    eventsById.set(ev.id, ev);
    if (ev.kind === 'spawn' || ev.kind === 'audit_started') {
      recordedPairKeys.add(`${ev.kind}:${ev.fromSession ?? ''}:${ev.toSession ?? ''}`);
    }
    if (ev.kind === 'cohort_settled' && ev.cohortId) {
      recordedCohortIds.add(ev.cohortId);
    }
  };

  for (const n of nodes) {
    if (n.id === rootSessionId) continue;
    if (n.role === 'auditor' && n.reviewOf) {
      addSynthetic({
        id: `syn:audit:${n.id}`,
        rootSessionId,
        at: n.createdAt,
        kind: 'audit_started',
        fromSession: n.reviewOf,
        toSession: n.id,
        label: 'Blind audit started',
        summary: sanitizeOrchestrationText(`Launched blind read-only review on ${n.title}.`),
        stateHint: 'working',
      });
    } else if (n.parentId) {
      addSynthetic({
        id: `syn:spawn:${n.id}`,
        rootSessionId,
        at: n.createdAt,
        kind: 'spawn',
        fromSession: n.parentId,
        toSession: n.id,
        label: 'Worker spawned',
        summary: sanitizeOrchestrationText(`Started worker “${n.title}” (${n.backend}).`),
        stateHint: 'working',
      });
    }
  }

  for (const c of relevantCohorts) {
    if (c.settledAt !== undefined) {
      const doneCount = c.members.filter((m) => m.settled).length;
      addSynthetic({
        id: `syn:cohort:${c.cohortId}`,
        rootSessionId,
        at: c.settledAt,
        kind: 'cohort_settled',
        fromSession: c.members[0]?.childSession,
        toSession: c.parentSession,
        cohortId: c.cohortId,
        label: `Cohort settled (${doneCount}/${c.members.length})`,
        summary: sanitizeOrchestrationText(
          c.members.map((m) => m.summary).filter(Boolean).join(' · ') || 'Parallel workers finished.',
        ),
        stateHint: 'done',
      });
    }
  }

  const rawGoal = input.goal ?? null;
  const goal: GoalRecord | null = rawGoal
    ? {
        ...rawGoal,
        objective: sanitizeOrchestrationText(rawGoal.objective, MAX_SUMMARY_CHARS),
        verification: sanitizeOrchestrationText(rawGoal.verification, MAX_SUMMARY_CHARS),
        constraints: sanitizeOrchestrationText(rawGoal.constraints, MAX_SUMMARY_CHARS),
        ...(rawGoal.summary ? { summary: sanitizeOrchestrationText(rawGoal.summary, MAX_SUMMARY_CHARS) } : {}),
        ...(rawGoal.pauseReason ? { pauseReason: sanitizeOrchestrationText(rawGoal.pauseReason, MAX_SUMMARY_CHARS) } : {}),
        audits: rawGoal.audits.map((a) => ({
          ...a,
          ...(a.verdictExcerpt ? { verdictExcerpt: sanitizeOrchestrationText(a.verdictExcerpt, MAX_SUMMARY_CHARS) } : {}),
        })),
      }
    : null;
  if (goal && (goal.sessionId === rootSessionId || lineageIds.has(goal.sessionId))) {
    addSynthetic({
      id: `syn:goal:created:${goal.id}`,
      rootSessionId,
      at: goal.createdAt,
      kind: 'goal_status',
      toSession: goal.sessionId,
      label: 'Goal started',
      summary: sanitizeOrchestrationText(goal.objective),
      stateHint: 'working',
    });
    for (const a of goal.audits) {
      addSynthetic({
        id: `syn:goal:audit:start:${a.id}`,
        rootSessionId,
        at: a.createdAt,
        kind: 'audit_started',
        fromSession: goal.sessionId,
        toSession: a.auditorSessionId,
        label: `Audit round ${a.round} started`,
        summary: `Blind ${a.backend} verification round ${a.round}.`,
        stateHint: 'working',
      });
      if (a.settledAt !== undefined) {
        const approved = a.status === 'approved';
        addSynthetic({
          id: `syn:goal:audit:end:${a.id}`,
          rootSessionId,
          at: a.settledAt,
          kind: 'audit_verdict',
          fromSession: a.auditorSessionId,
          toSession: goal.sessionId,
          label: approved ? `Audit round ${a.round} · Approved` : `Audit round ${a.round} · Changes requested`,
          summary: sanitizeOrchestrationText(a.verdictExcerpt || (approved ? 'Approved.' : 'Requested changes.')),
          stateHint: approved ? 'done' : 'needs_you',
        });
      }
    }
    if (goal.completedAt !== undefined) {
      addSynthetic({
        id: `syn:goal:done:${goal.id}`,
        rootSessionId,
        at: goal.completedAt,
        kind: 'goal_status',
        toSession: goal.sessionId,
        label: goal.status === 'met' ? 'Goal met' : `Goal ${goal.status.replace('_', ' ')}`,
        summary: sanitizeOrchestrationText(goal.summary || goal.pauseReason || goal.objective),
        stateHint: goal.status === 'met' ? 'done' : goal.status === 'needs_human' ? 'needs_you' : 'idle',
      });
    }
  }

  const events = [...eventsById.values()]
    .sort((a, b) => (a.at !== b.at ? a.at - b.at : a.id.localeCompare(b.id)))
    .slice(-MAX_SNAPSHOT_EVENTS);

  // Build edges from structural lineage + message events.
  const edgeMap = new Map<string, OrchestrationEdge>();
  const touchEdge = (from: string, to: string, kind: OrchestrationEdge['kind'], at: number) => {
    if (!from || !to || from === to) return;
    if (!lineageIds.has(from) || !lineageIds.has(to)) return;
    const k = `${from}->${to}:${kind}`;
    const existing = edgeMap.get(k);
    if (existing) {
      existing.count += 1;
      existing.lastAt = Math.max(existing.lastAt, at);
    } else {
      edgeMap.set(k, { from, to, kind, count: 1, lastAt: at });
    }
  };

  for (const n of nodes) {
    if (n.role === 'auditor' && n.reviewOf) {
      touchEdge(n.reviewOf, n.id, 'audit', n.createdAt);
    } else if (n.parentId) {
      touchEdge(n.parentId, n.id, 'spawn', n.createdAt);
    }
  }
  for (const ev of events) {
    if (ev.fromSession && ev.toSession) {
      if (ev.kind === 'message') touchEdge(ev.fromSession, ev.toSession, 'message', ev.at);
      else if (ev.kind === 'audit_started' || ev.kind === 'audit_verdict') touchEdge(ev.fromSession, ev.toSession, 'audit', ev.at);
    }
  }

  const edges = [...edgeMap.values()].sort((a, b) => a.lastAt - b.lastAt);
  const activeCount = nodes.filter((n) => n.status === 'working').length;
  const needsYouCount = nodes.filter((n) => n.status === 'needs_you' || n.status === 'error').length;

  return {
    rootSessionId,
    nodes,
    edges,
    events,
    goal,
    activeCount,
    needsYouCount,
  };
}
