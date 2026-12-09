// Immersive Artifact Mode — Full-Bleed Background Surface + Sky-Inspired Floating Overlay.
//
// Promotes any non-thread surface (Live Preview, Sandboxed Widget, Interactive Visual,
// Native Surface, Note/File, Mission Board, Changes, Terminal) to 100vw x 100vh while
// workspace UI recedes into a compact, stacked frosted glass card + floating action pills
// underneath (inspired by Sky for Mac).
//
// Security invariants preserved verbatim:
// - Sandboxed widgets & visuals stay inside their exact opaque-origin `sandbox="allow-scripts"`
//   frames (`default-src 'none'`, zero `allow-same-origin`).
// - Live previews stay inside Superspace's separate-origin preview proxy iframe.
// - Pending approval prompts NEVER auto-hide and display a subtle depth-blur scrim over the
//   background artifact so an untrusted full-screen surface can never spoof a host approval card.

import { createEffect, createMemo, createSignal, For, Match, onSettled, Show, Switch, untrack } from 'solid-js';
import type {
  Artifact,
  ArtifactIntent,
  SessionSummary,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { Changes } from '../Changes.tsx';
import { Conversation } from '../Conversation.tsx';
import { backendLabel, plainTitle } from '../format.ts';
import { PendingCards } from '../Live.tsx';
import { Markdown } from '../Markdown.tsx';
import { getConversation } from '../state/conversation.ts';
import {
  exitImmersive,
  extractLatestSkyTurn,
  immersiveStore,
  setImmersiveHud,
  setImmersiveQuiet,
  toggleImmersiveHud,
  type ImmersiveHudState,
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
const BOTTOM_WAKE_ZONE_PX = 104;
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
      width="13"
      height="13"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2.1"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M12 19V5" />
      <path d="m5 12 7-7 7 7" />
    </svg>
  );
}

function HistoryIcon() {
  return (
    <svg
      width="12"
      height="12"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.9"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M3 12a9 9 0 1 0 3-6.7L3 8" />
      <path d="M3 3v5h5" />
      <path d="M12 7v5l3 2" />
    </svg>
  );
}

function CheckTinyIcon() {
  return (
    <svg
      width="11"
      height="11"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2.4"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M20 6 9 17l-5-5" />
    </svg>
  );
}

/**
 * Sky-inspired floating HUD bound to a steering session:
 * - Stacked frosted glass card (compact single-turn card with peeking history lip,
 *   collapsible to a quiet prompt bar or expandable to full conversation history)
 * - Floating translucent action strip directly underneath on the live background
 */
