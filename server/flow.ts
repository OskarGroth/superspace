// Adaptive Surface Flow Projection (Host-Derived, Disposable).
//
// SECURITY INVARIANT:
// Untrusted content (agent-authored `decision` artifacts, `TurnBrief`s, messages, transcripts)
// MUST NEVER promote into host runtime `AttentionKind` or `needsYouCount` or `FlowStream.state === 'needs_you'`.
// Runtime needs-you items come strictly from host-owned `pendingBySession` and host holds/errors.

import { createHash, randomUUID } from 'node:crypto';
import { statfsSync } from 'node:fs';
import { cpus, freemem, homedir, loadavg, totalmem } from 'node:os';
import { basename, dirname } from 'node:path';
import type {
  Artifact,
  BackendId,
  DecisionOption,
  DecisionPayload,
  FlowDigest,
  FlowDigestHighlight,
  FlowItem,
  FlowItemKind,
  FlowProofRef,
  FlowSnapshot,
  FlowSnoozeEntry,
  FlowStream,
  FlowStreamState,
  FlowUnlinkedSession,
  FlowWorkBlockingDependency,
  FlowWorkBriefItem,
  FlowWorkDerivedState,
  FlowWorkItem,
  FlowWorkProof,
  FlowWorkProofKind,
  GoalRecord,
  LiveState,
  MissionCohort,
  PendingRequest,
  SessionSummary,
  SystemStatusSnapshot,
  WorkItem,
  WorkKind,
} from '../shared/types.ts';
import type { TurnBrief } from './briefs.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { isGoalVerified, latestSettledGoalAudit } from './goals.ts';
import {
  isHostLandingReceiptLink,
  isLinkedGitWorktreeSync,
  MAX_WORK_NOTE_CHARS,
  readGitHeadOidSync,
  resolveWorktreeRootSync,
} from './work.ts';

export const OUTCOME_WINDOW_MS = 12 * 60 * 60 * 1000;
export const GOAL_MET_WINDOW_MS = 24 * 60 * 60 * 1000;
export const MIN_SNOOZE_MS = 60_000;
export const MAX_SNOOZE_MS = 86_400_000;
export const DEFAULT_SNOOZE_MS = 900_000;
export const MAX_SNOOZE_ITEM_ID_CHARS = 200;
export const MAX_SNOOZE_REVISION_CHARS = 100;
export const DEFAULT_WORK_STALE_MS = 5 * 60_000;
export const MAX_WORK_BRIEF_ITEMS = 5;

const WORKTREE_PATH_RE = /\/(?:\.claude|\.superspace)\/worktrees\//;

const RICH_PROOF_KINDS = new Set<Artifact['kind']>(['swiftui', 'preview', 'visual', 'surface']);
const SECONDARY_PROOF_KINDS = new Set<Artifact['kind']>(['diff', 'document', 'file']);

export interface DeriveFlowInputs {
  sessions: SessionSummary[];
  pendingBySession: Map<string, PendingRequest[]>;
  artifacts: Artifact[];
  cohorts: MissionCohort[];
  goals: GoalRecord[];
  latestBriefBySession: Map<string, TurnBrief>;
  snoozes: FlowSnoozeEntry[];
  now: number;
  /** Canonical Work Ledger items (with links hydrated) projected as single-owner records. */
  workItems?: WorkItem[];
  /** When true, includes archived work items in `workItems` (used by `GET /api/work?includeArchived=1`). */
  includeArchivedWork?: boolean;
  /** When false, omits terminal (`done`/`canceled`) work items while still surfacing any open children at top level. Defaults to true. */
  includeDoneWork?: boolean;
  /** Optional stall threshold (ms) for host-derived `stale` flag on active work items (default 5m). */
  stallThresholdMs?: number;
  /** Optional live runtime state map (used for ephemeral active tool/focus whispers while working). */
  liveBySession?: Map<string, LiveState>;
  /** Optional set of session ids with known uncommitted git changes. */
  dirtySessionIds?: Set<string>;
  /** Optional lookup for resolving archived or filtered-out `dependsOn` work items by id without surfacing them as top-level items. */
  resolveWorkItemById?: (id: string) => WorkItem | undefined;
  /** Optional set of session IDs owned by work items / goals in OTHER spaces when `workItems` is space-filtered (prevents cross-space presence/ephemeralStep leaks). */
  foreignSessionIds?: ReadonlySet<string>;
  /** Optional set of Goal IDs to suppress from `Tasks → Now` (e.g. quiet-by-default clean routine runs). */
  suppressedGoalIds?: ReadonlySet<string>;
}

function cleanText(raw: string | undefined | null, max = 280): string {
  if (!raw) return '';
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    if (code === 0x0a || code === 0x0d || code === 0x09) {
      out += ' ';
    } else if (
      code < 0x20 ||
      code === 0x7f ||
      (code >= 0x80 && code <= 0x9f) ||
      (code >= 0x200b && code <= 0x200f) ||
      (code >= 0x202a && code <= 0x202e) ||
      (code >= 0x2066 && code <= 0x2069) ||
      code === 0xfeff
    ) {
      // Strip C0/C1/DEL and Unicode bidi/zero-width control characters.
      continue;
    } else {
      out += raw[i];
    }
  }
  const collapsed = out.replace(/\s+/g, ' ').trim();
  if (!collapsed) return '';
  if (collapsed.length <= max) return collapsed;
  let cut = Math.max(0, max - 1);
  if (cut > 0) {
    const lastCode = collapsed.charCodeAt(cut - 1);
    if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
      cut -= 1;
    }
  }
  return `${collapsed.slice(0, cut).trimEnd()}…`;
}

function normalizeProjectName(raw: string | undefined | null): string {
  return cleanText(raw, 80) || 'Workspace';
}

/**
 * Strictly sanitizes a brief item label into plain single-line text:
 * strips HTML tags, markdown formatting punctuation, C0/C1/DEL, and Unicode bidi/zero-width
 * controls, then bounds to `max` characters. Never passes raw agent prose or markup.
 */
