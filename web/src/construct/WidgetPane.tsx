// Malleable Declarative Sandboxed Widget Pane & Tile (Solid 2).
//
// Security invariants (AGENTS.md):
// - Widgets NEVER run same-origin: `<iframe sandbox="allow-scripts" referrerpolicy="no-referrer">`
//   with zero `allow-same-origin` and `buildInteractiveDocument`'s strict zero-network CSP.
// - Disabled widgets, Safe Mode widgets, crash-paused widgets, and compact tile previews NEVER
//   mount an iframe.
// - Host pushes ONLY the widget's scope-filtered read-only `WidgetProjection` via `postMessage`
//   keyed by a per-instance cryptographic token; widget runtime errors are reported back and
//   auto-pause the widget once it reaches 3 errors.

import { createEffect, createMemo, createSignal, For, Match, onSettled, Show, snapshot, Switch } from 'solid-js';
import type { ArtifactIntent, WidgetManifest, WidgetProjection } from '../../../shared/types.ts';
import {
  buildInteractiveDocument,
  INTENT_INITIAL_ARM_MS,
  INTENT_RATE_LIMIT_MS,
  INTENT_REPLACE_ARM_MS,
  parseArtifactIntent,
} from '../sandbox.ts';
import './widgetPane.css';

export const MAX_WIDGET_ERRORS = 3;

const SAFE_TOKEN_RE = /^[a-zA-Z0-9_-]{8,128}$/;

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

