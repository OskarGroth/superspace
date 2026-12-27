import { createEffect, createMemo, createSignal, For, onSettled, Show, untrack } from 'solid-js';
import type { JSX } from '@solidjs/web';
import type {
  BackendId,
  BackendOption,
  LiveState,
  ProfileOption,
  SessionSummary,
  ThreadSwitchRequest,
  ThreadSwitchResult,
  ThreadSwitchState,
} from '../../shared/types.ts';
import { STATUS_LABEL, ago, backendLabel, bytes, plainTitle, profileLabel } from './format.ts';
import { parseFileChipTarget } from './markdown.ts';
import { Popover } from './Popover.tsx';
import { ReviewForwardBar } from './ReviewForwardBar.tsx';
import { ThreadSwitchPopover } from './ThreadSwitchPopover.tsx';
import { preferredReadyProfile } from './state/carryTargets.ts';
import { Collapsible, EntryView } from './Entries.tsx';
import { GoalStrip } from './GoalStrip.tsx';
import { InlineMentions } from './InlineMentions.tsx';
import { DesktopSupervisionBar } from './DesktopSupervisionBar.tsx';
import { Changes } from './Changes.tsx';
import { Composer, PendingCards, StreamingRow } from './Live.tsx';
import { toRows, workedFor, type Row, type ToolResult } from './rows.ts';
import { post, requestIds, sessionPath } from './api.ts';
import { fromStore } from './adapter.ts';
import { sessions as sessionsState } from './state/sessions.ts';
import { presenceStore, resolveWebCompanionState } from './state/presence.ts';
import { LivingOrb } from './LivingOrb.tsx';
import { select } from './state/route.ts';
import { startOptions } from './settings.tsx';
import { getConversation } from './state/conversation.ts';
import { VirtualList, type VirtualListHandle } from './VirtualList.tsx';

const threadStateCache = new Map<string, ThreadSwitchState>();
let cachedBackends: BackendOption[] = [];
let cachedProfiles: ProfileOption[] = [];
let cachedCodexProfiles: ProfileOption[] = [];

const agoLong = (ms: number) => (ago(ms) === 'now' ? 'just now' : `${ago(ms)} ago`);

/** The reply streaming in is the list's last row, so following the end keeps it in view. */
const STREAMING: Row = { kind: 'streaming', id: 'streaming' };

function RowView(props: {
  row: Row;
  results: Map<string, ToolResult>;
  session: SessionSummary;
  live: LiveState | null;
  onOpenCompanionSession?: (sessionId: string) => void;
}) {
  return (
    <Show when={props.row.kind !== 'streaming'} fallback={<Show when={props.live}>{(live) => <StreamingRow live={live()} />}</Show>}>
      <Show
        when={props.row.kind === 'fold' ? props.row : undefined}
        fallback={
          <Show when={props.row.kind === 'entry' ? props.row : undefined}>
            {(r) => (
              <EntryView
                entry={r().entry}
                results={props.results}
                session={props.session}
                live={r().live}
                onOpenCompanionSession={props.onOpenCompanionSession}
              />
            )}
          </Show>
        }
      >
        {(fold) => (
          <div class="row">
            <Collapsible
              id={fold().id}
              class="fold"
              label={workedFor(fold().durationMs, fold().live, fold().steps)}
              detail={fold().failed ? <span class="failed">{fold().failed} failed</span> : undefined}
            >
              <For each={fold().entries}>
                {(e) => (
                  <EntryView
                    entry={e}
                    results={props.results}
                    session={props.session}
                    onOpenCompanionSession={props.onOpenCompanionSession}
                  />
                )}
              </For>
            </Collapsible>
          </div>
        )}
      </Show>
    </Show>
  );
}

