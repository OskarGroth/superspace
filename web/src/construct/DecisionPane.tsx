// Reviewable Artifacts (DecisionPane, ArtifactReviewBar) and ChildBlockers.
// Human-authenticated review actions submit strictly to POST /api/artifacts/:id/review;
// agent-presented payloads are pure presentation data and never trigger approvals or host modes.

import { createEffect, createMemo, createSignal, For, Show } from 'solid-js';
import type { Artifact, DecisionPayload, LiveState, SessionSummary } from '../../../shared/types.ts';
import { sessionPath } from '../api.ts';
import { backendLabel, plainTitle } from '../format.ts';
import { PendingCards } from '../Live.tsx';
import { select } from '../state/route.ts';
import { collectBlockedDescendants } from '../state/sessionTree.ts';
import { StatusDot } from '../StatusDot.tsx';
import { reviewArtifact as submitReview } from './store.ts';
import './reviewable.css';

export interface ReviewSubmitBody {
  action: 'approve' | 'changes_requested' | 'decide';
  note?: string;
  optionId?: string;
  expectedRevision: number;
  clientId?: string;
}

export interface ReviewSubmitResult {
  artifact?: Artifact;
  delivered?: boolean;
  deliveryError?: string;
}

export type ReviewSubmitFn = (body: ReviewSubmitBody) => Promise<ReviewSubmitResult | unknown>;

