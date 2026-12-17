// Quiet, host-authoritative human confirmation bar for forwarding blind Second Opinion findings
// back to the original builder session — with a calm P0–P3 Decide checklist & Fix Selected flow
// when structured findings exist, and the original prose Send-to-builder flow otherwise.
//
// Invariants (locked by 3-model council):
// - Never auto-sends; requires explicit human review & confirmation.
// - Previews authoritative state fetched from `GET /api/sessions/:id/review-info` and binds
//   confirmation to `(expectedTargetId, expectedReplyDigest / findingIds, allowResume, allowStale, clientId)`
//   so mid-gesture reply/workspace changes fail closed with 409 instead of misdelivering.
// - Never silently resumes an exited builder: shows explicit "Resume <builder> & …".

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type {
  ForwardSelectedFindingsResult,
  ReviewFinding,
  ReviewFindingPriority,
  SessionSummary,
} from '../../shared/types.ts';
import { post, requestIds, sessionPath } from './api.ts';
import { plainTitle } from './format.ts';
import {
  reconcileStaleConsent,
  resolveEffectiveAllowStale,
  staleConsentFingerprint,
} from './state/reviewConsent.ts';

interface ReviewInfo {
  reviewOf: string;
  replyDigest?: string;
  replyPreview?: string;
  replyChars: number;
  auditorPhase: string;
  targetExists: boolean;
  targetArchived: boolean;
  targetTitle: string;
  targetPhase: string;
  targetPendingCount: number;
  findings?: ReviewFinding[];
  disagreementCount?: number;
  councilReviewIds?: string[];
  stale?: boolean;
  staleReason?: 'workspace_changed' | 'mid_review_drift' | 'unverified_revision';
  reviewedHeadOid?: string;
  currentHeadOid?: string;
  reviewedDiffDigest?: string;
  currentDiffDigest?: string;
}

const BACKEND_LABELS: Record<string, string> = {
  claude: 'Claude',
  codex: 'Codex',
  antigravity: 'Antigravity',
};

function formatBackendLabel(backend: string): string {
  const key = backend.trim().toLowerCase();
  return BACKEND_LABELS[key] ?? (backend.trim() || 'Reviewer');
}

function formatProvenance(finding: ReviewFinding): string {
  const raised = finding.raisedBy.map(formatBackendLabel);
  const disagreeCount = finding.votes.filter((v) => v.verdict === 'disagree').length;
  const parts: string[] = [];
  if (raised.length > 0) parts.push(raised.join(' · '));
  if (disagreeCount > 0) parts.push(`${disagreeCount} disagrees`);
  return parts.join(' · ');
}

function summarizeFindings(findings: ReviewFinding[], disagreementCount: number): string {
  const counts: Record<ReviewFindingPriority, number> = { 0: 0, 1: 0, 2: 0, 3: 0 };
  for (const f of findings) {
    counts[f.priority] = (counts[f.priority] ?? 0) + 1;
  }
  const parts: string[] = [`${findings.length} ${findings.length === 1 ? 'finding' : 'findings'}`];
  for (const p of [0, 1, 2, 3] as const) {
    if (counts[p] > 0) parts.push(`${counts[p]} P${p}`);
  }
  if (disagreementCount > 0) {
    parts.push(`${disagreementCount} ${disagreementCount === 1 ? 'disagreement' : 'disagreements'}`);
  }
  return parts.join(' · ');
}

