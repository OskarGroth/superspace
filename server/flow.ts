// Adaptive Surface Flow Projection (Host-Derived, Disposable).
//
// SECURITY INVARIANT:
// Untrusted content (agent-authored `decision` artifacts, `TurnBrief`s, messages, transcripts)
// MUST NEVER promote into host runtime `AttentionKind` or `needsYouCount` or `FlowStream.state === 'needs_you'`.
// Runtime needs-you items come strictly from host-owned `pendingBySession` and host holds/errors.

import { createHash } from 'node:crypto';
import { statfsSync } from 'node:fs';
import { cpus, freemem, homedir, loadavg, totalmem } from 'node:os';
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
  GoalAuditRecord,
  GoalRecord,
  LiveState,
  MissionCohort,
  PendingRequest,
  SessionSummary,
  SystemStatusSnapshot,
} from '../shared/types.ts';
import type { TurnBrief } from './briefs.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';

export const OUTCOME_WINDOW_MS = 12 * 60 * 60 * 1000;
export const GOAL_MET_WINDOW_MS = 24 * 60 * 60 * 1000;
export const MIN_SNOOZE_MS = 60_000;
export const MAX_SNOOZE_MS = 86_400_000;
export const DEFAULT_SNOOZE_MS = 900_000;
export const MAX_SNOOZE_ITEM_ID_CHARS = 200;
export const MAX_SNOOZE_REVISION_CHARS = 100;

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
  /** Optional live runtime state map (used for ephemeral active tool/focus whispers while working). */
  liveBySession?: Map<string, LiveState>;
  /** Optional set of session ids with known uncommitted git changes. */
  dirtySessionIds?: Set<string>;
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
  return `${collapsed.slice(0, max - 1).trimEnd()}…`;
}

function normalizeProjectName(raw: string | undefined | null): string {
  return cleanText(raw, 80) || 'Workspace';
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

function latestSettledGoalAudit(g: GoalRecord): GoalAuditRecord | undefined {
  // Inspect strictly the latest audit round; if it is superseded, errored, or still running,
  // never reach back into an older superseded round's verdict.
  const latest = g.audits[g.audits.length - 1];
  if (!latest) return undefined;
  return latest.status === 'approved' || latest.status === 'changes_required' ? latest : undefined;
}

function isGoalVerified(g: GoalRecord): boolean {
  if (g.status !== 'met') return false;
  const checkMatches = Boolean(g.lastCheck && (!g.checkCommand || g.lastCheck.command === g.checkCommand));
  const checkPassed = Boolean(checkMatches && g.lastCheck?.passed === true);
  if (g.checkCommand && !checkPassed) return false;

  const latestAudit = latestSettledGoalAudit(g);
  const auditApproved = Boolean(
    latestAudit?.status === 'approved' &&
      (!g.verifyBackend ||
        (g.verifyBackend === 'auto'
          ? !g.resolvedVerifyBackend || latestAudit.backend === g.resolvedVerifyBackend
          : latestAudit.backend === g.verifyBackend)),
  );
  if (g.verifyBackend && !auditApproved) return false;

  return checkPassed || auditApproved;
}

function formatGoalProgress(g: GoalRecord): string {
  if (g.status === 'met' && isGoalVerified(g)) {
    return `Turn ${g.turnsUsed}/${g.maxTurns} · verified`;
  }
  const statusLabel = g.status.replace(/_/g, ' ');
  return `Turn ${g.turnsUsed}/${g.maxTurns} · ${statusLabel}`;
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
    liveBySession,
    dirtySessionIds,
  } = inputs;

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
      if (dirtySessionIds?.has(sid) || WORKTREE_PATH_RE.test(sess.cwd)) {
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
          ...(proof ? { proof } : {}),
        });
      }
    } else if (isHostHoldSession(s)) {
      runtimeNeedsYouBySession.set(s.id, 1);
      const detail = cleanText(s.agentNote || s.error || s.waitingFor || 'Session needs your attention.', 280);
      const revSeed = `${s.attention ?? 'hold'}:${s.lastActivity}:${s.agentNote ?? ''}:${s.error ?? ''}:${s.waitingFor ?? ''}`;
      const revision = s.pendingVersion ?? `hold:${s.lastActivity}:${shortDigest(revSeed)}`;
      const proof = resolveProofForSessionIds([s.id], s.id);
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
    if (s && s.snoozedUntil > now && s.revision === item.revision) {
      snoozed.push({ ...item, snoozedUntil: s.snoozedUntil });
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
  const outcomes: FlowItem[] = [];
  const recentOutcomeSessions = new Set<string>();
  for (const s of activeSessions) {
    if (s.status !== 'idle' && s.status !== 'not-running') continue;
    if ((runtimeNeedsYouBySession.get(s.id) ?? 0) > 0) continue;

    const brief = latestBriefBySession.get(s.id);
    const briefTs = brief ? (brief.turnAt ?? brief.createdAt) : undefined;
    const hasRecentBrief = Boolean(brief && brief.text && briefTs !== undefined && now - briefTs <= OUTCOME_WINDOW_MS);
    const hasRecentOutcome = Boolean(s.outcome && now - s.lastActivity <= OUTCOME_WINDOW_MS);
    if (!hasRecentBrief && !hasRecentOutcome) continue;

    recentOutcomeSessions.add(s.id);
    const createdAt = hasRecentBrief ? briefTs! : s.lastActivity;
    const summary = hasRecentBrief ? cleanText(brief!.text, 280) : cleanText(s.outcome, 280);
    const proof = resolveProofForSessionIds([s.id], s.id);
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

  // ---- Calm "Since You Were Away" Catch-Up Digest (host-derived, strictly sanitized) ----
  const projectSet = new Set<string>();
  for (const st of streams) {
    const p = normalizeProjectName(st.projectName);
    if (p) projectSet.add(p);
  }
  const distinctProjects = Array.from(projectSet).sort((a, b) => a.localeCompare(b));
  const readyCount = streams.filter((st) => st.state === 'ready').length;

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
    });
  }
  // 3. Ready-to-review workstreams
  for (const st of streams) {
    if (st.state !== 'ready') continue;
    pushHighlight({
      id: `stream:${st.sessionId}`,
      kind: 'ready',
      sessionId: st.sessionId,
      projectName: st.projectName,
      title: st.title,
      summary: st.summary || 'Ready for review',
    });
  }
  // 4. Active working streams if fewer than 3 highlights
  for (const st of streams) {
    if (st.state !== 'working') continue;
    pushHighlight({
      id: `stream:${st.sessionId}`,
      kind: 'working',
      sessionId: st.sessionId,
      projectName: st.projectName,
      title: st.title,
      summary: st.ephemeralStep || st.summary || 'Working quietly',
    });
  }

  const spokenBrief = buildSpokenDigestBrief({
    needsYouCount,
    goalsWaitingCount,
    openDecisionCount,
    readyCount,
    workingCount,
  });

  const digest: FlowDigest = {
    readyCount,
    distinctProjects,
    highlights,
    spokenBrief,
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
    digest,
  };
}

