// Live Website / Dev-Server Preview Surface (1:1 interactive pane + lightweight tile).
// Loads the active loopback dev server strictly from Superspace's separate-origin preview
// proxy (local opposite-host port or Tailscale Serve :8443) inside a sandboxed iframe
// without `allow-top-navigation`.

import { createEffect, createMemo, createSignal, For, Match, onSettled, Show, Switch } from 'solid-js';
import type { Artifact, DetectedPort, PreviewStatus, PreviewTarget } from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { postHeaders } from '../api.ts';
import { unpaired } from '../state/key.ts';
import { notifyPreviewSwitching, previewUpdates } from '../state/sessions.ts';
import './previewPane.css';

type ViewportMode = 'desktop' | 'tablet' | 'mobile';
type PreviewPhase = 'loading' | 'awaiting_connect' | 'ready' | 'offline' | 'tailnet_setup' | 'no_port' | 'error';

const MIN_PORT = 1024;
const MAX_PORT = 65535;
const MAX_PATH_LENGTH = 1024;

function hasControlChar(str: string): boolean {
  for (let i = 0; i < str.length; i++) {
    const code = str.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return true;
  }
  return false;
}

function stripControlChars(str: string): string {
  let out = '';
  for (let i = 0; i < str.length; i++) {
    const code = str.charCodeAt(i);
    if (code >= 0x20 && code !== 0x7f) out += str[i];
  }
  return out;
}

/** Safely parses a `preview` artifact's JSON content without throwing on malformed input. */
export function parsePreviewPayload(content?: string): PreviewTarget | undefined {
  if (!content || typeof content !== 'string') return undefined;
  try {
    const raw = JSON.parse(content) as Partial<PreviewTarget> | null;
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
    if (typeof raw.port !== 'number' || !Number.isInteger(raw.port) || raw.port < MIN_PORT || raw.port > MAX_PORT) {
      return undefined;
    }
    if (raw.path === undefined || raw.path === '') {
      return { port: raw.port };
    }
    if (
      typeof raw.path !== 'string' ||
      raw.path.length > MAX_PATH_LENGTH ||
      !raw.path.startsWith('/') ||
      raw.path.startsWith('//') ||
      raw.path.startsWith('/\\') ||
      hasControlChar(raw.path)
    ) {
      return undefined;
    }
    return { port: raw.port, path: raw.path };
  } catch {
    return undefined;
  }
}

/** Normalizes user-typed URL paths into a safe relative path starting with `/`. */
function normalizePreviewPath(raw: string): string {
  const cleaned = stripControlChars(raw.trim());
  if (!cleaned) return '/';
  const withSlash = cleaned.startsWith('/') ? cleaned : `/${cleaned}`;
  const safe = withSlash.startsWith('//') || withSlash.startsWith('/\\') ? `/${withSlash.replace(/^[/\\]+/, '')}` : withSlash;
  return safe.slice(0, MAX_PATH_LENGTH);
}

function formatPortLabel(p: DetectedPort): string {
  const parts = [`:${p.port}`, p.command];
  if (p.sessionTitle) parts.push(p.sessionTitle);
  return parts.join(' · ');
}

function serializeTarget(port: number, path: string): string {
  return JSON.stringify(path && path !== '/' ? { port, path } : { port });
}

// ---- Minimal inline SVG icons (matching icons.tsx stroke craft) ----------------------

function GlobeIcon() {
  return (
    <svg width={13} height={13} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <circle cx="12" cy="12" r="9" />
      <path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18" />
    </svg>
  );
}

function RefreshIcon() {
  return (
    <svg width={14} height={14} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <path d="M21 12a9 9 0 1 1-2.64-6.36" />
      <path d="M21 3v6h-6" />
    </svg>
  );
}

function ExternalIcon() {
  return (
    <svg width={14} height={14} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <path d="M15 3h6v6" />
      <path d="M10 14 21 3" />
      <path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6" />
    </svg>
  );
}

