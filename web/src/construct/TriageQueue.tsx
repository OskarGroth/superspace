// Phone-first & desktop-calm "Needs You" Triage Queue.
//
// Invariants (locked by 3-model council):
// - Inline single-plane stage view (no modal overlay, no WorkspaceSpec mutation, no Undo pollution).
// - Strictly one active request at a time — never a vertically collapsing stack of Approve buttons.
// - Never auto-advances under Oskar's thumb:
//     Reviewing -> Submitting -> Confirmed / Checking outcome / Resolved elsewhere -> explicit Next.
// - 450ms post-mount arming guard per request key (applies even under prefers-reduced-motion).
// - Strict payload/identity matching: never renders stale `/live` controls for a different session or version.
// - Reuses hardened `PendingCard` with full input display, `inputTruncated` block, `defaultToNo`,
//   consistent button positions, inline scope disclosure, and zero "Approve all".

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type { LiveState, PendingRequest, SessionSummary } from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { sessionPath } from '../api.ts';
import { ago, backendLabel, plainTitle } from '../format.ts';
import { PendingCard, type AnswerOutcome } from '../Live.tsx';
import { lineageParent } from '../state/sessionTree.ts';
import {
  buildTriageEntries,
  closeTriage,
  setActiveTriageSession,
  stepTriageSessionId,
  syncTriageOrder,
  triageStore,
  visibleArmingKey,
  type TriageEntry,
} from '../state/triage.ts';
import { ChevronLeftIcon, ChevronRightIcon } from './icons.tsx';
import './triage.css';

const ARMING_DELAY_MS = 450;

interface FetchedLive {
  sessionId: string;
  pendingVersion: string;
  snapshotSeq: number;
  live: LiveState | null;
  error?: string;
}

interface AnchoredOutcome {
  sessionId: string;
  sessionTitle: string;
  outcome: AnswerOutcome;
  label: string;
}

export interface TriageQueueProps {
  sessions: Map<string, SessionSummary>;
  now: number;
  connected: boolean;
  snapshotSeq: number;
  onOpenThread: (sessionId: string) => void;
  onClose: () => void;
}

function liveCacheKey(sessionId: string, pendingVersion: string, snapshotSeq: number, resumeSeq: number): string {
  return `${sessionId}::${pendingVersion}::${snapshotSeq}::${resumeSeq}`;
}

/** Picks the first actionable request inside a session's `live.pending` (live requests before ended cleanup). */
function pickPrimaryPending(live: LiveState | null | undefined): PendingRequest | undefined {
  if (!live?.pending?.length) return undefined;
  return live.pending.find((p) => !p.ended) ?? live.pending[0];
}

