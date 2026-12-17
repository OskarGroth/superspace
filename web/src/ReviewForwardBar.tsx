// Quiet, host-authoritative human confirmation bar for forwarding blind Second Opinion findings
// back to the original builder session.
//
// Invariants (locked by 3-model council):
// - Never auto-sends; requires explicit two-step human review & confirmation.
// - Previews the authoritative reply fetched from `GET /api/sessions/:id/review-info` and binds
//   confirmation to `(expectedTargetId, expectedReplyDigest, allowResume, clientId)` so mid-gesture
//   reply/destination changes fail closed with 409 instead of misdelivering.
// - Never silently resumes an exited builder: shows explicit "Resume <builder> & send".

import { createEffect, createMemo, createSignal, onSettled, Show } from 'solid-js';
import type { SessionSummary } from '../../shared/types.ts';
import { post, requestIds, sessionPath } from './api.ts';
import { plainTitle } from './format.ts';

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
  stale?: boolean;
  staleReason?: 'workspace_changed' | 'mid_review_drift' | 'unverified_revision';
  reviewedHeadOid?: string;
  currentHeadOid?: string;
  reviewedDiffDigest?: string;
  currentDiffDigest?: string;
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
  const [allowStale, setAllowStale] = createSignal(false);
  const forwardIdFor = requestIds();
  let disposed = false;
  let infoReqGen = 0;
  let sendReqGen = 0;

  onSettled(() => {
    return () => {
      disposed = true;
      infoReqGen++;
      sendReqGen++;
    };
  });

  // Reset all preview/send state when switching to a different audit session.
  createEffect(
    () => props.session.id,
    () => {
      infoReqGen++;
      sendReqGen++;
      setOpen(false);
      setLoading(false);
      setSending(false);
      setInfo(undefined);
      setError(undefined);
      setSentDigest(undefined);
      setAllowStale(false);
    },
  );

  // Close open preview and clear pending flags when auditor starts a new turn.
  createEffect(
    () => props.phase ?? '',
    (phase) => {
      if (phase === 'working' || phase === 'starting') {
        infoReqGen++;
        sendReqGen++;
        setOpen(false);
        setLoading(false);
        setSending(false);
        setInfo(undefined);
        setError(undefined);
        setAllowStale(false);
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

  const loadInfo = async (opts?: { preserveError?: boolean }) => {
    const sid = props.session.id;
    const gen = ++infoReqGen;
    setLoading(true);
    if (!opts?.preserveError) setError(undefined);
    try {
      const res = await fetch(sessionPath(sid, 'review-info'), { cache: 'no-store' });
      const body = (await res.json().catch(() => ({}))) as Partial<ReviewInfo> & { error?: string };
      if (!res.ok) throw new Error(body.error || `Couldn’t load review details (${res.status})`);
      if (disposed || gen !== infoReqGen || props.session.id !== sid) return;
      setInfo(body as ReviewInfo);
    } catch (err) {
      if (disposed || gen !== infoReqGen || props.session.id !== sid) return;
      if (!opts?.preserveError) setError((err as Error).message);
    } finally {
      if (!disposed && gen === infoReqGen && props.session.id === sid) setLoading(false);
    }
  };

  const handleOpen = () => {
    setAllowStale(false);
    setOpen(true);
    void loadInfo();
  };

  const blockedReason = createMemo(() => {
    const cur = info();
    if (!cur) return undefined;
    if (!cur.replyDigest || !cur.replyPreview) return 'No completed findings to forward yet.';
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

  const handleConfirmSend = async () => {
    const cur = info();
    if (!cur?.replyDigest || sending() || blockedReason() || (cur.stale && !allowStale())) return;
    const sid = props.session.id;
    const gen = ++sendReqGen;
    setSending(true);
    setError(undefined);
    try {
      const key = `${sid}:${cur.reviewOf}:${cur.replyDigest}:${allowStale() ? 'stale' : 'fresh'}`;
      await post<{ ok: true; targetId: string; replyDigest: string }>(
        sessionPath(sid, 'forward-review'),
        {
          expectedTargetId: cur.reviewOf,
          expectedReplyDigest: cur.replyDigest,
          allowResume: needsResume(),
          allowStale: allowStale(),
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
                <label
                  class="small"
                  style={{ display: 'inline-flex', 'align-items': 'center', gap: '6px', 'margin-top': '6px', cursor: 'pointer' }}
                >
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
      </div>
    </Show>
  );
}