function sanitizeBriefLabel(raw: string | undefined | null, max = 110): string {
  if (!raw) return '';
  const withoutHtml = raw.replace(/<[^>]*>/g, ' ');
  const withoutMarkup = withoutHtml.replace(/[`*_#~<>[\]{}|\\]/g, ' ');
  return cleanText(withoutMarkup, max);
}

function spokenNumberEn(n: number, capitalize = false): string {
  const words = ['zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten'];
  const word = n >= 0 && n < words.length ? words[n]! : String(n);
  if (!capitalize) return word;
  return word.charAt(0).toUpperCase() + word.slice(1);
}

function joinNaturalClauses(clauses: string[]): string {
  if (clauses.length === 0) return '';
  const cap = (s: string) => (s ? s.charAt(0).toUpperCase() + s.slice(1) : s);
  if (clauses.length === 1) return cap(clauses[0]!);
  if (clauses.length === 2) return `${cap(clauses[0]!)}, and ${clauses[1]!}`;
  return `${cap(clauses[0]!)}, ${clauses.slice(1, -1).join(', ')}, and ${clauses[clauses.length - 1]!}`;
}

function primaryBriefProofKind(w: FlowWorkItem): FlowWorkProofKind | undefined {
  const firstProof = w.proofs[0];
  if (firstProof) return firstProof.kind;
  if (w.hasUnlandedWorktree) return 'commits';
  if (w.proof) {
    if (w.proof.kind === 'preview') return 'preview';
    if (w.proof.kind === 'diffs') return 'uncommittedChanges';
    return 'artifact';
  }
  return undefined;
}

function workBriefSummaryForStatus(w: FlowWorkItem): string {
  if (w.derivedState === 'needs_you' || w.needsYouCount > 0 || w.goalStatus === 'needs_human') {
    return 'Waiting on your input';
  }
  if (w.stuck) {
    return w.stuckReason || 'Stuck';
  }
  if (
    w.derivedState === 'blocked' ||
    w.status === 'blocked' ||
    w.goalStatus === 'exhausted' ||
    w.goalStatus === 'paused'
  ) {
    return 'Stuck';
  }
  if (w.derivedState === 'working' || w.working) return 'Running in the background';
  if (w.derivedState === 'review' || w.status === 'review') {
    if (w.verified && w.hasUnlandedWorktree) return 'Verified · unlanded branch';
    if (w.verified) return 'Verified · ready to review';
    if (w.hasUnlandedWorktree) return 'Ready to review · unlanded branch';
    return 'Ready to review';
  }
  if (w.status === 'active') return 'In progress';
  if (w.status === 'done') return 'Recently shipped';
  return 'Work update';
}

function shortDigest(raw: string): string {
  return createHash('sha256').update(raw, 'utf8').digest('hex').slice(0, 8);
}

function parseDecisionPayload(content: string | undefined): DecisionPayload | undefined {
  if (!content) return undefined;
  try {
    const parsed = JSON.parse(content) as unknown;
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return undefined;
    return parsed as DecisionPayload;
  } catch {
    return undefined;
  }
}

function parsePreviewPort(content: string | undefined): number | undefined {
  if (!content) return undefined;
  try {
    const parsed = JSON.parse(content) as { port?: unknown };
    if (typeof parsed.port === 'number' && Number.isInteger(parsed.port) && parsed.port >= 1024 && parsed.port <= 65535) {
      return parsed.port;
    }
  } catch {
    // Ignore malformed preview content.
  }
  return undefined;
}

function formatOptionsSummary(options: DecisionOption[] | undefined): string {
  if (!Array.isArray(options) || options.length === 0) return '';
  return options
    .map((o) => (o.recommended ? `${o.label} (recommended)` : o.label))
    .join(' · ');
}

function proofRefFromArtifact(artifact: Artifact, fallbackSessionId: string): FlowProofRef | undefined {
  const sessionId = artifact.sessionId ?? fallbackSessionId;
  if (artifact.kind === 'swiftui') {
    return {
      kind: 'swiftui',
      label: cleanText(artifact.title, 80) || 'SwiftUI Preview',
      sessionId,
      artifactId: artifact.id,
      artifactKind: 'swiftui',
    };
  }
  if (artifact.kind === 'preview') {
    const port = parsePreviewPort(artifact.content);
    return {
      kind: 'preview',
      label: cleanText(artifact.title, 80) || (port ? `localhost:${port}` : 'Live Preview'),
      sessionId,
      artifactId: artifact.id,
      artifactKind: 'preview',
      ...(port !== undefined ? { port } : {}),
    };
  }
  if (artifact.kind === 'diff') {
    return {
      kind: 'diffs',
      label: cleanText(artifact.title, 80) || 'Changes',
      sessionId,
      artifactId: artifact.id,
      artifactKind: 'diff',
    };
  }
  if (artifact.kind === 'visual' || artifact.kind === 'surface' || artifact.kind === 'document' || artifact.kind === 'file') {
    return {
      kind: 'artifact',
      label: cleanText(artifact.title, 80) || 'Artifact',
      sessionId,
      artifactId: artifact.id,
      artifactKind: artifact.kind,
    };
  }
  return undefined;
}

function isRuntimeNeedsYouKind(kind: FlowItemKind): boolean {
  return kind === 'approval' || kind === 'plan' || kind === 'question' || kind === 'hold';
}

function actionableBucket(kind: FlowItemKind): number {
  if (kind === 'approval' || kind === 'plan' || kind === 'question') return 0;
  if (kind === 'hold') return 1;
  if (kind === 'goal') return 2;
  return 3;
}

function goalFlowSubRank(item: FlowItem): number {
  if (item.kind !== 'goal') return 0;
  return item.goalStatus === 'met' ? 1 : 0;
}

function isHostHoldSession(s: SessionSummary): boolean {
  const attn = s.attention as string | undefined;
  if (attn === 'hold' || attn === 'error' || attn === 'needs-you') return true;
  if (s.status === 'waiting' && Boolean(s.agentNote || s.error || s.waitingFor)) return true;
  return false;
}

function pendingItemTitle(req: PendingRequest): string {
  if (req.kind === 'plan') {
    return cleanText(req.title, 120) || 'Approve plan';
  }
  if (req.kind === 'question') {
    const q = req.questions?.[0];
    return cleanText(q?.header || q?.question || req.title, 120) || 'Question';
  }
  return cleanText(req.title, 120) || (req.toolName ? `Allow ${req.toolName}` : 'Approval required');
}

function pendingItemSummary(req: PendingRequest, session: SessionSummary): string {
  if (req.kind === 'plan') {
    return cleanText(req.plan || req.description || session.waitingFor || 'Plan ready for review.', 280);
  }
  if (req.kind === 'question') {
    const q = req.questions?.[0];
    return cleanText(q?.question || req.description || session.waitingFor || 'Waiting for your answer.', 280);
  }
  return cleanText(
    req.description || req.decisionReason || req.blockedPath || session.waitingFor || (req.toolName ? `Permission requested for ${req.toolName}` : ''),
    280,
  );
}

function formatGoalProgress(g: GoalRecord): string {
  if (g.status === 'met' && isGoalVerified(g)) {
    return `Turn ${g.turnsUsed}/${g.maxTurns} · verified`;
  }
  const statusLabel = g.status.replace(/_/g, ' ');
  return `Turn ${g.turnsUsed}/${g.maxTurns} · ${statusLabel}`;
}

function workDerivedStateRank(state: FlowWorkDerivedState): number {
  switch (state) {
    case 'needs_you':
      return 0;
    case 'review':
      return 1;
    case 'blocked':
      return 2;
    case 'working':
      return 3;
    case 'active':
      return 4;
    case 'pending':
      return 5;
    case 'done':
      return 6;
    case 'canceled':
      return 7;
  }
}

function workStatusPriority(status: WorkItem['status']): number {
  switch (status) {
    case 'active':
      return 0;
    case 'review':
      return 1;
    case 'blocked':
      return 2;
    case 'pending':
      return 3;
    case 'done':
      return 4;
    case 'canceled':
      return 5;
  }
}

function streamStateRank(state: FlowStreamState): number {
  switch (state) {
    case 'needs_you':
      return 0;
    case 'working':
      return 1;
    case 'ready':
      return 2;
    case 'idle':
      return 3;
  }
}

/**
 * Pure, disposable host-derived projection for Superspace's Calm Adaptive Surface.
 * Computes Focus, Decisions, Snoozed, Workstreams, and Recent Outcomes strictly from host state.
 */
export function deriveFlow(inputs: DeriveFlowInputs): FlowSnapshot {
  const {
    sessions,
    pendingBySession,
    artifacts,
    cohorts,
    goals,
    latestBriefBySession,
    snoozes,
    now,
    workItems: rawWorkItems = [],
    stallThresholdMs = DEFAULT_WORK_STALE_MS,
    liveBySession,
    dirtySessionIds,
  } = inputs;

  const workById = new Map<string, WorkItem>();
  for (const w of rawWorkItems) {
    workById.set(w.id, w);
  }
  const goalById = new Map<string, GoalRecord>();
  for (const g of goals) {
    goalById.set(g.id, g);
  }
  const workIdByGoalId = new Map<string, string>();
  const workIdBySessionId = new Map<string, string>();
  const linkedSessionIdsAnyWork = new Set<string>();
  const setPreferredSessionWork = (sid: string, w: WorkItem) => {
    if (!sid) return;
    linkedSessionIdsAnyWork.add(sid);
    const prevId = workIdBySessionId.get(sid);
    if (!prevId) {
      workIdBySessionId.set(sid, w.id);
      return;
    }
    const prev = workById.get(prevId);
    if (!prev) {
      workIdBySessionId.set(sid, w.id);
      return;
    }
    const prevPrio = workStatusPriority(prev.status);
    const nextPrio = workStatusPriority(w.status);
    if (nextPrio < prevPrio || (nextPrio === prevPrio && w.updatedAt > prev.updatedAt)) {
      workIdBySessionId.set(sid, w.id);
    }
  };
  for (const w of rawWorkItems) {
    if (w.archivedAt != null) continue;
    if (w.delegateThread) setPreferredSessionWork(w.delegateThread, w);
    for (const link of w.links ?? []) {
      if (link.kind === 'goal' && link.target && !workIdByGoalId.has(link.target)) {
        const g = goalById.get(link.target);
        if (!g?.workId || g.workId === w.id) {
          workIdByGoalId.set(link.target, w.id);
        }
      } else if (link.kind === 'thread' && link.target) {
        setPreferredSessionWork(link.target, w);
      }
    }
  }
  for (const g of goals) {
    if (g.workId && workById.has(g.workId)) {
      workIdByGoalId.set(g.id, g.workId);
      const linkedW = workById.get(g.workId)!;
      if (linkedW.archivedAt == null) {
        setPreferredSessionWork(g.sessionId, linkedW);
      }
    }
  }
  const resolveWorkIdFor = (opts: { goalId?: string; sessionId?: string }): string | undefined => {
    if (opts.goalId) {
      const byGoal = workIdByGoalId.get(opts.goalId);
      if (byGoal) return byGoal;
      // If the Goal explicitly belongs to a workId (e.g. archived/filtered out), never rebind it to another work item via session fallback.
      const g = goalById.get(opts.goalId);
      if (g?.workId) return undefined;
    }
    if (opts.sessionId) {
      return workIdBySessionId.get(opts.sessionId);
    }
    return undefined;
  };

  const sessionById = new Map<string, SessionSummary>();
  const activeSessions: SessionSummary[] = [];
  for (const s of sessions) {
    sessionById.set(s.id, s);
    if (!s.archived) activeSessions.push(s);
  }

  const artifactById = new Map<string, Artifact>();
  const proofArtifactsBySession = new Map<string, Artifact[]>();
  for (const art of artifacts) {
    artifactById.set(art.id, art);
    if (art.sessionId && (RICH_PROOF_KINDS.has(art.kind) || SECONDARY_PROOF_KINDS.has(art.kind))) {
      const list = proofArtifactsBySession.get(art.sessionId) ?? [];
      list.push(art);
      proofArtifactsBySession.set(art.sessionId, list);
    }
  }

  const resolveProofForSessionIds = (sessionIds: string[], fallbackSessionId: string): FlowProofRef | undefined => {
    let bestRich: Artifact | undefined;
    let bestSecondary: Artifact | undefined;
    for (const sid of sessionIds) {
      const list = proofArtifactsBySession.get(sid);
      if (!list) continue;
      for (const art of list) {
        if (RICH_PROOF_KINDS.has(art.kind)) {
          if (!bestRich || art.updatedAt > bestRich.updatedAt) bestRich = art;
        } else if (SECONDARY_PROOF_KINDS.has(art.kind)) {
          if (!bestSecondary || art.updatedAt > bestSecondary.updatedAt) bestSecondary = art;
        }
      }
    }
    if (bestRich) return proofRefFromArtifact(bestRich, fallbackSessionId);
    if (bestSecondary) return proofRefFromArtifact(bestSecondary, fallbackSessionId);

    for (const sid of sessionIds) {
      const sess = sessionById.get(sid);
      if (!sess) continue;
      if (dirtySessionIds?.has(sid) || WORKTREE_PATH_RE.test(sess.cwd) || isLinkedGitWorktreeSync(sess.cwd)) {
        return {
          kind: 'diffs',
          label: 'Changes',
          sessionId: sid,
        };
      }
    }
    return undefined;
  };

  // Track host-owned runtime needs-you counts per session (strictly pending requests + host holds/errors).
  const runtimeNeedsYouBySession = new Map<string, number>();
  // Track open structured decision counts per session (strictly separate from runtime attention!).
  const openDecisionIdsBySession = new Map<string, Set<string>>();
  const addOpenDecisionForSession = (sid: string, decId: string) => {
    if (!sid) return;
    const set = openDecisionIdsBySession.get(sid) ?? new Set<string>();
    set.add(decId);
    openDecisionIdsBySession.set(sid, set);
  };

  const actionable: FlowItem[] = [];

  // 1. Runtime pending requests & host holds (strictly host-owned runtime signals).
  for (const s of activeSessions) {
    const pending = pendingBySession.get(s.id) ?? [];
    if (pending.length > 0) {
      runtimeNeedsYouBySession.set(s.id, pending.length);
      const proof = resolveProofForSessionIds([s.id], s.id);
      for (const req of pending) {
        const kind: FlowItemKind = req.kind === 'plan' ? 'plan' : req.kind === 'question' ? 'question' : 'approval';
        const revision = req.revision ?? String(req.since);
        const linkedWorkId = resolveWorkIdFor({ sessionId: s.id });
        const sandboxScope =
          req.requestId.startsWith('sandbox:') &&
          typeof req.input?.host === 'string' &&
          typeof req.input?.port === 'number'
            ? {
                heldId:
                  typeof req.input.heldId === 'string' && req.input.heldId
                    ? req.input.heldId
                    : req.requestId.slice('sandbox:'.length),
                host: req.input.host,
                port: req.input.port,
                protocol: typeof req.input.protocol === 'string' ? req.input.protocol : (req.networkContext?.protocol ?? 'http-connect'),
                ...(typeof req.input.projectKey === 'string' && req.input.projectKey ? { projectKey: req.input.projectKey } : {}),
              }
            : undefined;
        actionable.push({
          id: `req:${s.id}:${req.requestId}`,
          kind,
          sessionId: s.id,
          sessionTitle: s.title,
          projectName: normalizeProjectName(s.project.name),
          ...(s.backend ? { backend: s.backend } : {}),
          revision,
          title: pendingItemTitle(req),
          summary: pendingItemSummary(req, s),
          createdAt: req.since,
          ...(req.defaultToNo ? { defaultToNo: true } : {}),
          requestId: req.requestId,
          ...(sandboxScope ? { sandboxScope } : {}),
          ...(linkedWorkId ? { workId: linkedWorkId } : {}),
          ...(proof ? { proof } : {}),
        });
      }
    } else if (isHostHoldSession(s)) {
      runtimeNeedsYouBySession.set(s.id, 1);
      const detail = cleanText(s.agentNote || s.error || s.waitingFor || 'Session needs your attention.', 280);
      const revSeed = `${s.attention ?? 'hold'}:${s.lastActivity}:${s.agentNote ?? ''}:${s.error ?? ''}:${s.waitingFor ?? ''}`;
      const revision = s.pendingVersion ?? `hold:${s.lastActivity}:${shortDigest(revSeed)}`;
      const proof = resolveProofForSessionIds([s.id], s.id);
      const linkedWorkId = resolveWorkIdFor({ sessionId: s.id });
      actionable.push({
        id: `hold:${s.id}`,
        kind: 'hold',
        sessionId: s.id,
        sessionTitle: s.title,
        projectName: normalizeProjectName(s.project.name),
        ...(s.backend ? { backend: s.backend } : {}),
        revision,
        title: s.error ? 'Session error' : s.agentNote ? 'Agent hold' : 'Needs attention',
        summary: detail,
        createdAt: s.pendingSince ?? s.lastActivity,
        ...(linkedWorkId ? { workId: linkedWorkId } : {}),
        ...(proof ? { proof } : {}),
      });
    }
  }

  // Pick the most recent Goal per session (`createdAt` descending, then `updatedAt`, then `id`)
  // so an older exhausted Goal can NEVER shadow a newer completed or active Goal.
  const goalBySession = new Map<string, GoalRecord>();
  for (const g of goals) {
    const prev = goalBySession.get(g.sessionId);
    if (
      !prev ||
      g.createdAt > prev.createdAt ||
      (g.createdAt === prev.createdAt && g.updatedAt > prev.updatedAt) ||
      (g.createdAt === prev.createdAt && g.updatedAt === prev.updatedAt && g.id > prev.id)
    ) {
      goalBySession.set(g.sessionId, g);
    }
  }

  // 1B. Distinct Goal review items (blocked / exhausted / paused / recently met within 24h).
  // Strictly separate from runtime `needs_you` attention (never elevates AttentionKind or needsYouCount).
  for (const s of activeSessions) {
    const g = goalBySession.get(s.id);
    if (!g) continue;
    if (inputs.suppressedGoalIds?.has(g.id)) continue;
    if (g.status !== 'needs_human' && g.status !== 'exhausted' && g.status !== 'paused' && g.status !== 'met') {
      continue;
    }
    const metAt = g.completedAt ?? g.updatedAt;
    if (g.status === 'met' && now - metAt > GOAL_MET_WINDOW_MS) continue;

    const shortObjective = cleanText(g.objective, 96) || 'Goal';
    const latestAudit = latestSettledGoalAudit(g);
    const verified = isGoalVerified(g);
    const auditBackend: BackendId | undefined =
      latestAudit?.backend ??
      g.resolvedVerifyBackend ??
      (g.verifyBackend && g.verifyBackend !== 'auto' ? g.verifyBackend : undefined);
    const checkCommand = cleanText(g.lastCheck?.command ?? g.checkCommand, 160) || undefined;
    const checkOutput = g.lastCheck?.outputTail ? cleanText(g.lastCheck.outputTail, 280) : undefined;

    let title: string;
    let summary: string;
    let createdAt: number;
    let canResume = false;

    if (g.status === 'needs_human') {
      title = `Goal blocked: ${shortObjective}`;
      summary = cleanText(g.pauseReason || g.summary || g.objective, 280);
      createdAt = g.updatedAt;
      canResume = true;
    } else if (g.status === 'exhausted') {
      title = `Goal budget reached: ${shortObjective}`;
      summary = cleanText(`Turn ${g.turnsUsed}/${g.maxTurns} · ${g.pauseReason || g.summary || g.objective}`, 280);
      createdAt = g.completedAt ?? g.updatedAt;
      canResume = true;
    } else if (g.status === 'paused') {
      title = `Goal paused: ${shortObjective}`;
      summary = cleanText(g.pauseReason || g.objective, 280);
      createdAt = g.updatedAt;
      canResume = true;
    } else {
      title = `${verified ? 'Verified' : 'Completed'}: ${shortObjective}`;
      const parts: string[] = [];
      if (g.lastCheck) {
        const sec = (Math.max(0, g.lastCheck.durationMs) / 1000).toFixed(1);
        parts.push(`Check ${g.lastCheck.passed ? 'passed' : 'failed'}: ${g.lastCheck.command} (${sec}s)`);
      }
      if (latestAudit) {
        parts.push(
          latestAudit.status === 'approved'
            ? `Approved by ${latestAudit.backend}`
            : `Changes requested by ${latestAudit.backend}`,
        );
      }
      if (g.summary) parts.push(g.summary);
      summary = cleanText(parts.join(' · ') || g.objective, 280);
      createdAt = metAt;
    }

    let proof = resolveProofForSessionIds([s.id], s.id);
    if (!proof && g.status === 'met') {
      proof = {
        kind: 'constellation',
        label: 'Goal proof',
        sessionId: s.id,
      };
    }

    const linkedWorkId = resolveWorkIdFor({ goalId: g.id, sessionId: s.id });
    actionable.push({
      id: `goal:${g.id}`,
      kind: 'goal',
      sessionId: s.id,
      sessionTitle: s.title,
      projectName: normalizeProjectName(s.project.name),
      ...(s.backend ? { backend: s.backend } : {}),
      revision: String(g.revision),
      title: cleanText(title, 140) || 'Goal update',
      summary,
      createdAt,
      ...(linkedWorkId ? { workId: linkedWorkId } : {}),
      goalId: g.id,
      goalRevision: g.revision,
      goalStatus: g.status,
      goalVerified: verified,
      ...(g.lastCheck ? { goalCheckPassed: g.lastCheck.passed } : {}),
      ...(checkCommand ? { goalCheckCommand: checkCommand } : {}),
      ...(checkOutput ? { goalCheckOutput: checkOutput } : {}),
      ...(latestAudit ? { goalAuditVerdict: latestAudit.status as 'approved' | 'changes_required' } : {}),
      ...(auditBackend ? { goalAuditBackend: auditBackend } : {}),
      goalProgress: formatGoalProgress(g),
      ...(g.quotaPaceWarning ? { quotaPaceWarning: cleanText(g.quotaPaceWarning, 160) } : {}),
      ...(canResume ? { goalCanResume: true } : {}),
      ...(proof ? { proof } : {}),
    });
  }

  // 2. Open structured `decision` artifacts (untrusted agent presentation; NEVER elevates AttentionKind).
  for (const art of artifacts) {
    if (art.kind !== 'decision') continue;
    if (art.reviewState !== 'review' && art.reviewState !== 'draft') continue;
    const payload = parseDecisionPayload(art.content);
    if (payload?.resolvedAt !== undefined || payload?.withdrawnAt !== undefined) continue;
    const boundSession = art.sessionId ? sessionById.get(art.sessionId) : undefined;
    if (boundSession?.archived) continue;

    const sessionId = art.sessionId ?? '';
    const linkedArt = payload?.artifactId ? artifactById.get(payload.artifactId) : undefined;
    const proof =
      (linkedArt ? proofRefFromArtifact(linkedArt, sessionId) : undefined) ??
      (sessionId ? resolveProofForSessionIds([sessionId], sessionId) : undefined);

    const itemId = `dec:${art.id}`;
    if (sessionId) addOpenDecisionForSession(sessionId, itemId);
    if (Array.isArray(payload?.sessionIds)) {
      for (const sid of payload.sessionIds) {
        if (typeof sid === 'string' && sid.trim()) addOpenDecisionForSession(sid.trim(), itemId);
      }
    }

    const question = cleanText(payload?.question, 200) || cleanText(art.title, 200) || 'Decision';
    const summary = cleanText(payload?.reason || formatOptionsSummary(payload?.options) || art.title, 280);

    const linkedWorkId = resolveWorkIdFor({ sessionId });
    actionable.push({
      id: itemId,
      kind: 'decision',
      sessionId,
      sessionTitle: boundSession?.title ?? art.title,
      projectName: normalizeProjectName(boundSession?.project.name),
      ...(boundSession?.backend ? { backend: boundSession.backend } : {}),
      revision: String(art.revision),
      title: question,
      summary,
      createdAt: art.createdAt,
      artifactId: art.id,
      ...(linkedWorkId ? { workId: linkedWorkId } : {}),
      ...(proof ? { proof } : {}),
    });
  }

  // Order: runtime approvals/plans/questions oldest-first, then holds, then Goal review items (blocked/exhausted/paused before met), then open decisions.
  actionable.sort((a, b) => {
    const ba = actionableBucket(a.kind);
    const bb = actionableBucket(b.kind);
    if (ba !== bb) return ba - bb;
    if (a.kind === 'goal' && b.kind === 'goal') {
      const sa = goalFlowSubRank(a);
      const sb = goalFlowSubRank(b);
      if (sa !== sb) return sa - sb;
    }
    if (a.createdAt !== b.createdAt) return a.createdAt - b.createdAt;
    return a.id.localeCompare(b.id);
  });

  // Apply snooze suppression ONLY while `snoozedUntil > now && snooze.revision === item.revision`.
  const snoozeById = new Map<string, FlowSnoozeEntry>();
  for (const entry of snoozes) {
    snoozeById.set(entry.itemId, entry);
  }

  const decisions: FlowItem[] = [];
  const snoozed: FlowItem[] = [];
  for (const item of actionable) {
    const s = snoozeById.get(item.id);
    const itemSnoozed = Boolean(s && s.snoozedUntil > now && s.revision === item.revision);
    // Unify linked Goal + Work snoozes: snoozing a work item also suppresses its linked Goal card & goalsWaitingCount.
    const linkedWork = item.kind === 'goal' && item.workId ? workById.get(item.workId) : undefined;
    const ws = linkedWork ? snoozeById.get(`work:${linkedWork.id}`) : undefined;
    const workSnoozed = Boolean(ws && linkedWork && ws.snoozedUntil > now && ws.revision === String(linkedWork.revision));
    if (itemSnoozed || workSnoozed) {
      const snoozedUntil = Math.max(itemSnoozed ? s!.snoozedUntil : 0, workSnoozed ? ws!.snoozedUntil : 0);
      snoozed.push({ ...item, snoozedUntil });
    } else {
      decisions.push(item);
    }
  }

  const focus = decisions[0];

  // Counts: strictly split host-owned runtime needs-you vs open decision artifacts.
  let workingCount = 0;
  for (const s of activeSessions) {
    if (s.status === 'working') workingCount += 1;
  }
  let needsYouCount = 0;
  let openDecisionCount = 0;
  let goalsWaitingCount = 0;
  const unsnoozedGoalSessions = new Set<string>();
  for (const item of decisions) {
    if (isRuntimeNeedsYouKind(item.kind)) needsYouCount += 1;
    else if (item.kind === 'goal') {
      goalsWaitingCount += 1;
      if (item.sessionId) unsnoozedGoalSessions.add(item.sessionId);
    } else if (item.kind === 'decision') openDecisionCount += 1;
  }

  // 3. Completed recent outcomes (non-archived idle sessions with committed TurnBrief or outcome within 12h).
  // P2 #10: Exclude quiet-by-default suppressed routine sessions (when their latest Goal is suppressed and
  // they have no other actionable state) so clean quiet runs never emit ready streams or review highlights!
  const suppressedQuietSessionIds = new Set<string>();
  if (inputs.suppressedGoalIds && inputs.suppressedGoalIds.size > 0) {
    for (const s of activeSessions) {
      const latestGoal = goalBySession.get(s.id);
      if (!latestGoal || !inputs.suppressedGoalIds.has(latestGoal.id)) continue;
      if ((runtimeNeedsYouBySession.get(s.id) ?? 0) > 0) continue;
      if ((openDecisionIdsBySession.get(s.id)?.size ?? 0) > 0) continue;
      const settledAt = latestGoal.completedAt ?? latestGoal.updatedAt;
      // Only suppress if there was no fresh post-routine human/agent activity well after the quiet Goal settled.
      if (s.lastActivity <= settledAt + 5_000) {
        suppressedQuietSessionIds.add(s.id);
      }
    }
  }

  const outcomes: FlowItem[] = [];
  const recentOutcomeSessions = new Set<string>();
  for (const s of activeSessions) {
    if (s.status !== 'idle' && s.status !== 'not-running') continue;
    if ((runtimeNeedsYouBySession.get(s.id) ?? 0) > 0) continue;
    if (suppressedQuietSessionIds.has(s.id)) continue;

    const brief = latestBriefBySession.get(s.id);
    const briefTs = brief ? (brief.turnAt ?? brief.createdAt) : undefined;
    const hasRecentBrief = Boolean(brief && brief.text && briefTs !== undefined && now - briefTs <= OUTCOME_WINDOW_MS);
    const hasRecentOutcome = Boolean(s.outcome && now - s.lastActivity <= OUTCOME_WINDOW_MS);
    if (!hasRecentBrief && !hasRecentOutcome) continue;

    recentOutcomeSessions.add(s.id);
    const createdAt = hasRecentBrief ? briefTs! : s.lastActivity;
    const summary = hasRecentBrief ? cleanText(brief!.text, 280) : cleanText(s.outcome, 280);
    const proof = resolveProofForSessionIds([s.id], s.id);
    const linkedWorkId = resolveWorkIdFor({ sessionId: s.id });
    outcomes.push({
      id: `out:${s.id}:${hasRecentBrief ? brief!.id : s.lastActivity}`,
      kind: 'outcome',
      sessionId: s.id,
      sessionTitle: s.title,
      projectName: normalizeProjectName(s.project.name),
      ...(s.backend ? { backend: s.backend } : {}),
      revision: hasRecentBrief ? brief!.id : String(s.lastActivity),
      title: s.title,
      summary,
      createdAt,
      ...(linkedWorkId ? { workId: linkedWorkId } : {}),
      ...(proof ? { proof } : {}),
    });
  }
  outcomes.sort((a, b) => (b.createdAt !== a.createdAt ? b.createdAt - a.createdAt : a.id.localeCompare(b.id)));

  // 4. Workstreams: group root sessions rolling up child workers via `parent` / `reviewOf` / `MissionCohort`.
  const activeSet = new Set(activeSessions.map((s) => s.id));
  const parentOf = new Map<string, string>();
  const cohortChildrenByParent = new Map<string, Set<string>>();

  for (const s of activeSessions) {
    const p = s.parent ?? s.reviewOf;
    if (p && p !== s.id && activeSet.has(p)) {
      parentOf.set(s.id, p);
    }
  }
  for (const cohort of cohorts) {
    if (!activeSet.has(cohort.parentSession)) continue;
    const set = cohortChildrenByParent.get(cohort.parentSession) ?? new Set<string>();
    for (const member of cohort.members) {
      if (member.childSession === cohort.parentSession) continue;
      set.add(member.childSession);
      if (activeSet.has(member.childSession) && !parentOf.has(member.childSession)) {
        parentOf.set(member.childSession, cohort.parentSession);
      }
    }
    cohortChildrenByParent.set(cohort.parentSession, set);
  }

  const directChildrenBySession = new Map<string, Set<string>>();
  const addDirectChild = (parentId: string, childId: string) => {
    if (!parentId || !childId || parentId === childId) return;
    let set = directChildrenBySession.get(parentId);
    if (!set) {
      set = new Set<string>();
      directChildrenBySession.set(parentId, set);
    }
    set.add(childId);
  };
  for (const [childId, parentId] of parentOf) {
    addDirectChild(parentId, childId);
  }
  for (const [parentId, children] of cohortChildrenByParent) {
    for (const cid of children) addDirectChild(parentId, cid);
  }

  const resolveRoot = (sessionId: string): string => {
    let cur = sessionId;
    const seen = new Set<string>([cur]);
    while (true) {
      const next = parentOf.get(cur);
      if (!next || seen.has(next)) return cur;
      seen.add(next);
      cur = next;
    }
  };

  const workersByRoot = new Map<string, SessionSummary[]>();
  const rootSessions: SessionSummary[] = [];
  for (const s of activeSessions) {
    const rootId = resolveRoot(s.id);
    if (rootId === s.id) {
      rootSessions.push(s);
    } else {
      const list = workersByRoot.get(rootId) ?? [];
      list.push(s);
      workersByRoot.set(rootId, list);
    }
  }

  const deriveEphemeralStep = (root: SessionSummary, workers: SessionSummary[]): string | undefined => {
    const rootLive = liveBySession?.get(root.id);
    if (rootLive?.focus) return cleanText(rootLive.focus, 120);
    const activeTool = rootLive?.activeTools?.[rootLive.activeTools.length - 1];
    if (activeTool) return cleanText(activeTool.summary || activeTool.name, 120);
    const doing = root.checklist?.find((item) => item.state === 'doing');
    if (doing?.text) return cleanText(doing.text, 120);
    if (root.status === 'working' && root.glance) return cleanText(root.glance, 120);
    for (const w of workers) {
      if (w.status !== 'working') continue;
      const wLive = liveBySession?.get(w.id);
      if (wLive?.focus) return cleanText(`${w.title}: ${wLive.focus}`, 120);
      const wTool = wLive?.activeTools?.[wLive.activeTools.length - 1];
      if (wTool) return cleanText(`${w.title}: ${wTool.summary || wTool.name}`, 120);
      if (w.glance) return cleanText(`${w.title}: ${w.glance}`, 120);
    }
    return undefined;
  };

  const streams: FlowStream[] = rootSessions.map((root) => {
    const workers = workersByRoot.get(root.id) ?? [];
    const members = [root, ...workers];
    const memberIds = members.map((m) => m.id);

    const uniqueWorkerIds = new Set<string>(workers.map((w) => w.id));
    for (const cid of cohortChildrenByParent.get(root.id) ?? []) {
      if (cid !== root.id) uniqueWorkerIds.add(cid);
    }
    const workerCount = uniqueWorkerIds.size;
    let activeWorkers = 0;
    for (const w of workers) {
      if (w.status === 'working') activeWorkers += 1;
    }

    let streamNeedsYou = 0;
    const streamDecisionIds = new Set<string>();
    let lastActivity = root.lastActivity;
    for (const m of members) {
      streamNeedsYou += runtimeNeedsYouBySession.get(m.id) ?? 0;
      for (const decId of openDecisionIdsBySession.get(m.id) ?? []) {
        streamDecisionIds.add(decId);
      }
      if (m.lastActivity > lastActivity) lastActivity = m.lastActivity;
    }
    const streamOpenDecisions = streamDecisionIds.size;
    const goal = goalBySession.get(root.id);

    // State priority: host-owned needs_you > working > ready > idle.
    // Open decision artifacts NEVER promote stream state to 'needs_you'!
    let state: FlowStreamState;
    if (streamNeedsYou > 0) {
      state = 'needs_you';
    } else if (root.status === 'working' || activeWorkers > 0) {
      state = 'working';
    } else if (
      streamOpenDecisions > 0 ||
      recentOutcomeSessions.has(root.id) ||
      unsnoozedGoalSessions.has(root.id)
    ) {
      state = 'ready';
    } else {
      state = 'idle';
    }

    const rootBrief = latestBriefBySession.get(root.id);
    const summary = cleanText(rootBrief?.text || root.glance || root.outcome || root.waitingFor || '', 240);
    const ephemeralStep = state === 'working' ? deriveEphemeralStep(root, workers) : undefined;
    let proof = resolveProofForSessionIds(memberIds, root.id);
    if (!proof && workerCount > 0) {
      proof = {
        kind: 'constellation',
        label: `${workerCount} worker${workerCount === 1 ? '' : 's'}`,
        sessionId: root.id,
      };
    }

    const canBlindAudit = state === 'ready' && !root.reviewOf;
    const streamWorkId = resolveWorkIdFor({ sessionId: root.id });

    return {
      sessionId: root.id,
      title: root.title,
      projectName: normalizeProjectName(root.project.name),
      ...(root.backend ? { backend: root.backend } : {}),
      state,
      summary,
      ...(ephemeralStep ? { ephemeralStep } : {}),
      workerCount,
      activeWorkers,
      needsYouCount: streamNeedsYou,
      openDecisionCount: streamOpenDecisions,
      ...(goal ? { goalObjective: cleanText(goal.objective, 160), goalProgress: formatGoalProgress(goal) } : {}),
      ...(proof ? { proof } : {}),
      lastActivity,
      sourceLastActivity: root.lastActivity,
      ...(streamWorkId ? { workId: streamWorkId } : {}),
      ...(canBlindAudit ? { canBlindAudit: true } : {}),
    };
  });

  streams.sort((a, b) => {
    const sa = streamStateRank(a.state);
    const sb = streamStateRank(b.state);
    if (sa !== sb) return sa - sb;
    if (b.lastActivity !== a.lastActivity) return b.lastActivity - a.lastActivity;
    return a.sessionId.localeCompare(b.sessionId);
  });

  // 5. Single-Owner Work Ledger Projection (`workItems`, `unlinkedActiveSessions`, `runningWorkCount`).
  // Strictly derives runtime needs_you / working / stale / verified / snoozed from host runtime truth —
  // NEVER persists them on `work_items`, and NEVER lets untrusted work item text elevate attention!
  const goalByWorkId = new Map<string, GoalRecord>();
  const setNewestGoalForWork = (wid: string, g: GoalRecord) => {
    const prev = goalByWorkId.get(wid);
    if (
      !prev ||
      g.createdAt > prev.createdAt ||
      (g.createdAt === prev.createdAt && g.updatedAt > prev.updatedAt) ||
      (g.createdAt === prev.createdAt && g.updatedAt === prev.updatedAt && g.id > prev.id)
    ) {
      goalByWorkId.set(wid, g);
    }
  };
  for (const g of goals) {
    if (g.workId && workById.has(g.workId)) {
      setNewestGoalForWork(g.workId, g);
    }
  }
  for (const w of rawWorkItems) {
    for (const link of w.links ?? []) {
      if (link.kind === 'goal') {
        const g = goalById.get(link.target);
        if (g && (!g.workId || g.workId === w.id)) setNewestGoalForWork(w.id, g);
      }
    }
  }

  // Track which work items explicitly claim each session so downward traversal never spills into
  // an unrelated sibling or separately-tracked work item's session.
  const explicitWorkOwnersBySession = new Map<string, Set<string>>();
  const markSessionOwner = (sid: string | undefined, wid: string) => {
    if (!sid) return;
    let set = explicitWorkOwnersBySession.get(sid);
    if (!set) {
      set = new Set<string>();
      explicitWorkOwnersBySession.set(sid, set);
    }
    set.add(wid);
  };
  for (const w of rawWorkItems) {
    if (w.archivedAt != null) continue;
    markSessionOwner(w.delegateThread, w.id);
    const g = goalByWorkId.get(w.id);
    if (g?.sessionId) markSessionOwner(g.sessionId, w.id);
    for (const link of w.links ?? []) {
      if (link.kind === 'thread' && link.target) markSessionOwner(link.target, w.id);
    }
  }

  const includeArchivedWork = inputs.includeArchivedWork === true;
  const includeDoneWork = inputs.includeDoneWork !== false;
  const isWorkVisible = (w: WorkItem): boolean => {
    if (!includeArchivedWork && w.archivedAt != null) return false;
    if (!includeDoneWork && (w.status === 'done' || w.status === 'canceled')) return false;
    return true;
  };
  const visibleWorkIds = new Set<string>();
  for (const w of rawWorkItems) {
    if (isWorkVisible(w)) visibleWorkIds.add(w.id);
  }

  const allActiveChildrenByParent = new Map<string, WorkItem[]>();
  for (const w of rawWorkItems) {
    if (w.archivedAt != null || w.status === 'canceled') continue;
    if (w.parentId) {
      const parent = workById.get(w.parentId);
      if (parent && parent.spaceId !== w.spaceId) continue;
      const list = allActiveChildrenByParent.get(w.parentId) ?? [];
      list.push(w);
      allActiveChildrenByParent.set(w.parentId, list);
    }
  }

  const childrenByParent = new Map<string, WorkItem[]>();
  const topLevelWork: WorkItem[] = [];
  for (const w of rawWorkItems) {
    if (!visibleWorkIds.has(w.id)) continue;
    // If same-space parent is visible, nest under parent; if parent is hidden (or in another space),
    // surface still-open children at top-level so unfinished work is never hidden and spaces never leak.
    const parentInSameSpace = w.parentId ? workById.get(w.parentId)?.spaceId === w.spaceId : false;
    if (w.parentId && visibleWorkIds.has(w.parentId) && parentInSameSpace) {
      const list = childrenByParent.get(w.parentId) ?? [];
      list.push(w);
      childrenByParent.set(w.parentId, list);
    } else {
      topLevelWork.push(w);
    }
  }

function disambiguatedProjectLabelsByKey(items: readonly WorkItem[]): Map<string, string> {
  const keys = new Set<string>();
  for (const w of items) {
    const pk = w.projectKey?.trim();
    if (pk) keys.add(pk);
  }
  const byBase = new Map<string, string[]>();
  for (const pk of keys) {
    const base = normalizeProjectName(basename(pk)).toLowerCase();
    const list = byBase.get(base) ?? [];
    list.push(pk);
    byBase.set(base, list);
  }
  const collisions = new Map<string, string>();
  for (const group of byBase.values()) {
    if (group.length < 2) continue;
    const segmentsFor = (pk: string, depth: number): string => {
      const parts: string[] = [];
      let cur = pk.replace(/\/+$/, '') || pk;
      for (let i = 0; i < depth; i++) {
        const b = basename(cur);
        if (!b || b === cur) break;
        parts.unshift(b);
        const parent = dirname(cur);
        if (!parent || parent === cur) break;
        cur = parent;
      }
      return normalizeProjectName(parts.join('/') || basename(pk));
    };
    const maxDepth = Math.max(
      2,
      ...group.map((pk) => pk.replace(/\/+$/, '').split('/').filter(Boolean).length),
    );
    let depth = 2;
    let resolvedUnique = false;
    while (depth <= maxDepth) {
      const seen = new Set<string>();
      let unique = true;
      for (const pk of group) {
        const lbl = segmentsFor(pk, depth).toLowerCase();
        if (seen.has(lbl)) {
          unique = false;
          break;
        }
        seen.add(lbl);
      }
      if (unique) {
        resolvedUnique = true;
        break;
      }
      depth += 1;
    }
    for (const pk of group) {
      collisions.set(pk, resolvedUnique ? segmentsFor(pk, depth) : normalizeProjectName(pk));
    }
  }
  return collisions;
}

  const collidingProjectNames = disambiguatedProjectLabelsByKey(rawWorkItems);
  const hasOwnNeedsYouByWorkId = new Map<string, boolean>();
  const unmetDepsByWorkId = new Map<string, Array<{ id: string; title: string; archived: boolean }>>();

  const projectWorkItem = (w: WorkItem, depth: number): FlowWorkItem => {
    const links = w.links ?? [];
    let linkedGoal = goalByWorkId.get(w.id);
    if (!linkedGoal && w.delegateThread) {
      const candidate = goalBySession.get(w.delegateThread);
      if (
        candidate &&
        (!candidate.workId || candidate.workId === w.id) &&
        (!workIdByGoalId.has(candidate.id) || workIdByGoalId.get(candidate.id) === w.id)
      ) {
        linkedGoal = candidate;
      }
    }

    const directSessionIds = new Set<string>();
    if (w.delegateThread) directSessionIds.add(w.delegateThread);
    if (linkedGoal?.sessionId) directSessionIds.add(linkedGoal.sessionId);
    for (const link of links) {
      if (link.kind === 'thread' && link.target) directSessionIds.add(link.target);
    }

    // Scope runtime signals strictly to sessions explicitly linked to THIS work item plus their
    // own direct descendants — NEVER climbing up to a shared root and pulling in sibling workers!
    const runtimeSessionIds = new Set<string>(directSessionIds);
    const bfsQueue = [...directSessionIds];
    while (bfsQueue.length > 0) {
      const cur = bfsQueue.shift()!;
      for (const childSid of directChildrenBySession.get(cur) ?? []) {
        if (runtimeSessionIds.has(childSid)) continue;
        if (inputs.foreignSessionIds?.has(childSid)) continue;
        const childGoal = goalBySession.get(childSid);
        if (childGoal && childGoal.spaceId !== w.spaceId) continue;
        const owners = explicitWorkOwnersBySession.get(childSid);
        if (owners && owners.size > 0) {
          let belongsToOtherWork = true;
          let ownedByForeignSpace = false;
          for (const ownerId of owners) {
            const ownerWork = workById.get(ownerId) ?? inputs.resolveWorkItemById?.(ownerId);
            if (ownerWork && ownerWork.spaceId !== w.spaceId) {
              ownedByForeignSpace = true;
              break;
            }
            if (ownerId === w.id || (ownerWork && ownerWork.parentId === w.id && ownerWork.spaceId === w.spaceId)) {
              belongsToOtherWork = false;
            }
          }
          if (ownedByForeignSpace || belongsToOtherWork) continue;
        }
        runtimeSessionIds.add(childSid);
        bfsQueue.push(childSid);
      }
    }

    let primarySession: SessionSummary | undefined;
    if (linkedGoal?.sessionId) primarySession = sessionById.get(linkedGoal.sessionId);
    if (!primarySession && w.delegateThread) primarySession = sessionById.get(w.delegateThread);
    if (!primarySession) {
      for (const sid of directSessionIds) {
        const found = sessionById.get(sid);
        if (found) {
          primarySession = found;
          break;
        }
      }
    }

    let itemNeedsYou = 0;
    let ownNeedsYou = 0;
    let working = false;
    let latestLinkedActivity = 0;
    const workingSessions: SessionSummary[] = [];
    const seenWorkingSessionIds = new Set<string>();
    const addWorkingSession = (sess: SessionSummary | undefined) => {
      if (!sess || sess.archived || sess.status !== 'working' || seenWorkingSessionIds.has(sess.id)) return;
      seenWorkingSessionIds.add(sess.id);
      workingSessions.push(sess);
    };
    if (primarySession && runtimeSessionIds.has(primarySession.id)) {
      addWorkingSession(primarySession);
    }
    for (const sid of runtimeSessionIds) {
      const sidNeedsYou = runtimeNeedsYouBySession.get(sid) ?? 0;
      itemNeedsYou += sidNeedsYou;
      if (sidNeedsYou > 0) {
        const owners = explicitWorkOwnersBySession.get(sid);
        const ownedByChildOnly =
          !directSessionIds.has(sid) &&
          Boolean(
            owners &&
              owners.size > 0 &&
              !owners.has(w.id) &&
              Array.from(owners).some((oid) => {
                const ow = workById.get(oid);
                return ow?.parentId === w.id && ow.spaceId === w.spaceId;
              }),
          );
        if (!ownedByChildOnly) {
          ownNeedsYou += sidNeedsYou;
        }
      }
      const sess = sessionById.get(sid);
      if (sess && !sess.archived) {
        if (sess.status === 'working') {
          working = true;
          addWorkingSession(sess);
        }
        if (sess.lastActivity > latestLinkedActivity) latestLinkedActivity = sess.lastActivity;
      }
    }
    hasOwnNeedsYouByWorkId.set(
      w.id,
      ownNeedsYou > 0 || (w.status !== 'done' && w.status !== 'canceled' && linkedGoal?.status === 'needs_human'),
    );

    const isTerminalWork = w.status === 'done' || w.status === 'canceled' || w.archivedAt != null;

    // Live presence (`ephemeralStep`, `activeBackends`, `activeWorkerCount`) strictly when actively working & non-terminal.
    let ephemeralStep: string | undefined;
    let activeBackends: BackendId[] | undefined;
    let activeWorkerCount: number | undefined;
    if (working && !isTerminalWork && workingSessions.length > 0) {
      const seenBackends = new Set<BackendId>();
      const backendList: BackendId[] = [];
      for (const sess of workingSessions) {
        const b: BackendId = sess.backend ?? 'claude';
        if (!seenBackends.has(b)) {
          seenBackends.add(b);
          backendList.push(b);
        }
      }
      if (backendList.length > 0) activeBackends = backendList;
      if (workingSessions.length > 1) activeWorkerCount = workingSessions.length;

      for (const sess of workingSessions) {
        const live = liveBySession?.get(sess.id);
        const rawFocus = live?.focus ? sanitizeBriefLabel(live.focus, 72) : '';
        if (rawFocus) {
          ephemeralStep = rawFocus;
          break;
        }
        const activeTool = live?.activeTools?.[live.activeTools.length - 1];
        const rawTool = activeTool ? sanitizeBriefLabel(activeTool.summary || activeTool.name, 72) : '';
        if (rawTool) {
          ephemeralStep = rawTool;
          break;
        }
        const doing = sess.checklist?.find((item) => item.state === 'doing');
        const rawDoing = doing?.text ? sanitizeBriefLabel(doing.text, 72) : '';
        if (rawDoing) {
          ephemeralStep = rawDoing;
          break;
        }
        const rawGlance = sess.glance ? sanitizeBriefLabel(sess.glance, 72) : '';
        if (rawGlance) {
          ephemeralStep = rawGlance;
          break;
        }
      }
    }

    const verified = linkedGoal ? isGoalVerified(linkedGoal) : undefined;
    const latestAudit = linkedGoal ? latestSettledGoalAudit(linkedGoal) : undefined;
    const auditBackend: BackendId | undefined = linkedGoal
      ? latestAudit?.backend ??
        linkedGoal.resolvedVerifyBackend ??
        (linkedGoal.verifyBackend && linkedGoal.verifyBackend !== 'auto' ? linkedGoal.verifyBackend : undefined)
      : undefined;
    const checkCommand = linkedGoal ? cleanText(linkedGoal.lastCheck?.command ?? linkedGoal.checkCommand, 160) || undefined : undefined;
    const checkOutput = linkedGoal?.lastCheck?.outputTail ? cleanText(linkedGoal.lastCheck.outputTail, 280) : undefined;
    const goalCanResume = linkedGoal
      ? linkedGoal.status === 'needs_human' || linkedGoal.status === 'exhausted' || linkedGoal.status === 'paused'
      : false;

    const workSnooze = snoozeById.get(`work:${w.id}`);
    const goalSnooze = linkedGoal ? snoozeById.get(`goal:${linkedGoal.id}`) : undefined;
    let snoozedUntil: number | undefined;
    let snoozeVersion: number | undefined;
    if (workSnooze && workSnooze.snoozedUntil > now && workSnooze.revision === String(w.revision)) {
      snoozedUntil = workSnooze.snoozedUntil;
      snoozeVersion = workSnooze.snoozeVersion;
    } else if (goalSnooze && linkedGoal && goalSnooze.snoozedUntil > now && goalSnooze.revision === String(linkedGoal.revision)) {
      snoozedUntil = goalSnooze.snoozedUntil;
      snoozeVersion = goalSnooze.snoozeVersion;
    }

    const stale =
      w.status === 'active' &&
      !working &&
      itemNeedsYou === 0 &&
      now - Math.max(w.updatedAt, latestLinkedActivity) >= stallThresholdMs;

    let derivedState: FlowWorkDerivedState;
    if (w.status === 'done') {
      derivedState = 'done';
    } else if (w.status === 'canceled') {
      derivedState = 'canceled';
    } else if (itemNeedsYou > 0) {
      derivedState = 'needs_you';
    } else if (working) {
      derivedState = 'working';
    } else if (w.status === 'review') {
      derivedState = 'review';
    } else if (w.status === 'blocked') {
      derivedState = 'blocked';
    } else if (w.status === 'active') {
      derivedState = 'active';
    } else {
      derivedState = 'pending';
    }

    // Build typed proof outputs (`uncommittedChanges | commits | pullRequest | artifact | preview`).
    const proofs: FlowWorkProof[] = [];
    const seenProofKeys = new Set<string>();
    const pushProof = (p: FlowWorkProof, dedupeKey: string) => {
      if (seenProofKeys.has(dedupeKey)) return;
      seenProofKeys.add(dedupeKey);
      proofs.push(p);
    };

    const landedOidByTarget = new Map<string, string>();
    for (const l of links) {
      if (isHostLandingReceiptLink(l) && l.target) {
        const canon = resolveWorktreeRootSync(l.target);
        landedOidByTarget.set(canon, l.version!.trim().toLowerCase());
      }
    }
    const isTargetUnlanded = (target: string): boolean => {
      const canon = resolveWorktreeRootSync(target);
      const landedOid = landedOidByTarget.get(canon);
      if (!landedOid) return true;
      const currentHead = readGitHeadOidSync(canon);
      if (!currentHead) return true;
      return landedOid !== currentHead.toLowerCase();
    };
    let worktreePath: string | undefined;
    let hasUnlandedWorktree = false;

    for (const link of links) {
      if (link.kind === 'pr') {
        pushProof(
          {
            kind: 'pullRequest',
            label: cleanText(link.target, 120) || 'Pull Request',
            target: link.target,
            ...(link.version ? { version: link.version } : {}),
          },
          `pr:${link.target}`,
        );
      } else if (link.kind === 'worktree') {
        if (!worktreePath) worktreePath = link.target;
        if (link.role !== 'outcome' && isTargetUnlanded(link.target)) {
          hasUnlandedWorktree = true;
        }
        pushProof(
          {
            kind: 'commits',
            label:
              link.role === 'outcome'
                ? link.version
                  ? `Landed ${link.version.slice(0, 8)}`
                  : 'Landed commits'
                : 'Worktree branch',
            ...(primarySession ? { sessionId: primarySession.id } : {}),
            target: link.target,
            ...(link.version ? { version: link.version } : {}),
          },
          `wt:${link.role}:${link.target}`,
        );
      } else if (link.kind === 'artifact') {
        const art = artifactById.get(link.target);
        if (art?.kind === 'preview') {
          const port = parsePreviewPort(art.content);
          pushProof(
            {
              kind: 'preview',
              label: cleanText(art.title, 80) || (port ? `localhost:${port}` : 'Live Preview'),
              ...(art.sessionId ?? primarySession?.id ? { sessionId: art.sessionId ?? primarySession?.id } : {}),
              artifactId: art.id,
              artifactKind: 'preview',
              ...(port !== undefined ? { port } : {}),
              ...(link.version ? { version: link.version } : {}),
            },
            `art:${art.id}`,
          );
        } else if (art?.kind === 'diff') {
          pushProof(
            {
              kind: 'uncommittedChanges',
              label: cleanText(art.title, 80) || 'Changes',
              ...(art.sessionId ?? primarySession?.id ? { sessionId: art.sessionId ?? primarySession?.id } : {}),
              artifactId: art.id,
              artifactKind: 'diff',
              ...(link.version ? { version: link.version } : {}),
            },
            `art:${art.id}`,
          );
        } else {
          pushProof(
            {
              kind: 'artifact',
              label: cleanText(art?.title, 80) || cleanText(link.target, 80) || 'Artifact',
              ...(art?.sessionId ?? primarySession?.id ? { sessionId: art?.sessionId ?? primarySession?.id } : {}),
              artifactId: link.target,
              ...(art ? { artifactKind: art.kind } : {}),
              ...(link.version ? { version: link.version } : {}),
            },
            `art:${link.target}`,
          );
        }
      }
    }

    const sessionIdList = [...runtimeSessionIds];
    for (const sid of sessionIdList) {
      const sess = sessionById.get(sid);
      if (sess && (WORKTREE_PATH_RE.test(sess.cwd) || isLinkedGitWorktreeSync(sess.cwd))) {
        if (!worktreePath) worktreePath = sess.cwd;
        if (isTargetUnlanded(sess.cwd)) hasUnlandedWorktree = true;
      }
      if (dirtySessionIds?.has(sid)) {
        pushProof(
          {
            kind: 'uncommittedChanges',
            label: 'Uncommitted changes',
            sessionId: sid,
          },
          `dirty:${sid}`,
        );
      }
      for (const art of proofArtifactsBySession.get(sid) ?? []) {
        if (art.kind === 'preview') {
          const port = parsePreviewPort(art.content);
          pushProof(
            {
              kind: 'preview',
              label: cleanText(art.title, 80) || (port ? `localhost:${port}` : 'Live Preview'),
              sessionId: art.sessionId ?? sid,
              artifactId: art.id,
              artifactKind: 'preview',
              ...(port !== undefined ? { port } : {}),
            },
            `art:${art.id}`,
          );
        } else if (art.kind === 'diff') {
          pushProof(
            {
              kind: 'uncommittedChanges',
              label: cleanText(art.title, 80) || 'Changes',
              sessionId: art.sessionId ?? sid,
              artifactId: art.id,
              artifactKind: 'diff',
            },
            `art:${art.id}`,
          );
        } else {
          pushProof(
            {
              kind: 'artifact',
              label: cleanText(art.title, 80) || 'Artifact',
              sessionId: art.sessionId ?? sid,
              artifactId: art.id,
              artifactKind: art.kind,
            },
            `art:${art.id}`,
          );
        }
      }
    }

    const proof = primarySession
      ? resolveProofForSessionIds(sessionIdList, primarySession.id)
      : undefined;

    const kind: WorkKind = w.kind === 'milestone' ? 'milestone' : 'task';
    const validChildren = allActiveChildrenByParent.get(w.id) ?? [];
    const hasMilestoneProgress = kind === 'milestone' || validChildren.length > 0;
    const milestoneTotalCount = hasMilestoneProgress ? validChildren.length : undefined;
    const milestoneDoneCount = hasMilestoneProgress
      ? validChildren.filter((c) => c.status === 'done').length
      : undefined;
    const milestoneCompleted = hasMilestoneProgress
      ? validChildren.length >= 1 && milestoneDoneCount === validChildren.length
      : undefined;

    let milestoneId: string | undefined;
    let milestoneTitle: string | undefined;
    if (w.parentId) {
      const parentItem = workById.get(w.parentId) ?? inputs.resolveWorkItemById?.(w.parentId);
      // Strict same-space boundary: NEVER expose a milestone title across spaces (even for legacy rows).
      if (parentItem && parentItem.kind === 'milestone' && parentItem.spaceId === w.spaceId) {
        milestoneId = parentItem.id;
        milestoneTitle = sanitizeBriefLabel(parentItem.title, 80) || 'Milestone';
      }
    }

    const disambiguatedProject = w.projectKey ? collidingProjectNames.get(w.projectKey.trim()) : undefined;
    let projectName: string;
    if (disambiguatedProject) {
      projectName = disambiguatedProject;
    } else if (primarySession) {
      projectName = normalizeProjectName(primarySession.project.name);
    } else if (w.projectKey) {
      projectName = normalizeProjectName(basename(w.projectKey));
    } else if (kind === 'milestone' && validChildren.length > 0) {
      const childProjects = new Set<string>();
      for (const c of validChildren) {
        const ck = c.projectKey?.trim();
        if (ck) {
          childProjects.add(collidingProjectNames.get(ck) ?? normalizeProjectName(basename(ck)));
        }
      }
      if (childProjects.size === 1) {
        projectName = Array.from(childProjects)[0]!;
      } else if (childProjects.size > 1) {
        projectName = 'Multi-repo';
      } else {
        projectName = 'Workspace';
      }
    } else {
      projectName = 'Workspace';
    }

    const subItems =
      depth === 0
        ? (childrenByParent.get(w.id) ?? []).map((child) => projectWorkItem(child, 1))
        : [];

    const cleanDesc = w.description ? cleanText(w.description, 400) || undefined : undefined;
    const cleanOutcome = w.outcomeNote ? cleanText(w.outcomeNote, 280) || undefined : undefined;
    const cleanBlocked = w.blockedNote ? cleanText(w.blockedNote, 280) || undefined : undefined;

    // Resolve unmet same-space `dependsOn` items matching `server/work.ts` (`dep.status !== 'done'`,
    // including canceled or archived non-done blockers; max 3 for UI display summary, while tracking
    // ALL unmet non-archived dependency IDs/records for exact `isDownstreamBlockedOnly` classification).
    const blockingDependencies: FlowWorkBlockingDependency[] = [];
    const allUnmetDeps: Array<{ id: string; title: string; archived: boolean }> = [];
    if (!isTerminalWork && Array.isArray(w.dependsOn) && w.dependsOn.length > 0) {
      const seenDeps = new Set<string>();
      for (const depId of w.dependsOn) {
        if (!depId || depId === w.id || seenDeps.has(depId)) continue;
        seenDeps.add(depId);
        const dep = workById.get(depId) ?? inputs.resolveWorkItemById?.(depId);
        if (!dep) {
          if (inputs.resolveWorkItemById) {
            allUnmetDeps.push({ id: depId, title: depId, archived: true });
            if (blockingDependencies.length < 3) {
              blockingDependencies.push({
                id: depId,
                title: sanitizeBriefLabel(depId, 80) || 'Missing dependency',
                status: 'pending',
                archived: true,
              });
            }
          }
          continue;
        }
        if (dep.status === 'done') continue;
        const isForeignSpace = dep.spaceId !== w.spaceId;
        const depArchived = dep.archivedAt != null || isForeignSpace;
        allUnmetDeps.push({ id: dep.id, title: dep.title, archived: depArchived });
        if (blockingDependencies.length < 3) {
          blockingDependencies.push({
            id: dep.id,
            title: isForeignSpace
              ? 'Dependency in another space'
              : sanitizeBriefLabel(dep.title, 80) || 'Untitled work',
            status: dep.status,
            ...(depArchived ? { archived: true } : {}),
          });
        }
      }
    }
    if (allUnmetDeps.length > 0) {
      unmetDepsByWorkId.set(w.id, allUnmetDeps);
    }

    // Strictly distinguish Stuck (agent hit a wall) from Needs you (human approval/plan/question/needs_human).
    const isSnoozed = snoozedUntil !== undefined && snoozedUntil > now;
    const isNeedsYou =
      itemNeedsYou > 0 || derivedState === 'needs_you' || linkedGoal?.status === 'needs_human';
    const checkFailed = linkedGoal?.lastCheck?.passed === false;
    const auditChangesRequired = latestAudit?.status === 'changes_required';
    const budgetExhausted = linkedGoal?.status === 'exhausted';
    const hasBlockingDeps = blockingDependencies.length > 0;
    const isBlockedStatus = w.status === 'blocked' || derivedState === 'blocked';
    const stuck =
      !isTerminalWork &&
      !isSnoozed &&
      !isNeedsYou &&
      (isBlockedStatus ||
        stale ||
        budgetExhausted ||
        checkFailed ||
        auditChangesRequired ||
        hasBlockingDeps);

    let stuckReason: string | undefined;
    if (stuck) {
      if (checkFailed) {
        stuckReason = 'Check failed';
      } else if (auditChangesRequired) {
        stuckReason = 'Audit requested changes';
      } else if (budgetExhausted) {
        stuckReason = 'Turn budget exhausted';
      } else if (hasBlockingDeps) {
        stuckReason = 'Blocked by dependency';
      } else if (stale) {
        stuckReason = 'Session stalled';
      } else {
        stuckReason = sanitizeBriefLabel(w.blockedNote, 72) || 'Blocked';
      }
    }

    return {
      id: w.id,
      spaceId: w.spaceId,
      kind,
      ...(w.projectKey ? { projectKey: w.projectKey } : {}),
      projectName,
      ...(w.parentId ? { parentId: w.parentId } : {}),
      ...(milestoneId ? { milestoneId } : {}),
      ...(milestoneTitle ? { milestoneTitle } : {}),
      title: cleanText(w.title, 160) || 'Untitled work',
      ...(cleanDesc ? { description: cleanDesc } : {}),
      status: w.status,
      derivedState,
      ...(verified !== undefined ? { verified } : {}),
      ...(stale ? { stale: true } : {}),
      ...(snoozedUntil !== undefined ? { snoozedUntil } : {}),
      ...(snoozeVersion !== undefined ? { snoozeVersion } : {}),
      needsYouCount: itemNeedsYou,
      working,
      ...(ephemeralStep ? { ephemeralStep } : {}),
      ...(activeBackends ? { activeBackends } : {}),
      ...(activeWorkerCount !== undefined ? { activeWorkerCount } : {}),
      ...(stuck ? { stuck: true } : {}),
      ...(stuckReason ? { stuckReason } : {}),
      ...(milestoneTotalCount !== undefined ? { milestoneTotalCount } : {}),
      ...(milestoneDoneCount !== undefined ? { milestoneDoneCount } : {}),
      ...(milestoneCompleted !== undefined ? { milestoneCompleted } : {}),
      ...(blockingDependencies.length > 0 ? { blockingDependencies } : {}),
      ...(primarySession ? { sessionId: primarySession.id } : w.delegateThread ? { sessionId: w.delegateThread } : {}),
      ...(w.delegateThread ? { delegateThread: w.delegateThread } : {}),
      ...(primarySession?.backend ? { backend: primarySession.backend } : {}),
      ...(linkedGoal
        ? {
            goalId: linkedGoal.id,
            goalRevision: linkedGoal.revision,
            goalStatus: linkedGoal.status,
            ...(linkedGoal.lastCheck ? { goalCheckPassed: linkedGoal.lastCheck.passed } : {}),
            ...(checkCommand ? { goalCheckCommand: checkCommand } : {}),
            ...(checkOutput ? { goalCheckOutput: checkOutput } : {}),
            ...(latestAudit ? { goalAuditVerdict: latestAudit.status as 'approved' | 'changes_required' } : {}),
            ...(auditBackend ? { goalAuditBackend: auditBackend } : {}),
            goalProgress: formatGoalProgress(linkedGoal),
            ...(goalCanResume ? { goalCanResume: true } : {}),
          }
        : {}),
      ...(hasUnlandedWorktree ? { hasUnlandedWorktree: true } : {}),
      ...(worktreePath ? { worktreePath } : {}),
      proofs,
      ...(proof ? { proof } : {}),
      dependsOn: w.dependsOn,
      ...(cleanOutcome ? { outcomeNote: cleanOutcome } : {}),
      ...(cleanBlocked ? { blockedNote: cleanBlocked } : {}),
      revision: w.revision,
      ...(w.shippedAt !== undefined ? { shippedAt: w.shippedAt } : {}),
      ...(w.shippedBy ? { shippedBy: w.shippedBy } : {}),
      ...(w.archivedAt !== undefined ? { archivedAt: w.archivedAt } : {}),
      createdAt: w.createdAt,
      updatedAt: w.updatedAt,
      subItems,
      links,
    };
  };

  const projectedWorkItems = topLevelWork.map((w) => projectWorkItem(w, 0));

  // Second pass: mark `isDownstreamBlockedOnly` when a task is `stuck === true` solely because of
  // unmet `dependsOn` items AND at least one unfinished dependency is already actively working or
  // actionable in `Now` (and the task has NO independent failure).
  const projectedById = new Map<string, FlowWorkItem>();
  const indexProjected = (list: readonly FlowWorkItem[]) => {
    for (const item of list) {
      projectedById.set(item.id, item);
      if (item.subItems.length > 0) indexProjected(item.subItems);
    }
  };
  indexProjected(projectedWorkItems);

  // Normalize whitespace & strip control chars WITHOUT truncating, so `isDependencyBlockedNote`
  // compares against the FULL raw untruncated `blockedNote` (never fooled by blockers past char 280!).
  const normalizeFullBlockedNote = (raw: string | undefined | null): string => {
    if (!raw) return '';
    return cleanText(raw, Number.MAX_SAFE_INTEGER).toLowerCase();
  };

  const isDependencyBlockedNote = (item: FlowWorkItem): boolean => {
    // Compare against the RAW untruncated `WorkItem.blockedNote` (before 280-char UI truncation).
    const rawNote = workById.get(item.id)?.blockedNote ?? item.blockedNote;
    const normalized = normalizeFullBlockedNote(rawNote);
    if (!normalized) return true;
    if (
      normalized === 'waiting on unfinished dependencies' ||
      normalized === 'waiting on unfinished dependencies.' ||
      normalized === 'blocked by dependency' ||
      normalized === 'blocked by dependency.'
    ) {
      return true;
    }
    const unmet = unmetDepsByWorkId.get(item.id);
    if (!unmet || unmet.length === 0) return false;
    const buildCandidates = (list: ReadonlyArray<{ id: string; title: string }>): string[] => {
      const titles = list.map((u) => u.title).join(', ');
      const ids = list.map((u) => u.id).join(', ');
      const titledWithIds = list
        .map((u) => (u.title && u.title !== u.id ? `${u.title} (${u.id})` : u.id))
        .join(', ');
      return [
        `Waiting on unfinished dependencies: ${titles}`,
        `Waiting on unfinished dependencies: ${titles}.`,
        `Waiting on unfinished dependencies: ${titledWithIds}`,
        `Waiting on unfinished dependencies: ${titledWithIds}.`,
        `Waiting on unfinished dependencies: ${ids}`,
        `Waiting on unfinished dependencies: ${ids}.`,
        `Landed commits, but waiting on unfinished dependencies: ${titles}`,
        `Landed commits, but waiting on unfinished dependencies: ${titles}.`,
        `Landed commits, but waiting on unfinished dependencies: ${titledWithIds}`,
        `Landed commits, but waiting on unfinished dependencies: ${titledWithIds}.`,
      ];
    };
    const candidates = buildCandidates(unmet);
    if (item.dependsOn.length > unmet.length) {
      const allDepRecords = item.dependsOn.map((depId) => {
        const dep = workById.get(depId) ?? inputs.resolveWorkItemById?.(depId);
        return { id: depId, title: dep?.title ?? depId };
      });
      candidates.push(...buildCandidates(allDepRecords));
    }
    return candidates.some((candidate) => {
      const full = normalizeFullBlockedNote(candidate);
      if (full === normalized) return true;
      // Host storage (`MAX_WORK_NOTE_CHARS = 500` in `server/work.ts`) caps stored notes at 500 chars
      // (both plain `.slice(0, 500)` from `syncWorkForGoalTransition` and `capText` ellipsis truncation).
      if (candidate.length > MAX_WORK_NOTE_CHARS) {
        if (normalizeFullBlockedNote(candidate.slice(0, MAX_WORK_NOTE_CHARS)) === normalized) {
          return true;
        }
        if (normalizeFullBlockedNote(`${candidate.slice(0, MAX_WORK_NOTE_CHARS - 1)}…`) === normalized) {
          return true;
        }
      }
      return false;
    });
  };

  const hasIndependentFailureOrNeedsYou = (item: FlowWorkItem): boolean => {
    if (item.needsYouCount > 0 || item.derivedState === 'needs_you' || item.goalStatus === 'needs_human') {
      return true;
    }
    if (
      item.goalCheckPassed === false ||
      item.goalAuditVerdict === 'changes_required' ||
      item.goalStatus === 'exhausted' ||
      item.stale === true
    ) {
      return true;
    }
    if ((item.status === 'blocked' || item.derivedState === 'blocked') && !isDependencyBlockedNote(item)) {
      return true;
    }
    return false;
  };

  const isDepActiveOrActionableInNow = (depId: string, visited: Set<string>): boolean => {
    if (visited.has(depId)) return false;
    visited.add(depId);
    const dep = projectedById.get(depId);
    if (!dep || dep.archivedAt != null || dep.status === 'done' || dep.status === 'canceled') return false;
    // Raw `kind: 'milestone'` containers are NEVER surfaced directly in `Now` or `workBriefItems`,
    // so a milestone only absorbs downstream visibility if at least one concrete child task is active
    // or actionable in `Now` (never merely because the milestone container itself is blocked!).
    if (dep.kind === 'milestone') {
      return dep.subItems.some((sub) => isDepActiveOrActionableInNow(sub.id, visited));
    }
    if (dep.snoozedUntil !== undefined && dep.snoozedUntil > now) return false;
    if (dep.working || dep.derivedState === 'working') return true;
    if (dep.needsYouCount > 0 || dep.derivedState === 'needs_you' || dep.goalStatus === 'needs_human') return true;
    if (
      dep.derivedState === 'review' ||
      dep.status === 'review' ||
      dep.hasUnlandedWorktree === true ||
      (dep.verified === true && !dep.working)
    ) {
      return true;
    }
    if (dep.stuck === true) {
      if (hasIndependentFailureOrNeedsYou(dep)) return true;
      const unmetDepIds = unmetDepsByWorkId.get(dep.id)?.filter((u) => !u.archived).map((u) => u.id) ?? [];
      if (unmetDepIds.length > 0) {
        return unmetDepIds.some((id) => isDepActiveOrActionableInNow(id, visited));
      }
      return true;
    }
    return false;
  };

  const markDownstreamBlockedOnly = (list: FlowWorkItem[]) => {
    for (const item of list) {
      if (item.subItems.length > 0) markDownstreamBlockedOnly(item.subItems);
      const unmetDeps = unmetDepsByWorkId.get(item.id) ?? [];
      if (
        item.stuck === true &&
        unmetDeps.length > 0 &&
        !hasIndependentFailureOrNeedsYou(item)
      ) {
        const hasActiveOrActionableDep = unmetDeps.some(
          (bd) => !bd.archived && isDepActiveOrActionableInNow(bd.id, new Set([item.id])),
        );
        if (hasActiveOrActionableDep) {
          item.isDownstreamBlockedOnly = true;
        }
      }
    }
  };
  markDownstreamBlockedOnly(projectedWorkItems);

  projectedWorkItems.sort((a, b) => {
    const ra = workDerivedStateRank(a.derivedState);
    const rb = workDerivedStateRank(b.derivedState);
    if (ra !== rb) return ra - rb;
    if (b.updatedAt !== a.updatedAt) return b.updatedAt - a.updatedAt;
    return a.id.localeCompare(b.id);
  });

  const runningWorkCount = projectedWorkItems.filter(
    (w) => w.working || w.subItems.some((sub) => sub.working),
  ).length;

  const unlinkedActiveSessions: FlowUnlinkedSession[] = [];
  for (const root of rootSessions) {
    if (root.reviewOf) continue;
    if (inputs.foreignSessionIds?.has(root.id)) continue;
    const workers = workersByRoot.get(root.id) ?? [];
    const anyLinked =
      linkedSessionIdsAnyWork.has(root.id) ||
      workers.some((w) => linkedSessionIdsAnyWork.has(w.id));
    if (anyLinked) continue;
    const brief = latestBriefBySession.get(root.id);
    const summary = cleanText(brief?.text || root.glance || root.outcome || '', 180) || undefined;
    unlinkedActiveSessions.push({
      sessionId: root.id,
      title: root.title,
      projectName: normalizeProjectName(root.project.name),
      ...(root.backend ? { backend: root.backend } : {}),
      status: root.status,
      lastActivity: root.lastActivity,
      ...(summary ? { summary } : {}),
    });
  }
  unlinkedActiveSessions.sort((a, b) =>
    b.lastActivity !== a.lastActivity ? b.lastActivity - a.lastActivity : a.sessionId.localeCompare(b.sessionId),
  );

  // ---- Calm "Since You Were Away" Catch-Up Digest (Work-grounded, host-derived, strictly sanitized) ----
  const projectSet = new Set<string>();
  for (const st of streams) {
    const p = normalizeProjectName(st.projectName);
    if (p) projectSet.add(p);
  }
  for (const w of projectedWorkItems) {
    if (w.archivedAt != null || w.status === 'canceled') continue;
    const p = normalizeProjectName(w.projectName);
    if (p) projectSet.add(p);
  }
  const distinctProjects = Array.from(projectSet).sort((a, b) => a.localeCompare(b));
  const readyCount = streams.filter((st) => st.state === 'ready').length;

  // Classify non-archived, non-canceled, non-snoozed top-level Work items for canonical Living Brief.
  let reviewWorkCount = 0;
  let verifiedWorkCount = 0;
  let blockedWorkCount = 0;
  let needsYouWorkCount = 0;
  let stuckWorkCount = 0;
  let digestRunningWorkCount = 0;
  const blockedWorkIds = new Set<string>();
  const representedWorkIds = new Set<string>();
  const countedDigestIds = new Set<string>();

  interface RankedWorkBriefCandidate {
    tier: number;
    hasUnlanded: boolean;
    hasProof: boolean;
    work: FlowWorkItem;
  }
  const workBriefCandidates: RankedWorkBriefCandidate[] = [];

  // Roll nested child `needs_you`, `stuck`, and `review` signals directly into Living Brief counts & items
  // (preserving the exact child `workId` for navigation) so a blocked, waiting, or review-ready child
  // under a pending, active, or snoozed parent never lets the Brief or Focus falsely announce "All clear".
  const isChildNeedsYouUnsnoozed = (sub: FlowWorkItem): boolean => {
    if (sub.archivedAt != null || sub.status === 'canceled' || sub.status === 'done') return false;
    if (sub.snoozedUntil !== undefined && sub.snoozedUntil > now) return false;
    return sub.derivedState === 'needs_you' || sub.needsYouCount > 0 || sub.goalStatus === 'needs_human';
  };

  const collectNestedWorkSignals = (subs: readonly FlowWorkItem[], parentIsMilestone = false): void => {
    for (const sub of subs) {
      if (sub.archivedAt != null || sub.status === 'canceled' || sub.status === 'done') continue;
      const subSnoozed = sub.snoozedUntil !== undefined && sub.snoozedUntil > now;
      if (!subSnoozed && !countedDigestIds.has(sub.id)) {
        const subNeedsYou =
          sub.derivedState === 'needs_you' ||
          sub.needsYouCount > 0 ||
          sub.goalStatus === 'needs_human';
        const subStuckOrBlocked =
          !subNeedsYou &&
          sub.isDownstreamBlockedOnly !== true &&
          (sub.stuck === true ||
            sub.derivedState === 'blocked' ||
            sub.status === 'blocked' ||
            sub.goalStatus === 'exhausted' ||
            sub.goalStatus === 'paused');
        const subReview =
          !subNeedsYou &&
          !subStuckOrBlocked &&
          sub.isDownstreamBlockedOnly !== true &&
          !sub.working &&
          (sub.derivedState === 'review' || sub.status === 'review');
        if (subNeedsYou) {
          countedDigestIds.add(sub.id);
          blockedWorkCount += 1;
          needsYouWorkCount += 1;
          blockedWorkIds.add(sub.id);
          representedWorkIds.add(sub.id);
          workBriefCandidates.push({
            tier: 0,
            hasUnlanded: Boolean(sub.hasUnlandedWorktree),
            hasProof: sub.proofs.length > 0 || Boolean(sub.proof),
            work: sub,
          });
        } else if (subStuckOrBlocked) {
          countedDigestIds.add(sub.id);
          blockedWorkCount += 1;
          stuckWorkCount += 1;
          blockedWorkIds.add(sub.id);
          representedWorkIds.add(sub.id);
          workBriefCandidates.push({
            tier: 1,
            hasUnlanded: Boolean(sub.hasUnlandedWorktree),
            hasProof: sub.proofs.length > 0 || Boolean(sub.proof),
            work: sub,
          });
        } else if (subReview) {
          countedDigestIds.add(sub.id);
          reviewWorkCount += 1;
          representedWorkIds.add(sub.id);
          if (sub.verified === true) verifiedWorkCount += 1;
          workBriefCandidates.push({
            tier: sub.verified === true ? 2 : 3,
            hasUnlanded: Boolean(sub.hasUnlandedWorktree),
            hasProof: sub.proofs.length > 0 || Boolean(sub.proof),
            work: sub,
          });
        } else if (parentIsMilestone && sub.working) {
          countedDigestIds.add(sub.id);
          digestRunningWorkCount += 1;
          workBriefCandidates.push({
            tier: 4,
            hasUnlanded: Boolean(sub.hasUnlandedWorktree),
            hasProof: sub.proofs.length > 0 || Boolean(sub.proof),
            work: sub,
          });
        }
      }
      if (sub.subItems.length > 0) collectNestedWorkSignals(sub.subItems, sub.kind === 'milestone');
    }
  };

  for (const w of projectedWorkItems) {
    // Never surface `kind: 'milestone'` containers directly inside `Now` or `workBriefItems` —
    // surface only their concrete actionable child tasks (which carry `milestoneTitle` as quiet context).
    if (w.kind === 'milestone') {
      if (w.subItems.length > 0) collectNestedWorkSignals(w.subItems, true);
      continue;
    }
    if (w.archivedAt != null || w.status === 'canceled') {
      if (w.subItems.length > 0) collectNestedWorkSignals(w.subItems);
      continue;
    }
    const isSnoozed = w.snoozedUntil !== undefined && w.snoozedUntil > now;
    if (isSnoozed) {
      if (w.subItems.length > 0) collectNestedWorkSignals(w.subItems);
      continue;
    }

    const rawNeedsYou =
      w.derivedState === 'needs_you' ||
      w.needsYouCount > 0 ||
      (w.status !== 'done' && w.goalStatus === 'needs_human');
    // Avoid double-counting a child approval inherited up the parent's runtime session tree:
    // when the parent has no direct needs-you of its own and an unsnoozed child owns the approval,
    // let the exact child own the `needs_you` count and brief item (preserving child workId!).
    const inheritedChildNeedsYouOnly =
      rawNeedsYou &&
      !hasOwnNeedsYouByWorkId.get(w.id) &&
      w.subItems.some((sub) => isChildNeedsYouUnsnoozed(sub));
    const isNeedsYou = rawNeedsYou && !inheritedChildNeedsYouOnly;
    const isStuckOrBlocked =
      w.status !== 'done' &&
      w.isDownstreamBlockedOnly !== true &&
      (w.stuck === true ||
        w.derivedState === 'blocked' ||
        w.status === 'blocked' ||
        w.goalStatus === 'exhausted' ||
        w.goalStatus === 'paused');
    const isRunning = w.status !== 'done' && (w.working || w.subItems.some((sub) => sub.working));
    const isReview =
      w.status !== 'done' &&
      w.isDownstreamBlockedOnly !== true &&
      !w.working &&
      (w.derivedState === 'review' || w.status === 'review');
    // Trust ONLY canonical host `verified === true` (never a passing command check while an audit is pending).
    const isVerifiedWin = w.verified === true;
    const isRecentShipped =
      w.status === 'done' && w.shippedAt !== undefined && now - w.shippedAt <= GOAL_MET_WINDOW_MS;

    if (isNeedsYou) {
      countedDigestIds.add(w.id);
      blockedWorkCount += 1;
      needsYouWorkCount += 1;
      blockedWorkIds.add(w.id);
      representedWorkIds.add(w.id);
      workBriefCandidates.push({
        tier: 0,
        hasUnlanded: Boolean(w.hasUnlandedWorktree),
        hasProof: w.proofs.length > 0 || Boolean(w.proof),
        work: w,
      });
    } else if (inheritedChildNeedsYouOnly) {
      representedWorkIds.add(w.id);
      blockedWorkIds.add(w.id);
    } else if (isStuckOrBlocked) {
      countedDigestIds.add(w.id);
      blockedWorkCount += 1;
      stuckWorkCount += 1;
      blockedWorkIds.add(w.id);
      representedWorkIds.add(w.id);
      workBriefCandidates.push({
        tier: 1,
        hasUnlanded: Boolean(w.hasUnlandedWorktree),
        hasProof: w.proofs.length > 0 || Boolean(w.proof),
        work: w,
      });
    } else if (isReview) {
      countedDigestIds.add(w.id);
      reviewWorkCount += 1;
      representedWorkIds.add(w.id);
      if (isVerifiedWin) verifiedWorkCount += 1;
      workBriefCandidates.push({
        tier: isVerifiedWin ? 2 : 3,
        hasUnlanded: Boolean(w.hasUnlandedWorktree),
        hasProof: w.proofs.length > 0 || Boolean(w.proof),
        work: w,
      });
    } else if (isRunning) {
      countedDigestIds.add(w.id);
      digestRunningWorkCount += 1;
      workBriefCandidates.push({
        tier: 4,
        hasUnlanded: Boolean(w.hasUnlandedWorktree),
        hasProof: w.proofs.length > 0 || Boolean(w.proof),
        work: w,
      });
    } else if (w.status === 'active' && !w.stale) {
      countedDigestIds.add(w.id);
      workBriefCandidates.push({
        tier: 5,
        hasUnlanded: Boolean(w.hasUnlandedWorktree),
        hasProof: w.proofs.length > 0 || Boolean(w.proof),
        work: w,
      });
    } else if (isRecentShipped) {
      countedDigestIds.add(w.id);
      workBriefCandidates.push({
        tier: 6,
        hasUnlanded: Boolean(w.hasUnlandedWorktree),
        hasProof: w.proofs.length > 0 || Boolean(w.proof),
        work: w,
      });
    }

    if (w.subItems.length > 0) collectNestedWorkSignals(w.subItems);
  }

  workBriefCandidates.sort((a, b) => {
    if (a.tier !== b.tier) return a.tier - b.tier;
    if (a.tier === 2 || a.tier === 3) {
      if (a.hasUnlanded !== b.hasUnlanded) return a.hasUnlanded ? -1 : 1;
      if (a.hasProof !== b.hasProof) return a.hasProof ? -1 : 1;
    }
    if (b.work.updatedAt !== a.work.updatedAt) return b.work.updatedAt - a.work.updatedAt;
    return a.work.id.localeCompare(b.work.id);
  });

  const workBriefItems: FlowWorkBriefItem[] = workBriefCandidates
    .slice(0, MAX_WORK_BRIEF_ITEMS)
    .map((entry, idx) => {
      const w = entry.work;
      const proofKind = primaryBriefProofKind(w);
      return {
        ordinal: idx + 1,
        workId: w.id,
        status: w.status,
        derivedState: w.stuck === true && w.derivedState !== 'needs_you' ? 'blocked' : w.derivedState,
        label: sanitizeBriefLabel(w.title, 110) || 'Work item',
        projectName: normalizeProjectName(w.projectName),
        ...(w.verified !== undefined ? { verified: w.verified } : {}),
        ...(proofKind ? { proofKind } : {}),
        ...(w.hasUnlandedWorktree ? { hasUnlandedWorktree: true } : {}),
        ...(w.sessionId ? { sessionId: w.sessionId } : {}),
      };
    });

  const highlights: FlowDigestHighlight[] = [];
  const seenHighlightKeys = new Set<string>();
  const pushHighlight = (h: FlowDigestHighlight): void => {
    if (highlights.length >= 3) return;
    if (seenHighlightKeys.has(h.id)) return;
    seenHighlightKeys.add(h.id);
    highlights.push({
      ...h,
      projectName: normalizeProjectName(h.projectName),
      title: cleanText(h.title, 110) || 'Update',
      summary: cleanText(h.summary, 160),
    });
  };

  // 1. Host-owned runtime needs-you items first (never untrusted decisions)
  for (const item of decisions) {
    if (!isRuntimeNeedsYouKind(item.kind)) continue;
    pushHighlight({
      id: item.id,
      kind: 'needs_you',
      sessionId: item.sessionId,
      projectName: item.projectName,
      title: item.title,
      summary: item.summary || item.sessionTitle,
      ...(item.workId ? { workId: item.workId } : {}),
    });
  }
  // 2. Goal review items (blocked/exhausted/paused/verified; NEVER runtime needs_you)
  for (const item of decisions) {
    if (item.kind !== 'goal') continue;
    pushHighlight({
      id: item.id,
      kind: item.goalStatus === 'met' ? 'ready' : 'decision',
      sessionId: item.sessionId,
      projectName: item.projectName,
      title: item.title,
      summary: item.summary || item.sessionTitle,
      ...(item.workId ? { workId: item.workId } : {}),
    });
  }
  // 3. Open structured decisions
  for (const item of decisions) {
    if (item.kind !== 'decision') continue;
    pushHighlight({
      id: item.id,
      kind: 'decision',
      sessionId: item.sessionId,
      projectName: item.projectName,
      title: item.title,
      summary: item.summary || item.sessionTitle,
      ...(item.workId ? { workId: item.workId } : {}),
    });
  }
  // 4. Ready-to-review workstreams
  for (const st of streams) {
    if (st.state !== 'ready') continue;
    pushHighlight({
      id: `stream:${st.sessionId}`,
      kind: 'ready',
      sessionId: st.sessionId,
      projectName: st.projectName,
      title: st.title,
      summary: st.summary || 'Ready for review',
      ...(st.workId ? { workId: st.workId } : {}),
    });
  }
  // 5. Canonical Work items not yet surfaced via decisions/streams
  for (const entry of workBriefCandidates) {
    if (highlights.length >= 3) break;
    const w = entry.work;
    const hlKind =
      w.derivedState === 'needs_you' || w.needsYouCount > 0 || w.goalStatus === 'needs_human'
        ? 'needs_you'
        : w.stuck || w.derivedState === 'blocked' || w.status === 'blocked'
          ? 'decision'
          : w.derivedState === 'review' || w.status === 'review' || w.status === 'done'
            ? 'ready'
            : 'working';
    pushHighlight({
      id: `work:${w.id}`,
      kind: hlKind,
      sessionId: w.sessionId ?? '',
      projectName: w.projectName,
      title: sanitizeBriefLabel(w.title, 110) || 'Work item',
      summary: workBriefSummaryForStatus(w),
      workId: w.id,
    });
  }
  // 6. Active working streams if fewer than 3 highlights
  for (const st of streams) {
    if (st.state !== 'working') continue;
    pushHighlight({
      id: `stream:${st.sessionId}`,
      kind: 'working',
      sessionId: st.sessionId,
      projectName: st.projectName,
      title: st.title,
      summary: st.ephemeralStep || st.summary || 'Working quietly',
      ...(st.workId ? { workId: st.workId } : {}),
    });
  }

  // Exact set-based dedupe so snoozed/completed/multi-pending items never mask unrelated unsnoozed items.
  let unlinkedNeedsYouCount = 0;
  let unlinkedGoalsWaitingCount = 0;
  for (const item of decisions) {
    if (isRuntimeNeedsYouKind(item.kind)) {
      if (!item.workId || !blockedWorkIds.has(item.workId)) {
        unlinkedNeedsYouCount += 1;
      }
    } else if (item.kind === 'goal') {
      if (!item.workId || !representedWorkIds.has(item.workId)) {
        unlinkedGoalsWaitingCount += 1;
      }
    }
  }
  const unlinkedReadyCount = streams.filter(
    (st) => st.state === 'ready' && (!st.workId || !representedWorkIds.has(st.workId)),
  ).length;

  const spokenBrief = buildSpokenDigestBrief({
    needsYouCount,
    unlinkedNeedsYouCount,
    goalsWaitingCount,
    unlinkedGoalsWaitingCount,
    openDecisionCount,
    readyCount,
    unlinkedReadyCount,
    workingCount,
    reviewWorkCount,
    verifiedWorkCount,
    blockedWorkCount,
    needsYouWorkCount,
    stuckWorkCount,
    runningWorkCount: digestRunningWorkCount,
  });

  const digest: FlowDigest = {
    readyCount,
    distinctProjects,
    highlights,
    spokenBrief,
    workBriefItems,
    reviewWorkCount,
    verifiedWorkCount,
    blockedWorkCount,
    needsYouWorkCount,
    stuckWorkCount,
    runningWorkCount: digestRunningWorkCount,
    unlinkedReadyCount,
    unlinkedNeedsYouCount,
    unlinkedGoalsWaitingCount,
  };

  return {
    generatedAt: now,
    ...(focus ? { focus } : {}),
    decisions,
    snoozed,
    streams,
    outcomes,
    workingCount,
    needsYouCount,
    openDecisionCount,
    goalsWaitingCount,
    workItems: projectedWorkItems,
    unlinkedActiveSessions,
    runningWorkCount,
    digest,
  };
}

/**
 * Generates a calm spoken catch-up brief strictly from trusted host-owned templates and counts.
 * Grounded directly in canonical `work_items` counts & verified milestones when present, with
 * seamless fallback to stream/decision counts for unlinked sessions.
 * Never interpolates untrusted agent-authored decision questions, session titles, work titles, or prose
 * so untrusted content can never impersonate spoken approval instructions.
 */
function buildSpokenDigestBrief(opts: {
  needsYouCount: number;
  unlinkedNeedsYouCount: number;
  goalsWaitingCount: number;
  unlinkedGoalsWaitingCount: number;
  openDecisionCount: number;
  readyCount: number;
  unlinkedReadyCount: number;
  workingCount: number;
  reviewWorkCount: number;
  verifiedWorkCount: number;
  blockedWorkCount: number;
  needsYouWorkCount?: number;
  stuckWorkCount?: number;
  runningWorkCount: number;
}): string {
  const {
    needsYouCount,
    unlinkedNeedsYouCount,
    goalsWaitingCount,
    unlinkedGoalsWaitingCount,
    openDecisionCount,
    readyCount,
    unlinkedReadyCount,
    workingCount,
    reviewWorkCount,
    verifiedWorkCount,
    blockedWorkCount,
    needsYouWorkCount,
    stuckWorkCount,
    runningWorkCount,
  } = opts;

  const hasSplitBlockedCounts = needsYouWorkCount !== undefined || stuckWorkCount !== undefined;
  const effNeedsYouWork = needsYouWorkCount ?? 0;
  const effStuckWork = stuckWorkCount ?? 0;
  const totalBlockedOrStuckWork = hasSplitBlockedCounts ? effNeedsYouWork + effStuckWork : blockedWorkCount;

  const hasWorkSignal = reviewWorkCount > 0 || totalBlockedOrStuckWork > 0 || runningWorkCount > 0;
  if (hasWorkSignal) {
    if (
      reviewWorkCount === 0 &&
      totalBlockedOrStuckWork === 0 &&
      unlinkedNeedsYouCount === 0 &&
      openDecisionCount === 0 &&
      unlinkedGoalsWaitingCount === 0 &&
      unlinkedReadyCount === 0
    ) {
      if (runningWorkCount > 0) {
        return cleanText(
          `All clear. ${spokenNumberEn(runningWorkCount, true)} ${runningWorkCount === 1 ? 'work item is' : 'work items are'} running quietly in the background.`,
          280,
        );
      }
      return 'All clear. Nothing needs your attention right now.';
    }

    const clauses: string[] = [];
    if (reviewWorkCount > 0) {
      const noun = reviewWorkCount === 1 ? 'item is' : 'items are';
      if (verifiedWorkCount > 0 && verifiedWorkCount === reviewWorkCount) {
        clauses.push(`${spokenNumberEn(reviewWorkCount)} ${noun} ready to review with passing checks`);
      } else if (verifiedWorkCount > 0) {
        clauses.push(`${spokenNumberEn(reviewWorkCount)} ${noun} ready to review, ${spokenNumberEn(verifiedWorkCount)} verified`);
      } else {
        clauses.push(`${spokenNumberEn(reviewWorkCount)} ${noun} ready to review`);
      }
    }
    if (hasSplitBlockedCounts) {
      if (effNeedsYouWork > 0) {
        clauses.push(
          `${spokenNumberEn(effNeedsYouWork)} ${effNeedsYouWork === 1 ? 'needs' : 'need'} your input`,
        );
      }
      if (effStuckWork > 0) {
        clauses.push(
          `${spokenNumberEn(effStuckWork)} ${effStuckWork === 1 ? 'is' : 'are'} stuck`,
        );
      }
    } else if (blockedWorkCount > 0) {
      clauses.push(
        `${spokenNumberEn(blockedWorkCount)} ${blockedWorkCount === 1 ? 'is' : 'are'} blocked waiting on your input`,
      );
    }
    if (unlinkedNeedsYouCount > 0) {
      clauses.push(
        `${spokenNumberEn(unlinkedNeedsYouCount)} ${unlinkedNeedsYouCount === 1 ? 'item needs' : 'items need'} your input`,
      );
    }
    if (unlinkedGoalsWaitingCount > 0) {
      clauses.push(
        `${spokenNumberEn(unlinkedGoalsWaitingCount)} ${unlinkedGoalsWaitingCount === 1 ? 'goal needs' : 'goals need'} review`,
      );
    }
    if (openDecisionCount > 0) {
      clauses.push(
        `${spokenNumberEn(openDecisionCount)} open ${openDecisionCount === 1 ? 'decision' : 'decisions'}`,
      );
    }
    if (unlinkedReadyCount > 0) {
      clauses.push(
        `${spokenNumberEn(unlinkedReadyCount)} ${unlinkedReadyCount === 1 ? 'workstream is' : 'workstreams are'} ready to review`,
      );
    }
    if (runningWorkCount > 0) {
      clauses.push(
        `${spokenNumberEn(runningWorkCount)} ${runningWorkCount === 1 ? 'is' : 'are'} running in the background`,
      );
    } else if (workingCount > 0) {
      clauses.push(`${spokenNumberEn(workingCount)} still working`);
    }
    return cleanText(`${joinNaturalClauses(clauses)}. Review details on screen when ready.`, 280);
  }

  if (needsYouCount === 0 && goalsWaitingCount === 0 && openDecisionCount === 0 && readyCount === 0) {
    if (workingCount > 0) {
      return `All clear. ${workingCount} ${workingCount === 1 ? 'agent is' : 'agents are'} working quietly.`;
    }
    return 'All clear. Nothing needs your attention right now.';
  }
  const clauses: string[] = [];
  if (needsYouCount > 0) {
    clauses.push(`${needsYouCount} ${needsYouCount === 1 ? 'item needs' : 'items need'} your input`);
  }
  if (goalsWaitingCount > 0) {
    clauses.push(`${goalsWaitingCount} ${goalsWaitingCount === 1 ? 'goal needs' : 'goals need'} review`);
  }
  if (openDecisionCount > 0) {
    clauses.push(`${openDecisionCount} open ${openDecisionCount === 1 ? 'decision' : 'decisions'}`);
  }
  if (readyCount > 0) {
    clauses.push(`${readyCount} ${readyCount === 1 ? 'workstream is' : 'workstreams are'} ready to review`);
  }
  if (workingCount > 0) {
    clauses.push(`${workingCount} still working`);
  }
  return cleanText(`${clauses.join(', ')}. Review details on screen when ready.`, 280);
}

// ---- SQLite Snooze Persistence ---------------------------------------------------------

export class FlowSnoozeStore {
  private readonly db: Db;
  private readonly now: () => number;

  constructor(db: Db, now: () => number = () => Date.now()) {
    this.db = db;
    this.now = now;
  }

  private tx<T>(fn: () => T): T {
    if (this.db.sql.isTransaction) {
      const sp = `sp_snooze_${randomUUID().replace(/-/g, '').slice(0, 12)}`;
      this.db.sql.exec(`SAVEPOINT ${sp}`);
      try {
        const res = fn();
        this.db.sql.exec(`RELEASE SAVEPOINT ${sp}`);
        return res;
      } catch (err) {
        try {
          this.db.sql.exec(`ROLLBACK TO SAVEPOINT ${sp}`);
          this.db.sql.exec(`RELEASE SAVEPOINT ${sp}`);
        } catch {
          // Keep original error.
        }
        throw err;
      }
    }
    this.db.sql.exec('BEGIN IMMEDIATE');
    try {
      const res = fn();
      this.db.sql.exec('COMMIT');
      return res;
    } catch (err) {
      try {
        this.db.sql.exec('ROLLBACK');
      } catch {
        // Keep original error.
      }
      throw err;
    }
  }

  private parseExpectedVersion(raw: unknown): number | undefined {
    if (raw === undefined || raw === null) return undefined;
    if (typeof raw !== 'number' || !Number.isInteger(raw) || raw < 0) {
      throw new DriveError(400, 'expectedSnoozeVersion must be a non-negative integer.');
    }
    return raw;
  }

  getVersion(itemId: string): number {
    const trimmed = itemId.trim();
    if (!trimmed) return 0;
    const row = this.db.sql
      .prepare('SELECT version FROM flow_snoozes WHERE item_id = ?')
      .get(trimmed) as { version?: number } | undefined;
    return row ? Number(row.version ?? 1) : 0;
  }

  /** Returns the current active snooze entry (`snoozedUntil > 0`) for `itemId`, if any. */
  getEntry(itemId: string): FlowSnoozeEntry | undefined {
    const trimmed = itemId.trim();
    if (!trimmed) return undefined;
    const row = this.db.sql
      .prepare('SELECT item_id, revision, snoozed_until, created_at, version FROM flow_snoozes WHERE item_id = ? AND snoozed_until > 0')
      .get(trimmed) as
      | { item_id: string; revision: string; snoozed_until: number; created_at: number; version?: number }
      | undefined;
    if (!row) return undefined;
    return {
      itemId: row.item_id,
      revision: row.revision,
      snoozedUntil: row.snoozed_until,
      createdAt: row.created_at,
      snoozeVersion: Number(row.version ?? 1),
    };
  }

  /** Validates `expectedSnoozeVersion` before mutating a combined work + snooze PATCH. */
  assertExpectedVersion(itemId: string, expectedSnoozeVersion: unknown): void {
    const expected = this.parseExpectedVersion(expectedSnoozeVersion);
    if (expected === undefined) return;
    const trimmed = itemId.trim();
    const currentVersion = this.getVersion(trimmed);
    if (currentVersion !== expected) {
      throw new DriveError(
        409,
        `Snooze version is stale for ${trimmed}: expected ${expected}, current is ${currentVersion}.`,
      );
    }
  }

  listAll(): FlowSnoozeEntry[] {
    const rows = this.db.sql
      .prepare('SELECT item_id, revision, snoozed_until, created_at, version FROM flow_snoozes WHERE snoozed_until > 0 ORDER BY snoozed_until ASC')
      .all() as Array<{ item_id: string; revision: string; snoozed_until: number; created_at: number; version?: number }>;
    return rows.map((r) => ({
      itemId: r.item_id,
      revision: r.revision,
      snoozedUntil: r.snoozed_until,
      createdAt: r.created_at,
      snoozeVersion: Number(r.version ?? 1),
    }));
  }

  snooze(input: {
    itemId: unknown;
    revision: unknown;
    durationMs?: unknown;
    expectedSnoozeVersion?: unknown;
  }): FlowSnoozeEntry {
    if (typeof input.itemId !== 'string') {
      throw new DriveError(400, 'itemId must be a non-empty string.');
    }
    const itemId = input.itemId.trim();
    if (!itemId || itemId.length > MAX_SNOOZE_ITEM_ID_CHARS) {
      throw new DriveError(400, `itemId must be 1..${MAX_SNOOZE_ITEM_ID_CHARS} characters.`);
    }

    if (typeof input.revision !== 'string') {
      throw new DriveError(400, 'revision must be a string.');
    }
    const revision = input.revision.trim();
    if (!revision || revision.length > MAX_SNOOZE_REVISION_CHARS) {
      throw new DriveError(400, `revision must be 1..${MAX_SNOOZE_REVISION_CHARS} characters.`);
    }

    let durationMs = DEFAULT_SNOOZE_MS;
    if (input.durationMs !== undefined && input.durationMs !== null) {
      if (typeof input.durationMs !== 'number' || !Number.isFinite(input.durationMs)) {
        throw new DriveError(400, 'durationMs must be a finite number.');
      }
      durationMs = Math.max(MIN_SNOOZE_MS, Math.min(MAX_SNOOZE_MS, Math.round(input.durationMs)));
    }
    const expectedSnoozeVersion = this.parseExpectedVersion(input.expectedSnoozeVersion);

    const now = this.now();
    const snoozedUntil = now + durationMs;
    const snoozeVersion = this.tx(() => {
      const existing = this.db.sql
        .prepare('SELECT version FROM flow_snoozes WHERE item_id = ?')
        .get(itemId) as { version?: number } | undefined;
      const currentVersion = existing ? Number(existing.version ?? 1) : 0;
      if (expectedSnoozeVersion !== undefined && currentVersion !== expectedSnoozeVersion) {
        throw new DriveError(
          409,
          `Snooze version is stale for ${itemId}: expected ${expectedSnoozeVersion}, current is ${currentVersion}.`,
        );
      }
      const nextVersion = currentVersion + 1;
      this.db.sql
        .prepare(
          `INSERT INTO flow_snoozes (item_id, revision, snoozed_until, created_at, version)
           VALUES (?, ?, ?, ?, ?)
           ON CONFLICT(item_id) DO UPDATE SET
             revision = excluded.revision,
             snoozed_until = excluded.snoozed_until,
             created_at = excluded.created_at,
             version = excluded.version`,
        )
        .run(itemId, revision, snoozedUntil, now, nextVersion);
      return nextVersion;
    });

    return {
      itemId,
      revision,
      snoozedUntil,
      createdAt: now,
      snoozeVersion,
    };
  }

  unsnoozeWithVersion(
    itemId: string,
    opts?: { expectedSnoozeVersion?: unknown },
  ): { unsnoozed: boolean; snoozeVersion: number } {
    const trimmed = itemId.trim();
    if (!trimmed || trimmed.length > MAX_SNOOZE_ITEM_ID_CHARS) {
      throw new DriveError(400, `itemId must be 1..${MAX_SNOOZE_ITEM_ID_CHARS} characters.`);
    }
    const expectedSnoozeVersion = this.parseExpectedVersion(opts?.expectedSnoozeVersion);
    return this.tx(() => {
      const existing = this.db.sql
        .prepare('SELECT version, snoozed_until FROM flow_snoozes WHERE item_id = ?')
        .get(trimmed) as { version?: number; snoozed_until?: number } | undefined;
      const currentVersion = existing ? Number(existing.version ?? 1) : 0;
      if (expectedSnoozeVersion !== undefined && currentVersion !== expectedSnoozeVersion) {
        throw new DriveError(
          409,
          `Snooze version is stale for ${trimmed}: expected ${expectedSnoozeVersion}, current is ${currentVersion}.`,
        );
      }
      if (!existing) {
        return { unsnoozed: false, snoozeVersion: 0 };
      }
      if (Number(existing.snoozed_until ?? 0) <= 0) {
        return { unsnoozed: false, snoozeVersion: currentVersion };
      }
      const nextVersion = currentVersion + 1;
      this.db.sql
        .prepare('UPDATE flow_snoozes SET snoozed_until = 0, version = ? WHERE item_id = ?')
        .run(nextVersion, trimmed);
      return { unsnoozed: true, snoozeVersion: nextVersion };
    });
  }

  unsnooze(itemId: string, opts?: { expectedSnoozeVersion?: unknown }): boolean {
    return this.unsnoozeWithVersion(itemId, opts).unsnoozed;
  }
}

// ---- Read-Only Local Host System Status (Zero Process Enumeration) ---------------------

export function captureSystemStatus(opts: {
  activeSessions: number;
  workingSessions: number;
  activeWorktrees: number;
  diskPath?: string;
  now?: number;
}): SystemStatusSnapshot {
  const cpuCount = Math.max(1, cpus().length);
  const rawLoad1m = loadavg()[0] ?? 0;
  const loadAvg1m = Number((Number.isFinite(rawLoad1m) ? rawLoad1m : 0).toFixed(2));
  const loadPerCore = Number((loadAvg1m / cpuCount).toFixed(2));
  const memoryTotalBytes = totalmem();
  const memoryFreeBytes = freemem();
  const freeRatio = memoryTotalBytes > 0 ? memoryFreeBytes / memoryTotalBytes : 1;
  const memoryPressure: SystemStatusSnapshot['memoryPressure'] =
    freeRatio < 0.1 ? 'high' : freeRatio < 0.25 ? 'elevated' : 'nominal';

  let diskFreeBytes: number | undefined;
  try {
    const st = statfsSync(opts.diskPath ?? homedir());
    const free = Number(st.bavail) * Number(st.bsize);
    if (Number.isFinite(free) && free >= 0) diskFreeBytes = free;
  } catch {
    // Optional: omit if statfsSync is unavailable or fails on target path.
  }

  return {
    capturedAt: opts.now ?? Date.now(),
    cpuCount,
    loadAvg1m,
    loadPerCore,
    memoryTotalBytes,
    memoryFreeBytes,
    memoryPressure,
    ...(diskFreeBytes !== undefined ? { diskFreeBytes } : {}),
    activeSessions: Math.max(0, Math.floor(opts.activeSessions)),
    workingSessions: Math.max(0, Math.floor(opts.workingSessions)),
    activeWorktrees: Math.max(0, Math.floor(opts.activeWorktrees)),
  };
}