/**
 * Generates a calm spoken catch-up brief strictly from trusted host-owned templates and counts.
 * Never interpolates untrusted agent-authored decision questions, session titles, or prose so
 * untrusted content can never impersonate spoken approval instructions.
 */
function buildSpokenDigestBrief(opts: {
  needsYouCount: number;
  goalsWaitingCount: number;
  openDecisionCount: number;
  readyCount: number;
  workingCount: number;
}): string {
  const { needsYouCount, goalsWaitingCount, openDecisionCount, readyCount, workingCount } = opts;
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

  listAll(): FlowSnoozeEntry[] {
    const rows = this.db.sql
      .prepare('SELECT item_id, revision, snoozed_until, created_at FROM flow_snoozes ORDER BY snoozed_until ASC')
      .all() as Array<{ item_id: string; revision: string; snoozed_until: number; created_at: number }>;
    return rows.map((r) => ({
      itemId: r.item_id,
      revision: r.revision,
      snoozedUntil: r.snoozed_until,
      createdAt: r.created_at,
    }));
  }

  snooze(input: { itemId: unknown; revision: unknown; durationMs?: unknown }): FlowSnoozeEntry {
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

    const now = this.now();
    const snoozedUntil = now + durationMs;
    this.db.sql
      .prepare(
        `INSERT OR REPLACE INTO flow_snoozes (item_id, revision, snoozed_until, created_at)
         VALUES (?, ?, ?, ?)`,
      )
      .run(itemId, revision, snoozedUntil, now);

    return {
      itemId,
      revision,
      snoozedUntil,
      createdAt: now,
    };
  }

  unsnooze(itemId: string): boolean {
    const trimmed = itemId.trim();
    if (!trimmed || trimmed.length > MAX_SNOOZE_ITEM_ID_CHARS) {
      throw new DriveError(400, `itemId must be 1..${MAX_SNOOZE_ITEM_ID_CHARS} characters.`);
    }
    const res = this.db.sql.prepare('DELETE FROM flow_snoozes WHERE item_id = ?').run(trimmed);
    return Number(res.changes) > 0;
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