function makeReviewClientId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `rev-${crypto.randomUUID()}`;
  }
  return `rev-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

/** Safely parses a `decision` artifact's JSON content without throwing on malformed data. */
export function parseDecisionPayload(content?: string): DecisionPayload | undefined {
  if (!content) return undefined;
  try {
    const raw = JSON.parse(content) as Partial<DecisionPayload> | null;
    if (!raw || typeof raw !== 'object') return undefined;
    if (typeof raw.question !== 'string' || !raw.question.trim()) return undefined;
    if (!Array.isArray(raw.options) || raw.options.length === 0) return undefined;
    const options = raw.options.filter(
      (o): o is DecisionPayload['options'][number] =>
        !!o && typeof o === 'object' && typeof o.id === 'string' && typeof o.label === 'string',
    );
    if (!options.length) return undefined;
    return {
      question: raw.question,
      ...(typeof raw.reason === 'string' && raw.reason ? { reason: raw.reason } : {}),
      options,
      ...(typeof raw.artifactId === 'string' && raw.artifactId.trim() ? { artifactId: raw.artifactId.trim() } : {}),
      ...(Array.isArray(raw.sessionIds)
        ? { sessionIds: raw.sessionIds.filter((s): s is string => typeof s === 'string' && s.trim().length > 0) }
        : {}),
      ...(typeof raw.selectedOptionId === 'string' ? { selectedOptionId: raw.selectedOptionId } : {}),
      ...(typeof raw.customNote === 'string' ? { customNote: raw.customNote } : {}),
      ...(typeof raw.resolvedAt === 'number' ? { resolvedAt: raw.resolvedAt } : {}),
      ...(typeof raw.resolvedBy === 'string' ? { resolvedBy: raw.resolvedBy } : {}),
      ...(typeof raw.withdrawnAt === 'number' ? { withdrawnAt: raw.withdrawnAt } : {}),
      ...(typeof raw.withdrawnReason === 'string' && raw.withdrawnReason ? { withdrawnReason: raw.withdrawnReason } : {}),
      ...(typeof raw.withdrawnBy === 'string' && raw.withdrawnBy ? { withdrawnBy: raw.withdrawnBy } : {}),
    };
  } catch {
    return undefined;
  }
}

/** Inline live approval banner for a waiting session inside any surface. */
export function InlinePending(props: { session: SessionSummary }) {
  const [live, setLive] = createSignal<LiveState | null>(null);
  let seq = 0;

  createEffect(
    () => `${props.session.id}::${props.session.pendingVersion ?? ''}`,
    (key) => {
      const [id, ver] = key.split('::');
      const cur = ++seq;
      if (!ver || !id) {
        setLive(null);
        return;
      }
      const ac = new AbortController();
      fetch(sessionPath(id, 'live'), { signal: ac.signal })
        .then((r) => (r.ok ? (r.json() as Promise<LiveState | null>) : null))
        .then(
          (l) => {
            if (cur === seq) setLive(l);
          },
          () => {
            if (cur === seq) setLive(null);
          },
        );
      return () => ac.abort();
    },
  );

  return (
    <Show when={live()?.pending?.length ? live() : undefined}>
      {(l) => (
        <div class="acard-pending" onPointerDown={(e) => e.stopPropagation()}>
          <PendingCards sessionId={props.session.id} live={l()} />
        </div>
      )}
    </Show>
  );
}

/** Interactive 1-question, 2–3 option Decision artifact view ('pane' or compact 'tile' preview). */
export function DecisionPane(props: {
  artifact: Artifact;
  mode?: 'pane' | 'tile';
  onReview?: ReviewSubmitFn;
  onPeekArtifact?: (artifactId: string) => void;
}) {
  const payload = createMemo(() => parseDecisionPayload(props.artifact.content));
  const isWithdrawn = createMemo(
    () => props.artifact.reviewState === 'withdrawn' || payload()?.withdrawnAt !== undefined,
  );
  const resolvedOption = createMemo(() => {
    const p = payload();
    if (!p?.selectedOptionId) return undefined;
    return p.options.find((o) => o.id === p.selectedOptionId);
  });
  const isResolved = createMemo(
    () => !isWithdrawn() && !!resolvedOption() && props.artifact.reviewState === 'approved',
  );

  const [pickedId, setPickedId] = createSignal<string | undefined>(undefined);
  const [note, setNote] = createSignal('');
  const [reopening, setReopening] = createSignal(false);
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string | undefined>(undefined);
  const [pendingRetry, setPendingRetry] = createSignal<ReviewSubmitBody | undefined>(undefined);
  const [deliveryWarn, setDeliveryWarn] = createSignal<string | undefined>(undefined);

  // Clear local draft & retry state whenever the decision artifact or its revision changes.
  createEffect(
    () => `${props.artifact.id}#${props.artifact.revision}`,
    () => {
      setPickedId(undefined);
      setNote('');
      setReopening(false);
      setError(undefined);
      setPendingRetry(undefined);
      setDeliveryWarn(undefined);
    },
    { defer: true },
  );

  const selectedId = createMemo(() => {
    const opts = payload()?.options ?? [];
    const cur = pickedId();
    if (cur && opts.some((o) => o.id === cur)) return cur;
    return payload()?.selectedOptionId ?? opts.find((o) => o.recommended)?.id ?? opts[0]?.id;
  });

  const durableRetryBody = createMemo<ReviewSubmitBody | undefined>(() => {
    if (isWithdrawn()) return undefined;
    const local = pendingRetry();
    if (local) return local;
    if (!props.artifact.reviewPendingDelivery || !props.artifact.reviewClientId) return undefined;
    const optId = payload()?.selectedOptionId;
    if (!optId) return undefined;
    return {
      action: 'decide',
      optionId: optId,
      ...(props.artifact.reviewNote ? { note: props.artifact.reviewNote } : {}),
      expectedRevision: props.artifact.revision,
      clientId: props.artifact.reviewClientId,
    };
  });

  const durableDeliveryWarn = createMemo(() => {
    if (isWithdrawn()) return undefined;
    if (deliveryWarn()) return deliveryWarn();
    if (props.artifact.reviewPendingDelivery) {
      return 'Decision saved, but the session has not received it yet.';
    }
    return undefined;
  });

  const submitBody = async (body: ReviewSubmitBody) => {
    if (busy()) return;
    setBusy(true);
    setError(undefined);
    try {
      const res = (props.onReview ? await props.onReview(body) : await submitReview(props.artifact.id, body)) as
        | ReviewSubmitResult
        | undefined;
      setReopening(false);
      setNote('');
      if (props.artifact.sessionId && res && res.delivered === false) {
        setPendingRetry(body);
        setDeliveryWarn(`Decision saved, but could not notify the session: ${res.deliveryError ?? 'session unavailable'}`);
      } else {
        setPendingRetry(undefined);
        setDeliveryWarn(undefined);
      }
    } catch (err) {
      setError((err as Error).message || 'Could not save decision');
    } finally {
      setBusy(false);
    }
  };

  const confirm = async () => {
    const optionId = selectedId();
    if (!optionId || busy()) return;
    await submitBody({
      action: 'decide',
      optionId,
      note: note().trim() || undefined,
      expectedRevision: props.artifact.revision,
      clientId: makeReviewClientId(),
    });
  };

  return (
    <Show
      when={payload()}
      fallback={<div class="surface-empty muted">Invalid decision artifact payload.</div>}
    >
      {(p) => (
        <Show
          when={(props.mode ?? 'pane') === 'pane'}
          fallback={
            <div class="decision-tile">
              <p class="decision-tile-q">{p().question}</p>
              <div class="decision-tile-opts">
                <For each={p().options}>
                  {(opt) => {
                    const isChosen = createMemo(() => isResolved() && opt.id === p().selectedOptionId);
                    return (
                      <span
                        class={[
                          'decision-tile-opt',
                          {
                            chosen: isChosen(),
                            recommended: !isResolved() && !!opt.recommended,
                          },
                        ]}
                      >
                        {isChosen() ? `✓ ${opt.label}` : opt.label}
                      </span>
                    );
                  }}
                </For>
              </div>
              <Show
                when={isWithdrawn()}
                fallback={
                  <Show when={isResolved()} fallback={<span class="review-pill review">Decision</span>}>
                    <span class="review-pill approved">Decided</span>
                  </Show>
                }
              >
                <span class="review-pill withdrawn">Resolved by worker</span>
              </Show>
            </div>
          }
        >
          <div class="decision-pane" data-allow-scroll="true" onPointerDown={(e) => e.stopPropagation()}>
            <header class="decision-head">
              <div class="decision-head-meta">
                <span class="decision-kicker">Decision</span>
                <Show
                  when={isWithdrawn()}
                  fallback={
                    <Show
                      when={isResolved()}
                      fallback={<span class="review-pill review">Awaiting choice</span>}
                    >
                      <span class="review-pill approved">Resolved</span>
                    </Show>
                  }
                >
                  <span class="review-pill withdrawn">Resolved by worker</span>
                </Show>
                <Show when={p().artifactId && props.onPeekArtifact}>
                  <button
                    type="button"
                    class="decision-ghost-btn decision-peek-btn"
                    onClick={() => {
                      const compId = p().artifactId;
                      if (compId) props.onPeekArtifact?.(compId);
                    }}
                  >
                    Peek comparison
                  </button>
                </Show>
              </div>
              <h2 class="decision-question">{p().question}</h2>
              <Show when={p().reason}>
                {(r) => <p class="decision-reason">{r()}</p>}
              </Show>
            </header>

            <Show
              when={!isWithdrawn()}
              fallback={
                <div class="decision-withdrawn" role="status">
                  <div class="decision-withdrawn-title">Resolved by worker</div>
                  <Show when={p().withdrawnReason}>
                    {(reason) => <p class="decision-withdrawn-reason">{reason()}</p>}
                  </Show>
                </div>
              }
            >
            <Show
              when={!isResolved() || reopening()}
              fallback={
                <div class="decision-resolved">
                  <div class="decision-resolved-head">
                    <span class="decision-resolved-choice">✓ {resolvedOption()?.label}</span>
                    <button
                      type="button"
                      class="decision-ghost-btn"
                      onClick={() => {
                        setPickedId(p().selectedOptionId);
                        setNote(p().customNote ?? '');
                        setError(undefined);
                        setReopening(true);
                      }}
                    >
                      Change
                    </button>
                  </div>
                  <Show when={resolvedOption()?.description}>
                    {(d) => <div class="decision-option-desc">{d()}</div>}
                  </Show>
                  <Show when={p().customNote}>
                    {(cn) => <p class="decision-resolved-note">“{cn()}”</p>}
                  </Show>
                </div>
              }
            >
              <div class="decision-options" role="radiogroup" aria-label={p().question}>
                <For each={p().options}>
                  {(opt) => {
                    const isSelected = createMemo(() => selectedId() === opt.id);
                    return (
                      <button
                        type="button"
                        role="radio"
                        aria-checked={isSelected() ? 'true' : 'false'}
                        class={['decision-option', { selected: isSelected() }]}
                        disabled={busy()}
                        onClick={() => setPickedId(opt.id)}
                      >
                        <span class="decision-radio" aria-hidden="true">
                          <Show when={isSelected()}>
                            <span class="decision-radio-dot" />
                          </Show>
                        </span>
                        <span class="decision-option-body">
                          <span class="decision-option-top">
                            <span class="decision-option-label">{opt.label}</span>
                            <Show when={opt.recommended}>
                              <span class="decision-rec-pill">Recommended</span>
                            </Show>
                          </span>
                          <Show when={opt.description}>
                            {(d) => <span class="decision-option-desc">{d()}</span>}
                          </Show>
                        </span>
                      </button>
                    );
                  }}
                </For>
              </div>

              <input
                type="text"
                class="decision-note-input"
                placeholder="Optional note for the agent…"
                value={note()}
                disabled={busy()}
                onInput={(e) => setNote(e.currentTarget.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter' && !e.isComposing) {
                    e.preventDefault();
                    void confirm();
                  }
                }}
              />

              <div class="decision-actions">
                <button
                  type="button"
                  class="decision-primary-btn"
                  disabled={busy() || !selectedId()}
                  onClick={() => void confirm()}
                >
                  {busy() ? 'Saving…' : 'Confirm decision'}
                </button>
                <Show when={reopening()}>
                  <button
                    type="button"
                    class="decision-ghost-btn"
                    disabled={busy()}
                    onClick={() => {
                      setReopening(false);
                      setError(undefined);
                    }}
                  >
                    Cancel
                  </button>
                </Show>
              </div>
            </Show>
            </Show>

            <Show when={error()}>
              {(msg) => (
                <div class="decision-error" role="alert">
                  {msg()}
                </div>
              )}
            </Show>

            <Show when={durableDeliveryWarn()}>
              {(msg) => (
                <div class="decision-error" role="status">
                  <span>{msg()}</span>{' '}
                  <Show when={durableRetryBody()}>
                    {(retryBody) => (
                      <button
                        type="button"
                        class="decision-ghost-btn"
                        disabled={busy()}
                        onClick={() => void submitBody(retryBody())}
                      >
                        Retry notify
                      </button>
                    )}
                  </Show>
                </div>
              )}
            </Show>
          </div>
        </Show>
      )}
    </Show>
  );
}