export function Conversation(props: {
  session: SessionSummary;
  embedded?: boolean;
  headerLeft?: JSX.Element;
  headerRight?: JSX.Element;
  headerEnd?: JSX.Element;
  childBlockers?: JSX.Element;
  onOpenCompanionSession?: (sessionId: string) => void;
}) {
  // Reuse cached LRU conversation store so switching between chats renders on frame 0 with no blank flash.
  const initialSessionId = untrack(() => props.session.id);
  const initialBackend = untrack(() => props.session.backend ?? 'claude');
  const conversation = getConversation(initialSessionId);
  onSettled(() => conversation.open());
  const state = fromStore(conversation.store);
  // Split out, so a live update (many per second while streaming) doesn't rebuild the rows.
  const entries = createMemo(() => state().entries);
  // Who started this session, and whom it started, with their tools (Superspace's own sessions only).
  const feed = fromStore(sessionsState);
  // undefined: none (or not known yet); null: it was deleted.
  const parent = createMemo(() => {
    const list = feed().sessions;
    return props.session.parent && list ? (list.find((s) => s.id === props.session.parent) ?? null) : undefined;
  });
  const handoffSource = createMemo(() => {
    const list = feed().sessions;
    return props.session.handoffFrom && list ? (list.find((s) => s.id === props.session.handoffFrom) ?? null) : undefined;
  });
  const reviewSource = createMemo(() => {
    const list = feed().sessions;
    return props.session.reviewOf && list ? (list.find((s) => s.id === props.session.reviewOf) ?? null) : undefined;
  });
  const isReviewSession = createMemo(() => Boolean(props.session.reviewOf));
  const hasAssistantReply = createMemo(() => entries().some((e) => e.kind === 'assistant' && e.text.trim().length > 0));
  const started = createMemo(() => feed().sessions?.filter((s) => s.parent === props.session.id || s.reviewOf === props.session.id) ?? []);
  const [allBackends, setAllBackends] = createSignal<BackendOption[]>(cachedBackends);
  const [allProfiles, setAllProfiles] = createSignal<ProfileOption[]>(cachedProfiles);
  const [allCodexProfiles, setAllCodexProfiles] = createSignal<ProfileOption[]>(cachedCodexProfiles);
  const [otherBackends, setOtherBackends] = createSignal<BackendOption[]>(
    cachedBackends.filter((b) => b.ready && b.id !== initialBackend),
  );
  const [threadState, setThreadState] = createSignal<ThreadSwitchState | undefined>(
    threadStateCache.get(initialSessionId),
  );
  const [handoffBusy, setHandoffBusy] = createSignal(false);
  const [reviewSeq, setReviewSeq] = createSignal(0);
  const handoffIdFor = requestIds();
  const reviewIdFor = requestIds();
  const switchIdFor = requestIds();
  let disposed = false;
  let reviewReqGen = 0;
  onSettled(() => {
    const sid = props.session.id;
    const ownBackend = props.session.backend ?? 'claude';
    reviewReqGen++;
    void startOptions().then(
      (o) => {
        if (disposed || props.session.id !== sid) return;
        cachedBackends = o.backends ?? [];
        cachedProfiles = o.profiles ?? [];
        cachedCodexProfiles = o.codexProfiles ?? [];
        setAllBackends(cachedBackends);
        setAllProfiles(cachedProfiles);
        setAllCodexProfiles(cachedCodexProfiles);
        setOtherBackends(cachedBackends.filter((b) => b.ready && b.id !== ownBackend));
      },
      () => {},
    );
    void fetch(`/api/threads/${encodeURIComponent(sid)}/segments`, { cache: 'no-store' })
      .then((r) => (r.ok ? (r.json() as Promise<ThreadSwitchState>) : undefined))
      .then((st) => {
        if (st && !disposed && props.session.id === sid) {
          threadStateCache.set(sid, st);
          setThreadState(st);
        }
      })
      .catch(() => {});
    return () => {
      disposed = true;
      reviewReqGen++;
    };
  });
  const switchThreadBackend = async (req: Omit<ThreadSwitchRequest, 'clientId'>) => {
    setHandoffBusy(true);
    setActionError(undefined);
    try {
      const key = `${req.targetBackend}:${req.profile ?? ''}:${req.model ?? ''}:${req.effort ?? ''}:${req.note ?? ''}`;
      const res = await post<ThreadSwitchResult>(`/api/threads/${encodeURIComponent(props.session.id)}/switch`, {
        ...req,
        clientId: switchIdFor(key),
      });
      setThreadState(res.state);
      if (res.activeSessionId && res.activeSessionId !== props.session.id) {
        select(res.activeSessionId);
      }
    } catch (err) {
      setActionError((err as Error).message);
      throw err;
    } finally {
      setHandoffBusy(false);
    }
  };
  const handoffTo = async (target: BackendId) => {
    setHandoffBusy(true);
    setActionError(undefined);
    const profile = preferredReadyProfile(target, allProfiles(), allCodexProfiles());
    try {
      const { id } = await post<{ id: string }>(sessionPath(props.session.id, 'handoff'), {
        backend: target,
        ...(profile ? { profile } : {}),
        clientId: handoffIdFor(`${target}:${profile ?? ''}`),
      });
      select(id);
    } catch (err) {
      setActionError((err as Error).message);
    } finally {
      setHandoffBusy(false);
    }
  };
  const startSecondOpinion = async (target: BackendId) => {
    const sourceId = props.session.id;
    const reqGen = ++reviewReqGen;
    setHandoffBusy(true);
    setActionError(undefined);
    const profile = preferredReadyProfile(target, allProfiles(), allCodexProfiles());
    try {
      const { id } = await post<{ id: string }>(sessionPath(sourceId, 'review'), {
        backend: target,
        ...(profile ? { profile } : {}),
        clientId: reviewIdFor(`${sourceId}:${target}:${profile ?? ''}:${reviewSeq()}`),
      });
      if (disposed || reqGen !== reviewReqGen || props.session.id !== sourceId) return;
      setReviewSeq((n) => n + 1);
      if (props.onOpenCompanionSession) props.onOpenCompanionSession(id);
      else select(id);
    } catch (err) {
      if (disposed || reqGen !== reviewReqGen || props.session.id !== sourceId) return;
      setActionError((err as Error).message);
    } finally {
      if (!disposed && reqGen === reviewReqGen && props.session.id === sourceId) setHandoffBusy(false);
    }
  };
  const live = createMemo(() => state().live);
  const phase = createMemo(() => live()?.phase);

  const running = createMemo(() => (phase() ? phase() === 'working' : props.session.status === 'working' || props.session.status === 'waiting'));
  const hasStepsStrip = createMemo(() => Boolean(props.session.checklist?.length));
  const view = createMemo(() =>
    toRows(entries(), running(), {
      suppressInlineSteps: hasStepsStrip(),
      backend: props.session.backend,
      isReview: Boolean(props.session.reviewOf),
    }),
  );
  const rows = createMemo(() => (phase() === 'working' ? [...view().rows, STREAMING] : view().rows));
  const edge = createMemo(() => (state().cursor ? (state().earlierFailed ? 'Couldn’t load earlier messages' : 'Loading earlier…') : ''));
  const [atEnd, setAtEnd] = createSignal(true);
  const [editing, setEditing] = createSignal(false);
  const [confirmDelete, setConfirmDelete] = createSignal(false);
  const [showChanges, setShowChanges] = createSignal(false);
  // Header actions (rename, archive, end): a refusal is shown, not swallowed.
  const [actionError, setActionError] = createSignal<string>();
  const act = async (fn: () => Promise<unknown>) => {
    setActionError(undefined);
    try {
      await fn();
    } catch (err) {
      setActionError((err as Error).message);
    }
  };
  let list: VirtualListHandle | undefined;
  let convEl: HTMLDivElement | undefined;

  onSettled(() => {
    const el = convEl;
    if (!el) return;
    const onOpenFile = (ev: Event) => {
      const detail = (ev as CustomEvent<{ target?: string }>).detail;
      if (!detail?.target || !live()) return;
      const resolved = parseFileChipTarget(detail.target, props.session.cwd);
      if (!resolved) return;
      const previewEv = new CustomEvent('superspace:open-file-preview', {
        bubbles: true,
        cancelable: true,
        detail: {
          sessionId: props.session.id,
          path: resolved.path,
          startLine: resolved.startLine,
          endLine: resolved.endLine,
        },
      });
      el.dispatchEvent(previewEv);
      if (previewEv.defaultPrevented) {
        ev.preventDefault();
      }
    };
    el.addEventListener('superspace:open-file', onOpenFile);
    return () => el.removeEventListener('superspace:open-file', onOpenFile);
  });

  const presenceMap = fromStore(presenceStore);
  type WebPokeBeat = {
    projection: 'eyes' | 'raindrop';
    emote: 'wink' | 'joyful' | 'amazed' | 'happy' | 'love' | 'curious' | 'dizzy';
  };
  // Ordinary poke pool excludes reserved 4-tap escalation emotes (`dizzy`, `love`) so cooldowns stay strict.
  const POKE_BEATS: ReadonlyArray<WebPokeBeat> = [
    { projection: 'eyes', emote: 'wink' },
    { projection: 'eyes', emote: 'joyful' },
    { projection: 'raindrop', emote: 'curious' },
    { projection: 'eyes', emote: 'amazed' },
    { projection: 'eyes', emote: 'happy' },
  ];
  const [pokeState, setPokeState] = createSignal<{ sessionId: string; beat: WebPokeBeat; seq: number } | null>(null);
  let lastPokeIdx = -1;
  let pokeComboCount = 0;
  let lastPokeAt = 0;
  let pokeEscalationCooldownUntil = 0;
  let pokeEscalationToggle = false;
  let lastPokeSessionId = '';

  const resetPokeCombo = (includeAlternation = false) => {
    pokeComboCount = 0;
    lastPokeAt = 0;
    if (includeAlternation) {
      pokeEscalationCooldownUntil = 0;
      pokeEscalationToggle = false;
    }
  };

  const isSessionWaiting = () =>
    (props.session.pendingCount ?? 0) > 0 ||
    props.session.status === 'waiting' ||
    (live()?.pending.length ?? 0) > 0;

  const isSessionWorking = () =>
    props.session.status === 'working' ||
    phase() === 'working' ||
    phase() === 'starting';

  const isPokeBlocked = () => {
    const activePresence = presenceMap().bySession[props.session.id];
    const hasActivePresence = Boolean(activePresence && activePresence.expiresAt > Date.now());
    return isSessionWaiting() || isSessionWorking() || hasActivePresence;
  };

  // Invalidate any active poke & combo immediately when higher-priority state arrives (summary OR live stream)
  // or the session changes so a blocked poke can never resurface after transient presence expires.
  createEffect(
    () => ({
      sid: props.session.id,
      blocked: isPokeBlocked(),
      presenceSeq: presenceMap().bySession[props.session.id]?.seq ?? 0,
    }),
    ({ sid, blocked }) => {
      if (sid !== lastPokeSessionId) {
        lastPokeSessionId = sid;
        resetPokeCombo(true);
      }
      if (blocked) {
        resetPokeCombo(false);
      }
      const cur = pokeState();
      if (!cur) return;
      if (blocked || cur.sessionId !== sid) {
        setPokeState(null);
      }
    },
  );

  createEffect(
    () => pokeState()?.seq ?? 0,
    (seq) => {
      if (!seq) return;
      const timer = setTimeout(() => {
        setPokeState((cur) => (cur?.seq === seq ? null : cur));
      }, 1500);
      return () => clearTimeout(timer);
    },
  );

  const onPokeEmptyHero = () => {
    if (isPokeBlocked()) return;
    const now = Date.now();
    if (now - lastPokeAt <= 1800) {
      pokeComboCount += 1;
    } else {
      pokeComboCount = 1;
    }
    lastPokeAt = now;

    let beat: WebPokeBeat;
    if (pokeComboCount >= 4 && now >= pokeEscalationCooldownUntil) {
      pokeComboCount = 0;
      pokeEscalationCooldownUntil = now + 3500;
      beat = { projection: 'eyes', emote: pokeEscalationToggle ? 'love' : 'dizzy' };
      pokeEscalationToggle = !pokeEscalationToggle;
    } else if (pokeComboCount === 3) {
      beat = { projection: 'eyes', emote: 'joyful' };
    } else {
      let next = Math.floor(Math.random() * POKE_BEATS.length);
      if (next === lastPokeIdx) next = (next + 1) % POKE_BEATS.length;
      lastPokeIdx = next;
      beat = POKE_BEATS[next] ?? POKE_BEATS[0]!;
    }
    const sid = props.session.id;
    setPokeState((cur) => ({ sessionId: sid, beat, seq: (cur?.seq ?? 0) + 1 }));
  };

  const emptyHeroOrb = createMemo(() => {
    const activePresence = presenceMap().bySession[props.session.id];
    const now = Date.now();
    const base = resolveWebCompanionState({
      isWaiting: isSessionWaiting(),
      isWorking: isSessionWorking(),
      isEmptyThread: true,
      presence: activePresence,
      now,
    });
    const poke = pokeState();
    // Never override host waiting, active working, or explicit SSE presence; auto-scoped to active session
    if (poke && poke.sessionId === props.session.id && !isPokeBlocked() && base.projection === 'eyes') {
      return { projection: poke.beat.projection, emote: poke.beat.emote, progress: undefined, restingIdle: false };
    }
    const isRestingIdle =
      !isSessionWaiting() &&
      !isSessionWorking() &&
      !(activePresence && activePresence.expiresAt > now);
    if (isRestingIdle && base.projection === 'eyes') {
      return { projection: 'calm' as const, emote: base.emote, progress: undefined, restingIdle: true };
    }
    return { ...base, restingIdle: false };
  });

  return (
    <div ref={(el) => (convEl = el)} class={['conversation', { embedded: !!props.embedded }]}>
      <header class="conv-head">
        <Show when={!props.embedded}>
          <a class="back" href="#/threads" aria-label="All threads">
            ‹
          </a>
        </Show>
        <Show when={props.headerLeft}>{props.headerLeft}</Show>
        <div class="conv-heading">
          {/* A click on the title renames the session. */}
          <Show
            when={editing()}
            fallback={
              <h1 class="conv-title renamable" title="Rename (Enter saves; Esc or clicking away keeps the old name)" onClick={() => setEditing(true)}>
                {plainTitle(props.session.title)}
              </h1>
            }
          >
            <input
              class="title-input"
              ref={(el) =>
                queueMicrotask(() => {
                  el.focus();
                  el.select();
                })
              }
              value={props.session.title}
              aria-label="Session title"
              onKeyDown={(e) => {
                if (e.key === 'Escape') setEditing(false);
                if (e.key === 'Enter' && !e.isComposing) {
                  const title = e.currentTarget.value.trim();
                  setEditing(false);
                  if (title && title !== props.session.title) void act(() => post(sessionPath(props.session.id, 'title'), { title }));
                }
              }}
              onBlur={() => setEditing(false)}
            />
          </Show>
        </div>
        <Show
          when={!isReviewSession()}
          fallback={
            <span class="review-ro-pill" title="Strict read-only blind audit (zero write tools, zero auto-messaging)">
              Read-only · {backendLabel(props.session.backend)}
            </span>
          }
        >
          <Show when={threadState()}>
            {(st) => {
              const blocked = () => handoffBusy() || phase() === 'working' || phase() === 'starting' || (live()?.pending.length ?? 0) > 0;
              const reason = () =>
                phase() === 'working' || phase() === 'starting'
                  ? 'Wait for the current turn to finish before switching models'
                  : (live()?.pending.length ?? 0) > 0
                    ? 'Answer open prompts before switching models'
                    : undefined;
              return (
                <ThreadSwitchPopover
                  state={st()}
                  backends={allBackends()}
                  profiles={allProfiles()}
                  codexProfiles={allCodexProfiles()}
                  disabled={blocked()}
                  disabledReason={reason()}
                  onSwitch={switchThreadBackend}
                  onSelectSegment={(sid) => {
                    if (sid !== props.session.id) select(sid);
                  }}
                />
              );
            }}
          </Show>
        </Show>
        <Show when={props.headerRight}>
          <div class="conv-head-extra">{props.headerRight}</div>
        </Show>
        <Popover class="conv-menu" title="More" label={<span class="dots" aria-hidden="true" />} onClose={() => setConfirmDelete(false)}>
          <div class="menu-info">
            <span>
              {props.session.project.name}
              {props.session.backend && props.session.backend !== 'claude' ? ` · ${backendLabel(props.session.backend)}` : ''}
              {props.session.profile ? ` · ${profileLabel(props.session.profile)}` : ''} · {props.session.waitingFor ? `waiting for ${props.session.waitingFor}` : STATUS_LABEL[props.session.status].toLowerCase()} · {agoLong(props.session.lastActivity)}
            </span>
            {/* The mark keeps the leading slash in place while the start is what gets cut. */}
            <span class="menu-path" title={props.session.cwd}>
              {'\u200e' + (props.session.cwd || props.session.project.name) + '\u200e'}
            </span>
            <span>{bytes(props.session.size)}</span>
            <Show when={parent() !== undefined}>
              <span>
                Started by <Show when={parent()} fallback="a session that’s gone">{(p) => <a class="session-link" href={`#/s/${encodeURIComponent(p().id)}`}>{plainTitle(p().title)}</a>}</Show>
              </span>
            </Show>
            <Show when={reviewSource() !== undefined}>
              <span>
                Reviewing{' '}
                <Show when={reviewSource()} fallback="a session that’s gone">
                  {(s) => (
                    <a class="session-link" href={`#/s/${encodeURIComponent(s().id)}`}>
                      {plainTitle(s().title)}
                    </a>
                  )}
                </Show>
              </span>
            </Show>
            <Show when={handoffSource() !== undefined}>
              <span>
                Continued from <Show when={handoffSource()} fallback="a session that’s gone">{(s) => <a class="session-link" href={`#/s/${encodeURIComponent(s().id)}`}>{plainTitle(s().title)}</a>}</Show>
              </span>
            </Show>
            <Show when={started().length}>
              <span>
                Started{' '}
                <For each={started()}>
                  {(s, i) => (
                    <>
                      {i() ? ', ' : ''}
                      <a class="session-link" href={`#/s/${encodeURIComponent(s.id)}`}>
                        {plainTitle(s.title)}
                      </a>
                    </>
                  )}
                </For>
              </span>
            </Show>
          </div>
          <button class="menu-item" title="Uncommitted changes in this session’s repository" onClick={() => setShowChanges((v) => !v)}>
            {showChanges() ? 'Show conversation' : 'Show changes'}
          </button>
          <button class="menu-item" onClick={() => setEditing(true)}>
            Rename
          </button>
          <Show when={!isReviewSession() && otherBackends().length}>
            <div class="menu-sep" />
            <For each={otherBackends()}>
              {(b) => {
                const blocked = () => handoffBusy() || phase() === 'working' || phase() === 'starting' || (live()?.pending.length ?? 0) > 0;
                const why = () =>
                  phase() === 'working' || phase() === 'starting'
                    ? 'Wait for the current turn to finish before requesting a second opinion'
                    : (live()?.pending.length ?? 0) > 0
                      ? 'Answer open prompts before requesting a second opinion'
                      : `Start an independent, strictly read-only blind audit with ${b.label}`;
                return (
                  <button class="menu-item" disabled={blocked()} title={why()} onClick={() => void startSecondOpinion(b.id)}>
                    Second opinion from {b.label}
                  </button>
                );
              }}
            </For>
            <div class="menu-sep" />
            <For each={otherBackends()}>
              {(b) => {
                const blocked = () => handoffBusy() || phase() === 'working' || phase() === 'starting' || (live()?.pending.length ?? 0) > 0;
                const why = () =>
                  phase() === 'working' || phase() === 'starting'
                    ? 'Wait for the current turn to finish before handing off'
                    : (live()?.pending.length ?? 0) > 0
                      ? 'Answer open prompts before handing off'
                      : `Carry this session’s context and working tree over to ${b.label}`;
                return (
                  <button class="menu-item" disabled={blocked()} title={why()} onClick={() => void handoffTo(b.id)}>
                    Hand off to {b.label}
                  </button>
                );
              }}
            </For>
            <div class="menu-sep" />
          </Show>
          <button
            class="menu-item"
            title={props.session.archived ? 'Show it in the list again' : 'Hide it from the list; nothing else changes'}
            onClick={() => void act(() => post(sessionPath(props.session.id, 'archive'), { archived: !props.session.archived }))}
          >
            {props.session.archived ? 'Unarchive' : 'Archive'}
          </button>
          <Show when={live() && phase() !== 'exited'}>
            <button class="menu-item" onClick={() => void act(() => post(sessionPath(props.session.id, 'stop')))}>
              End session
            </button>
          </Show>
          {/* Superspace's own record of an ended session; the conversation stays in Claude Code. */}
          <Show when={phase() === 'exited' && !live()?.lost?.length}>
            <Show
              when={confirmDelete()}
              fallback={
                <button class="menu-item" data-keep-open onClick={() => setConfirmDelete(true)}>
                  Delete from Superspace…
                </button>
              }
            >
              <div class="menu-confirm">
                <span class="muted small">
                  Removes Superspace’s settings and logs for this session.
                  {!props.session.backend || props.session.backend === 'claude' ? ' The conversation itself stays in Claude Code.' : ''}
                </span>
                <span class="menu-confirm-actions">
                  <button class="btn small" onClick={() => void act(() => post(sessionPath(props.session.id, 'delete')))}>
                    Delete
                  </button>
                  <button class="link" data-keep-open onClick={() => setConfirmDelete(false)}>
                    Keep
                  </button>
                </span>
              </div>
            </Show>
          </Show>
        </Popover>
        <Show when={props.headerEnd}>
          <div class="conv-head-extra">{props.headerEnd}</div>
        </Show>
        <Show when={actionError()}>
          <div class="card-error">{actionError()}</div>
        </Show>
      </header>
      <Show when={state().missing}>
        <div class="banner">The transcript is no longer available.</div>
      </Show>
      <Show when={!state().connected}>
        <div class="banner quiet">Reconnecting…</div>
      </Show>
      <Show when={showChanges()}>
        <div class="rows">
          <Changes
            sessionId={props.session.id}
            session={props.session}
            onOpenCompanionSession={props.onOpenCompanionSession}
          />
        </div>
      </Show>
      <Show when={!showChanges() && state().loaded} fallback={<Show when={!showChanges()}><div class="empty">Loading…</div></Show>}>
        <div class="conv-viewport">
          <Show
            when={view().rows.length > 0}
            fallback={
              <Show
                when={live()?.phase === 'working' ? live() : undefined}
                fallback={
                  <div class="empty empty-companion-hero">
                    <button
                      type="button"
                      class="empty-companion-btn"
                      aria-label="Living Glass Companion"
                      title="Tap Companion"
                      onClick={onPokeEmptyHero}
                    >
                      <LivingOrb
                        projection={emptyHeroOrb().projection}
                        emote={emptyHeroOrb().emote}
                        progress={emptyHeroOrb().progress}
                        restingIdle={emptyHeroOrb().restingIdle}
                        size={88}
                      />
                    </button>
                    <span class="empty-companion-label">No messages yet</span>
                  </div>
                }
              >
                {(live) => (
                  <div class="rows">
                    <StreamingRow live={live()} />
                  </div>
                )}
              </Show>
            }
          >
            {/* A fresh snapshot (reconnect, rewind) starts a new list at the end. */}
            <Show when={`snapshot-${state().generation}`} keyed>
              <VirtualList
                items={rows()}
                key={(r) => r.id}
                edge={edge()}
                onReachTop={() => void conversation.loadEarlier()}
                onEndChange={setAtEnd}
                handle={(h) => (list = h)}
              >
                {(row) => (
                  <RowView
                    row={row()}
                    results={view().results}
                    session={props.session}
                    live={live()}
                    onOpenCompanionSession={props.onOpenCompanionSession}
                  />
                )}
              </VirtualList>
            </Show>
          </Show>
          <Show when={!atEnd() && rows().length > 0}>
            <button type="button" class="to-bottom" onClick={() => list?.toEnd()}>
              ↓ Latest
            </button>
          </Show>
        </div>
      </Show>
      <Show when={!isReviewSession()}>
        <DesktopSupervisionBar
          sessionId={props.session.id}
          pending={live()?.pending}
          snapshotSeq={feed().snapshotSeq}
        />
        <GoalStrip session={props.session} live={live() ?? undefined} onOpenSession={props.onOpenCompanionSession} />
        <InlineMentions
          sessionId={props.session.id}
          parentBackend={props.session.backend}
          parentPhase={phase()}
          onOpenSession={props.onOpenCompanionSession}
        />
      </Show>
      <Show when={isReviewSession()}>
        <ReviewForwardBar
          session={props.session}
          phase={phase()}
          targetSession={reviewSource()}
          hasAssistantReply={hasAssistantReply()}
          onJumpToTarget={(sid) => select(sid)}
        />
      </Show>
      {props.childBlockers}
      <Show when={!isReviewSession() && live()}>
        {(live) => <PendingCards sessionId={props.session.id} live={live()} cwd={props.session.cwd} />}
      </Show>
      <Composer session={props.session} live={live() ?? undefined} />
    </div>
  );
}