function DesktopIcon() {
  return (
    <svg width={14} height={14} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <rect x="2" y="3" width="20" height="14" rx="2" />
      <path d="M8 21h8M12 17v4" />
    </svg>
  );
}

function TabletIcon() {
  return (
    <svg width={14} height={14} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <rect x="4" y="2" width="16" height="20" rx="2" />
      <path d="M12 18h.01" />
    </svg>
  );
}

function MobileIcon() {
  return (
    <svg width={14} height={14} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <rect x="6" y="2" width="12" height="20" rx="2" />
      <path d="M12 18h.01" />
    </svg>
  );
}

// ---- Component -----------------------------------------------------------------------

export function PreviewPane(props: {
  artifact: Artifact;
  mode: 'pane' | 'tile';
  onUpdateContent?: (content: string) => Promise<void>;
}) {
  const parsed = createMemo(() => parsePreviewPayload(props.artifact.content));

  const [portOverride, setPortOverride] = createSignal<number | undefined>(undefined);
  const [pathOverride, setPathOverride] = createSignal<string | undefined>(undefined);
  const [pathDraft, setPathDraft] = createSignal('/');
  const [status, setStatus] = createSignal<PreviewStatus | null>(null);
  const [phase, setPhase] = createSignal<PreviewPhase>('loading');
  const [errorMsg, setErrorMsg] = createSignal<string | undefined>(undefined);
  const [busy, setBusy] = createSignal(false);
  const [viewport, setViewport] = createSignal<ViewportMode>('desktop');
  const [reloadNonce, setReloadNonce] = createSignal(0);
  const [copiedHint, setCopiedHint] = createSignal(false);
  const [frameEl, setFrameEl] = createSignal<HTMLIFrameElement | undefined>(undefined);

  let seq = 0;
  let refreshAc: AbortController | undefined;
  let activateAc: AbortController | undefined;
  let copyTimer: ReturnType<typeof setTimeout> | undefined;
  let pendingUserActivationPort: number | undefined;
  let activatingHere = false;

  const previewEv = fromStore(previewUpdates);
  const targetPort = createMemo(() => portOverride() ?? parsed()?.port);
  const activePath = createMemo(() => pathOverride() ?? parsed()?.path ?? '/');

  // Reset local overrides when switching artifacts or when persisted content changes externally.
  createEffect(
    () => `${props.artifact.id}::${props.artifact.content ?? ''}`,
    () => {
      setPortOverride(undefined);
      setPathOverride(undefined);
    },
  );

  // Keep editable path bar in sync with the active normalized path.
  createEffect(
    () => activePath(),
    (nextPath) => {
      setPathDraft(nextPath);
    },
  );

  const persistTarget = (port: number, path: string) => {
    const updater = props.onUpdateContent;
    if (!updater) return;
    void updater(serializeTarget(port, path)).catch(() => {
      // Artifact persistence failure should not block local preview navigation.
    });
  };

  /** Read-only status sync (NEVER auto-activates proxy on mount or agent artifact arrival). */
  const refreshStatus = async (requestedPort: number | undefined, externalAc?: AbortController) => {
    refreshAc?.abort();
    const ac = externalAc ?? new AbortController();
    refreshAc = ac;
    const mySeq = ++seq;
    setBusy(true);
    setErrorMsg(undefined);

    try {
      const statusRes = await fetch('/api/previews', { cache: 'no-store', signal: ac.signal });
      if (mySeq !== seq) return;
      if (!statusRes.ok) {
        const body = (await statusRes.json().catch(() => ({}))) as { error?: string };
        if (mySeq !== seq) return;
        setPhase('error');
        setErrorMsg(body.error ?? `Could not load preview status (${statusRes.status}).`);
        return;
      }

      const data = (await statusRes.json()) as PreviewStatus;
      if (mySeq !== seq) return;
      setStatus(data);

      if (data.tailnetConfigured === false) {
        setPhase('tailnet_setup');
        return;
      }
      if (!data.enabled) {
        setPhase('error');
        setErrorMsg('Live preview proxy is not enabled on the host.');
        return;
      }

      const effectivePort = requestedPort ?? data.activePort ?? data.ports[0]?.port;
      if (!effectivePort) {
        setPhase('no_port');
        return;
      }

      // On Tailnet, require explicit human activation in THIS browser so its HttpOnly capability cookie
      // is bound cleanly; on local loopback, already-activated targets can reconnect immediately.
      if (data.activePort === effectivePort && data.origin && !data.tailnetConfigured) {
        if (requestedPort === undefined) setPortOverride(effectivePort);
        setPhase('ready');
        return;
      }

      // Target port is not yet activated by Oskar — wait for an explicit click gesture.
      const isListening = data.ports.some((p) => p.port === effectivePort);
      setPhase(isListening ? 'awaiting_connect' : 'offline');
      if (!isListening) {
        setErrorMsg(`Port ${effectivePort} isn’t listening right now.`);
      }
    } catch (err) {
      if (mySeq !== seq) return;
      if ((err as Error)?.name === 'AbortError') return;
      setPhase('error');
      setErrorMsg('Could not reach the Superspace preview host.');
    } finally {
      if (mySeq === seq) {
        setBusy(false);
      }
    }
  };

  /** Explicit human-initiated proxy activation (invoked ONLY from direct user clicks/selections). */
  const activateExplicit = async (requestedPort: number | undefined) => {
    refreshAc?.abort();
    activateAc?.abort();
    const ac = new AbortController();
    activateAc = ac;
    const mySeq = ++seq;
    setBusy(true);
    setErrorMsg(undefined);

    // Tear down this pane's own live iframe synchronously before switching target so no old
    // preview document can execute across a target switch.
    const existingEl = frameEl();
    if (existingEl) existingEl.removeAttribute('src');
    if (phase() === 'ready') setPhase('loading');

    try {
      const statusRes = await fetch('/api/previews', { cache: 'no-store', signal: ac.signal });
      if (mySeq !== seq) return;
      if (!statusRes.ok) {
        const body = (await statusRes.json().catch(() => ({}))) as { error?: string };
        if (mySeq !== seq) return;
        setPhase('error');
        setErrorMsg(body.error ?? `Could not load preview status (${statusRes.status}).`);
        return;
      }

      const data = (await statusRes.json()) as PreviewStatus;
      if (mySeq !== seq) return;
      setStatus(data);

      if (data.tailnetConfigured === false) {
        setPhase('tailnet_setup');
        return;
      }
      if (!data.enabled) {
        setPhase('error');
        setErrorMsg('Live preview proxy is not enabled on the host.');
        return;
      }

      const effectivePort = requestedPort ?? data.activePort ?? data.ports[0]?.port;
      if (!effectivePort) {
        setPhase('no_port');
        return;
      }

      // Synchronously unmount any sibling preview iframes (this tab + other tabs via BroadcastChannel)
      // BEFORE activating the new target on the host.
      activatingHere = true;
      notifyPreviewSwitching(effectivePort);
      if (data.tailnetConfigured) {
        await new Promise((r) => setTimeout(r, 40));
        if (mySeq !== seq || ac.signal.aborted) return;
      }

      const actRes = await fetch('/api/previews/activate', {
        method: 'POST',
        headers: postHeaders(),
        body: JSON.stringify({ port: effectivePort }),
        signal: ac.signal,
      });
      if (mySeq !== seq) return;

      if (actRes.status === 401) {
        unpaired.set(true);
        setPhase('error');
        setErrorMsg('Pair this browser to activate live previews.');
        return;
      }

      const actBody = (await actRes.json().catch(() => ({}))) as Partial<PreviewStatus> & {
        ok?: boolean;
        error?: string;
        activePort?: number;
        activeGen?: number;
        resetToken?: string;
      };
      if (mySeq !== seq) return;

      if (actRes.status === 404) {
        setPhase('offline');
        setErrorMsg(actBody.error ?? `Port ${effectivePort} isn’t listening right now.`);
        return;
      }
      if (!actRes.ok) {
        setPhase('error');
        setErrorMsg(actBody.error ?? `Could not activate port ${effectivePort} (${actRes.status}).`);
        return;
      }

      const nextOrigin = actBody.origin ?? data.origin;
      if (!nextOrigin) {
        setPhase(actBody.tailnetConfigured === false ? 'tailnet_setup' : 'error');
        setErrorMsg('Preview origin is not available.');
        return;
      }

      setStatus((prev) => ({
        enabled: actBody.enabled ?? prev?.enabled ?? data.enabled,
        origin: nextOrigin,
        tailnetConfigured: actBody.tailnetConfigured ?? prev?.tailnetConfigured ?? data.tailnetConfigured,
        setupHint: actBody.setupHint ?? prev?.setupHint ?? data.setupHint,
        ports: Array.isArray(actBody.ports) ? actBody.ports : (prev?.ports ?? data.ports),
        activePort: actBody.activePort ?? effectivePort,
        activeGen: actBody.activeGen ?? prev?.activeGen ?? data.activeGen,
        resetToken: actBody.resetToken ?? prev?.resetToken ?? data.resetToken,
      }));
      if (requestedPort === undefined) {
        setPortOverride(effectivePort);
      }
      setPhase('ready');
    } catch (err) {
      if (mySeq !== seq) return;
      if ((err as Error)?.name === 'AbortError') return;
      setPhase('error');
      setErrorMsg('Could not reach the Superspace preview host.');
    } finally {
      activatingHere = false;
      if (mySeq === seq) {
        setBusy(false);
      }
    }
  };

  // On mount or artifact/target change, fetch read-only preview status (never auto-activates proxy).
  // Uses a dedicated per-effect AbortController so cleanup NEVER aborts a user-initiated `activateExplicit()`.
  createEffect(
    () => [props.mode, targetPort()] as const,
    ([mode, port]) => {
      if (mode !== 'pane') return;
      if (pendingUserActivationPort !== undefined && port === pendingUserActivationPort) {
        pendingUserActivationPort = undefined;
        return;
      }
      pendingUserActivationPort = undefined;
      const effectAc = new AbortController();
      void refreshStatus(port, effectAc);
      return () => {
        effectAc.abort();
      };
    },
  );

  // Tear down this pane's live iframe immediately whenever another pane or remote window switches
  // or deactivates the proxy target so no old preview document survives target replacement.
  createEffect(
    () => previewEv().seq,
    (evSeq) => {
      if (evSeq === 0 || props.mode !== 'pane' || activatingHere) return;
      const ev = previewEv();
      const cur = status();
      if (phase() !== 'ready') return;
      if (ev.switching || ev.activePort !== cur?.activePort || (ev.activeGen !== undefined && ev.activeGen !== cur?.activeGen)) {
        const el = frameEl();
        if (el) el.removeAttribute('src');
        setPhase('awaiting_connect');
      }
    },
  );

  // Clean up pending timers/requests and tear down iframe island on unmount.
  onSettled(() => {
    return () => {
      refreshAc?.abort();
      activateAc?.abort();
      if (copyTimer) clearTimeout(copyTimer);
      const el = frameEl();
      if (el) {
        el.removeAttribute('src');
        setFrameEl(undefined);
      }
    };
  });

  const SYSTEM_DAEMON_RE = /^(controlce|rapportd|sharingd|airplayxp|identitys|commcente|userevent|mdnsrespo|language_|claude$|codex$)/i;
  const DEV_SERVER_RE = /^(node|vite|bun|deno|python|ruby|go|next|astro|php|java|caddy|nginx|cargo|esbuild|webpack|parcel|hugo|jekyll|flask|uvicorn|gunicorn)/i;

  const detectedPorts = createMemo(() => {
    const raw = status()?.ports ?? [];
    const cur = targetPort();
    const filtered = raw.filter((p) => p.port === cur || p.sessionId || !SYSTEM_DAEMON_RE.test(p.command));
    return [...filtered].sort((a, b) => {
      const aScore = (a.port === cur ? 4 : 0) + (a.sessionId ? 2 : 0) + (DEV_SERVER_RE.test(a.command) ? 1 : 0);
      const bScore = (b.port === cur ? 4 : 0) + (b.sessionId ? 2 : 0) + (DEV_SERVER_RE.test(b.command) ? 1 : 0);
      if (aScore !== bScore) return bScore - aScore;
      return a.port - b.port;
    });
  });

  const portOptions = createMemo(() => {
    const ports = detectedPorts();
    const cur = targetPort();
    const items = ports.map((p) => ({ port: p.port, label: formatPortLabel(p) }));
    if (cur !== undefined && !ports.some((p) => p.port === cur)) {
      items.unshift({ port: cur, label: `:${cur} (offline)` });
    }
    return items;
  });

  const activePortNumber = createMemo(() => status()?.activePort ?? targetPort());

  const targetPortMeta = createMemo(() => {
    const port = targetPort();
    if (port === undefined) return undefined;
    return (status()?.ports ?? []).find((p) => p.port === port);
  });

  const fullUrl = createMemo(() => {
    const st = status();
    if (!st?.origin || phase() !== 'ready') return undefined;
    return `${st.origin}${activePath()}`;
  });

  // On Tailnet (:8443), route initial load for each activation through the host's cryptographic
  // Clear-Site-Data reset endpoint so previous target storage/executionContexts are wiped cleanly.
  const iframeSrcUrl = createMemo(() => {
    const st = status();
    if (!st?.origin || phase() !== 'ready') return undefined;
    if (st.tailnetConfigured && st.resetToken) {
      return `${st.origin}/__superspace_preview_activate?token=${encodeURIComponent(st.resetToken)}&next=${encodeURIComponent(activePath())}`;
    }
    return `${st.origin}${activePath()}`;
  });

  // Key iframe instance on origin + activePort + activeGen so switching ports at the same path
  // ALWAYS creates a fresh iframe browsing context.
  const iframeInstanceKey = createMemo(() => {
    const st = status();
    if (phase() !== 'ready' || !st?.origin) return undefined;
    return `${st.origin}::${st.activePort ?? ''}::${st.activeGen ?? ''}`;
  });

  // Drive the iframe island's `src` attribute via ref (handles cross-origin reloads cleanly).
  createEffect(
    () => [frameEl(), iframeSrcUrl(), reloadNonce()] as const,
    ([el, url]) => {
      if (!el) return;
      if (!url) {
        el.removeAttribute('src');
        return;
      }
      if (el.getAttribute('src') === url) {
        el.src = 'about:blank';
        queueMicrotask(() => {
          if (frameEl() === el && iframeSrcUrl() === url) {
            el.src = url;
          }
        });
      } else {
        el.src = url;
      }
    },
  );

  const selectPort = (nextPort: number) => {
    if (!Number.isInteger(nextPort) || nextPort < MIN_PORT || nextPort > MAX_PORT) return;
    if (nextPort !== targetPort()) pendingUserActivationPort = nextPort;
    setPortOverride(nextPort);
    persistTarget(nextPort, activePath());
    void activateExplicit(nextPort);
  };

  const handlePathSubmit = (e: SubmitEvent) => {
    e.preventDefault();
    const nextPath = normalizePreviewPath(pathDraft());
    setPathDraft(nextPath);
    const same = nextPath === activePath();
    setPathOverride(nextPath);
    const port = activePortNumber();
    if (port !== undefined) {
      persistTarget(port, nextPath);
    }
    if (same && phase() === 'ready') {
      setReloadNonce((n) => n + 1);
    }
  };

  const handleCopyHint = async () => {
    const hint = status()?.setupHint;
    if (!hint) return;
    try {
      await navigator.clipboard.writeText(hint);
      setCopiedHint(true);
      if (copyTimer) clearTimeout(copyTimer);
      copyTimer = setTimeout(() => setCopiedHint(false), 1800);
    } catch {
      // Clipboard API may be unavailable on non-secure origins; command stays selectable.
    }
  };

  const tileAddress = createMemo(() => {
    const p = parsed();
    if (!p) return 'No preview port configured';
    return `localhost:${p.port}${p.path ?? '/'}`;
  });

  return (
    <Show
      when={props.mode === 'pane'}
      fallback={
        <div class="preview-tile">
          <div class="preview-tile-head">
            <span class="preview-tile-kicker">
              <GlobeIcon />
              <span>Live preview</span>
            </span>
            <span class={['preview-tile-badge', { live: parsed() !== undefined }]}>
              <span class="preview-tile-dot" />
              <span>{parsed() ? `:${parsed()!.port}` : 'Unconfigured'}</span>
            </span>
          </div>
          <p class="preview-tile-addr">{tileAddress()}</p>
        </div>
      }
    >
      <div class="preview-pane" data-allow-scroll="true">
        <div class="preview-toolbar">
          <div class="preview-port-group">
            <select
              class="preview-port-select"
              aria-label="Preview server port"
              value={targetPort() !== undefined ? String(targetPort()) : ''}
              onChange={(e) => {
                const next = Number(e.currentTarget.value);
                if (Number.isInteger(next) && next >= MIN_PORT) selectPort(next);
              }}
            >
              <Show when={portOptions().length === 0}>
                <option value="">No servers detected</option>
              </Show>
              <For each={portOptions()}>
                {(item) => <option value={String(item.port)}>{item.label}</option>}
              </For>
            </select>
            <button
              type="button"
              class="preview-icon-btn"
              title="Refresh detected ports"
              aria-label="Refresh detected ports"
              disabled={busy()}
              onClick={() => void refreshStatus(targetPort())}
            >
              <RefreshIcon />
            </button>
          </div>

          <form class="preview-path-form" onSubmit={handlePathSubmit}>
            <input
              type="text"
              class="preview-path-input"
              aria-label="Preview URL path"
              placeholder="/"
              spellcheck="false"
              value={pathDraft()}
              onInput={(e) => setPathDraft(e.currentTarget.value)}
            />
          </form>

          <div class="preview-tools-right">
            <button
              type="button"
              class="preview-icon-btn"
              title="Reload preview"
              aria-label="Reload preview"
              disabled={phase() !== 'ready'}
              onClick={() => setReloadNonce((n) => n + 1)}
            >
              <RefreshIcon />
            </button>

            <div class="preview-segmented" role="group" aria-label="Viewport size">
              <button
                type="button"
                class={['preview-seg-btn', { active: viewport() === 'desktop' }]}
                title="Desktop (100%)"
                aria-label="Desktop viewport"
                aria-pressed={viewport() === 'desktop' ? 'true' : 'false'}
                onClick={() => setViewport('desktop')}
              >
                <DesktopIcon />
              </button>
              <button
                type="button"
                class={['preview-seg-btn', { active: viewport() === 'tablet' }]}
                title="Tablet (768px)"
                aria-label="Tablet viewport"
                aria-pressed={viewport() === 'tablet' ? 'true' : 'false'}
                onClick={() => setViewport('tablet')}
              >
                <TabletIcon />
              </button>
              <button
                type="button"
                class={['preview-seg-btn', { active: viewport() === 'mobile' }]}
                title="Mobile (390px)"
                aria-label="Mobile viewport"
                aria-pressed={viewport() === 'mobile' ? 'true' : 'false'}
                onClick={() => setViewport('mobile')}
              >
                <MobileIcon />
              </button>
            </div>

            {/* On Tailnet (:8443), standalone tabs are disabled so every remote preview stays lifecycle-managed. */}
            <Show when={!status()?.tailnetConfigured ? fullUrl() : undefined}>
              {(url) => (
                <a
                  class="preview-icon-btn"
                  href={url()}
                  target="_blank"
                  rel="noopener noreferrer"
                  title="Open preview in new tab"
                  aria-label="Open preview in new tab"
                >
                  <ExternalIcon />
                </a>
              )}
            </Show>
          </div>
        </div>

        <Switch>
          <Match when={phase() === 'tailnet_setup'}>
            <div class="preview-state">
              <div class="preview-card">
                <span class="preview-card-kicker">Remote preview setup</span>
                <h3 class="preview-card-title">Separate Tailscale Serve origin required</h3>
                <p class="preview-card-desc">
                  For security, remote live previews run on a dedicated Tailscale Serve HTTPS port so previewed apps stay isolated from Superspace’s origin and pairing key. Run this once on the host Mac:
                </p>
                <Show when={status()?.setupHint}>
                  {(hint) => (
                    <div class="preview-cmd-box">
                      <code class="preview-cmd-code">{hint()}</code>
                      <button type="button" class="preview-btn-ghost" onClick={() => void handleCopyHint()}>
                        {copiedHint() ? 'Copied' : 'Copy'}
                      </button>
                    </div>
                  )}
                </Show>
                <div class="preview-card-actions">
                  <button
                    type="button"
                    class="preview-btn-primary"
                    disabled={busy()}
                    onClick={() => void refreshStatus(targetPort())}
                  >
                    {busy() ? 'Checking…' : 'Recheck'}
                  </button>
                </div>
              </div>
            </div>
          </Match>

          <Match when={phase() === 'awaiting_connect'}>
            <div class="preview-state">
              <div class="preview-card">
                <span class="preview-card-kicker">Live preview</span>
                <h3 class="preview-card-title">
                  Connect to localhost:{targetPort()}
                  {activePath() !== '/' ? activePath() : ''}
                </h3>
                <p class="preview-card-desc">
                  <Show
                    when={targetPortMeta()}
                    fallback="Click Connect to route this local server through Superspace’s isolated separate-origin preview proxy."
                  >
                    {(meta) => (
                      <>
                        Detected <strong>{meta().command}</strong> (PID {meta().pid})
                        {meta().sessionTitle ? ` from “${meta().sessionTitle}”` : ''}. Click Connect to attach this server to an isolated separate-origin preview.
                      </>
                    )}
                  </Show>
                </p>
                <div class="preview-card-actions">
                  <button
                    type="button"
                    class="preview-btn-primary"
                    disabled={busy()}
                    onClick={() => void activateExplicit(targetPort())}
                  >
                    {busy() ? 'Connecting…' : 'Connect preview'}
                  </button>
                  <button
                    type="button"
                    class="preview-btn-ghost"
                    disabled={busy()}
                    onClick={() => void refreshStatus(targetPort())}
                  >
                    Refresh
                  </button>
                </div>
                <Show when={detectedPorts().length > 1}>
                  <div class="preview-port-list">
                    <span class="preview-port-list-label">Other detected local servers</span>
                    <div class="preview-port-pills">
                      <For each={detectedPorts().filter((p) => p.port !== targetPort())}>
                        {(p) => (
                          <button type="button" class="preview-port-pill" onClick={() => selectPort(p.port)}>
                            <span class="preview-port-pill-num">:{p.port}</span>
                            <span class="preview-port-pill-meta">
                              {p.sessionTitle ? `${p.command} · ${p.sessionTitle}` : p.command}
                            </span>
                          </button>
                        )}
                      </For>
                    </div>
                  </div>
                </Show>
              </div>
            </div>
          </Match>

          <Match when={phase() === 'offline'}>
            <div class="preview-state">
              <div class="preview-card">
                <span class="preview-card-kicker">Preview offline</span>
                <h3 class="preview-card-title">
                  Port {targetPort() ?? activePortNumber()} isn’t listening right now
                </h3>
                <p class="preview-card-desc">
                  Start the dev server on that port and retry, or switch to one of the local servers currently listening on this Mac.
                </p>
                <div class="preview-card-actions">
                  <button
                    type="button"
                    class="preview-btn-primary"
                    disabled={busy()}
                    onClick={() => void activateExplicit(targetPort())}
                  >
                    {busy() ? 'Checking…' : 'Retry'}
                  </button>
                </div>
                <Show when={detectedPorts().length > 0}>
                  <div class="preview-port-list">
                    <span class="preview-port-list-label">Detected local servers</span>
                    <div class="preview-port-pills">
                      <For each={detectedPorts()}>
                        {(p) => (
                          <button type="button" class="preview-port-pill" onClick={() => selectPort(p.port)}>
                            <span class="preview-port-pill-num">:{p.port}</span>
                            <span class="preview-port-pill-meta">
                              {p.sessionTitle ? `${p.command} · ${p.sessionTitle}` : p.command}
                            </span>
                          </button>
                        )}
                      </For>
                    </div>
                  </div>
                </Show>
              </div>
            </div>
          </Match>

          <Match when={phase() === 'no_port'}>
            <div class="preview-state">
              <div class="preview-card">
                <span class="preview-card-kicker">Live preview</span>
                <h3 class="preview-card-title">No local dev servers detected</h3>
                <p class="preview-card-desc">
                  Start a dev server (Vite, Next.js, or any localhost HTTP server) and scan again to attach it here.
                </p>
                <div class="preview-card-actions">
                  <button
                    type="button"
                    class="preview-btn-primary"
                    disabled={busy()}
                    onClick={() => void refreshStatus(undefined)}
                  >
                    {busy() ? 'Scanning…' : 'Scan ports'}
                  </button>
                </div>
              </div>
            </div>
          </Match>

          <Match when={phase() === 'error'}>
            <div class="preview-state">
              <div class="preview-card">
                <span class="preview-card-kicker">Live preview</span>
                <h3 class="preview-card-title">Unable to connect preview</h3>
                <p class="preview-card-desc">{errorMsg() ?? 'The preview proxy returned an unexpected error.'}</p>
                <div class="preview-card-actions">
                  <button
                    type="button"
                    class="preview-btn-primary"
                    disabled={busy()}
                    onClick={() => void activateExplicit(targetPort())}
                  >
                    {busy() ? 'Retrying…' : 'Retry'}
                  </button>
                </div>
              </div>
            </div>
          </Match>

          <Match when={phase() === 'loading'}>
            <div class="preview-state">
              <div class="preview-card">
                <span class="preview-card-kicker">Live preview</span>
                <h3 class="preview-card-title">Checking preview…</h3>
                <p class="preview-card-desc">
                  Checking local dev servers and separate-origin preview proxy status.
                </p>
              </div>
            </div>
          </Match>

          <Match when={phase() === 'ready'}>
            <div class={['preview-stage', { framed: viewport() !== 'desktop' }]}>
              <div
                class={[
                  'preview-frame-shell',
                  {
                    tablet: viewport() === 'tablet',
                    mobile: viewport() === 'mobile',
                  },
                ]}
              >
                <Show when={viewport() !== 'desktop'}>
                  <div class="preview-device-bar">
                    {viewport() === 'tablet' ? 'Tablet · 768px' : 'Mobile · 390px'}
                  </div>
                </Show>
                <Show when={iframeInstanceKey()} keyed>
                  {(_key) => (
                    <iframe
                      ref={(el) => setFrameEl(el)}
                      class="preview-iframe"
                      title={props.artifact.title || 'Live preview'}
                      sandbox={
                        status()?.tailnetConfigured
                          ? 'allow-scripts allow-same-origin allow-forms allow-modals allow-downloads'
                          : 'allow-scripts allow-same-origin allow-forms allow-popups allow-modals allow-downloads'
                      }
                      referrerpolicy="origin"
                    />
                  )}
                </Show>
              </div>
            </div>
          </Match>
        </Switch>
      </div>
    </Show>
  );
}