/** Calm docked bottom review bar on reviewable Markdown documents (Proceed / Request changes). */
export function ArtifactReviewBar(props: { artifact: Artifact; onReview?: ReviewSubmitFn }) {
  const [requestingChanges, setRequestingChanges] = createSignal(false);
  const [reReviewing, setReReviewing] = createSignal(false);
  const [note, setNote] = createSignal('');
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string | undefined>(undefined);
  const [pendingRetry, setPendingRetry] = createSignal<ReviewSubmitBody | undefined>(undefined);
  const [deliveryWarn, setDeliveryWarn] = createSignal<string | undefined>(undefined);

  const visible = createMemo(
    () => props.artifact.kind === 'document' && Boolean(props.artifact.requestFeedback || props.artifact.reviewState),
  );
  const needsReview = createMemo(() => {
    if (reReviewing()) return true;
    const state = props.artifact.reviewState;
    return state === 'review' || (!!props.artifact.requestFeedback && (!state || state === 'draft'));
  });

  const durableRetryBody = createMemo<ReviewSubmitBody | undefined>(() => {
    const local = pendingRetry();
    if (local) return local;
    if (!props.artifact.reviewPendingDelivery || !props.artifact.reviewClientId) return undefined;
    const action = props.artifact.reviewState === 'changes_requested' ? 'changes_requested' : 'approve';
    return {
      action,
      ...(props.artifact.reviewNote ? { note: props.artifact.reviewNote } : {}),
      expectedRevision: props.artifact.revision,
      clientId: props.artifact.reviewClientId,
    };
  });

  const durableDeliveryWarn = createMemo(() => {
    if (deliveryWarn()) return deliveryWarn();
    if (props.artifact.reviewPendingDelivery) {
      return 'Review saved, but the session has not received it yet.';
    }
    return undefined;
  });

  const submitBody = async (body: ReviewSubmitBody) => {
    if (busy()) return;
    setBusy(true);
    setError(undefined);
    try {
      const res = (props.onReview ? await props.onReview(body) : await submitReview(props.artifact.id, body)) as
        | ReviewSubmitResult
        | undefined;
      setRequestingChanges(false);
      setReReviewing(false);
      setNote('');
      if (props.artifact.sessionId && res && res.delivered === false) {
        setPendingRetry(body);
        setDeliveryWarn(`Review saved, but could not notify the session: ${res.deliveryError ?? 'session unavailable'}`);
      } else {
        setPendingRetry(undefined);
        setDeliveryWarn(undefined);
      }
    } catch (err) {
      setError((err as Error).message || 'Could not submit review');
    } finally {
      setBusy(false);
    }
  };

  const runAction = async (action: 'approve' | 'changes_requested', feedback?: string) => {
    await submitBody({
      action,
      ...(feedback ? { note: feedback } : {}),
      expectedRevision: props.artifact.revision,
      clientId: makeReviewClientId(),
    });
  };

  const submitChanges = () => {
    const trimmed = note().trim();
    if (!trimmed) {
      setError('Add a short note describing what should change.');
      return;
    }
    void runAction('changes_requested', trimmed);
  };

  return (
    <Show when={visible()}>
      <div class="review-bar" onPointerDown={(e) => e.stopPropagation()}>
        <Show
          when={needsReview()}
          fallback={
            <div class="review-bar-row">
              <div class="review-bar-meta">
                <span
                  class={[
                    'review-pill',
                    {
                      approved: props.artifact.reviewState === 'approved',
                      changes: props.artifact.reviewState === 'changes_requested',
                    },
                  ]}
                >
                  {props.artifact.reviewState === 'approved' ? 'Approved' : 'Changes requested'}
                </span>
                <Show when={props.artifact.reviewNote}>
                  {(n) => (
                    <span class="review-bar-note" title={n()}>
                      {n()}
                    </span>
                  )}
                </Show>
              </div>
              <div class="review-bar-actions">
                <button
                  type="button"
                  class="decision-ghost-btn"
                  onClick={() => {
                    setReReviewing(true);
                    setError(undefined);
                  }}
                >
                  Review again
                </button>
              </div>
            </div>
          }
        >
          <div class="review-bar-row">
            <div class="review-bar-meta">
              <span class="review-pill review">Review</span>
              <span class="review-bar-label">Ready for your feedback</span>
            </div>
            <div class="review-bar-actions">
              <Show when={reReviewing() && !requestingChanges()}>
                <button
                  type="button"
                  class="decision-ghost-btn"
                  disabled={busy()}
                  onClick={() => {
                    setReReviewing(false);
                    setError(undefined);
                  }}
                >
                  Cancel
                </button>
              </Show>
              <button
                type="button"
                class="decision-ghost-btn"
                disabled={busy()}
                onClick={() => {
                  setRequestingChanges((v) => !v);
                  setError(undefined);
                }}
              >
                Request changes
              </button>
              <button
                type="button"
                class="decision-primary-btn"
                disabled={busy()}
                onClick={() => void runAction('approve')}
              >
                {busy() && !requestingChanges() ? 'Sending…' : 'Proceed'}
              </button>
            </div>
          </div>

          <Show when={requestingChanges()}>
            <div class="review-bar-form">
              <textarea
                class="review-bar-textarea"
                placeholder="Describe what you’d like changed…"
                value={note()}
                disabled={busy()}
                onInput={(e) => setNote(e.currentTarget.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
                    e.preventDefault();
                    submitChanges();
                  }
                  if (e.key === 'Escape') {
                    e.stopPropagation();
                    setRequestingChanges(false);
                    setError(undefined);
                  }
                }}
              />
              <div class="decision-actions">
                <button
                  type="button"
                  class="decision-primary-btn"
                  disabled={busy() || !note().trim()}
                  onClick={submitChanges}
                >
                  {busy() ? 'Sending…' : 'Send changes'}
                </button>
                <button
                  type="button"
                  class="decision-ghost-btn"
                  disabled={busy()}
                  onClick={() => {
                    setRequestingChanges(false);
                    setError(undefined);
                  }}
                >
                  Cancel
                </button>
              </div>
            </div>
          </Show>
        </Show>

        <Show when={durableDeliveryWarn()}>
          {(msg) => (
            <div class="decision-error" role="status">
              <span>{msg()}</span>{' '}
              <Show when={durableRetryBody()}>
                {(retryBody) => (
                  <button
                    type="button"
                    class="decision-ghost-btn"
                    disabled={busy()}
                    onClick={() => void submitBody(retryBody())}
                  >
                    Retry notify
                  </button>
                )}
              </Show>
            </div>
          )}
        </Show>

        <Show when={error()}>
          {(msg) => (
            <div class="decision-error" role="alert">
              {msg()}
            </div>
          )}
        </Show>
      </div>
    </Show>
  );
}