export interface WidgetPaneProps {
  widget: WidgetManifest;
  /** Live scoped read-only projection built for this widget's declared scopes. */
  projection: WidgetProjection;
  /** Global Safe Mode flag (pauses all widget execution cleanly). */
  safeMode?: boolean;
  mode?: 'pane' | 'tile';
  onSetEnabled: (id: string, enabled: boolean) => Promise<void>;
  onRollback?: (id: string) => Promise<void>;
  onDelete?: (id: string) => Promise<void>;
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

function makeInstanceToken(): string {
  try {
    return crypto.randomUUID().replace(/-/g, '');
  } catch {
    return `${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 12)}`;
  }
}

function toPlainProjection(projection: WidgetProjection): WidgetProjection {
  try {
    return snapshot(projection);
  } catch {
    try {
      return JSON.parse(JSON.stringify(projection)) as WidgetProjection;
    } catch {
      return {};
    }
  }
}

/**
 * Wraps declarative widget HTML with a minimal host postMessage data/error bridge and passes it
 * through `buildInteractiveDocument` (zero-network CSP, Trusted Types, neutralized WebRTC/popups).
 */
export function buildWidgetDocument(
  html: string,
  themeVars: Record<string, string>,
  scheme: 'light' | 'dark',
  token: string,
): string {
  const safeToken = SAFE_TOKEN_RE.test(token) ? token : 'invalid-token';
  const bridgeScript = `<script>(() => {
  const TOKEN = ${JSON.stringify(safeToken)};
  const parentWin = window.parent;
  const post = parentWin && typeof parentWin.postMessage === 'function' ? parentWin.postMessage.bind(parentWin) : null;
  const addListener = window.addEventListener.bind(window);
  const dispatch = window.dispatchEvent.bind(window);
  const CEvent = window.CustomEvent;
  const reportError = (msg) => {
    if (!post) return;
    try {
      const text = typeof msg === 'string' && msg ? msg : 'Widget runtime error';
      post({ type: 'superspace-widget-error', token: TOKEN, message: text.slice(0, 240) }, '*');
    } catch {}
  };
  addListener('error', (ev) => {
    const msg = (ev && (ev.message || (ev.error && ev.error.message))) || 'Widget script error';
    reportError(String(msg));
  });
  addListener('unhandledrejection', (ev) => {
    const reason = ev && ev.reason;
    const msg = reason instanceof Error ? reason.message : typeof reason === 'string' ? reason : 'Unhandled promise rejection';
    reportError(String(msg));
  });
  addListener('message', (e) => {
    if (e.source !== parentWin) return;
    const d = e.data;
    if (!d || typeof d !== 'object' || d.type !== 'superspace-widget-data' || d.token !== TOKEN) return;
    window.__superspaceData = d.data;
    if (typeof window.onSuperspaceData === 'function') {
      try {
        window.onSuperspaceData(d.data);
      } catch (err) {
        reportError(err instanceof Error ? err.message : String(err));
      }
    }
    try {
      dispatch(new CEvent('superspace:data', { detail: d.data }));
    } catch (err) {
      reportError(err instanceof Error ? err.message : String(err));
    }
  });
})();</script>`;

  return buildInteractiveDocument(`${bridgeScript}\n${html}`, themeVars, scheme, safeToken);
}

export function WidgetPane(props: WidgetPaneProps) {
  let frameEl: HTMLIFrameElement | undefined;
  const instanceToken = makeInstanceToken();

  const [showSource, setShowSource] = createSignal(false);
  const [busy, setBusy] = createSignal(false);
  const [actionError, setActionError] = createSignal<string | undefined>(undefined);
  const [errorCount, setErrorCount] = createSignal(0);
  const [lastError, setLastError] = createSignal<string | undefined>(undefined);
  const [themeRev, setThemeRev] = createSignal(0);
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

  const mode = createMemo(() => props.mode ?? 'pane');
  const isSafeMode = createMemo(() => Boolean(props.safeMode));
  const isCrashPaused = createMemo(() => errorCount() >= MAX_WIDGET_ERRORS);
  const isAgentProposed = createMemo(() => Boolean(props.widget.creatorSession));
  const isRunningFrame = createMemo(
    () => mode() === 'pane' && props.widget.enabled && !isSafeMode() && !isCrashPaused() && !showSource(),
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

  // Build srcdoc ONLY when running and widget identity/revision/html changes.
  // Intentionally does NOT track `themeRev()` or `props.projection` so live updates
  // flow through `postMessage` without reloading widget state.
  const doc = createMemo(() => {
    if (!isRunningFrame()) return '';
    void props.widget.id;
    void props.widget.revision;
    const { vars, scheme } = readTheme();
    return buildWidgetDocument(props.widget.html, vars, scheme, instanceToken);
  });

  const postThemeToFrame = () => {
    if (!frameEl?.isConnected || !frameEl.contentWindow) return;
    const { vars, scheme } = readTheme();
    try {
      frameEl.contentWindow.postMessage({ type: 'superspace-theme', vars, scheme }, '*');
    } catch {
      // Ignore if iframe is detached.
    }
  };

  const postProjectionToFrame = (projection: WidgetProjection) => {
    if (!frameEl?.isConnected || !frameEl.contentWindow) return;
    const data = toPlainProjection(projection);
    try {
      frameEl.contentWindow.postMessage({ type: 'superspace-widget-data', token: instanceToken, data }, '*');
    } catch {
      // Ignore if iframe is detached.
    }
  };

  // Observe live light/dark theme switches and sandboxed widget runtime error reports.
  onSettled(() => {
    const mo = new MutationObserver(() => setThemeRev((n) => n + 1));
    mo.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
    const mq = matchMedia('(prefers-color-scheme: dark)');
    const onMq = () => setThemeRev((n) => n + 1);
    mq.addEventListener('change', onMq);

    const onMessage = (e: MessageEvent) => {
      if (!frameEl || e.source !== frameEl.contentWindow) return;
      const d = e.data as Record<string, unknown> | null;
      if (!d || typeof d !== 'object') return;
      if (d.token !== instanceToken) return;
      if (d.type === 'superspace-widget-error') {
        const msg =
          typeof d.message === 'string' && d.message.trim() ? d.message.trim().slice(0, 240) : 'Widget runtime error';
        setLastError(msg);
        setErrorCount((n) => n + 1);
        return;
      }
      if (d.type === 'superspace-intent') {
        if (!isRunningFrame()) return;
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

    return () => {
      clearIntentTimers();
      mo.disconnect();
      mq.removeEventListener('change', onMq);
      window.removeEventListener('message', onMessage);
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

  // Reset per-revision crash counters and pending intents whenever the widget switches or updates/rolls back.
  createEffect(
    () => `${props.widget.id}:${props.widget.revision}`,
    () => {
      setErrorCount(0);
      setLastError(undefined);
      setActionError(undefined);
      resetPendingIntent();
    },
  );

  // Clear pending intent state whenever execution pauses or disables.
  createEffect(
    () => [props.widget.enabled, isSafeMode(), isCrashPaused()] as const,
    ([enabled, safe, crashed]) => {
      if (!enabled || safe || crashed) {
        resetPendingIntent();
      }
    },
  );

  // Push live theme updates into the running sandboxed iframe.
  createEffect(
    () => [isRunningFrame(), themeRev()] as const,
    ([running]) => {
      if (!running) return;
      postThemeToFrame();
    },
  );

  // Push live scoped read-only projection updates into the running sandboxed iframe.
  createEffect(
    () => [isRunningFrame(), props.projection] as const,
    ([running, projection]) => {
      if (!running) return;
      postProjectionToFrame(projection);
    },
  );

  const runAction = async (work: Promise<void>, fallbackMessage: string) => {
    setBusy(true);
    setActionError(undefined);
    try {
      await work;
    } catch (err) {
      setActionError((err as Error).message || fallbackMessage);
    } finally {
      setBusy(false);
    }
  };

  const handleToggleEnabled = (nextEnabled: boolean) => {
    if (busy()) return;
    void runAction(props.onSetEnabled(props.widget.id, nextEnabled), 'Could not update widget state.');
  };

  const handleRollback = async () => {
    const rollback = props.onRollback;
    if (!rollback || busy()) return;
    setBusy(true);
    setActionError(undefined);
    try {
      await rollback(props.widget.id);
      setErrorCount(0);
      setLastError(undefined);
    } catch (err) {
      setActionError((err as Error).message || 'Could not roll back widget.');
    } finally {
      setBusy(false);
    }
  };

  const handleDelete = () => {
    const remove = props.onDelete;
    if (!remove || busy()) return;
    void runAction(remove(props.widget.id), 'Could not delete widget.');
  };

  const tileStatus = createMemo<{ label: string; tone: 'active' | 'paused' | 'error' | 'idle' }>(() => {
    if (!props.widget.enabled) return { label: 'Pending review', tone: 'idle' };
    if (isSafeMode()) return { label: 'Safe Mode', tone: 'paused' };
    if (isCrashPaused()) return { label: 'Paused', tone: 'error' };
    return { label: 'Active', tone: 'active' };
  });

  return (
    <Show
      when={mode() === 'pane'}
      fallback={
        <div class="widget-tile">
          <div class="widget-tile-head">
            <span class="widget-tile-name" title={props.widget.name}>
              {props.widget.name}
            </span>
            <span
              class={[
                'widget-badge',
                {
                  active: tileStatus().tone === 'active',
                  paused: tileStatus().tone === 'paused',
                  error: tileStatus().tone === 'error',
                },
              ]}
            >
              {tileStatus().label}
            </span>
          </div>
          <Show when={props.widget.description}>
            {(desc) => (
              <p class="widget-tile-desc" title={desc()}>
                {desc()}
              </p>
            )}
          </Show>
          <div class="widget-scopes">
            <Show
              when={props.widget.scopes.length > 0}
              fallback={<span class="widget-scope-chip muted">No data scopes</span>}
            >
              <For each={props.widget.scopes}>{(scope) => <span class="widget-scope-chip">{scope}</span>}</For>
            </Show>
          </div>
        </div>
      }
    >
      <div
        class={['widget-pane', { 'is-running': isRunningFrame() && errorCount() === 0 }]}
        data-allow-scroll="true"
        onPointerDown={(e) => e.stopPropagation()}
      >
        <Switch>
          {/* State 1: Disabled / Pending Review — zero iframe mounted */}
          <Match when={!props.widget.enabled}>
            <div class="widget-card">
              <header class="widget-card-head">
                <div class="widget-card-meta">
                  <span class="widget-kicker">Sandboxed widget</span>
                  <span class={['widget-badge', { agent: isAgentProposed() }]}>
                    {isAgentProposed() ? 'Agent-proposed' : 'Custom'}
                  </span>
                  <span class="widget-badge">Disabled</span>
                </div>
                <h2 class="widget-title">{props.widget.name}</h2>
                <Show when={props.widget.description}>
                  {(desc) => <p class="widget-desc">{desc()}</p>}
                </Show>
              </header>

              <div class="widget-scope-box">
                <span class="widget-scope-title">Declared read-only scopes</span>
                <div class="widget-scopes">
                  <Show
                    when={props.widget.scopes.length > 0}
                    fallback={<span class="widget-scope-chip muted">None (self-contained)</span>}
                  >
                    <For each={props.widget.scopes}>{(scope) => <span class="widget-scope-chip">{scope}</span>}</For>
                  </Show>
                </div>
                <p class="widget-security-note">
                  Runs in an opaque sandboxed frame with no network access, no host credentials, and read-only access
                  limited to the scopes listed above.
                </p>
              </div>

              <div class="widget-actions">
                <button
                  type="button"
                  class="widget-primary-btn"
                  disabled={busy()}
                  onClick={() => handleToggleEnabled(true)}
                >
                  {busy() ? 'Enabling…' : 'Enable widget'}
                </button>
                <button
                  type="button"
                  class="widget-ghost-btn"
                  aria-expanded={showSource() ? 'true' : 'false'}
                  onClick={() => setShowSource((v) => !v)}
                >
                  {showSource() ? 'Hide source' : 'View source'}
                </button>
                <Show when={props.widget.hasRollback && props.onRollback}>
                  <button type="button" class="widget-ghost-btn" disabled={busy()} onClick={handleRollback}>
                    Rollback
                  </button>
                </Show>
                <Show when={props.onDelete}>
                  <button type="button" class="widget-ghost-btn danger" disabled={busy()} onClick={handleDelete}>
                    Delete
                  </button>
                </Show>
              </div>

              <Show when={actionError()}>
                {(msg) => (
                  <div class="widget-error" role="alert">
                    {msg()}
                  </div>
                )}
              </Show>

              <Show when={showSource()}>
                <pre class="widget-source">{props.widget.html}</pre>
              </Show>
            </div>
          </Match>

          {/* State 2: Global Safe Mode active — zero iframe mounted */}
          <Match when={isSafeMode()}>
            <div class="widget-card">
              <header class="widget-card-head">
                <div class="widget-card-meta">
                  <span class="widget-kicker">Sandboxed widget</span>
                  <span class="widget-badge paused">Paused by Safe Mode</span>
                </div>
                <h2 class="widget-title">{props.widget.name}</h2>
                <Show when={props.widget.description}>
                  {(desc) => <p class="widget-desc">{desc()}</p>}
                </Show>
              </header>

              <div class="widget-banner" role="status">
                <strong>Paused by Safe Mode</strong>
                <span>Widget execution is paused globally. Turn off Safe Mode to resume rendering.</span>
              </div>

              <div class="widget-scopes">
                <Show
                  when={props.widget.scopes.length > 0}
                  fallback={<span class="widget-scope-chip muted">No data scopes</span>}
                >
                  <For each={props.widget.scopes}>{(scope) => <span class="widget-scope-chip">{scope}</span>}</For>
                </Show>
              </div>

              <div class="widget-actions">
                <button
                  type="button"
                  class="widget-ghost-btn"
                  aria-expanded={showSource() ? 'true' : 'false'}
                  onClick={() => setShowSource((v) => !v)}
                >
                  {showSource() ? 'Hide source' : 'View source'}
                </button>
                <Show when={props.widget.hasRollback && props.onRollback}>
                  <button type="button" class="widget-ghost-btn" disabled={busy()} onClick={handleRollback}>
                    Rollback
                  </button>
                </Show>
                <button
                  type="button"
                  class="widget-ghost-btn"
                  disabled={busy()}
                  onClick={() => handleToggleEnabled(false)}
                >
                  Disable
                </button>
                <Show when={props.onDelete}>
                  <button type="button" class="widget-ghost-btn danger" disabled={busy()} onClick={handleDelete}>
                    Delete
                  </button>
                </Show>
              </div>

              <Show when={actionError()}>
                {(msg) => (
                  <div class="widget-error" role="alert">
                    {msg()}
                  </div>
                )}
              </Show>

              <Show when={showSource()}>
                <pre class="widget-source">{props.widget.html}</pre>
              </Show>
            </div>
          </Match>

          {/* State 3: Auto-paused after >= 3 runtime errors — zero iframe mounted */}
          <Match when={isCrashPaused()}>
            <div class="widget-card">
              <header class="widget-card-head">
                <div class="widget-card-meta">
                  <span class="widget-kicker">Sandboxed widget</span>
                  <span class="widget-badge error">Auto-paused</span>
                </div>
                <h2 class="widget-title">{props.widget.name}</h2>
              </header>

              <div class="widget-banner error" role="alert">
                <strong>Paused after {errorCount()} runtime errors</strong>
                <Show when={lastError()}>
                  {(msg) => <span class="widget-banner-detail">{msg()}</span>}
                </Show>
              </div>

              <div class="widget-actions">
                <Show when={props.widget.hasRollback && props.onRollback}>
                  <button type="button" class="widget-primary-btn" disabled={busy()} onClick={handleRollback}>
                    {busy() ? 'Rolling back…' : 'Rollback'}
                  </button>
                </Show>
                <button
                  type="button"
                  class="widget-ghost-btn"
                  aria-expanded={showSource() ? 'true' : 'false'}
                  onClick={() => setShowSource((v) => !v)}
                >
                  {showSource() ? 'Hide source' : 'View source'}
                </button>
                <button
                  type="button"
                  class="widget-ghost-btn"
                  disabled={busy()}
                  onClick={() => {
                    setErrorCount(0);
                    setLastError(undefined);
                  }}
                >
                  Retry
                </button>
                <button
                  type="button"
                  class="widget-ghost-btn"
                  disabled={busy()}
                  onClick={() => handleToggleEnabled(false)}
                >
                  Disable
                </button>
              </div>

              <Show when={actionError()}>
                {(msg) => (
                  <div class="widget-error" role="alert">
                    {msg()}
                  </div>
                )}
              </Show>

              <Show when={showSource()}>
                <pre class="widget-source">{props.widget.html}</pre>
              </Show>
            </div>
          </Match>

          {/* State 4: Active widget */}
          <Match when={true}>
            <div class="widget-bar">
              <div class="widget-bar-left">
                <span class="widget-bar-name" title={props.widget.name}>
                  {props.widget.name}
                </span>
                <div class="widget-scopes">
                  <For each={props.widget.scopes}>{(scope) => <span class="widget-scope-chip">{scope}</span>}</For>
                </div>
                <Show when={errorCount() > 0}>
                  <span class="widget-badge error" title={lastError()}>
                    {errorCount()} error{errorCount() === 1 ? '' : 's'}
                  </span>
                </Show>
              </div>
              <div class="widget-bar-right">
                <button
                  type="button"
                  class="widget-bar-btn"
                  aria-expanded={showSource() ? 'true' : 'false'}
                  onClick={() => setShowSource((v) => !v)}
                >
                  {showSource() ? 'Widget' : 'Source'}
                </button>
                <Show when={props.widget.hasRollback && props.onRollback}>
                  <button type="button" class="widget-bar-btn" disabled={busy()} onClick={handleRollback}>
                    Rollback
                  </button>
                </Show>
                <button
                  type="button"
                  class="widget-bar-btn"
                  disabled={busy()}
                  onClick={() => handleToggleEnabled(false)}
                >
                  Disable
                </button>
                <Show when={props.onDelete}>
                  <button type="button" class="widget-bar-btn danger" disabled={busy()} onClick={handleDelete}>
                    Delete
                  </button>
                </Show>
              </div>
            </div>

            <Show when={actionError()}>
              {(msg) => (
                <div class="widget-error" role="alert">
                  {msg()}
                </div>
              )}
            </Show>

            <div class="widget-stage">
              <Show
                when={!showSource()}
                fallback={<pre class="widget-source">{props.widget.html}</pre>}
              >
                <iframe
                  ref={(el) => {
                    frameEl = el;
                  }}
                  class="widget-frame"
                  title={props.widget.name}
                  sandbox="allow-scripts"
                  referrerpolicy="no-referrer"
                  srcdoc={doc()}
                  onLoad={() => {
                    postThemeToFrame();
                    postProjectionToFrame(props.projection);
                  }}
                />
              </Show>
            </div>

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
          </Match>
        </Switch>
      </div>
    </Show>
  );
}