export function TriageQueue(props: TriageQueueProps) {
  const ui = fromStore(triageStore);
  const [fetched, setFetched] = createSignal<FetchedLive | undefined>(undefined);
  const [loading, setLoading] = createSignal(false);
  const [resumeSeq, setResumeSeq] = createSignal(0);
  const [armed, setArmed] = createSignal(false);
  const [anchored, setAnchored] = createSignal<AnchoredOutcome | undefined>(undefined);

  // Small transient prefetch cache for the next session in queue (cleared on reconnect/resume).
  const prefetchCache = new Map<string, LiveState | null>();
  let fetchSeq = 0;
  let lastViewedSessionId = '';
  let lastViewedTitle = '';
  let lastViewedReqKey = '';
  let titleEl: HTMLDivElement | undefined;

  // Re-verify live state whenever iPhone PWA or browser tab returns to foreground.
  onSettled(() => {
    const onVis = () => {
      if (document.visibilityState === 'visible') {
        prefetchCache.clear();
        setResumeSeq((n) => n + 1);
      }
    };
    document.addEventListener('visibilitychange', onVis);
    return () => document.removeEventListener('visibilitychange', onVis);
  });

  const allSessionsList = createMemo(() => [...props.sessions.values()]);

  // Keep frozen queue order synchronized without shuffling existing cards.
  createEffect(
    () => allSessionsList(),
    (list) => {
      syncTriageOrder(list);
    },
  );

  const entries = createMemo<TriageEntry[]>(() =>
    buildTriageEntries(allSessionsList(), ui().frozenOrder),
  );

  // Active entry by immutable sessionId (never by index). If the active session disappeared while
  // not anchored, keep `activeEntry` undefined so we can show a calm "Resolved elsewhere" state
  // or land on the first item only when entering fresh.
  const activeEntry = createMemo<TriageEntry | undefined>(() => {
    const list = entries();
    const wanted = ui().activeSessionId;
    if (!wanted) return list[0];
    return list.find((e) => e.session.id === wanted);
  });

  // Detect external resolution (e.g. answered on desktop) of BOTH the active session AND an
  // individual request inside a multi-request session — anchoring a calm non-actionable notice
  // instead of silently shifting another approval under Oskar's thumb!
  createEffect(
    () => ({
      wantedId: ui().activeSessionId,
      found: Boolean(activeEntry()),
      hasAnchored: Boolean(anchored()),
      entryTitle: activeEntry() ? plainTitle(activeEntry()!.session.title) : '',
      matchedSessionId: matchedLive() !== undefined ? activeEntry()?.session.id ?? '' : '',
      reqKey: activeRequestKey(),
    }),
    ({ wantedId, found, hasAnchored, entryTitle, matchedSessionId, reqKey }) => {
      if (hasAnchored) return;
      if (!wantedId) {
        if (entries().length > 0) setActiveTriageSession(entries()[0]!.session.id);
        return;
      }
      // Case 1: The entire session left the actionable queue while Oskar was viewing it.
      if (!found) {
        if (lastViewedSessionId === wantedId) {
          setAnchored({
            sessionId: wantedId,
            sessionTitle: lastViewedTitle || 'Session',
            outcome: 'resolved-elsewhere',
            label: 'Resolved elsewhere',
          });
          lastViewedSessionId = '';
          lastViewedReqKey = '';
        }
        return;
      }
      // Case 2: Same session stayed in queue (e.g. had 2 pending requests A & B), and desktop resolved A:
      // NEVER silently swap B under Oskar's thumb! Anchor "Resolved elsewhere" until explicit Next.
      if (
        lastViewedSessionId === wantedId &&
        lastViewedReqKey &&
        matchedSessionId === wantedId &&
        reqKey !== lastViewedReqKey
      ) {
        setAnchored({
          sessionId: wantedId,
          sessionTitle: lastViewedTitle || entryTitle || 'Session',
          outcome: 'resolved-elsewhere',
          label: 'Resolved elsewhere',
        });
        lastViewedSessionId = '';
        lastViewedReqKey = '';
        return;
      }
      lastViewedSessionId = wantedId;
      lastViewedTitle = entryTitle;
      if (matchedSessionId === wantedId && reqKey) {
        lastViewedReqKey = reqKey;
      }
    },
  );

  const activeIndex = createMemo(() => {
    const cur = activeEntry();
    if (!cur) return -1;
    return entries().findIndex((e) => e.session.id === cur.session.id);
  });

  const prevId = createMemo(() => stepTriageSessionId(entries(), activeEntry()?.session.id, -1));
  const nextId = createMemo(() => stepTriageSessionId(entries(), activeEntry()?.session.id, 1));

  const nextEntry = createMemo(() => {
    const nid = nextId();
    return nid ? entries().find((e) => e.session.id === nid) : undefined;
  });

  // Fetch `/api/sessions/:id/live` strictly for the active pending session (re-fetching on version,
  // SSE reconnect `snapshotSeq`, or foreground `resumeSeq`), plus optional prefetch for the next item.
  createEffect(
    () => {
      const cur = activeEntry();
      const needsLive = Boolean(cur && (cur.kind === 'live-request' || cur.kind === 'ended-request'));
      return {
        sessionId: needsLive ? cur!.session.id : '',
        pendingVersion: needsLive ? (cur!.session.pendingVersion ?? '') : '',
        snapshotSeq: props.snapshotSeq,
        resumeSeq: resumeSeq(),
        connected: props.connected,
        nextSessionId: nextEntry()?.session.id ?? '',
        nextPendingVersion: nextEntry()?.session.pendingVersion ?? '',
        nextNeedsLive: Boolean(
          nextEntry() && (nextEntry()!.kind === 'live-request' || nextEntry()!.kind === 'ended-request'),
        ),
      };
    },
    (params) => {
      const curSeq = ++fetchSeq;
      if (!params.sessionId) {
        setFetched(undefined);
        setLoading(false);
        return;
      }
      if (!params.connected) {
        setLoading(false);
        return;
      }

      const key = liveCacheKey(params.sessionId, params.pendingVersion, params.snapshotSeq, params.resumeSeq);
      const cached = prefetchCache.get(key);
      if (cached !== undefined) {
        setFetched({
          sessionId: params.sessionId,
          pendingVersion: params.pendingVersion,
          snapshotSeq: params.snapshotSeq,
          live: cached,
        });
        setLoading(false);
      } else {
        setLoading(true);
        const ac = new AbortController();
        fetch(sessionPath(params.sessionId, 'live'), { signal: ac.signal, cache: 'no-store' })
          .then((r) => (r.ok ? (r.json() as Promise<LiveState | null>) : Promise.reject(new Error(`HTTP ${r.status}`))))
          .then(
            (live) => {
              if (curSeq !== fetchSeq) return;
              prefetchCache.set(key, live);
              if (prefetchCache.size > 12) {
                const oldest = prefetchCache.keys().next().value;
                if (oldest) prefetchCache.delete(oldest);
              }
              setFetched({
                sessionId: params.sessionId,
                pendingVersion: params.pendingVersion,
                snapshotSeq: params.snapshotSeq,
                live,
              });
              setLoading(false);
            },
            (err) => {
              if (curSeq !== fetchSeq || (err as Error)?.name === 'AbortError') return;
              setFetched({
                sessionId: params.sessionId,
                pendingVersion: params.pendingVersion,
                snapshotSeq: params.snapshotSeq,
                live: null,
                error: (err as Error)?.message || 'Could not load request details',
              });
              setLoading(false);
            },
          );
        return () => ac.abort();
      }

      // Silently prefetch the next pending session's `/live` payload so tapping Next is instant.
      if (params.nextNeedsLive && params.nextSessionId) {
        const nextKey = liveCacheKey(
          params.nextSessionId,
          params.nextPendingVersion,
          params.snapshotSeq,
          params.resumeSeq,
        );
        if (!prefetchCache.has(nextKey)) {
          fetch(sessionPath(params.nextSessionId, 'live'), { cache: 'no-store' })
            .then((r) => (r.ok ? (r.json() as Promise<LiveState | null>) : null))
            .then(
              (live) => {
                if (live) prefetchCache.set(nextKey, live);
              },
              () => {},
            );
        }
      }
    },
  );

  // Strict identity match: NEVER render controls from a previous session or stale version.
  const matchedLive = createMemo<LiveState | null | undefined>(() => {
    const cur = activeEntry();
    const f = fetched();
    if (!cur || !f || !props.connected) return undefined;
    if (f.sessionId !== cur.session.id) return undefined;
    if (f.pendingVersion !== (cur.session.pendingVersion ?? '')) return undefined;
    if (f.snapshotSeq !== props.snapshotSeq) return undefined;
    return f.live;
  });

  const activeRequest = createMemo<PendingRequest | undefined>(() => pickPrimaryPending(matchedLive()));
  const activeRequestCount = createMemo(() => matchedLive()?.pending.length ?? 0);

  // Composite key guarantees Solid remounts the card & resets arming/focus on every distinct request.
  const activeRequestKey = createMemo(() => {
    const cur = activeEntry();
    const req = activeRequest();
    if (!cur || !req) return '';
    return `${cur.session.id}::${req.requestId}::${req.revision ?? ''}`;
  });

  // 450ms arming guard tied strictly to the VISIBLE, unanchored request key so the delay never
  // expires behind an anchored "Resolved elsewhere" / "Confirmed" banner before Next reveals B!
  createEffect(
    () => visibleArmingKey(Boolean(anchored()), activeRequestKey()),
    (key) => {
      if (!key) {
        setArmed(false);
        return;
      }
      setArmed(false);
      const t = window.setTimeout(() => setArmed(true), ARMING_DELAY_MS);
      // Focus the request heading safely (never focusing Allow); PermissionCard focuses Deny if defaultToNo.
      queueMicrotask(() => {
        const req = activeRequest();
        if (req && !req.defaultToNo) titleEl?.focus();
      });
      return () => window.clearTimeout(t);
    },
  );

  const navigateTo = (sessionId: string | undefined) => {
    setAnchored(undefined);
    lastViewedSessionId = '';
    lastViewedReqKey = '';
    setActiveTriageSession(sessionId);
  };

  const advanceAfterOutcome = () => {
    const curAnchored = anchored();
    const list = entries();
    setAnchored(undefined);
    lastViewedSessionId = '';
    lastViewedReqKey = '';
    if (list.length === 0) {
      setActiveTriageSession(undefined);
      return;
    }
    // If the session we just answered still has another live pending request (multi-request session),
    // stay on it cleanly so Oskar reviews the next request in the same session!
    if (curAnchored && list.some((e) => e.session.id === curAnchored.sessionId)) {
      setActiveTriageSession(curAnchored.sessionId);
      return;
    }
    const next = nextId() ?? list[0]?.session.id;
    setActiveTriageSession(next);
  };

  const handleOpenThread = (sessionId: string) => {
    closeTriage();
    props.onOpenThread(sessionId);
  };

  const parentTitleOf = (s: SessionSummary): string | undefined => {
    const pid = lineageParent(s);
    if (!pid || pid === s.id) return undefined;
    const p = props.sessions.get(pid);
    return p ? plainTitle(p.title) : undefined;
  };

  // Single-element array for keyed `<For>` so Solid cleanly destroys & recreates PendingCard per request.
  const keyedActiveItem = createMemo(() => {
    const cur = activeEntry();
    const req = activeRequest();
    if (!cur || !req || anchored()) return [];
    return [{ key: `${cur.session.id}::${req.requestId}::${req.revision ?? ''}`, session: cur.session, request: req }];
  });

  const remainingAfterAnchored = createMemo(() => {
    const a = anchored();
    if (!a) return entries().length;
    return entries().filter((e) => e.session.id !== a.sessionId || (e.session.pendingCount ?? 0) > 0).length;
  });

  return (
    <section class="triage-view" aria-label="Needs you triage queue">
      <header class="triage-head">
        <div class="triage-head-left">
          <button
            type="button"
            class="triage-nav-btn"
            aria-label="Back to workspace"
            onClick={() => props.onClose()}
          >
            <ChevronLeftIcon size={16} />
            <span>Back</span>
          </button>
        </div>

        <div class="triage-head-center">
          <span class="triage-dot" aria-hidden="true" />
          <h1 class="triage-title">Needs you</h1>
          <Show when={entries().length > 0}>
            <span class="triage-counter">
              {activeIndex() >= 0 ? `${activeIndex() + 1} of ${entries().length}` : `${entries().length}`}
            </span>
          </Show>
        </div>

        <div class="triage-head-right">
          <Show when={entries().length > 1}>
            <button
              type="button"
              class="triage-icon-btn"
              title="Previous waiting session"
              aria-label="Previous waiting session"
              disabled={!prevId()}
              onClick={() => navigateTo(prevId())}
            >
              <ChevronLeftIcon size={16} />
            </button>
            <button
              type="button"
              class="triage-icon-btn"
              title="Next waiting session (leave current pending)"
              aria-label="Next waiting session, leave current pending"
              disabled={!nextId()}
              onClick={() => navigateTo(nextId())}
            >
              <ChevronRightIcon size={16} />
            </button>
          </Show>
        </div>
      </header>

      <div class="triage-scroll">
        <div class="triage-column">
          <Show when={!props.connected}>
            <div class="triage-status-banner" role="status">
              Reconnecting to Superspace… Actions pause until state is fresh.
            </div>
          </Show>

          <Show
            when={anchored()}
            fallback={
              <Show
                when={activeEntry()}
                fallback={
                  <div class="triage-empty">
                    <div class="triage-empty-title">Nothing needs you right now</div>
                    <p class="triage-empty-sub">All active agents are running smoothly or idle.</p>
                    <button type="button" class="btn primary triage-done-btn" onClick={() => props.onClose()}>
                      Back to workspace
                    </button>
                  </div>
                }
              >
                {(entry) => {
                  const s = () => entry().session;
                  const parentName = createMemo(() => parentTitleOf(s()));
                  return (
                    <>
                      <div class="triage-context">
                        <div class="triage-context-top">
                          <div class="triage-context-meta">
                            <span class="triage-pill">{backendLabel(s().backend)}</span>
                            <Show when={s().project.name}>
                              <span class="triage-meta-sep" aria-hidden="true">·</span>
                              <span class="triage-meta-text">{s().project.name}</span>
                            </Show>
                            <Show when={s().archived}>
                              <span class="triage-meta-sep" aria-hidden="true">·</span>
                              <span class="triage-pill">Archived</span>
                            </Show>
                            <span class="triage-meta-sep" aria-hidden="true">·</span>
                            <span class="triage-meta-text">{ago(entry().since, props.now)}</span>
                          </div>
                          <button
                            type="button"
                            class="triage-open-btn"
                            onClick={() => handleOpenThread(s().id)}
                          >
                            Open thread
                          </button>
                        </div>
                        <div class="triage-session-title">{plainTitle(s().title)}</div>
                        <Show when={parentName()}>
                          {(p) => <div class="triage-session-parent">Worker under {p()}</div>}
                        </Show>
                        <Show when={activeRequestCount() > 1}>
                          <div class="triage-multi-note">
                            Showing 1 of {activeRequestCount()} open requests in this session
                          </div>
                        </Show>
                      </div>

                      <Show
                        when={entry().kind === 'live-request' || entry().kind === 'ended-request'}
                        fallback={
                          <div class="triage-card triage-note-card">
                            <div class="triage-note-kicker">
                              {entry().kind === 'error' ? 'Session stopped on an error' : 'Session held for your input'}
                            </div>
                            <p class="triage-note-body">
                              {entry().kind === 'error'
                                ? s().error || s().waitingFor || 'This session needs your attention.'
                                : s().agentNote || 'This session is waiting for a word from you.'}
                            </p>
                            <div class="card-actions">
                              <button
                                type="button"
                                class="btn primary"
                                onClick={() => handleOpenThread(s().id)}
                              >
                                Open thread
                              </button>
                              <Show when={nextId()}>
                                {(nid) => (
                                  <button type="button" class="btn" onClick={() => navigateTo(nid())}>
                                    Next
                                  </button>
                                )}
                              </Show>
                            </div>
                          </div>
                        }
                      >
                        <Show
                          when={keyedActiveItem().length > 0}
                          fallback={
                            <div class="triage-card triage-loading-card" role="status">
                              <Show
                                when={fetched()?.sessionId === s().id && fetched()?.error}
                                fallback={
                                  <span>
                                    {loading() || !props.connected
                                      ? 'Loading fresh request details…'
                                      : 'Checking request status…'}
                                  </span>
                                }
                              >
                                {(errMsg) => (
                                  <>
                                    <div class="card-error">{errMsg()}</div>
                                    <div class="card-actions">
                                      <button
                                        type="button"
                                        class="btn"
                                        onClick={() => setResumeSeq((n) => n + 1)}
                                      >
                                        Retry
                                      </button>
                                      <button
                                        type="button"
                                        class="btn"
                                        onClick={() => handleOpenThread(s().id)}
                                      >
                                        Open thread
                                      </button>
                                    </div>
                                  </>
                                )}
                              </Show>
                            </div>
                          }
                        >
                          <div class="triage-card">
                            <For each={keyedActiveItem()} keyed={(item) => item.key}>
                              {(item) => (
                                <PendingCard
                                  sessionId={item().session.id}
                                  request={item().request}
                                  mode="triage"
                                  cwd={item().session.cwd}
                                  armed={armed() && props.connected}
                                  titleRef={(el) => (titleEl = el)}
                                  onOutcome={(outcome, label) => {
                                    lastViewedSessionId = '';
                                    lastViewedReqKey = '';
                                    setAnchored({
                                      sessionId: item().session.id,
                                      sessionTitle: plainTitle(item().session.title),
                                      outcome,
                                      label,
                                    });
                                  }}
                                />
                              )}
                            </For>
                          </div>
                        </Show>
                      </Show>
                    </>
                  );
                }}
              </Show>
            }
          >
            {(done) => (
              <div class="triage-card triage-outcome-card" role="status">
                <div class="triage-outcome-title">
                  {done().outcome === 'checking'
                    ? 'Checking outcome…'
                    : done().outcome === 'resolved-elsewhere'
                      ? 'Resolved elsewhere'
                      : done().label}
                </div>
                <div class="triage-outcome-sub">
                  {done().outcome === 'checking'
                    ? `Response sent to ${done().sessionTitle} — waiting for runner confirmation.`
                    : done().outcome === 'resolved-elsewhere'
                      ? `${done().sessionTitle} was already answered or closed.`
                      : `${done().sessionTitle} can continue now.`}
                </div>
                <div class="card-actions">
                  <Show
                    when={remainingAfterAnchored() > 0}
                    fallback={
                      <button
                        type="button"
                        class="btn primary"
                        onClick={() => {
                          setAnchored(undefined);
                          props.onClose();
                        }}
                      >
                        Done
                      </button>
                    }
                  >
                    <button type="button" class="btn primary" onClick={advanceAfterOutcome}>
                      Next waiting item
                    </button>
                  </Show>
                  <button
                    type="button"
                    class="btn"
                    onClick={() => handleOpenThread(done().sessionId)}
                  >
                    Open thread
                  </button>
                </div>
              </div>
            )}
          </Show>
        </div>
      </div>
    </section>
  );
}