/**
 * Surfaces blocked descendant sessions (children and grandchildren) currently waiting on Oskar
 * inside the parent thread pane, with inline approvals and a one-click jump to the child.
 * Skips any child session already visible on the stage (`excludeSessionIds`) to prevent duplicate cards.
 */
export function ChildBlockers(props: {
  parentId: string;
  sessions: SessionSummary[];
  excludeSessionIds?: ReadonlySet<string>;
  onSelectSession?: (sessionId: string) => void;
}) {
  const blockedChildren = createMemo(() =>
    collectBlockedDescendants(props.parentId, props.sessions, props.excludeSessionIds),
  );
  // On phone/narrow viewports, start collapsed to a quiet 1-line bar so chat stays readable.
  const isNarrow = () => typeof window !== 'undefined' && window.innerWidth < 768;
  const [expanded, setExpanded] = createSignal(!isNarrow());

  const openChild = (sessionId: string) => {
    if (props.onSelectSession) props.onSelectSession(sessionId);
    else select(sessionId);
  };

  return (
    <Show when={blockedChildren().length > 0}>
      <div class="child-blockers" aria-label="Blocked child sessions" onPointerDown={(e) => e.stopPropagation()}>
        <Show when={!expanded()}>
          <button
            type="button"
            class="child-blockers-summary"
            onClick={() => setExpanded(true)}
          >
            <StatusDot status="waiting" />
            <span class="child-blockers-summary-text">
              {blockedChildren().length === 1
                ? `Worker needs attention · ${plainTitle(blockedChildren()[0]!.title)}`
                : `${blockedChildren().length} workers need attention`}
            </span>
            <span class="child-blockers-summary-cta">Review ›</span>
          </button>
        </Show>
        <Show when={expanded()}>
          <For each={blockedChildren()}>
            {(child) => (
              <div class="child-blocker-card">
                <div class="child-blocker-head">
                  <div class="child-blocker-who">
                    <StatusDot status={child.status} />
                    <span class="child-blocker-label">
                      {child.attention === 'error' ? 'Error in' : child.attention === 'hold' ? 'Held' : 'Asked by'}
                    </span>
                    <span class="child-blocker-title" title={plainTitle(child.title)}>
                      {plainTitle(child.title)}
                    </span>
                    <span class="acard-pill">{backendLabel(child.backend)}</span>
                    <Show when={child.archived}>
                      <span class="acard-pill subtle">Archived</span>
                    </Show>
                  </div>
                  <div class="child-blocker-head-actions">
                    <button
                      type="button"
                      class="child-blocker-open"
                      title="Open child session"
                      onClick={() => openChild(child.id)}
                    >
                      Open
                    </button>
                    <Show when={isNarrow()}>
                      <button
                        type="button"
                        class="child-blocker-open"
                        title="Collapse worker card"
                        onClick={() => setExpanded(false)}
                      >
                        Hide
                      </button>
                    </Show>
                  </div>
                </div>
                <Show
                  when={(child.pendingCount ?? 0) > 0}
                  fallback={
                    <Show when={child.error || child.agentNote || child.waitingFor}>
                      {(detail) => <div class="muted small">{detail()}</div>}
                    </Show>
                  }
                >
                  <InlinePending session={child} />
                </Show>
              </div>
            )}
          </For>
        </Show>
      </div>
    </Show>
  );
}
