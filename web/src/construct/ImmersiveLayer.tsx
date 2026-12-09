// Immersive Artifact Mode — Full-Bleed Background Surface + Auto-Receding Floating HUD.
//
// Promotes any non-thread surface (Live Preview, Sandboxed Widget, Interactive Visual,
// Native Surface, Note/File, Mission Board, Changes, Terminal) to 100vw x 100vh while
// navigation and chat recede into a compact, auto-collapsing floating overlay.
//
// Security invariants preserved verbatim:
// - Sandboxed widgets & visuals stay inside their exact opaque-origin `sandbox="allow-scripts"`
//   frames (`default-src 'none'`, zero `allow-same-origin`).
// - Live previews stay inside Superspace's separate-origin preview proxy iframe.
// - Pending approval prompts NEVER auto-hide and display a subtle dim scrim over the background
//   artifact so an untrusted full-screen surface can never spoof a host approval card.

import { createEffect, createMemo, createSignal, Match, onSettled, Show, Switch, untrack } from 'solid-js';
import type {
  Artifact,
  ArtifactIntent,
  SessionSummary,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { Changes } from '../Changes.tsx';
import { Conversation } from '../Conversation.tsx';
import { plainTitle } from '../format.ts';
import { PendingCards } from '../Live.tsx';
import { getConversation } from '../state/conversation.ts';
import {
  exitImmersive,
  immersiveStore,
  setImmersiveHud,
  setImmersiveQuiet,
  toggleImmersiveHud,
} from '../state/immersive.ts';
import { unpaired } from '../state/key.ts';
import { outboxFor } from '../state/outbox.ts';
import { VoiceButton } from '../VoiceButton.tsx';
import {
  ArtifactGlyph,
  ArtifactSurface,
  artifactTitle,
  type SurfaceMissionContext,
  type SurfaceWidgetContext,
} from './ArtifactSurface.tsx';
import { ContentBlurLayer } from './ContentBlurLayer.tsx';
import {
  ChevronUpIcon,
  MinimizeIcon,
  PlusIcon,
} from './icons.tsx';
import { MissionBoard } from './MissionBoard.tsx';
import { TerminalPane } from './TerminalPane.tsx';
import { WidgetPane } from './WidgetPane.tsx';
import './immersive.css';

const IDLE_QUIET_MS = 4000;
const BOTTOM_WAKE_ZONE_PX = 96;
const TOP_LEFT_WAKE_X_PX = 320;
const TOP_LEFT_WAKE_Y_PX = 76;

export interface ImmersiveLayerProps {
  artifacts: Map<string, Artifact>;
  sessions: Map<string, SessionSummary>;
  now: number;
  missionCtx?: SurfaceMissionContext;
  widgetCtx?: SurfaceWidgetContext;
  fallbackSessionId?: string;
  targetSessionId?: string;
  targetSessionTitle?: string;
  waitingCount?: number;
  onSelectSession: (sessionId: string) => void;
  onOpenCompanionSession?: (sessionId: string) => void;
  onUpdateContent: (artifactId: string, content: string) => Promise<void>;
  onSendIntent?: (sourceTitle: string, intent: ArtifactIntent, expectedTargetSessionId?: string) => void;
  onOpenNewAgent?: () => void;
}

function parseWidgetArtifactId(content?: string): string | undefined {
  if (!content) return undefined;
  try {
    const parsed = JSON.parse(content) as { widgetId?: unknown } | null;
    return typeof parsed?.widgetId === 'string' && parsed.widgetId.trim() ? parsed.widgetId.trim() : undefined;
  } catch {
    return undefined;
  }
}

function SendArrowIcon() {
  return (
    <svg
      width="14"
      height="14"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M12 19V5" />
      <path d="m5 12 7-7 7 7" />
    </svg>
  );
}

/**
 * Floating HUD controller bound to a specific steering session.
 * Separated into a keyed child component so `getConversation(sessionId)` is opened cleanly once per session.
 */
function ImmersiveSessionHud(props: {
  session: SessionSummary;
  hud: 'collapsed' | 'expanded';
  quiet: boolean;
  artifactHeading: string;
  onWake: () => void;
  onPointerInsideChange: (inside: boolean) => void;
  onDraftActiveChange: (active: boolean) => void;
  onPendingChange: (hasPending: boolean) => void;
  onOpenCompanionSession?: (sessionId: string) => void;
}) {
  const initialSessionId = untrack(() => props.session.id);
  const conversation = getConversation(initialSessionId);
  onSettled(() => conversation.open());
  const convState = fromStore(conversation.store);
  const isUnpaired = fromStore(unpaired);

  const [draft, setDraft] = createSignal('');
  const [voiceErr, setVoiceErr] = createSignal<string | undefined>(undefined);
  const [inputFocused, setInputFocused] = createSignal(false);
  let inputEl: HTMLInputElement | undefined;

  const live = createMemo(() => convState().live);
  const pendingCount = createMemo(() => live()?.pending.length ?? 0);
  const hasPending = createMemo(() => pendingCount() > 0 && !props.session.reviewOf);
  const isWorking = createMemo(() => live()?.phase === 'working' || props.session.status === 'working');
  const isWaiting = createMemo(() => hasPending() || props.session.status === 'waiting');

  const liveSnippet = createMemo<string | undefined>(() => {
    if (hasPending()) return 'Needs approval';
    const lv = live();
    if (!lv || lv.phase !== 'working') return undefined;
    const focus = lv.focus?.trim();
    if (focus) return focus;
    const activeTool = lv.activeTools?.[0];
    if (activeTool) return activeTool.summary ? `${activeTool.name}: ${activeTool.summary}` : activeTool.name;
    const partial = lv.partial?.text?.trim();
    if (partial) {
      const firstLine = partial.split('\n').find((l) => l.trim().length > 0)?.trim() ?? '';
      if (firstLine) return firstLine.slice(0, 72);
    }
    return lv.partial?.thinking ? 'Thinking…' : 'Working…';
  });

  createEffect(
    () => hasPending(),
    (pending) => {
      props.onPendingChange(pending);
    },
  );

  createEffect(
    () => Boolean(draft().trim()) || inputFocused(),
    (active) => {
      props.onDraftActiveChange(active);
    },
  );

  onSettled(() => () => {
    props.onPendingChange(false);
    props.onDraftActiveChange(false);
  });

  const sessionTitle = createMemo(() => plainTitle(props.session.title));
  const isReadOnly = createMemo(() => Boolean(props.session.reviewOf) || isUnpaired());

  const submitQuickCommand = () => {
    const text = draft().trim();
    if (!text || isReadOnly()) return;
    setVoiceErr(undefined);
    outboxFor(props.session.id).send(text);
    setDraft('');
    setImmersiveHud('expanded');
  };

  const handleTranscript = (text: string) => {
    const clean = text.trim();
    if (!clean) return;
    setVoiceErr(undefined);
    props.onWake();
    setDraft((prev) => (prev.trim() ? `${prev.trim()} ${clean}` : clean));
    inputEl?.focus();
  };

  const effectiveQuiet = createMemo(
    () => props.quiet && props.hud === 'collapsed' && !hasPending() && !draft().trim() && !inputFocused(),
  );

  return (
    <>
      {/* Security anti-spoof scrim whenever a genuine host approval card is awaiting user decision */}
      <Show when={hasPending()}>
        <div class="immersive-approval-scrim" aria-hidden="true" />
      </Show>

      <div
        class={[
          'immersive-dock',
          {
            'is-expanded': props.hud === 'expanded',
            'is-quiet': effectiveQuiet(),
            'has-pending': hasPending(),
          },
        ]}
        onPointerEnter={() => {
          props.onPointerInsideChange(true);
          props.onWake();
        }}
        onPointerLeave={() => {
          props.onPointerInsideChange(false);
        }}
        onPointerDown={() => props.onWake()}
      >
        {/* Expanded Frosted Conversation Sheet (single unified Conversation header + Hide chip) */}
        <Show when={props.hud === 'expanded'}>
          <section class="immersive-sheet" aria-label={`Conversation: ${sessionTitle()}`}>
            <div class="immersive-sheet-body">
              <Show when={props.session.id} keyed>
                {(_sid) => (
                  <Conversation
                    session={props.session}
                    embedded
                    headerEnd={
                      <button
                        type="button"
                        class="immersive-chip-btn"
                        title="Collapse to floating pill (Esc)"
                        aria-label="Collapse conversation"
                        onClick={() => setImmersiveHud('collapsed')}
                      >
                        <span>Hide</span>
                      </button>
                    }
                    onOpenCompanionSession={props.onOpenCompanionSession}
                  />
                )}
              </Show>
            </div>
          </section>
        </Show>

        {/* Collapsed State: Pending Approval Cards ALWAYS surface above the pill & never auto-hide */}
        <Show when={props.hud === 'collapsed' && hasPending() && live()}>
          {(lv) => (
            <div class="immersive-pending-stack">
              <PendingCards sessionId={props.session.id} live={lv()} cwd={props.session.cwd} />
            </div>
          )}
        </Show>

        {/* Collapsed Floating Dynamic-Island / Spotlight Command Pill */}
        <Show when={props.hud === 'collapsed'}>
          <div class="immersive-pill" role="region" aria-label="Floating agent command bar">
            <button
              type="button"
              class={['immersive-pill-status', { 'is-working': isWorking(), 'is-waiting': isWaiting() }]}
              title={`Open ${sessionTitle()} conversation`}
              aria-label={`Expand ${sessionTitle()} conversation`}
              onClick={() => toggleImmersiveHud()}
            >
              <span
                class={[
                  'immersive-orb',
                  {
                    'is-waiting': isWaiting(),
                    'is-working': !isWaiting() && isWorking(),
                  },
                ]}
                aria-hidden="true"
              />
              <Show when={liveSnippet()}>
                {(snippet) => <span class="immersive-pill-snippet">{snippet()}</span>}
              </Show>
            </button>

            <Show when={!isReadOnly()} fallback={
              <button
                type="button"
                class="immersive-pill-readonly"
                onClick={() => setImmersiveHud('expanded')}
              >
                {isUnpaired() ? 'Read-only · Open conversation' : `${sessionTitle()} · View thread`}
              </button>
            }>
              <form
                class="immersive-pill-form"
                onSubmit={(e) => {
                  e.preventDefault();
                  submitQuickCommand();
                }}
              >
                <input
                  ref={(el) => (inputEl = el)}
                  type="text"
                  class="immersive-pill-input"
                  value={draft()}
                  placeholder={`Ask ${sessionTitle()}…`}
                  aria-label={`Message ${sessionTitle()}`}
                  onFocus={() => {
                    setInputFocused(true);
                    props.onWake();
                  }}
                  onBlur={() => setInputFocused(false)}
                  onInput={(e) => {
                    setDraft(e.currentTarget.value);
                    props.onWake();
                  }}
                  onKeyDown={(e) => {
                    if (e.key === 'Escape') {
                      e.stopPropagation();
                      if (draft().trim()) {
                        setDraft('');
                      } else {
                        inputEl?.blur();
                        setImmersiveQuiet(true);
                      }
                    }
                  }}
                />
                <Show when={draft().trim().length > 0}>
                  <button
                    type="submit"
                    class="immersive-pill-send"
                    title="Send message (Enter)"
                    aria-label="Send message"
                  >
                    <SendArrowIcon />
                  </button>
                </Show>
              </form>

              <div class="immersive-pill-voice">
                <VoiceButton
                  hint={props.session.project.name}
                  onTranscript={handleTranscript}
                  onError={(msg) => setVoiceErr(msg)}
                />
              </div>
            </Show>

            <button
              type="button"
              class="immersive-pill-expand"
              title="Expand conversation"
              aria-label="Expand conversation"
              onClick={() => setImmersiveHud('expanded')}
            >
              <ChevronUpIcon size={14} />
            </button>
          </div>
          <Show when={voiceErr()}>
            {(err) => (
              <div class="immersive-pill-err" role="status">
                {err()}
              </div>
            )}
          </Show>
        </Show>
      </div>
    </>
  );
}

export function ImmersiveLayer(props: ImmersiveLayerProps) {
  const state = fromStore(immersiveStore);
  const slot = createMemo(() => state().slot);
  const hud = createMemo(() => state().hud);
  const quiet = createMemo(() => state().quiet);

  const [pointerInHud, setPointerInHud] = createSignal(false);
  const [draftActive, setDraftActive] = createSignal(false);
  const [hasPending, setHasPending] = createSignal(false);

  let pendingActive = false;
  let idleTimer: ReturnType<typeof setTimeout> | undefined;

  const handlePendingChange = (pending: boolean) => {
    pendingActive = pending;
    setHasPending(pending);
  };

  const clearIdleTimer = () => {
    if (idleTimer !== undefined) {
      clearTimeout(idleTimer);
      idleTimer = undefined;
    }
  };

  const scheduleIdleQuiet = () => {
    clearIdleTimer();
    if (!slot() || hud() === 'expanded' || pointerInHud() || draftActive() || hasPending()) return;
    idleTimer = setTimeout(() => {
      const cur = immersiveStore.get();
      if (!cur.slot || cur.hud === 'expanded') return;
      if (pointerInHud() || draftActive() || hasPending()) return;
      setImmersiveQuiet(true);
    }, IDLE_QUIET_MS);
  };

  const wakeHud = () => {
    if (immersiveStore.get().quiet) {
      setImmersiveQuiet(false);
    }
    scheduleIdleQuiet();
  };

  // Reschedule auto-quiet whenever HUD state, hover, draft, or pending status changes.
  createEffect(
    () => ({
      active: Boolean(slot()),
      hudMode: hud(),
      inHud: pointerInHud(),
      typing: draftActive(),
      pending: hasPending(),
    }),
    ({ active, hudMode, inHud, typing, pending }) => {
      clearIdleTimer();
      if (!active || hudMode === 'expanded' || inHud || typing || pending) return;
      idleTimer = setTimeout(() => {
        const cur = immersiveStore.get();
        if (!cur.slot || cur.hud === 'expanded') return;
        setImmersiveQuiet(true);
      }, IDLE_QUIET_MS);
    },
  );

  // Detect clicks inside sandboxed/separate-origin iframes via window blur + activeElement === IFRAME,
  // and gently wake the HUD when the pointer approaches the bottom dock or top-left exit corner.
  onSettled(() => {
    const onWindowBlur = () => {
      if (!immersiveStore.get().slot) return;
      // Microtask lets document.activeElement settle onto the clicked iframe.
      queueMicrotask(() => {
        if (!immersiveStore.get().slot) return;
        if (document.activeElement instanceof HTMLIFrameElement) {
          if (!pendingActive) {
            setImmersiveQuiet(true);
          }
        }
      });
    };

    let lastWakeCheck = 0;
    const onPointerMove = (e: PointerEvent) => {
      if (!immersiveStore.get().slot) return;
      const now = performance.now();
      if (now - lastWakeCheck < 120) return;
      lastWakeCheck = now;
      const nearBottom = e.clientY >= window.innerHeight - BOTTOM_WAKE_ZONE_PX;
      const nearTopLeft = e.clientX <= TOP_LEFT_WAKE_X_PX && e.clientY <= TOP_LEFT_WAKE_Y_PX;
      if (nearBottom || nearTopLeft) {
        wakeHud();
      }
    };

    window.addEventListener('blur', onWindowBlur);
    window.addEventListener('pointermove', onPointerMove, { passive: true });
    return () => {
      clearIdleTimer();
      window.removeEventListener('blur', onWindowBlur);
      window.removeEventListener('pointermove', onPointerMove);
    };
  });

  const sessionList = createMemo(() => [...props.sessions.values()]);

  const resolvedArtifact = createMemo<Artifact | undefined>(() => {
    const s = slot();
    if (!s || (s.kind !== 'artifact' && s.kind !== 'preview')) return undefined;
    if (s.artifactId) return props.artifacts.get(s.artifactId);
    for (const a of props.artifacts.values()) {
      if (s.kind === 'preview' && a.kind === 'preview') return a;
      if (s.kind === 'artifact' && a.kind !== 'thread' && a.kind !== 'diff') return a;
    }
    return undefined;
  });

  const resolvedWidget = createMemo(() => {
    const s = slot();
    if (!s || s.kind !== 'widget') return undefined;
    const list = props.widgetCtx?.widgets ?? [];
    if (!list.length) return undefined;
    if (s.widgetId) {
      const hit = list.find((w) => w.id === s.widgetId);
      if (hit) return hit;
    }
    if (s.artifactId) {
      const art = props.artifacts.get(s.artifactId);
      const fromArt = parseWidgetArtifactId(art?.content);
      if (fromArt) {
        const hit = list.find((w) => w.id === fromArt);
        if (hit) return hit;
      }
    }
    return list[0];
  });

  const resolvedSlotSessionId = createMemo(() => {
    const s = slot();
    if (!s) return props.fallbackSessionId;
    if (s.kind === 'changes' || s.kind === 'terminal') return s.sessionId ?? props.fallbackSessionId;
    return resolvedArtifact()?.sessionId ?? s.sessionId ?? props.fallbackSessionId;
  });

  const resolvedSlotSession = createMemo(() => {
    const sid = resolvedSlotSessionId();
    return sid ? props.sessions.get(sid) : undefined;
  });

  // Target conversation for the floating HUD: prefer workspace intent target, then slot's session, then fallback.
  const hudSession = createMemo<SessionSummary | undefined>(() => {
    if (props.targetSessionId) {
      const hit = props.sessions.get(props.targetSessionId);
      if (hit) return hit;
    }
    const slotSess = resolvedSlotSession();
    if (slotSess) return slotSess;
    if (props.fallbackSessionId) {
      return props.sessions.get(props.fallbackSessionId);
    }
    return undefined;
  });

  const heading = createMemo(() => {
    const s = slot();
    if (!s) return '';
    if (s.title?.trim()) return s.title.trim();
    const art = resolvedArtifact();
    if (art) return artifactTitle(art, resolvedSlotSession());
    if (s.kind === 'widget') return resolvedWidget()?.name ?? 'Widget';
    if (s.kind === 'mission') return 'Mission Board';
    if (s.kind === 'changes') {
      const sess = resolvedSlotSession();
      return sess ? `Changes · ${sess.project.name}` : 'Changes';
    }
    if (s.kind === 'terminal') {
      const sess = resolvedSlotSession();
      return sess ? `Terminal · ${sess.project.name}` : 'Terminal';
    }
    return 'Artifact';
  });

  const isFlowArtifact = createMemo(() => {
    const s = slot();
    if (!s) return false;
    if (s.kind === 'changes' || s.kind === 'mission') return true;
    if (s.kind === 'artifact') {
      const k = resolvedArtifact()?.kind;
      return k !== 'visual' && k !== 'preview' && k !== 'widget';
    }
    return false;
  });

  const handleCanvasInteract = () => {
    if (!hasPending()) {
      setImmersiveQuiet(true);
    } else if (hud() === 'expanded') {
      setImmersiveHud('collapsed');
    }
  };

  return (
    <Show when={slot()}>
      {(activeSlot) => (
        <div
          class={[
            'immersive-root',
            {
              'is-quiet': quiet() && hud() === 'collapsed' && !hasPending() && !draftActive(),
              'is-flow': isFlowArtifact(),
              'is-hud-expanded': hud() === 'expanded',
            },
          ]}
          role="region"
          aria-label={`Immersive view: ${heading()}`}
          data-immersive-kind={activeSlot().kind}
        >
          {/* Layer 0: Full-Bleed Background Artifact */}
          <div class="immersive-canvas" onPointerDown={handleCanvasInteract}>
            <Switch>
              <Match when={activeSlot().kind === 'artifact' || activeSlot().kind === 'preview'}>
                <Show
                  when={resolvedArtifact()?.id}
                  keyed
                  fallback={
                    <div class="immersive-empty">
                      <p>This artifact is no longer available.</p>
                      <button type="button" class="immersive-chip-btn" onClick={() => exitImmersive()}>
                        Return to workspace
                      </button>
                    </div>
                  }
                >
                  {(artId) => (
                    <Show when={props.artifacts.get(artId)}>
                      {(art) => (
                        <ArtifactSurface
                          artifact={art()}
                          session={resolvedSlotSession()}
                          sessions={sessionList()}
                          now={props.now}
                          mode="pane"
                          embedded
                          missionCtx={props.missionCtx}
                          widgetCtx={props.widgetCtx}
                          onSelectSession={(sid) => {
                            exitImmersive();
                            props.onSelectSession(sid);
                          }}
                          onUpdateContent={(content) => props.onUpdateContent(artId, content)}
                          onSendIntent={props.onSendIntent}
                          targetSessionId={props.targetSessionId}
                          targetSessionTitle={props.targetSessionTitle}
                        />
                      )}
                    </Show>
                  )}
                </Show>
              </Match>

              <Match when={activeSlot().kind === 'widget'}>
                <Show
                  when={resolvedWidget() && props.widgetCtx ? { widget: resolvedWidget()!, ctx: props.widgetCtx } : undefined}
                  fallback={
                    <div class="immersive-empty">
                      <p>Widget unavailable.</p>
                      <button type="button" class="immersive-chip-btn" onClick={() => exitImmersive()}>
                        Return to workspace
                      </button>
                    </div>
                  }
                >
                  {(entry) => (
                    <WidgetPane
                      widget={entry().widget}
                      projection={entry().ctx.projections[entry().widget.id] ?? {}}
                      safeMode={entry().ctx.safeMode}
                      onSetEnabled={entry().ctx.onSetEnabled}
                      onRollback={entry().ctx.onRollback}
                      onDelete={entry().ctx.onDelete}
                      onIntent={
                        props.onSendIntent
                          ? (intent, expectedTargetSessionId) =>
                              props.onSendIntent?.(entry().widget.name, intent, expectedTargetSessionId)
                          : undefined
                      }
                      targetSessionId={props.targetSessionId}
                      targetSessionTitle={props.targetSessionTitle}
                    />
                  )}
                </Show>
              </Match>

              <Match when={activeSlot().kind === 'changes'}>
                <Show when={resolvedSlotSessionId()} keyed>
                  {(sid) => (
                    <div class="immersive-flow-inner">
                      <Changes
                        sessionId={sid}
                        session={resolvedSlotSession()}
                        onOpenCompanionSession={props.onOpenCompanionSession}
                      />
                    </div>
                  )}
                </Show>
              </Match>

              <Match when={activeSlot().kind === 'terminal'}>
                <div class="immersive-terminal-wrap">
                  <TerminalPane sessionId={resolvedSlotSessionId()} cwd={resolvedSlotSession()?.cwd} />
                </div>
              </Match>

              <Match when={activeSlot().kind === 'mission'}>
                <Show when={props.missionCtx}>
                  {(ctx) => (
                    <div class="immersive-flow-inner">
                      <MissionBoard
                        snapshot={ctx().snapshot}
                        sessions={sessionList()}
                        spaceId={ctx().spaceId}
                        onCreateTask={ctx().onCreateTask}
                        onUpdateTask={ctx().onUpdateTask}
                        onDeleteTask={ctx().onDeleteTask}
                        onDismissAlert={ctx().onDismissAlert}
                        onOpenSession={(sid) => {
                          exitImmersive();
                          props.onSelectSession(sid);
                        }}
                      />
                    </div>
                  )}
                </Show>
              </Match>
            </Switch>
          </div>

          {/* Layer 0.5: Borderless Feathered Optical Blur behind floating expanded conversation */}
          <Show when={hud() === 'expanded'}>
            <ContentBlurLayer falloffPx={22} class="immersive-blur-layer" />
          </Show>

          {/* Layer 1: Whisper-Quiet Top-Left Exit Pill */}
          <div
            class="immersive-topbar"
            onPointerEnter={() => {
              setPointerInHud(true);
              wakeHud();
            }}
            onPointerLeave={() => setPointerInHud(false)}
          >
            <button
              type="button"
              class="immersive-exit-pill"
              title="Exit Immersive Mode (Esc or ⌘⇧F)"
              aria-label={`Exit immersive view of ${heading()}`}
              onClick={() => exitImmersive()}
            >
              <MinimizeIcon size={13} />
              <span class="immersive-exit-label">Exit</span>
              <span class="immersive-exit-sep" aria-hidden="true" />
              <Show when={resolvedArtifact()}>
                {(art) => (
                  <span class="immersive-exit-glyph" aria-hidden="true">
                    <ArtifactGlyph artifact={art()} session={resolvedSlotSession()} size={12} />
                  </span>
                )}
              </Show>
              <span class="immersive-exit-title">{heading()}</span>
              <Show when={(props.waitingCount ?? 0) > 0}>
                <span
                  class="immersive-exit-badge"
                  title={`${props.waitingCount} ${props.waitingCount === 1 ? 'thread needs' : 'threads need'} your attention`}
                >
                  <span class="immersive-orb is-waiting" aria-hidden="true" />
                  <span>{props.waitingCount}</span>
                </span>
              </Show>
            </button>
          </div>

          {/* Layer 2 & 3: Floating Auto-Receding Agent HUD */}
          <Show
            when={hudSession()}
            fallback={
              <Show when={props.onOpenNewAgent}>
                <div
                  class={['immersive-dock', { 'is-quiet': quiet() }]}
                  onPointerEnter={() => {
                    setPointerInHud(true);
                    wakeHud();
                  }}
                  onPointerLeave={() => setPointerInHud(false)}
                >
                  <button
                    type="button"
                    class="immersive-pill immersive-pill-new"
                    onClick={() => {
                      exitImmersive();
                      props.onOpenNewAgent?.();
                    }}
                  >
                    <PlusIcon size={14} />
                    <span>New Agent to steer this surface</span>
                  </button>
                </div>
              </Show>
            }
          >
            {(sess) => (
              <Show when={sess().id} keyed>
                {(_sid) => (
                  <ImmersiveSessionHud
                    session={sess()}
                    hud={hud()}
                    quiet={quiet()}
                    artifactHeading={heading()}
                    onWake={wakeHud}
                    onPointerInsideChange={setPointerInHud}
                    onDraftActiveChange={setDraftActive}
                    onPendingChange={handlePendingChange}
                    onOpenCompanionSession={props.onOpenCompanionSession}
                  />
                )}
              </Show>
            )}
          </Show>
        </div>
      )}
    </Show>
  );
}
