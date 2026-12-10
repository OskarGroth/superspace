// Immersive Artifact Mode — Full-Bleed Background Surface + Sky-Inspired Fluid Card Deck.
//
// Motion & visual choreography modeled after Sky for Mac:
// - Borderless auto-growing multi-line `[Pearl Orb] | Ask…` typing ribbon (zero box when idle)
// - Physical Wallet-style deck of luminous glass turn cards:
//   * Compact front card + real peeking prior-turn cards tucked behind the top edge (`scale(0.95)`)
//   * Instant 0ms optimistic turn launch on Enter (prior turn springs back into the deck lip)
//   * Smooth spring height growth as tool pills & streaming text arrive (`■` morphs to `⌄` on finish)
//   * Clicking the peeking deck lip or scrolling up physically fans the deck open into stacked cards
// - Full security invariants preserved (opaque-origin sandboxes + anti-spoof approval scrim)

import { createEffect, createMemo, createSignal, For, Match, onSettled, Show, Switch, untrack } from 'solid-js';
import type {
  Artifact,
  ArtifactIntent,
  Attachment,
  SessionSummary,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { post } from '../api.ts';
import { Changes } from '../Changes.tsx';
import { Conversation } from '../Conversation.tsx';
import { desktopBridge } from '../desktop.ts';
import { backendLabel, plainTitle } from '../format.ts';
import { PendingCards } from '../Live.tsx';
import { Markdown } from '../Markdown.tsx';
import { getConversation } from '../state/conversation.ts';
import {
  computeSpatialFlip,
  exitImmersive,
  extractLatestSkyTurn,
  finalizeExitImmersive,
  formatSpatialFlipStyle,
  immersiveStore,
  measureSlotRect,
  setImmersiveHud,
  setImmersiveQuiet,
  toggleImmersiveHud,
  type ImmersiveHudState,
  type SkyTurnCard,
  type SpatialFlipGeometry,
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
  MinimizeIcon,
  PlusIcon,
  UndoIcon,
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

function ChevronDownTiny(props: { rotated?: boolean }) {
  return (
    <svg
      width="12"
      height="12"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
      stroke-linecap="round"
      stroke-linejoin="round"
      class={['sky-chevron', { 'is-rotated': props.rotated }]}
      aria-hidden="true"
    >
      <path d="m6 9 6 6 6-6" />
    </svg>
  );
}

function SendArrowIcon() {
  return (
    <svg
      width="12"
      height="12"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2.2"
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
      width="11"
      height="11"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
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
      width="10"
      height="10"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M20 6 9 17l-5-5" />
    </svg>
  );
}

function EyeTinyIcon() {
  return (
    <svg
      width="12"
      height="12"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M2.062 12.348a1 1 0 0 1 0-.696 10.75 10.75 0 0 1 19.876 0 1 1 0 0 1 0 .696 10.75 10.75 0 0 1-19.876 0" />
      <circle cx="12" cy="12" r="3" />
    </svg>
  );
}

function ImmersiveSessionHud(props: {
  session: SessionSummary;
  hud: ImmersiveHudState;
  quiet: boolean;
  viewContext?: string;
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
  const [attachView, setAttachView] = createSignal(false);
  const [voiceErr, setVoiceErr] = createSignal<string | undefined>(undefined);
  const [inputFocused, setInputFocused] = createSignal(false);
  const [deckFanned, setDeckFanned] = createSignal(false);
  const canCaptureView = Boolean(desktopBridge()?.captureViewportImage);
  const [optimisticTurn, setOptimisticTurn] = createSignal<{ id: string; text: string; baseCount: number } | undefined>(
    undefined,
  );
  let textareaEl: HTMLTextAreaElement | undefined;
  let frontCardMeasureEl: HTMLElement | undefined;
  let frontCardHeightEl: HTMLDivElement | undefined;

  const live = createMemo(() => convState().live);
  const entries = createMemo(() => convState().entries);
  const pendingCount = createMemo(() => live()?.pending.length ?? 0);
  const hasPending = createMemo(() => pendingCount() > 0 && !props.session.reviewOf);
  const isWorking = createMemo(() => live()?.phase === 'working' || props.session.status === 'working');
  const isWaiting = createMemo(() => hasPending() || props.session.status === 'waiting');

  const rawTurnSummary = createMemo(() => extractLatestSkyTurn(entries(), live()));

  // Clear optimistic launch turn as soon as the real transcript advances past it.
  createEffect(
    () => ({
      count: rawTurnSummary().turnCount,
      latestPrompt: rawTurnSummary().promptText,
      opt: optimisticTurn(),
    }),
    ({ count, latestPrompt, opt }) => {
      if (!opt) return;
      if (count > opt.baseCount || (latestPrompt && latestPrompt === opt.text)) {
        setOptimisticTurn(undefined);
      }
    },
  );

  // Merge any in-flight optimistic turn so hitting Enter springs the prior turn back on frame 0.
  const deckTurns = createMemo<SkyTurnCard[]>(() => {
    const base = rawTurnSummary().recentTurns;
    const opt = optimisticTurn();
    if (!opt) return base;
    const fresh: SkyTurnCard = {
      id: opt.id,
      promptText: opt.text,
      tools: [],
      extraTools: 0,
      streaming: false,
      statusText: 'Sending…',
    };
    return [...base.slice(-1), fresh];
  });

  const totalTurnCount = createMemo(() => {
    const base = rawTurnSummary().turnCount;
    return optimisticTurn() ? base + 1 : base;
  });

  const sessionTitle = createMemo(() => plainTitle(props.session.title));
  const backendName = createMemo(() => backendLabel(props.session.backend ?? 'claude'));
  const isReadOnly = createMemo(() => Boolean(props.session.reviewOf) || isUnpaired());

  const effectiveHud = createMemo<ImmersiveHudState>(() => {
    if (hasPending() && props.hud === 'collapsed') return 'card';
    return props.hud;
  });

  const isTypingMode = createMemo(() => inputFocused() || draft().trim().length > 0);

  // Reset fanned deck when collapsing back to the ribbon.
  createEffect(
    () => effectiveHud(),
    (mode) => {
      if (mode !== 'card') setDeckFanned(false);
    },
  );

  // Smoothly animate the front card's height as streaming text & tool pills arrive (f_10 -> f_18 -> f_24).
  createEffect(
    () => effectiveHud() === 'card' && !deckFanned(),
    (active) => {
      if (!active) {
        if (frontCardHeightEl) frontCardHeightEl.style.height = '';
        return;
      }
      const measure = frontCardMeasureEl;
      const box = frontCardHeightEl;
      if (!measure || !box) return;
      const syncHeight = () => {
        const h = Math.ceil(measure.getBoundingClientRect().height);
        if (h > 0) box.style.height = `${h}px`;
      };
      syncHeight();
      const ro = new ResizeObserver(syncHeight);
      ro.observe(measure);
      return () => {
        ro.disconnect();
        box.style.height = '';
      };
    },
  );

  createEffect(
    () => hasPending(),
    (pending) => {
      props.onPendingChange(pending);
    },
  );

  createEffect(
    () => isTypingMode(),
    (active) => {
      props.onDraftActiveChange(active);
    },
  );

  // Auto-size the borderless multi-line textarea cleanly (1 line -> up to 4 lines like Sky f_06).
  const resizeTextarea = () => {
    const el = textareaEl;
    if (!el) return;
    el.style.height = 'auto';
    el.style.height = `${Math.min(el.scrollHeight, 108)}px`;
  };

  createEffect(
    () => draft(),
    () => resizeTextarea(),
  );

  onSettled(() => () => {
    props.onPendingChange(false);
    props.onDraftActiveChange(false);
  });

  const submitPrompt = async () => {
    const text = draft().trim();
    if (!text || isReadOnly()) return;
    const includeView = attachView();
    setAttachView(false);
    setVoiceErr(undefined);
    setDeckFanned(false);
    setOptimisticTurn({
      id: `opt-${Date.now()}`,
      text,
      baseCount: rawTurnSummary().turnCount,
    });
    setDraft('');
    if (textareaEl) {
      textareaEl.style.height = 'auto';
      textareaEl.blur();
    }
    setImmersiveHud('card');

    const attachments: Attachment[] = [];
    if (includeView) {
      try {
        const snap = await desktopBridge()?.captureViewportImage?.();
        if (snap) attachments.push(snap);
      } catch {
        // Proceed cleanly without snapshot if capture fails.
      }
    }
    const payloadText = props.viewContext ? `${props.viewContext}\n\n${text}` : text;
    outboxFor(props.session.id).send(payloadText, attachments);
  };

  const handleTranscript = (text: string) => {
    const clean = text.trim();
    if (!clean) return;
    setVoiceErr(undefined);
    props.onWake();
    setDraft((prev) => (prev.trim() ? `${prev.trim()} ${clean}` : clean));
    textareaEl?.focus();
  };

  const effectiveQuiet = createMemo(
    () => props.quiet && effectiveHud() === 'collapsed' && !hasPending() && !isTypingMode(),
  );

  const hasBackTurn = createMemo(() => deckTurns().length > 1);
  const backTurn = createMemo<SkyTurnCard | undefined>(() =>
    hasBackTurn() ? deckTurns()[deckTurns().length - 2] : undefined,
  );
  const frontTurn = createMemo<SkyTurnCard>(() => deckTurns()[deckTurns().length - 1]!);

  const renderTurnBody = (turn: SkyTurnCard, isLatest: boolean) => {
    const isTurnActive = () => isLatest && (turn.streaming || Boolean(turn.statusText) || (isWorking() && !turn.replyText));
    return (
      <>
        <button
          type="button"
          class="sky-turn-head"
          onClick={() => {
            if (!isLatest) {
              setDeckFanned(false);
            } else if (deckFanned()) {
              setDeckFanned(false);
            } else {
              toggleImmersiveHud();
            }
          }}
        >
          <Show
            when={isTurnActive()}
            fallback={<ChevronDownTiny />}
          >
            <span class={['sky-mark', { 'is-waiting': isWaiting(), 'is-working': !isWaiting() }]} aria-hidden="true" />
          </Show>
          <span class="sky-turn-prompt-text">
            {turn.promptText ?? sessionTitle()}
          </span>
        </button>

        <Show when={turn.tools.length > 0}>
          <div class="sky-tools">
            <For each={turn.tools}>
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
            <Show when={turn.extraTools > 0}>
              <span class="sky-tool-pill sky-tool-more">+{turn.extraTools}</span>
            </Show>
          </div>
        </Show>

        <Show when={isLatest && hasPending() && live()}>
          {(lv) => (
            <div class="sky-pending-wrap">
              <PendingCards sessionId={props.session.id} live={lv()} cwd={props.session.cwd} />
            </div>
          )}
        </Show>

        <Show when={turn.replyText || turn.statusText || (!hasPending() && !isLatest)}>
          <div class="sky-turn-reply">
            <Show
              when={turn.replyText}
              fallback={
                <Show when={turn.statusText}>
                  {(st) => (
                    <div class="sky-turn-working">
                      <span class="sky-working-dot" aria-hidden="true" />
                      <span>{st()}</span>
                    </div>
                  )}
                </Show>
              }
            >
              {(reply) => <Markdown text={reply()} streaming={turn.streaming} />}
            </Show>
          </div>
        </Show>
      </>
    );
  };

  return (
    <>
      <Show when={hasPending()}>
        <div class="immersive-approval-scrim" aria-hidden="true" />
      </Show>

      <div
        class={[
          'sky-dock',
          {
            'is-card': effectiveHud() === 'card',
            'is-fanned': effectiveHud() === 'card' && deckFanned(),
            'is-history': effectiveHud() === 'history',
            'is-typing': isTypingMode(),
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
        {/* Mode 1: Physical Wallet-Style Fluid Card Deck */}
        <Show when={effectiveHud() === 'card'}>
          <div class={['sky-deck', { 'is-fanned': deckFanned(), 'has-back': hasBackTurn() }]}>
            {/* Earlier Turn Card: tucked physically behind the top edge (`scale(0.94)`), springs open on click! */}
            <Show when={backTurn()}>
              {(prev) => (
                <div
                  class={['sky-card-shell', 'sky-deck-back', { 'is-fanned': deckFanned() }]}
                  onClick={() => {
                    if (!deckFanned()) setDeckFanned(true);
                  }}
                >
                  <section
                    class="sky-card sky-card-turn"
                    aria-label={deckFanned() ? (prev().promptText ?? 'Previous turn') : 'Show previous turn'}
                  >
                    {renderTurnBody(prev(), false)}
                  </section>
                </div>
              )}
            </Show>

            {/* Front Active Turn Card: smooth spring height growth as response streams */}
            <div class="sky-card-shell sky-deck-front">
              <div ref={(el) => (frontCardHeightEl = el)} class="sky-card sky-card-height-shell">
                <section
                  ref={(el) => (frontCardMeasureEl = el)}
                  class="sky-card-turn"
                  aria-label={frontTurn().promptText ?? sessionTitle()}
                >
                  {renderTurnBody(frontTurn(), true)}
                </section>
              </div>
            </div>
          </div>
        </Show>

        {/* Mode 2: Full Scrollable Thread History inside the same Luminous Sky Slab */}
        <Show when={effectiveHud() === 'history'}>
          <div class="sky-card-shell">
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
                        title="Back to turn cards (Esc)"
                        onClick={() => setImmersiveHud('card')}
                      >
                        Cards
                      </button>
                    }
                    onOpenCompanionSession={props.onOpenCompanionSession}
                  />
                )}
              </Show>
            </section>
          </div>
        </Show>

        {/* Floating Luminous Sky Capsule — auto-growing prompt + micro-pills */}
        <div class={['sky-bar', { 'is-typing': isTypingMode() }]} role="region" aria-label="Floating prompt and actions">
          <button
            type="button"
            class="sky-orb-btn"
            title={effectiveHud() === 'collapsed' ? `Show ${sessionTitle()} cards` : 'Hide cards'}
            aria-label={effectiveHud() === 'collapsed' ? 'Show turn cards' : 'Hide turn cards'}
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
          </button>

          <Show
            when={!isReadOnly()}
            fallback={
              <button
                type="button"
                class="sky-bar-brand-label"
                onClick={() => toggleImmersiveHud()}
              >
                SUPERSPACE
              </button>
            }
          >
            <Show
              when={isTypingMode()}
              fallback={
                <button
                  type="button"
                  class="sky-bar-brand-label"
                  title="Click to type a prompt"
                  onClick={() => {
                    setInputFocused(true);
                    props.onWake();
                    queueMicrotask(() => textareaEl?.focus());
                  }}
                >
                  {isWaiting() ? 'NEEDS APPROVAL' : isWorking() ? 'WORKING…' : 'SUPERSPACE'}
                </button>
              }
            >
              <form
                class="sky-ribbon-form"
                onSubmit={(e) => {
                  e.preventDefault();
                  void submitPrompt();
                }}
              >
                <textarea
                  ref={(el) => (textareaEl = el)}
                  rows={1}
                  class="sky-ribbon-input"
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
                    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
                      e.preventDefault();
                      void submitPrompt();
                      return;
                    }
                    if (e.key === 'Escape') {
                      e.stopPropagation();
                      if (draft().trim()) {
                        setDraft('');
                      } else {
                        textareaEl?.blur();
                        setInputFocused(false);
                        setImmersiveQuiet(true);
                      }
                    }
                  }}
                />
                <Show when={canCaptureView && isTypingMode()}>
                  <button
                    type="button"
                    class={['sky-action-pill', 'sky-view-chip', { 'is-active': attachView() }]}
                    title={attachView() ? 'Will attach live view snapshot (click to remove)' : 'Attach live view snapshot'}
                    aria-pressed={attachView() ? 'true' : 'false'}
                    onMouseDown={(e) => e.preventDefault()}
                    onClick={() => setAttachView((v) => !v)}
                  >
                    <EyeTinyIcon />
                    <span>{attachView() ? 'View on' : 'See view'}</span>
                  </button>
                </Show>
                <Show when={draft().trim().length > 0}>
                  <button type="submit" class="sky-ribbon-send" title="Send (Enter)" aria-label="Send message">
                    <SendArrowIcon />
                  </button>
                </Show>
              </form>
            </Show>
          </Show>

          <Show when={!isTypingMode()}>
            <div class="sky-micro-pills" role="toolbar" aria-label="Floating workspace actions">
              <Show when={!isReadOnly()}>
                <div class="sky-action-pill sky-action-voice">
                  <VoiceButton
                    hint={props.session.project.name}
                    onTranscript={handleTranscript}
                    onError={(msg) => setVoiceErr(msg)}
                  />
                </div>
              </Show>

              <Show when={!isReadOnly() && canCaptureView}>
                <button
                  type="button"
                  class={['sky-action-pill', { 'is-active': attachView() }]}
                  title={attachView() ? 'Live view snapshot will attach to your next message' : 'Attach a live snapshot of this view to your next message'}
                  aria-pressed={attachView() ? 'true' : 'false'}
                  onClick={() => {
                    setAttachView((v) => !v);
                    setInputFocused(true);
                    props.onWake();
                    queueMicrotask(() => textareaEl?.focus());
                  }}
                >
                  <EyeTinyIcon />
                  <span>{attachView() ? 'View on' : 'See view'}</span>
                </button>
              </Show>

              <button
                type="button"
                class={['sky-action-pill', { 'is-active': effectiveHud() === 'history' || deckFanned() }]}
                title={
                  effectiveHud() === 'history'
                    ? 'Show turn cards'
                    : hasBackTurn() && !deckFanned()
                      ? 'Unstack previous turn'
                      : 'Show full conversation history'
                }
                onClick={() => {
                  if (effectiveHud() === 'history') {
                    setImmersiveHud('card');
                  } else if (effectiveHud() === 'card' && hasBackTurn() && !deckFanned()) {
                    setDeckFanned(true);
                  } else {
                    setImmersiveHud('history');
                  }
                }}
              >
                <HistoryIcon />
                <span>
                  {effectiveHud() === 'history'
                    ? 'Cards'
                    : totalTurnCount() > 1
                      ? `History ${totalTurnCount()}`
                      : 'History'}
                </span>
              </button>

              <button
                type="button"
                class="sky-action-pill"
                title={`Active model: ${backendName()}`}
                onClick={() => setImmersiveHud(effectiveHud() === 'collapsed' ? 'card' : 'history')}
              >
                <span>{backendName()}</span>
              </button>

              <Show when={effectiveHud() !== 'collapsed' && !hasPending()}>
                <button
                  type="button"
                  class="sky-action-pill"
                  title="Hide cards (Esc)"
                  onClick={() => setImmersiveHud('collapsed')}
                >
                  <span>Hide</span>
                </button>
              </Show>
            </div>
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
  const exiting = createMemo(() => state().exiting);

  const [pointerInHud, setPointerInHud] = createSignal(false);
  const [draftActive, setDraftActive] = createSignal(false);
  const [hasPending, setHasPending] = createSignal(false);
  const [pinchOutProgress, setPinchOutProgress] = createSignal(0);
  const [pinchOutGeo, setPinchOutGeo] = createSignal<SpatialFlipGeometry | undefined>(undefined);
  const [morphPhase, setMorphPhase] = createSignal<'pre-enter' | 'entering' | 'open' | 'exiting'>('open');
  const [morphGeo, setMorphGeo] = createSignal<SpatialFlipGeometry | undefined>(undefined);
  const [restoring, setRestoring] = createSignal(false);

  let pendingActive = false;
  let idleTimer: ReturnType<typeof setTimeout> | undefined;
  let pinchOutAccum = 0;
  let pinchOutTimer: ReturnType<typeof setTimeout> | undefined;
  let morphTimer: ReturnType<typeof setTimeout> | undefined;
  let morphRaf1 = 0;
  let morphRaf2 = 0;

  const clearMorphTimers = () => {
    if (morphTimer !== undefined) {
      clearTimeout(morphTimer);
      morphTimer = undefined;
    }
    if (morphRaf1) {
      cancelAnimationFrame(morphRaf1);
      morphRaf1 = 0;
    }
    if (morphRaf2) {
      cancelAnimationFrame(morphRaf2);
      morphRaf2 = 0;
    }
  };

  // Drive genuine shared-element FLIP enter & exit spring transitions.
  createEffect(
    () => ({
      slotId: slot()?.id,
      isExiting: exiting(),
    }),
    ({ slotId, isExiting }) => {
      clearMorphTimers();
      if (!slotId) {
        setMorphPhase('open');
        setMorphGeo(undefined);
        return;
      }
      const reduced =
        typeof window !== 'undefined' &&
        typeof window.matchMedia === 'function' &&
        window.matchMedia('(prefers-reduced-motion: reduce)').matches;
      const rect = state().sourceRect ?? measureSlotRect(slotId);
      const geo =
        rect && typeof window !== 'undefined'
          ? computeSpatialFlip(rect, window.innerWidth, window.innerHeight, 14)
          : undefined;

      if (isExiting) {
        if (reduced || !geo) {
          finalizeExitImmersive();
          return;
        }
        setMorphGeo(geo);
        setMorphPhase('exiting');
        morphTimer = setTimeout(() => {
          morphTimer = undefined;
          finalizeExitImmersive();
        }, 330);
        return;
      }

      if (reduced || !geo) {
        setMorphGeo(undefined);
        setMorphPhase('open');
        return;
      }

      // Frame 0: lock canvas pixel-for-pixel onto the originating slot rect, then spring to fullscreen.
      setMorphGeo(geo);
      setMorphPhase('pre-enter');
      morphRaf1 = requestAnimationFrame(() => {
        morphRaf1 = 0;
        // Force style commit at the slot rect before transitioning to full viewport.
        if (canvasEl) void canvasEl.offsetWidth;
        morphRaf2 = requestAnimationFrame(() => {
          morphRaf2 = 0;
          setMorphPhase('entering');
          morphTimer = setTimeout(() => {
            morphTimer = undefined;
            setMorphPhase('open');
            setMorphGeo(undefined);
          }, 440);
        });
      });
    },
  );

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
    const resetPinchOut = () => {
      if (pinchOutTimer !== undefined) {
        clearTimeout(pinchOutTimer);
        pinchOutTimer = undefined;
      }
      pinchOutAccum = 0;
      setPinchOutProgress(0);
      setPinchOutGeo(undefined);
    };
    const onWheel = (e: WheelEvent) => {
      const cur = immersiveStore.get();
      if (!e.ctrlKey || !cur.slot || cur.exiting) return;
      e.preventDefault();
      if (e.deltaY <= 0) {
        pinchOutAccum = Math.max(0, pinchOutAccum + e.deltaY);
        const p = 1 - Math.exp(-pinchOutAccum / 34);
        setPinchOutProgress(p);
        if (pinchOutAccum <= 0.5) resetPinchOut();
        return;
      }
      if (!pinchOutGeo()) {
        const rect = measureSlotRect(cur.slot.id) ?? cur.sourceRect;
        if (rect) {
          setPinchOutGeo(computeSpatialFlip(rect, window.innerWidth, window.innerHeight, 14));
        }
      }
      pinchOutAccum = Math.min(52, pinchOutAccum + e.deltaY);
      const p = 1 - Math.exp(-pinchOutAccum / 34);
      setPinchOutProgress(p);
      if (pinchOutTimer !== undefined) clearTimeout(pinchOutTimer);
      pinchOutTimer = setTimeout(resetPinchOut, 210);
      if (pinchOutAccum >= 26) {
        if (pinchOutTimer !== undefined) {
          clearTimeout(pinchOutTimer);
          pinchOutTimer = undefined;
        }
        pinchOutAccum = 0;
        setPinchOutProgress(0);
        setPinchOutGeo(undefined);
        exitImmersive();
      }
    };
    window.addEventListener('wheel', onWheel, { passive: false });
    return () => {
      clearIdleTimer();
      clearMorphTimers();
      resetPinchOut();
      window.removeEventListener('blur', onWindowBlur);
      window.removeEventListener('pointermove', onPointerMove);
      window.removeEventListener('wheel', onWheel);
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

  const defaultSurfaceTone = createMemo<'dark' | 'light'>(() => {
    const s = slot();
    if (!s || s.kind === 'terminal') return 'dark';
    if (isFlowArtifact()) {
      const light =
        typeof document !== 'undefined' &&
        (document.documentElement.dataset.theme === 'light' ||
          (document.documentElement.dataset.theme !== 'dark' &&
            typeof matchMedia === 'function' &&
            matchMedia('(prefers-color-scheme: light)').matches));
      return light ? 'light' : 'dark';
    }
    return 'dark';
  });

  const [probedTone, setProbedTone] = createSignal<'dark' | 'light' | undefined>(undefined);
  const surfaceTone = createMemo<'dark' | 'light'>(() => probedTone() ?? defaultSurfaceTone());

  let rootEl: HTMLDivElement | undefined;
  let canvasEl: HTMLDivElement | undefined;
  let probeTimer: ReturnType<typeof setTimeout> | undefined;
  let probeSeq = 0;

  const scheduleBackdropProbe = (delayMs = 240) => {
    const sampler = desktopBridge()?.sampleBackdropLuminance;
    if (!sampler) return;
    if (probeTimer) clearTimeout(probeTimer);
    probeTimer = setTimeout(() => {
      probeTimer = undefined;
      const root = rootEl;
      if (!root || !immersiveStore.get().slot) return;
      const bar = root.querySelector<HTMLElement>('.sky-bar');
      const dockRect = bar?.getBoundingClientRect();
      // Sample an unobstructed 18px strip directly above the borderless bar (or beside the dock if a card is open).
      const hasCard = Boolean(root.querySelector('.sky-card'));
      const vw = window.innerWidth;
      const vh = window.innerHeight;
      const rect = dockRect && dockRect.width > 20
        ? hasCard
          ? {
              x: Math.max(12, dockRect.left > 84 ? dockRect.left - 72 : Math.min(vw - 76, dockRect.right + 16)),
              y: Math.max(48, dockRect.top - 4),
              width: 56,
              height: 28,
            }
          : {
              x: Math.max(16, dockRect.left),
              y: Math.max(48, dockRect.top - 26),
              width: Math.min(vw - 32, Math.max(120, dockRect.width)),
              height: 18,
            }
        : {
            x: Math.round(vw * 0.3),
            y: Math.max(48, vh - 84),
            width: Math.round(vw * 0.4),
            height: 18,
          };
      const seq = ++probeSeq;
      void sampler(rect)
        .then((res) => {
          if (seq !== probeSeq || !res) return;
          setProbedTone(res.tone);
        })
        .catch(() => {});
    }, delayMs);
  };

  // Re-probe real backdrop pixels only on slot/artifact/widget switch (never in a 60fps loop).
  createEffect(
    () => ({
      s: slot(),
      artId: resolvedArtifact()?.id,
      artUpdated: resolvedArtifact()?.updatedAt,
      widId: resolvedWidget()?.id,
    }),
    ({ s }) => {
      setProbedTone(undefined);
      if (s) {
        scheduleBackdropProbe(260);
      }
    },
  );

  onSettled(() => {
    const onResize = () => scheduleBackdropProbe(220);
    window.addEventListener('resize', onResize, { passive: true });
    return () => {
      if (probeTimer) clearTimeout(probeTimer);
      window.removeEventListener('resize', onResize);
    };
  });

  const activeViewContext = createMemo<string | undefined>(() => {
    const s = slot();
    if (!s) return undefined;
    const art = resolvedArtifact();
    if (art) {
      const canPatch = art.kind === 'visual' || art.kind === 'document' || art.kind === 'surface';
      const hint = canPatch
        ? 'call read_artifact to inspect or patch_artifact to edit in place'
        : 'call read_artifact to inspect metadata';
      return `[Viewing "${art.title}" (id: ${art.id}, kind: ${art.kind}, rev: ${art.revision}) — ${hint}]`;
    }
    return `[Viewing "${heading()}" (${s.kind})]`;
  });

  const canUndoArtifact = createMemo(() => {
    const art = resolvedArtifact();
    return (
      Boolean(art) &&
      art!.revision > 1 &&
      (art!.kind === 'visual' || art!.kind === 'document' || art!.kind === 'surface')
    );
  });

  const undoImmersedArtifact = async () => {
    const art = resolvedArtifact();
    if (!art || restoring()) return;
    const spaceId = props.missionCtx?.spaceId || 'main';
    setRestoring(true);
    try {
      const resp = await fetch(
        `/api/spaces/${encodeURIComponent(spaceId)}/artifacts/${encodeURIComponent(art.id)}/revisions`,
      );
      if (!resp.ok) return;
      const res = (await resp.json()) as { revisions?: Array<{ revision: number }> };
      const prevRev = res.revisions?.[0]?.revision;
      if (!prevRev) return;
      await post(`/api/spaces/${encodeURIComponent(spaceId)}/artifacts/${encodeURIComponent(art.id)}/restore`, {
        revision: prevRev,
      });
    } catch {
      // Ignore transient restore error.
    } finally {
      setRestoring(false);
    }
  };

  const canvasStyle = createMemo<Record<string, string> | undefined>(() => {
    const p = pinchOutProgress();
    if (p > 0) {
      const geo = pinchOutGeo();
      if (geo) return formatSpatialFlipStyle(geo, p * 0.56);
      return {
        transform: `scale(${(1 - p * 0.08).toFixed(4)})`,
        'clip-path': `inset(0px 0px 0px 0px round ${Math.round(p * 18)}px)`,
      };
    }
    const phase = morphPhase();
    const geo = morphGeo();
    if (phase === 'pre-enter' && geo) {
      return formatSpatialFlipStyle(geo, 1);
    }
    if (phase === 'entering') {
      return {
        transform: 'translate3d(0px, 0px, 0) scale(1)',
        'clip-path': 'inset(0px 0px 0px 0px round 0px)',
      };
    }
    if (phase === 'exiting' && geo) {
      return formatSpatialFlipStyle(geo, 1);
    }
    return undefined;
  });

  const backdropOpacity = createMemo<number>(() => {
    const p = pinchOutProgress();
    if (p > 0) return Math.max(0.12, 1 - p * 0.72);
    const phase = morphPhase();
    if (phase === 'pre-enter' || phase === 'exiting') return 0;
    return 1;
  });

  const hudMorphHidden = createMemo(() => {
    const phase = morphPhase();
    return phase === 'pre-enter' || phase === 'exiting' || pinchOutProgress() > 0.14;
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
          ref={(el) => (rootEl = el)}
          class={[
            'immersive-root',
            {
              'is-quiet': quiet() && hud() === 'collapsed' && !hasPending() && !draftActive(),
              'is-flow': isFlowArtifact(),
              'is-hud-expanded': hud() !== 'collapsed',
              'is-surface-light': surfaceTone() === 'light',
              'is-morph-pre-enter': morphPhase() === 'pre-enter',
              'is-morph-entering': morphPhase() === 'entering',
              'is-morph-exiting': morphPhase() === 'exiting',
              'is-hud-morph-hidden': hudMorphHidden(),
            },
          ]}
          role="region"
          aria-label={`Immersive view: ${heading()}`}
          data-immersive-kind={activeSlot().kind}
        >
          {/* Spatial backdrop scrim that fades cleanly to reveal the stage underneath during zoom */}
          <div
            class={['immersive-scrim', { 'is-pinching': pinchOutProgress() > 0 }]}
            style={{ opacity: String(backdropOpacity()) }}
            aria-hidden="true"
          />

          {/* Layer 0: Full-Bleed Background Artifact */}
          <div
            ref={(el) => (canvasEl = el)}
            class={[
              'immersive-canvas',
              {
                'is-pinching-out': pinchOutProgress() > 0,
                'is-pre-enter': morphPhase() === 'pre-enter',
                'is-entering': morphPhase() === 'entering',
                'is-exiting': morphPhase() === 'exiting',
              },
            ]}
            style={canvasStyle()}
            onPointerDown={handleCanvasInteract}
            onScroll={() => scheduleBackdropProbe(220)}
          >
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
              title="Zoom out to workspace (Pinch in, Esc, or ⌘⇧F)"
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
            <Show when={canUndoArtifact() ? resolvedArtifact() : undefined}>
              {(art) => (
                <button
                  type="button"
                  class="immersive-exit-pill immersive-undo-pill"
                  disabled={restoring()}
                  title={`Undo last edit (v${art().revision} → previous)`}
                  aria-label={`Undo last edit on ${heading()}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    void undoImmersedArtifact();
                  }}
                >
                  <UndoIcon size={12} />
                  <span>Undo v{art().revision}</span>
                </button>
              )}
            </Show>
          </div>

          {/* Layer 2 & 3: Sky Fluid Card Deck + Borderless Glowing Bar */}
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
                    class="sky-bar sky-new-agent-btn"
                    onClick={() => {
                      exitImmersive();
                      props.onOpenNewAgent?.();
                    }}
                  >
                    <PlusIcon size={14} />
                    <span>New Agent</span>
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
                    viewContext={activeViewContext()}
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
