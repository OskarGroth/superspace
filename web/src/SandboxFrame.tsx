// Opaque-origin sandboxed frame for agent-generated inline visuals, interactive HTML/JS/Canvas
// artifacts, and pure-TS Mermaid diagrams.
//
// Security invariants:
// - Always wrapped in persistent host-owned chrome so agent content can never masquerade as
//   Superspace controls.
// - Static HTML & Mermaid use `sandbox=""` (zero scripts, zero same-origin, zero navigation,
//   zero popups, zero forms, zero network).
// - Interactive artifacts use `sandbox="allow-scripts"` — NEVER `allow-same-origin` — keeping an
//   opaque `null` origin with zero access to Superspace storage, pairing key, cookies, or DOM,
//   paired with a strict zero-network CSP `<meta>` placed first in `<head>`.

import { createEffect, createMemo, createSignal, onSettled, Show } from 'solid-js';
import type { JSX } from '@solidjs/web';
import type { ArtifactIntent, VisualAppearance } from '../../shared/types.ts';
import { detectVisualAppearance } from '../../shared/types.ts';
import {
  buildInteractiveDocument,
  buildSandboxedDocument,
  clampVisualHeight,
  DEFAULT_VISUAL_HEIGHT,
  INTENT_INITIAL_ARM_MS,
  INTENT_RATE_LIMIT_MS,
  INTENT_REPLACE_ARM_MS,
  MAX_VISUAL_BYTES,
  parseArtifactIntent,
  renderMermaidSvg,
} from './sandbox.ts';
import './construct/filePreview.css';

const THEME_KEYS = [
  '--bg',
  '--surface',
  '--text',
  '--text-2',
  '--muted',
  '--faint',
  '--line',
  '--fill',
  '--accent',
  '--needs-you',
  '--add-bg',
  '--add-fg',
  '--del-bg',
  '--del-fg',
  '--error',
] as const;

type ViewportPreset = 'auto' | 'tablet' | 'mobile';

function readTheme(): { vars: Record<string, string>; scheme: 'light' | 'dark' } {
  const cs = getComputedStyle(document.documentElement);
  const vars: Record<string, string> = {};
  for (const key of THEME_KEYS) {
    const val = cs.getPropertyValue(key).trim();
    if (val) vars[key] = val;
  }
  const attr = document.documentElement.dataset.theme;
  const dark = attr === 'dark' || (attr !== 'light' && matchMedia('(prefers-color-scheme: dark)').matches);
  return { vars, scheme: dark ? 'dark' : 'light' };
}