export function ReviewForwardBar(props: {
  session: SessionSummary;
  phase?: string;
  targetSession?: SessionSummary | null;
  hasAssistantReply: boolean;
  onJumpToTarget?: (sessionId: string) => void;
}) {
  const [open, setOpen] = createSignal(false);
  const [loading, setLoading] = createSignal(false);
  const [sending, setSending] = createSignal(false);
  const [info, setInfo] = createSignal<ReviewInfo | undefined>(undefined);
  const [error, setError] = createSignal<string | undefined>(undefined);
  const [sentDigest, setSentDigest] = createSignal<string | undefined>(undefined);
  const [sentSelectedSummary, setSentSelectedSummary] = createSignal<
    { sentCount: number; omittedCount: number } | undefined
  >(undefined);
  const [allowStale, setAllowStale] = createSignal(false);
  const [selectedMap, setSelectedMap] = createSignal<Record<string, boolean>>({});
  const [expandedMap, setExpandedMap] = createSignal<Record<string, boolean>>({});
  const [showDismissed, setShowDismissed] = createSignal(false);
  const [updatingId, setUpdatingId] = createSignal<string | undefined>(undefined);
  const forwardIdFor = requestIds();
  let disposed = false;
  let infoReqGen = 0;
  let sendReqGen = 0;
  let initializedSelectionForSession = '';

  onSettled(() => {
    return () => {
      disposed = true;
      infoReqGen++;
      sendReqGen++;
    };
  });

  // Reset all preview/checklist/send state when switching to a different audit session.
  createEffect(
    () => props.session.id,
    () => {
      infoReqGen++;
      sendReqGen++;
      initializedSelectionForSession = '';
      setOpen(false);
      setLoading(false);
      setSending(false);
      setInfo(undefined);
      setError(undefined);
      setSentDigest(undefined);
      setSentSelectedSummary(undefined);
      setAllowStale(false);
      setSelectedMap({});
      setExpandedMap({});
      setShowDismissed(false);
      setUpdatingId(undefined);
    },
  );

  // Close open preview and clear pending flags when auditor starts a new turn.
  createEffect(
    () => props.phase ?? '',
    (phase) => {
      if (phase === 'working' || phase === 'starting') {
        infoReqGen++;
        sendReqGen++;
        initializedSelectionForSession = '';
        setOpen(false);
        setLoading(false);
        setSending(false);
        setInfo(undefined);
        setError(undefined);
        setAllowStale(false);
        setSelectedMap({});
        setExpandedMap({});
      }
    },
  );

  const builderTitle = createMemo(() =>
    plainTitle(info()?.targetTitle || props.targetSession?.title || 'original session'),
  );

  const canOffer = createMemo(
    () =>
      Boolean(props.session.reviewOf) &&
      props.hasAssistantReply &&
      props.phase !== 'working' &&
      props.phase !== 'starting',
  );

  const syncSelectionDefaults = (sid: string, findings: ReviewFinding[]) => {
    if (findings.length === 0) return;
    if (initializedSelectionForSession !== sid) {
      initializedSelectionForSession = sid;
      const initial: Record<string, boolean> = {};
      for (const f of findings) {
        if (f.state === 'open') initial[f.id] = true;
      }
      setSelectedMap(initial);
      return;
    }
    const validIds = new Set(findings.filter((f) => f.state !== 'dismissed').map((f) => f.id));
    setSelectedMap((prev) => {
      const next: Record<string, boolean> = {};
      for (const [fid, checked] of Object.entries(prev)) {
        if (checked && validIds.has(fid)) next[fid] = true;
      }
      return next;
    });
  };

  const loadInfo = async (opts?: { preserveError?: boolean; silent?: boolean }) => {
    const sid = props.session.id;
    const gen = ++infoReqGen;
    setLoading(true);
    if (!opts?.preserveError && !opts?.silent) setError(undefined);
    try {
      const res = await fetch(sessionPath(sid, 'review-info'), { cache: 'no-store' });
      const body = (await res.json().catch(() => ({}))) as Partial<ReviewInfo> & { error?: string };
      if (!res.ok) throw new Error(body.error || `Couldn’t load review details (${res.status})`);
      if (disposed || gen !== infoReqGen || props.session.id !== sid) return;
      const loaded = body as ReviewInfo;
      const prevInfo = info();
      setAllowStale((prev) => reconcileStaleConsent(prevInfo, loaded, prev));
      setInfo(loaded);
      syncSelectionDefaults(sid, loaded.findings ?? []);
    } catch (err) {
      if (disposed || gen !== infoReqGen || props.session.id !== sid) return;
      if (!opts?.preserveError && !opts?.silent) setError((err as Error).message);
    } finally {
      if (!disposed && gen === infoReqGen && props.session.id === sid) setLoading(false);
    }
  };

  // Invalidate any prior `allowStale` opt-in whenever staleness or revision digests change
  // so consent can never silently persist after the checkbox hides and reappears.
  createEffect(
    () => staleConsentFingerprint(info()),
    () => {
      setAllowStale(false);
    },
  );

  // Quietly probe review-info once a review turn finishes so structured findings materialize directly.
  createEffect(
    () => (canOffer() ? props.session.id : ''),
    (sid) => {
      if (!sid) return;
      void loadInfo({ silent: true });
    },
  );

  const handleOpen = () => {
    setAllowStale(false);
    setOpen(true);
    void loadInfo();
  };

  const allFindings = createMemo(() => info()?.findings ?? []);
  const hasStructuredFindings = createMemo(() => allFindings().length > 0);
  const activeFindings = createMemo(() => allFindings().filter((f) => f.state !== 'dismissed'));
  const dismissedFindings = createMemo(() => allFindings().filter((f) => f.state === 'dismissed'));
  const visibleFindings = createMemo(() =>
    showDismissed() ? allFindings() : activeFindings(),
  );

  const selectedFindingIds = createMemo(() => {
    const sel = selectedMap();
    return activeFindings()
      .filter((f) => Boolean(sel[f.id]))
      .map((f) => f.id);
  });

  const allActiveSelected = createMemo(() => {
    const active = activeFindings();
    if (active.length === 0) return false;
    const sel = selectedMap();
    return active.every((f) => Boolean(sel[f.id]));
  });

  const summaryLine = createMemo(() =>
    summarizeFindings(activeFindings(), info()?.disagreementCount ?? 0),
  );

  const blockedReason = createMemo(() => {
    const cur = info();
    if (!cur) return undefined;
    if (!hasStructuredFindings() && (!cur.replyDigest || !cur.replyPreview)) {
      return 'No completed findings to forward yet.';
    }
    if (!cur.targetExists) return 'The original session no longer exists.';
    if (cur.targetArchived) return 'The original session is archived — unarchive it before sending.';
    if (cur.targetPhase === 'working' || cur.targetPhase === 'starting') {
      return 'Wait for the original session to finish its current turn first.';
    }
    if (cur.targetPendingCount > 0) {
      return 'Answer open prompts in the original session before sending findings.';
    }
    return undefined;
  });

  const needsResume = createMemo(() => info()?.targetPhase === 'exited');
  const alreadySentCurrent = createMemo(() => {
    const d = info()?.replyDigest;
    return Boolean(d && sentDigest() === d);
  });

  const toggleSelectAll = () => {
    const active = activeFindings();
    if (allActiveSelected()) {
      setSelectedMap({});
      return;
    }
    const next: Record<string, boolean> = {};
    for (const f of active) next[f.id] = true;
    setSelectedMap(next);
  };

  const toggleFindingSelected = (findingId: string) => {
    setSelectedMap((prev) => ({ ...prev, [findingId]: !prev[findingId] }));
  };

  const toggleFindingExpanded = (findingId: string) => {
    setExpandedMap((prev) => ({ ...prev, [findingId]: !prev[findingId] }));
  };

  const handleFindingState = async (findingId: string, state: 'open' | 'dismissed' | 'addressed') => {
    if (updatingId() || sending()) return;
    const sid = props.session.id;
    setUpdatingId(findingId);
    setError(undefined);
    if (state === 'dismissed') {
      // Immediately deselect so concurrent clicks cannot include a finding being dismissed.
      setSelectedMap((prev) => {
        if (!prev[findingId]) return prev;
        const next = { ...prev };
        delete next[findingId];
        return next;
      });
    }
    try {
      const res = await post<{ ok: true; finding: ReviewFinding }>(
        `/api/reviews/findings/${encodeURIComponent(findingId)}/state`,
        { state },
      );
      if (disposed || props.session.id !== sid) return;
      setInfo((prev) => {
        if (!prev?.findings) return prev;
        return {
          ...prev,
          findings: prev.findings.map((f) =>
            f.id === findingId ? { ...f, state: res.finding.state, updatedAt: res.finding.updatedAt } : f,
          ),
        };
      });
    } catch (err) {
      if (disposed || props.session.id !== sid) return;
      setError((err as Error).message);
    } finally {
      if (!disposed && props.session.id === sid) setUpdatingId(undefined);
    }
  };

  const handleFixSelected = async () => {
    const cur = info();
    const ids = selectedFindingIds();
    const effectiveAllowStale = resolveEffectiveAllowStale(cur, allowStale());
    if (
      !cur ||
      ids.length === 0 ||
      sending() ||
      Boolean(updatingId()) ||
      blockedReason() ||
      (cur.stale && !effectiveAllowStale)
    ) {
      return;
    }
    const sid = props.session.id;
    const gen = ++sendReqGen;
    setSending(true);
    setError(undefined);
    try {
      const staleKey = effectiveAllowStale
        ? `stale:${cur.currentDiffDigest ?? ''}:${cur.currentHeadOid ?? ''}`
        : 'fresh';
      const key = `fix:${sid}:${cur.reviewOf}:${[...ids].sort().join(',')}:${staleKey}`;
      const result = await post<ForwardSelectedFindingsResult>(
        sessionPath(sid, 'review-fix-selected'),
        {
          expectedTargetId: cur.reviewOf,
          findingIds: ids,
          allowResume: needsResume(),
          allowStale: effectiveAllowStale,
          ...(effectiveAllowStale && cur.currentDiffDigest
            ? { expectedCurrentDiffDigest: cur.currentDiffDigest }
            : {}),
          ...(effectiveAllowStale && cur.currentHeadOid
            ? { expectedCurrentHeadOid: cur.currentHeadOid }
            : {}),
          clientId: forwardIdFor(key),
        },
      );
      if (disposed || gen !== sendReqGen || props.session.id !== sid) return;
      const sentSet = new Set(result.findingIds);
      setInfo((prev) => {
        if (!prev?.findings) return prev;
        return {
          ...prev,
          findings: prev.findings.map((f) => (sentSet.has(f.id) ? { ...f, state: 'sent' as const } : f)),
        };
      });
      setSelectedMap((prev) => {
        const next = { ...prev };
        for (const fid of result.findingIds) delete next[fid];
        return next;
      });
      setSentSelectedSummary({
        sentCount: result.sentCount,
        omittedCount: result.omittedIds?.length ?? 0,
      });
      setAllowStale(false);
    } catch (err) {
      if (disposed || gen !== sendReqGen || props.session.id !== sid) return;
      setError((err as Error).message);
      setSending(false);
      void loadInfo({ preserveError: true });
    } finally {
      if (!disposed && gen === sendReqGen && props.session.id === sid) setSending(false);
    }
  };

  const handleConfirmSend = async () => {
    const cur = info();
    const effectiveAllowStale = resolveEffectiveAllowStale(cur, allowStale());
    if (!cur?.replyDigest || sending() || blockedReason() || (cur.stale && !effectiveAllowStale)) return;
    const sid = props.session.id;
    const gen = ++sendReqGen;
    setSending(true);
    setError(undefined);
    try {
      const staleKey = effectiveAllowStale
        ? `stale:${cur.currentDiffDigest ?? ''}:${cur.currentHeadOid ?? ''}`
        : 'fresh';
      const key = `${sid}:${cur.reviewOf}:${cur.replyDigest}:${staleKey}`;
      await post<{ ok: true; targetId: string; replyDigest: string }>(
        sessionPath(sid, 'forward-review'),
        {
          expectedTargetId: cur.reviewOf,
          expectedReplyDigest: cur.replyDigest,
          allowResume: needsResume(),
          allowStale: effectiveAllowStale,
          ...(effectiveAllowStale && cur.currentDiffDigest
            ? { expectedCurrentDiffDigest: cur.currentDiffDigest }
            : {}),
          ...(effectiveAllowStale && cur.currentHeadOid
            ? { expectedCurrentHeadOid: cur.currentHeadOid }
            : {}),
          clientId: forwardIdFor(key),
        },
      );
      if (disposed || gen !== sendReqGen || props.session.id !== sid) return;
      setSentDigest(cur.replyDigest);
      setAllowStale(false);
      setOpen(false);
    } catch (err) {
      if (disposed || gen !== sendReqGen || props.session.id !== sid) return;
      setError((err as Error).message);
      setSending(false);
      // Refresh authoritative host state without wiping out the send error so Oskar sees both.
      void loadInfo({ preserveError: true });
    } finally {
      if (!disposed && gen === sendReqGen && props.session.id === sid) setSending(false);
    }
  };

  return (
    <Show when={canOffer()}>
      <div class="review-forward-bar">
        <Show
          when={hasStructuredFindings()}
          fallback={
            <Show
              when={open()}
              fallback={
                <div class="review-forward-collapsed">
                  <Show
                    when={sentDigest()}
                    fallback={
                      <button
                        type="button"
                        class="review-forward-trigger"
                        onClick={handleOpen}
                      >
                        Send findings to {builderTitle()}…
                      </button>
                    }
                  >
                    <span class="review-forward-done">
                      Sent findings to{' '}
                      <button
                        type="button"
                        class="link"
                        onClick={() => props.session.reviewOf && props.onJumpToTarget?.(props.session.reviewOf)}
                      >
                        {builderTitle()}
                      </button>
                    </span>
                    <button type="button" class="link" onClick={handleOpen}>
                      Send latest again
                    </button>
                  </Show>
                </div>
              }
            >
              <div class="review-forward-panel" role="region" aria-label="Confirm sending second-opinion findings">
                <div class="review-forward-head">
                  <span class="review-forward-title">
                    Forward blind findings to <strong>{builderTitle()}</strong>
                  </span>
                  <div class="review-forward-head-actions">
                    <button
                      type="button"
                      class="link"
                      disabled={loading() || sending()}
                      onClick={() => void loadInfo()}
                    >
                      Refresh
                    </button>
                    <button
                      type="button"
                      class="link"
                      disabled={sending()}
                      onClick={() => {
                        setOpen(false);
                        setError(undefined);
                      }}
                    >
                      Cancel
                    </button>
                  </div>
                </div>

                <Show when={loading() && !info()}>
                  <div class="muted small">Loading latest findings…</div>
                </Show>

                <Show when={info()?.replyPreview}>
                  {(preview) => (
                    <pre class="review-forward-preview">{preview()}</pre>
                  )}
                </Show>

                <div class="review-forward-note muted small">
                  Sent as quoted untrusted review findings for {builderTitle()} to verify against the code — never an automatic approval.
                </div>

                <Show when={info()?.stale}>
                  <div class="review-forward-status" role="status">
                    <div>
                      {info()?.staleReason === 'unverified_revision'
                        ? 'Could not verify that the workspace matches the reviewed revision. Re-run the review for verified findings, or opt in to forward with an unverified warning banner.'
                        : info()?.staleReason === 'mid_review_drift'
                          ? 'Workspace changed while this review was running. Re-run the review for fresh findings, or opt in to forward with a stale warning banner.'
                          : 'Workspace changed since this review was captured. Re-run the review for fresh findings, or opt in to forward with a stale warning banner.'}
                    </div>
                    <label class="review-forward-stale-optin small">
                      <input
                        type="checkbox"
                        checked={allowStale()}
                        disabled={sending()}
                        onChange={(e) => setAllowStale(e.currentTarget.checked)}
                      />
                      <span>Forward stale findings anyway</span>
                    </label>
                  </div>
                </Show>

                <Show when={blockedReason()}>
                  {(reason) => <div class="review-forward-status">{reason()}</div>}
                </Show>

                <Show when={error()}>
                  {(err) => <div class="card-error">{err()}</div>}
                </Show>

                <div class="review-forward-actions">
                  <button
                    type="button"
                    class="btn primary"
                    disabled={
                      loading() ||
                      sending() ||
                      Boolean(blockedReason()) ||
                      !info()?.replyDigest ||
                      Boolean(info()?.stale && !allowStale())
                    }
                    onClick={() => void handleConfirmSend()}
                  >
                    {sending()
                      ? 'Sending…'
                      : alreadySentCurrent()
                        ? needsResume()
                          ? `Resume ${builderTitle()} & send again`
                          : `Send again to ${builderTitle()}`
                        : needsResume()
                          ? `Resume ${builderTitle()} & send`
                          : `Send to ${builderTitle()}`}
                  </button>
                </div>
              </div>
            </Show>
          }
        >
          <div class="review-forward-panel review-findings-card" role="region" aria-label="Review findings checklist">
            <div class="review-forward-head">
              <div class="review-findings-summary-group">
                <span class="review-forward-title">{summaryLine()}</span>
                <Show when={dismissedFindings().length > 0}>
                  <button
                    type="button"
                    class="link review-findings-quiet-toggle"
                    onClick={() => setShowDismissed((v) => !v)}
                  >
                    {showDismissed()
                      ? 'Hide dismissed'
                      : `${dismissedFindings().length} dismissed`}
                  </button>
                </Show>
              </div>
              <div class="review-forward-head-actions">
                <Show when={activeFindings().length > 0}>
                  <button
                    type="button"
                    class="link"
                    disabled={sending()}
                    onClick={toggleSelectAll}
                  >
                    {allActiveSelected() ? 'Clear selection' : 'Select all'}
                  </button>
                </Show>
                <button
                  type="button"
                  class="link"
                  disabled={loading() || sending()}
                  onClick={() => void loadInfo()}
                >
                  Refresh
                </button>
                <button
                  type="button"
                  class="btn primary review-findings-fix-btn"
                  disabled={
                    loading() ||
                    sending() ||
                    Boolean(updatingId()) ||
                    selectedFindingIds().length === 0 ||
                    Boolean(blockedReason()) ||
                    Boolean(info()?.stale && !allowStale())
                  }
                  onClick={() => void handleFixSelected()}
                >
                  {sending()
                    ? 'Sending…'
                    : needsResume()
                      ? `Resume & fix selected (${selectedFindingIds().length})`
                      : `Fix selected (${selectedFindingIds().length})`}
                </button>
              </div>
            </div>

            <Show when={sentSelectedSummary()}>
              {(summary) => (
                <div class="review-forward-done">
                  Sent {summary().sentCount} {summary().sentCount === 1 ? 'finding' : 'findings'} to{' '}
                  <button
                    type="button"
                    class="link"
                    onClick={() => props.session.reviewOf && props.onJumpToTarget?.(props.session.reviewOf)}
                  >
                    {builderTitle()}
                  </button>
                  <Show when={summary().omittedCount > 0}>
                    <span>
                      {' '}
                      ({summary().omittedCount} omitted due to payload size limit — still selected)
                    </span>
                  </Show>
                </div>
              )}
            </Show>

            <Show when={visibleFindings().length > 0}>
              <div class="review-findings-list">
                <For each={visibleFindings()}>
                  {(finding) => (
                    <div
                      class={[
                        'review-finding-row',
                        {
                          'is-dismissed': finding.state === 'dismissed',
                          'is-sent': finding.state === 'sent',
                          'is-outdated': finding.outdated,
                          'is-expanded': Boolean(expandedMap()[finding.id]),
                        },
                      ]}
                    >
                      <div class="review-finding-main">
                        <input
                          type="checkbox"
                          class="review-finding-check"
                          aria-label={`Select finding: ${finding.title}`}
                          checked={Boolean(selectedMap()[finding.id])}
                          disabled={sending() || finding.state === 'dismissed'}
                          onChange={() => toggleFindingSelected(finding.id)}
                        />
                        <span class={['review-finding-priority', `is-p${finding.priority}`]}>
                          P{finding.priority}
                        </span>
                        <button
                          type="button"
                          class="review-finding-toggle"
                          aria-expanded={expandedMap()[finding.id] ? 'true' : 'false'}
                          onClick={() => toggleFindingExpanded(finding.id)}
                        >
                          <span class="review-finding-title">{finding.title}</span>
                          <span class="review-finding-meta">
                            <Show when={finding.anchor}>
                              {(anchor) => (
                                <span class="review-finding-loc">
                                  {anchor().path}:{anchor().startLine}
                                </span>
                              )}
                            </Show>
                            <Show when={finding.outdated}>
                              <span class="review-finding-pill">Outdated</span>
                            </Show>
                            <Show when={finding.state === 'sent'}>
                              <span class="review-finding-pill">Fix requested</span>
                            </Show>
                            <Show when={finding.state === 'addressed'}>
                              <span class="review-finding-pill">Resolved</span>
                            </Show>
                            <Show when={formatProvenance(finding)}>
                              {(prov) => <span class="review-finding-provenance">{prov()}</span>}
                            </Show>
                          </span>
                        </button>
                        <Show
                          when={finding.state !== 'dismissed'}
                          fallback={
                            <button
                              type="button"
                              class="link review-finding-restore"
                              disabled={updatingId() === finding.id || sending()}
                              onClick={() => void handleFindingState(finding.id, 'open')}
                            >
                              Restore
                            </button>
                          }
                        >
                          <button
                            type="button"
                            class="review-finding-dismiss"
                            aria-label={`Dismiss finding: ${finding.title}`}
                            title="Dismiss finding"
                            disabled={updatingId() === finding.id || sending()}
                            onClick={() => void handleFindingState(finding.id, 'dismissed')}
                          >
                            ×
                          </button>
                        </Show>
                      </div>

                      <Show when={Boolean(expandedMap()[finding.id])}>
                        <div class="review-finding-detail">
                          <Show when={finding.body}>
                            <div class="review-finding-body">{finding.body}</div>
                          </Show>
                          <Show when={finding.votes.some((v) => v.verdict === 'disagree')}>
                            <div class="review-finding-votes">
                              <For each={finding.votes.filter((v) => v.verdict === 'disagree')}>
                                {(vote) => (
                                  <div class="review-finding-vote">
                                    <strong>{formatBackendLabel(vote.backend)} disagrees</strong>
                                    <Show when={vote.note}>
                                      <span>: {vote.note}</span>
                                    </Show>
                                  </div>
                                )}
                              </For>
                            </div>
                          </Show>
                          <Show when={finding.suggestion}>
                            {(suggestion) => (
                              <pre class="review-finding-suggestion">{suggestion()}</pre>
                            )}
                          </Show>
                        </div>
                      </Show>
                    </div>
                  )}
                </For>
              </div>
            </Show>

            <Show when={info()?.stale}>
              <div class="review-forward-status" role="status">
                <div>
                  {info()?.staleReason === 'unverified_revision'
                    ? 'Could not verify that the workspace matches the reviewed revision. Re-run the review for verified findings, or opt in to forward with an unverified warning banner.'
                    : info()?.staleReason === 'mid_review_drift'
                      ? 'Workspace changed while this review was running. Re-run the review for fresh findings, or opt in to forward with a stale warning banner.'
                      : 'Workspace changed since this review was captured. Re-run the review for fresh findings, or opt in to forward with a stale warning banner.'}
                </div>
                <label class="review-forward-stale-optin small">
                  <input
                    type="checkbox"
                    checked={allowStale()}
                    disabled={sending()}
                    onChange={(e) => setAllowStale(e.currentTarget.checked)}
                  />
                  <span>Forward stale findings anyway</span>
                </label>
              </div>
            </Show>

            <Show when={blockedReason()}>
              {(reason) => <div class="review-forward-status">{reason()}</div>}
            </Show>

            <Show when={error()}>
              {(err) => <div class="card-error">{err()}</div>}
            </Show>
          </div>
        </Show>
      </div>
    </Show>
  );
}