function ImmersiveSessionHud(props: {
  session: SessionSummary;
  hud: ImmersiveHudState;
  quiet: boolean;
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
  const entries = createMemo(() => convState().entries);
  const pendingCount = createMemo(() => live()?.pending.length ?? 0);
  const hasPending = createMemo(() => pendingCount() > 0 && !props.session.reviewOf);
  const isWorking = createMemo(() => live()?.phase === 'working' || props.session.status === 'working');
  const isWaiting = createMemo(() => hasPending() || props.session.status === 'waiting');

  const skyTurn = createMemo(() => extractLatestSkyTurn(entries(), live()));

  const sessionTitle = createMemo(() => plainTitle(props.session.title));
  const backendName = createMemo(() => backendLabel(props.session.backend ?? 'claude'));
  const isReadOnly = createMemo(() => Boolean(props.session.reviewOf) || isUnpaired());

  // Surface approvals immediately on the Sky card (never hidden behind collapsed bar).
  const effectiveHud = createMemo<ImmersiveHudState>(() => {
    if (hasPending() && props.hud === 'collapsed') return 'card';
    return props.hud;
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

  const submitPrompt = () => {
    const text = draft().trim();
    if (!text || isReadOnly()) return;
    setVoiceErr(undefined);
    outboxFor(props.session.id).send(text);
    setDraft('');
    setImmersiveHud('card');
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
    () => props.quiet && effectiveHud() === 'collapsed' && !hasPending() && !draft().trim() && !inputFocused(),
  );

  const showStackedLip = createMemo(
    () => effectiveHud() === 'card' && skyTurn().turnCount > 1,
  );

  const collapsedStatusText = createMemo(() => {
    if (hasPending()) return 'Needs approval';
    const st = skyTurn().statusText;
    if (st) return st;
    if (isWorking()) return 'Working…';
    return undefined;
  });

  return (
    <>
      {/* Security anti-spoof scrim whenever a genuine host approval card is awaiting user decision */}
      <Show when={hasPending()}>
        <div class="immersive-approval-scrim" aria-hidden="true" />
      </Show>

      <div
        class={[
          'sky-dock',
          {
            'is-card': effectiveHud() === 'card',
            'is-history': effectiveHud() === 'history',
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
        {/* Stacked Frosted Glass Card Container */}
        <div class="sky-stack">
          {/* Peeking previous-turn card lip (Sky signature) */}
          <Show when={showStackedLip()}>
            <button
              type="button"
              class="sky-stack-back"
              title={`Show all ${skyTurn().turnCount} turns`}
              aria-label={`Show all ${skyTurn().turnCount} turns in history`}
              onClick={() => setImmersiveHud('history')}
            />
          </Show>

          {/* Mode 1: Collapsed Quiet Prompt Slab */}
          <Show when={effectiveHud() === 'collapsed'}>
            <div class="sky-card sky-card-collapsed" role="region" aria-label="Floating agent prompt">
              <button
                type="button"
                class="sky-mark-btn"
                title={`Open ${sessionTitle()}`}
                aria-label={`Open ${sessionTitle()} card`}
                onClick={() => toggleImmersiveHud()}
              >
                <span
                  class={[
                    'sky-mark',
                    {
                      'is-waiting': isWaiting(),
                      'is-working': !isWaiting() && isWorking(),
                    },
                  ]}
                  aria-hidden="true"
                />
                <Show when={collapsedStatusText()}>
                  {(txt) => <span class={['sky-collapsed-status', { 'is-waiting': isWaiting() }]}>{txt()}</span>}
                </Show>
              </button>

              <Show
                when={!isReadOnly()}
                fallback={
                  <button
                    type="button"
                    class="sky-prompt-readonly"
                    onClick={() => setImmersiveHud('card')}
                  >
                    {isUnpaired() ? 'Read-only · View latest turn' : `${sessionTitle()} · View latest turn`}
                  </button>
                }
              >
                <form
                  class="sky-prompt-form"
                  onSubmit={(e) => {
                    e.preventDefault();
                    submitPrompt();
                  }}
                >
                  <input
                    ref={(el) => (inputEl = el)}
                    type="text"
                    class="sky-prompt-input"
                    value={draft()}
                    placeholder={`Ask ${sessionTitle()}…`}
                    aria-label={`Ask ${sessionTitle()}`}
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
                    <button type="submit" class="sky-send-btn" title="Send (Enter)" aria-label="Send message">
                      <SendArrowIcon />
                    </button>
                  </Show>
                </form>
              </Show>

              <button
                type="button"
                class="sky-expand-btn"
                title="Open latest turn card"
                aria-label="Open latest turn card"
                onClick={() => setImmersiveHud('card')}
              >
                <ChevronUpIcon size={14} />
              </button>
            </div>
          </Show>

          {/* Mode 2: Sky Single-Turn Frosted Glass Card */}
          <Show when={effectiveHud() === 'card'}>
            <section class="sky-card sky-card-turn" aria-label={`Active turn: ${sessionTitle()}`}>
              {/* Top Prompt Line (■ find a good bar near there) */}
              <div class="sky-turn-prompt">
                <span
                  class={[
                    'sky-mark',
                    {
                      'is-waiting': isWaiting(),
                      'is-working': !isWaiting() && isWorking(),
                    },
                  ]}
                  aria-hidden="true"
                />
                <span class="sky-turn-prompt-text">
                  {skyTurn().promptText ?? sessionTitle()}
                </span>
              </div>

              {/* Compact Translucent Tool Pills (Sky style: [Search Maps ✓]) */}
              <Show when={skyTurn().tools.length > 0}>
                <div class="sky-tools">
                  <For each={skyTurn().tools}>
                    {(tool) => (
                      <span class={['sky-tool-pill', { 'is-running': !tool.done, 'is-failed': tool.failed }]}>
                        <span class="sky-tool-dot" aria-hidden="true" />
                        <span class="sky-tool-label">{tool.label}</span>
                        <Show when={tool.done && !tool.failed}>
                          <CheckTinyIcon />
                        </Show>
                      </span>
                    )}
                  </For>
                  <Show when={skyTurn().extraTools > 0}>
                    <span class="sky-tool-pill sky-tool-more">+{skyTurn().extraTools}</span>
                  </Show>
                </div>
              </Show>

              {/* Pending Approval Card surfaces directly inside the Sky slab when awaiting user input */}
              <Show when={hasPending() && live()}>
                {(lv) => (
                  <div class="sky-pending-wrap">
                    <PendingCards sessionId={props.session.id} live={lv()} cwd={props.session.cwd} />
                  </div>
                )}
              </Show>

              {/* Crisp Airy Reply Body */}
              <div class="sky-turn-reply">
                <Show
                  when={skyTurn().replyText}
                  fallback={
                    <Show
                      when={skyTurn().statusText}
                      fallback={
                        <Show when={!hasPending()}>
                          <p class="sky-turn-empty">Ask a question or dictate a change below.</p>
                        </Show>
                      }
                    >
                      {(st) => (
                        <div class="sky-turn-working">
                          <span class="sky-working-dot" aria-hidden="true" />
                          <span>{st()}</span>
                        </div>
                      )}
                    </Show>
                  }
                >
                  {(reply) => <Markdown text={reply()} streaming={skyTurn().streaming} />}
                </Show>
              </div>

              {/* Whisper-Quiet Inline Follow-up Bar */}
              <Show when={!isReadOnly()}>
                <form
                  class="sky-followup-form"
                  onSubmit={(e) => {
                    e.preventDefault();
                    submitPrompt();
                  }}
                >
                  <input
                    ref={(el) => (inputEl = el)}
                    type="text"
                    class="sky-followup-input"
                    value={draft()}
                    placeholder="Ask a follow-up…"
                    aria-label={`Follow up with ${sessionTitle()}`}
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
                          setImmersiveHud('collapsed');
                        }
                      }
                    }}
                  />
                  <Show when={draft().trim().length > 0}>
                    <button type="submit" class="sky-send-btn" title="Send (Enter)" aria-label="Send follow-up">
                      <SendArrowIcon />
                    </button>
                  </Show>
                </form>
              </Show>
            </section>
          </Show>

          {/* Mode 3: Full Scrollable Thread History inside the same Frosted Sky Slab */}
          <Show when={effectiveHud() === 'history'}>
            <section class="sky-card sky-card-history" aria-label={`Conversation history: ${sessionTitle()}`}>
              <Show when={props.session.id} keyed>
                {(_sid) => (
                  <Conversation
                    session={props.session}
                    embedded
                    headerEnd={
                      <button
                        type="button"
                        class="sky-inline-btn"
                        title="Back to single-turn card (Esc)"
                        onClick={() => setImmersiveHud('card')}
                      >
                        Latest
                      </button>
                    }
                    onOpenCompanionSession={props.onOpenCompanionSession}
                  />
                )}
              </Show>
            </section>
          </Show>
        </div>

        {/* Floating Translucent Action Strip Underneath the Card (Sky signature: [Orb] SUPERSPACE [pills...]) */}
        <div class="sky-actions" role="toolbar" aria-label="Floating workspace actions">
          <button
            type="button"
            class="sky-brand"
            title={effectiveHud() === 'collapsed' ? 'Open card' : 'Collapse card'}
            onClick={() => toggleImmersiveHud()}
          >
            <span
              class={[
                'sky-brand-orb',
                {
                  'is-waiting': isWaiting(),
                  'is-working': !isWaiting() && isWorking(),
                },
              ]}
              aria-hidden="true"
            />
            <span class="sky-brand-name">SUPERSPACE</span>
          </button>

          <Show when={!isReadOnly()}>
            <div class="sky-action-pill sky-action-voice">
              <VoiceButton
                hint={props.session.project.name}
                onTranscript={handleTranscript}
                onError={(msg) => setVoiceErr(msg)}
              />
            </div>
          </Show>

          <button
            type="button"
            class={['sky-action-pill', { 'is-active': effectiveHud() === 'history' }]}
            title={effectiveHud() === 'history' ? 'Show latest turn card' : 'Show full conversation history'}
            onClick={() => setImmersiveHud(effectiveHud() === 'history' ? 'card' : 'history')}
          >
            <HistoryIcon />
            <span>
              {effectiveHud() === 'history'
                ? 'Latest'
                : skyTurn().turnCount > 1
                  ? `History · ${skyTurn().turnCount}`
                  : 'History'}
            </span>
          </button>

          <button
            type="button"
            class="sky-action-pill"
            title={`Active model: ${backendName()} — click to switch or view thread`}
            onClick={() => setImmersiveHud('history')}
          >
            <span>{backendName()}</span>
          </button>

          <Show when={effectiveHud() !== 'collapsed' && !hasPending()}>
            <button
              type="button"
              class="sky-action-pill"
              title="Collapse card out of the way (Esc)"
              onClick={() => setImmersiveHud('collapsed')}
            >
              <span>Hide</span>
            </button>
          </Show>
        </div>

        <Show when={voiceErr()}>
          {(err) => (
            <div class="sky-voice-err" role="status">
              {err()}
            </div>
          )}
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
    if (!slot() || hud() !== 'collapsed' || pointerInHud() || draftActive() || hasPending()) return;
    idleTimer = setTimeout(() => {
      const cur = immersiveStore.get();
      if (!cur.slot || cur.hud !== 'collapsed') return;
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
      if (!active || hudMode !== 'collapsed' || inHud || typing || pending) return;
      idleTimer = setTimeout(() => {
        const cur = immersiveStore.get();
        if (!cur.slot || cur.hud !== 'collapsed') return;
        setImmersiveQuiet(true);
      }, IDLE_QUIET_MS);
    },
  );

  // Detect clicks inside sandboxed/separate-origin iframes via window blur + activeElement === IFRAME,
  // and wake the HUD gently when the pointer approaches the bottom dock or top-left exit corner.
  onSettled(() => {
    const onWindowBlur = () => {
      if (!immersiveStore.get().slot) return;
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
    } else if (hud() === 'history') {
      setImmersiveHud('card');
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
              'is-hud-expanded': hud() !== 'collapsed',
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
                      <button type="button" class="sky-inline-btn" onClick={() => exitImmersive()}>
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
                      <button type="button" class="sky-inline-btn" onClick={() => exitImmersive()}>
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
                  <span class="sky-orb-dot is-waiting" aria-hidden="true" />
                  <span>{props.waitingCount}</span>
                </span>
              </Show>
            </button>
          </div>

          {/* Layer 2 & 3: Sky-Inspired Stacked Frosted Card + Floating Action Strip */}
          <Show
            when={hudSession()}
            fallback={
              <Show when={props.onOpenNewAgent}>
                <div
                  class={['sky-dock', { 'is-quiet': quiet() }]}
                  onPointerEnter={() => {
                    setPointerInHud(true);
                    wakeHud();
                  }}
                  onPointerLeave={() => setPointerInHud(false)}
                >
                  <button
                    type="button"
                    class="sky-card sky-card-collapsed sky-new-agent-btn"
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