function escapeHtmlText(text: string): string {
  return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function makeInstanceToken(): string {
  try {
    return crypto.randomUUID().replace(/-/g, '');
  } catch {
    return `${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 12)}`;
  }
}

export interface SandboxFrameProps {
  html: string;
  title?: string;
  height?: number;
  interactive?: boolean;
  appearance?: VisualAppearance;
  mermaid?: string;
  fillPane?: boolean;
  /** Optional host callback invoked ONLY after Oskar explicitly confirms an emitted intent. */
  onIntent?: (intent: ArtifactIntent, expectedTargetSessionId?: string) => void;
  /** Optional active thread ID bound to the reviewed intent confirmation. */
  targetSessionId?: string;
  /** Optional active thread title shown in the host intent confirmation button. */
  targetSessionTitle?: string;
}

type ReviewedIntent = {
  intent: ArtifactIntent;
  targetSessionId?: string;
  targetSessionTitle?: string;
};

export function SandboxFrame(props: SandboxFrameProps) {
  let stageEl: HTMLDivElement | undefined;
  let frameEl: HTMLIFrameElement | undefined;
  let instanceToken = makeInstanceToken();
  let activeInteractive: boolean | undefined;
  let stagedFrame: HTMLIFrameElement | undefined;
  let swapTimer: ReturnType<typeof setTimeout> | undefined;
  let swapSeq = 0;

  const [showSource, setShowSource] = createSignal(false);
  const [expanded, setExpanded] = createSignal(false);
  const [fullscreen, setFullscreen] = createSignal(false);
  const [viewport, setViewport] = createSignal<ViewportPreset>('auto');
  const [themeRev, setThemeRev] = createSignal(0);
  const [autoHeight, setAutoHeight] = createSignal<number | undefined>(undefined);
  const [pendingReviewed, setPendingReviewed] = createSignal<ReviewedIntent | undefined>(undefined);
  const [intentArmed, setIntentArmed] = createSignal(false);
  const [sentNotice, setSentNotice] = createSignal(false);
  let sentTimer: ReturnType<typeof setTimeout> | undefined;
  let armTimer: ReturnType<typeof setTimeout> | undefined;
  let lastIntentAt = 0;
  // Tracks the exact ReviewedIntent snapshot active at pointerdown/keydown so a gesture
  // that began while disarmed or before a replacement/destination shift can never confirm.
  let pressedReviewed: ReviewedIntent | null | undefined;

  const clearIntentTimers = () => {
    if (sentTimer !== undefined) {
      clearTimeout(sentTimer);
      sentTimer = undefined;
    }
    if (armTimer !== undefined) {
      clearTimeout(armTimer);
      armTimer = undefined;
    }
  };

  const armReviewedIntent = (next: ReviewedIntent, delayMs: number) => {
    clearIntentTimers();
    if (pressedReviewed !== undefined) pressedReviewed = null;
    setSentNotice(false);
    setIntentArmed(false);
    setPendingReviewed(next);
    armTimer = setTimeout(() => {
      armTimer = undefined;
      if (pendingReviewed() === next) setIntentArmed(true);
    }, delayMs);
  };

  const resetPendingIntent = () => {
    clearIntentTimers();
    pressedReviewed = undefined;
    setPendingReviewed(undefined);
    setIntentArmed(false);
    setSentNotice(false);
  };

  const isMermaid = createMemo(() => props.mermaid !== undefined);
  const isInteractive = createMemo(() => Boolean(props.interactive) && !isMermaid());
  const resolvedAppearance = createMemo<VisualAppearance>(() =>
    isMermaid() ? 'system' : (props.appearance ?? detectVisualAppearance(props.html)),
  );

  const sendLabel = createMemo(() => {
    if (!props.onIntent) return 'Open a thread to send';
    const title = pendingReviewed()?.targetSessionTitle ?? props.targetSessionTitle;
    return title ? `Send to ${title}` : 'Send to thread';
  });

  const handleSendGestureStart = () => {
    pressedReviewed = intentArmed() ? (pendingReviewed() ?? null) : null;
  };

  const handleSendGestureKeyDown = (e: KeyboardEvent) => {
    if (e.key === 'Enter' || e.key === ' ') {
      if (e.repeat) {
        pressedReviewed = null;
        return;
      }
      if (pressedReviewed === undefined) {
        pressedReviewed = intentArmed() ? (pendingReviewed() ?? null) : null;
      }
    }
  };

  const handleSendGestureCancel = () => {
    pressedReviewed = undefined;
  };

  const handleSendIntent = () => {
    const reviewed = pendingReviewed();
    const onIntent = props.onIntent;
    const pressed = pressedReviewed;
    pressedReviewed = undefined;
    if (!reviewed || !onIntent || !intentArmed()) return;
    if (pressed === null || (pressed !== undefined && pressed !== reviewed)) return;
    if (props.targetSessionId !== reviewed.targetSessionId) return;
    onIntent(reviewed.intent, reviewed.targetSessionId);
    clearIntentTimers();
    setPendingReviewed(undefined);
    setIntentArmed(false);
    setSentNotice(true);
    sentTimer = setTimeout(() => {
      sentTimer = undefined;
      setSentNotice(false);
    }, 1600);
  };

  const handleDismissIntent = () => {
    resetPendingIntent();
  };

  const pillLabel = createMemo(() => {
    if (isMermaid()) return 'Mermaid diagram';
    if (isInteractive()) return 'Interactive artifact';
    return 'Sandboxed visual';
  });

  const sourceText = createMemo(() => (isMermaid() ? (props.mermaid ?? '') : props.html));

  const postThemeToFrame = () => {
    if (!frameEl?.contentWindow) return;
    const { vars, scheme } = readTheme();
    try {
      frameEl.contentWindow.postMessage({ type: 'superspace-theme', vars, scheme }, '*');
    } catch {
      // Ignore if iframe is detached.
    }
  };

  const clearStagedSwap = () => {
    if (swapTimer !== undefined) {
      clearTimeout(swapTimer);
      swapTimer = undefined;
    }
    if (stagedFrame) {
      stagedFrame.remove();
      stagedFrame = undefined;
    }
  };

  const teardownFrames = () => {
    clearStagedSwap();
    if (frameEl) {
      frameEl.remove();
      frameEl = undefined;
    }
    activeInteractive = undefined;
  };

  // Follow live light/dark theme changes, verified interactive height posts, and Escape-to-close fullscreen.
  onSettled(() => {
    const mo = new MutationObserver(() => setThemeRev((n) => n + 1));
    mo.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
    const mq = matchMedia('(prefers-color-scheme: dark)');
    const onMq = () => setThemeRev((n) => n + 1);
    mq.addEventListener('change', onMq);

    const onMessage = (e: MessageEvent) => {
      if (!isInteractive()) return;
      if (!frameEl || e.source !== frameEl.contentWindow) return;
      const d = e.data as Record<string, unknown> | null;
      if (!d || typeof d !== 'object') return;
      if (d.token !== instanceToken) return;
      if (d.type === 'superspace-height') {
        if (typeof d.height !== 'number' || !Number.isFinite(d.height)) return;
        const clamped = Math.max(120, Math.min(800, Math.round(d.height)));
        setAutoHeight(clamped);
        return;
      }
      if (d.type === 'superspace-intent') {
        const parsed = parseArtifactIntent(d);
        if (!parsed) return;
        const prev = pendingReviewed();
        if (prev && prev.intent.action === parsed.action && prev.intent.detail === parsed.detail) return;
        const now = Date.now();
        if (now - lastIntentAt < INTENT_RATE_LIMIT_MS) return;
        lastIntentAt = now;
        const next: ReviewedIntent = {
          intent: parsed,
          targetSessionId: props.targetSessionId,
          targetSessionTitle: props.targetSessionTitle,
        };
        armReviewedIntent(next, prev ? INTENT_REPLACE_ARM_MS : INTENT_INITIAL_ARM_MS);
      }
    };
    window.addEventListener('message', onMessage);

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && fullscreen()) {
        setFullscreen(false);
      }
    };
    window.addEventListener('keydown', onKeyDown);

    return () => {
      clearIntentTimers();
      teardownFrames();
      mo.disconnect();
      mq.removeEventListener('change', onMq);
      window.removeEventListener('message', onMessage);
      window.removeEventListener('keydown', onKeyDown);
    };
  });

  // Invalidate and re-arm any pending confirmation if the destination thread changes in the background.
  createEffect(
    () => [props.targetSessionId, props.targetSessionTitle] as const,
    ([nextId, nextTitle]) => {
      const cur = pendingReviewed();
      if (!cur) return;
      if (cur.targetSessionId === nextId && cur.targetSessionTitle === nextTitle) return;
      armReviewedIntent(
        { intent: cur.intent, targetSessionId: nextId, targetSessionTitle: nextTitle },
        INTENT_REPLACE_ARM_MS,
      );
    },
  );

  // Clear any pending intent confirmation or sent notice when the artifact HTML changes.
  createEffect(
    () => props.html,
    () => {
      resetPendingIntent();
    },
  );

  const frameHeight = createMemo(() => {
    if (fullscreen() || props.fillPane) return undefined;
    const measured = isInteractive() ? autoHeight() : undefined;
    const base = measured ?? clampVisualHeight(props.height ?? DEFAULT_VISUAL_HEIGHT);
    return expanded() ? Math.min(900, Math.max(520, base * 2)) : base;
  });

  // Load `iframe.srcdoc` strictly via DOM property using double-buffered replacement when
  // updating an existing frame with the same execution policy (zero blank flash on patch_artifact).
  // In interactive mode (and static custom canvases), `themeRev()` is intentionally NOT tracked here
  // so live theme switches update CSS custom properties via postMessage without resetting widget JS state.
  createEffect(
    () =>
      [
        isInteractive(),
        isMermaid(),
        resolvedAppearance(),
        props.html,
        props.mermaid,
        showSource(),
        isInteractive() || resolvedAppearance() === 'custom' ? 0 : themeRev(),
      ] as const,
    ([interactive, mermaidMode, appearance, html, mermaidCode, source]) => {
      if (source) {
        teardownFrames();
        return;
      }
      if (!stageEl) return;
      const { vars, scheme } = readTheme();
      const nextToken = makeInstanceToken();
      let doc: string;
      try {
        if (mermaidMode) {
          const rendered = renderMermaidSvg(mermaidCode ?? '');
          if (rendered.svg) {
            doc = buildSandboxedDocument(rendered.svg, vars, scheme, 'system');
          } else {
            const note = escapeHtmlText(rendered.error ?? 'Unsupported Mermaid syntax.');
            const code = escapeHtmlText(mermaidCode ?? '');
            doc = buildSandboxedDocument(
              `<div style="font-size:12.5px;color:var(--muted);margin-bottom:8px">Mermaid preview fallback: ${note}</div>` +
                `<pre style="margin:0;padding:10px 12px;border-radius:8px;background:var(--fill);overflow:auto;font:12px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace">${code}</pre>`,
              vars,
              scheme,
              'system',
            );
          }
        } else if (interactive) {
          setAutoHeight(undefined);
          doc = buildInteractiveDocument(html, vars, scheme, nextToken, appearance);
        } else {
          doc = buildSandboxedDocument(html, vars, scheme, appearance);
        }
      } catch {
        doc = buildSandboxedDocument(
          '<p style="opacity:.65">Visual could not be rendered safely.</p>',
          vars,
          scheme,
          'system',
        );
      }

      const seq = ++swapSeq;
      clearStagedSwap();

      const nextFrame = document.createElement('iframe');
      nextFrame.className = 'sandbox-frame';
      nextFrame.title = props.title ?? pillLabel();
      nextFrame.setAttribute('sandbox', interactive ? 'allow-scripts' : '');
      nextFrame.referrerPolicy = 'no-referrer';
      const h = frameHeight();
      if (h !== undefined) nextFrame.style.height = `${h}px`;

      const canDoubleBuffer = Boolean(frameEl && frameEl.isConnected && activeInteractive === interactive);
      if (!canDoubleBuffer) {
        teardownFrames();
        frameEl = nextFrame;
        instanceToken = nextToken;
        activeInteractive = interactive;
        nextFrame.addEventListener(
          'load',
          () => {
            if (frameEl === nextFrame && interactive) postThemeToFrame();
          },
          { once: true },
        );
        // Set srcdoc BEFORE appending to DOM so no initial about:blank load fires and consumes the listener.
        nextFrame.srcdoc = doc;
        stageEl.appendChild(nextFrame);
        return;
      }

      // Stage behind the currently visible frame, then atomically promote on load (with bounded fallback).
      stagedFrame = nextFrame;
      nextFrame.classList.add('is-staging');
      const commitSwap = () => {
        if (seq !== swapSeq || stagedFrame !== nextFrame) return;
        if (swapTimer !== undefined) {
          clearTimeout(swapTimer);
          swapTimer = undefined;
        }
        stagedFrame = undefined;
        const prev = frameEl;
        nextFrame.classList.remove('is-staging');
        frameEl = nextFrame;
        instanceToken = nextToken;
        activeInteractive = interactive;
        if (prev && prev !== nextFrame) prev.remove();
        if (interactive) postThemeToFrame();
      };
      nextFrame.addEventListener(
        'load',
        () => {
          requestAnimationFrame(commitSwap);
        },
        { once: true },
      );
      swapTimer = setTimeout(commitSwap, 1200);
      nextFrame.srcdoc = doc;
      stageEl.appendChild(nextFrame);
    },
  );

  // Keep imperative iframe height synced when frameHeight() updates (resize / expand / fullscreen).
  createEffect(
    () => frameHeight(),
    (h) => {
      const val = h !== undefined ? `${h}px` : '';
      if (frameEl) frameEl.style.height = val;
      if (stagedFrame) stagedFrame.style.height = val;
    },
  );

  // Live theme sync for interactive artifacts via postMessage (preserves JS widget state).
  createEffect(
    () => [isInteractive(), themeRev(), showSource()] as const,
    ([interactive, , source]) => {
      if (!interactive || source) return;
      postThemeToFrame();
    },
  );

  const showViewportControls = createMemo(() => !showSource() && (isInteractive() || Boolean(props.fillPane)));

  return (
    <div
      class={[
        'sandbox-wrap',
        {
          'sandbox-fill': Boolean(props.fillPane),
          'sandbox-fullscreen': fullscreen(),
        },
      ]}
    >
      <div class="sandbox-bar">
        <span class="sandbox-label">
          <span class={['sandbox-pill', { 'sandbox-pill-interactive': isInteractive() }]}>{pillLabel()}</span>
          <Show when={props.title}>
            <span class="sandbox-title">{props.title}</span>
          </Show>
        </span>
        <span class="sandbox-actions">
          <Show when={showViewportControls()}>
            <span class="sandbox-vp-group" role="group" aria-label="Viewport width">
              <button
                type="button"
                class={['sandbox-vp-btn', { active: viewport() === 'auto' }]}
                onClick={() => setViewport('auto')}
              >
                Auto
              </button>
              <button
                type="button"
                class={['sandbox-vp-btn', { active: viewport() === 'tablet' }]}
                onClick={() => setViewport('tablet')}
              >
                768px
              </button>
              <button
                type="button"
                class={['sandbox-vp-btn', { active: viewport() === 'mobile' }]}
                onClick={() => setViewport('mobile')}
              >
                390px
              </button>
            </span>
          </Show>
          <Show when={!showSource() && !props.fillPane && !fullscreen()}>
            <button type="button" class="link small" onClick={() => setExpanded((v) => !v)}>
              {expanded() ? 'Compact' : 'Expand'}
            </button>
          </Show>
          <Show when={!showSource()}>
            <button type="button" class="link small" onClick={() => setFullscreen((v) => !v)}>
              {fullscreen() ? 'Exit' : 'Fullscreen'}
            </button>
          </Show>
          <button type="button" class="link small" onClick={() => setShowSource((v) => !v)}>
            {showSource() ? 'Visual' : 'Source'}
          </button>
        </span>
      </div>
      <Show
        when={!showSource()}
        fallback={<pre class="code-block sandbox-source">{sourceText()}</pre>}
      >
        <div
          ref={(el) => (stageEl = el)}
          class={[
            'sandbox-stage',
            {
              'sandbox-stage-tablet': viewport() === 'tablet',
              'sandbox-stage-mobile': viewport() === 'mobile',
              'sandbox-stage-fill': Boolean(props.fillPane) || fullscreen(),
            },
          ]}
        />
      </Show>
      <Show when={pendingReviewed() || sentNotice()}>
        <div class="intent-confirm-bar" role="status">
          <Show when={pendingReviewed()} fallback={<span class="intent-confirm-sent">Sent</span>}>
            {(reviewed) => (
              <>
                <span class="intent-confirm-text">
                  <span class="intent-confirm-action">{reviewed().intent.action}</span>
                  <Show when={reviewed().intent.detail}>
                    {(detail) => <span class="intent-confirm-detail">{detail()}</span>}
                  </Show>
                </span>
                <span class="intent-confirm-actions">
                  <button
                    type="button"
                    class="intent-confirm-send"
                    disabled={!props.onIntent || !intentArmed()}
                    title={sendLabel()}
                    onPointerDown={handleSendGestureStart}
                    onKeyDown={handleSendGestureKeyDown}
                    onPointerCancel={handleSendGestureCancel}
                    onBlur={handleSendGestureCancel}
                    onClick={handleSendIntent}
                  >
                    {sendLabel()}
                  </button>
                  <button
                    type="button"
                    class="intent-confirm-dismiss"
                    aria-label="Dismiss intent"
                    onClick={handleDismissIntent}
                  >
                    ×
                  </button>
                </span>
              </>
            )}
          </Show>
        </div>
      </Show>
    </div>
  );
}

/** Extension renderer for `{ kind: 'extension', extension: 'html' | 'superspace-ui' | 'inline-vis' | 'superspace-app' | 'mermaid' }`. */
export function renderHtmlExtension(data: unknown): JSX.Element {
  const d = data && typeof data === 'object' ? (data as Record<string, unknown>) : undefined;
  const mermaid = typeof d?.mermaid === 'string' && d.mermaid.trim() ? d.mermaid.trim() : undefined;
  const html = typeof d?.html === 'string' ? d.html.trim() : '';
  const payload = mermaid ?? html;
  if (!payload) return null;
  const bytes = new TextEncoder().encode(payload).byteLength;
  if (bytes > MAX_VISUAL_BYTES) {
    return <div class="sandbox-placeholder">Visual omitted (exceeds {Math.round(MAX_VISUAL_BYTES / 1024)} KiB limit).</div>;
  }
  const title = typeof d?.title === 'string' && d.title.trim() ? d.title.trim().slice(0, 80) : undefined;
  const height = typeof d?.height === 'number' ? d.height : undefined;
  const interactive = d?.interactive === true && !mermaid;
  return <SandboxFrame html={html} mermaid={mermaid} interactive={interactive} title={title} height={height} />;
}
