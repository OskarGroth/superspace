// Authenticated Interactive PTY Terminal Surface (Solid 2 Island over @xterm/xterm).
// Mounts xterm.js + FitAddon strictly on a container ref, streams UTF-8 PTY output
// over SSE with sequence-based delta replay (`sinceSeq`), micro-batches input frames,
// syncs theme with Superspace's light/dark appearance, and cleans up every resource
// in `onSettled`.

import { FitAddon } from '@xterm/addon-fit';
import { Terminal, type ITheme } from '@xterm/xterm';
import '@xterm/xterm/css/xterm.css';
import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type { TerminalInfo, TerminalStreamEvent, TerminalTarget } from '../../../shared/types.ts';
import { post, postHeaders } from '../api.ts';
import { unpaired } from '../state/key.ts';
import { openStream } from '../stream.ts';
import './terminalPane.css';

export interface TerminalPaneProps {
  /** Optional bound session id (creates/attaches a worktree-scoped terminal for this session). */
  sessionId?: string;
  /** Fallback working directory when no sessionId is bound. */
  cwd?: string;
  /** Optional existing terminalId to attach directly. */
  terminalId?: string;
  /** Compact mode when docked in Workbench inspector vs full pane in Strip/Canvas. */
  compact?: boolean;
  /** Optional callback when a terminal id is created/restarted. */
  onTerminalId?: (id: string) => void;
}

type TerminalPhase = 'connecting' | 'running' | 'exited' | 'error';

const INPUT_BATCH_MS = 12;
const INPUT_FLUSH_BYTES = 8192;
const RESIZE_DEBOUNCE_MS = 80;
const RECONNECT_DELTA_MS = 1400;
const NARROW_WIDTH_PX = 560;

const LIGHT_THEME: ITheme = {
  background: '#ffffff',
  foreground: '#1d1d1f',
  cursor: '#0071e3',
  cursorAccent: '#ffffff',
  selectionBackground: 'rgba(0, 113, 227, 0.18)',
  selectionInactiveBackground: 'rgba(0, 0, 0, 0.08)',
  black: '#1d1d1f',
  red: '#c0362c',
  green: '#1d7a37',
  yellow: '#9c6500',
  blue: '#0066cc',
  magenta: '#8944ab',
  cyan: '#0b7285',
  white: '#6e6e73',
  brightBlack: '#86868b',
  brightRed: '#d70015',
  brightGreen: '#248a3d',
  brightYellow: '#b25000',
  brightBlue: '#0071e3',
  brightMagenta: '#af52de',
  brightCyan: '#007aff',
  brightWhite: '#1d1d1f',
};

const DARK_THEME: ITheme = {
  background: '#161618',
  foreground: '#f2f2f2',
  cursor: '#0a84ff',
  cursorAccent: '#161618',
  selectionBackground: 'rgba(10, 132, 255, 0.28)',
  selectionInactiveBackground: 'rgba(255, 255, 255, 0.12)',
  black: '#1c1c1e',
  red: '#ff6961',
  green: '#6fdc8c',
  yellow: '#ffd60a',
  blue: '#64a8ff',
  magenta: '#da8fff',
  cyan: '#66d4cf',
  white: '#d1d1d6',
  brightBlack: '#7c7c80',
  brightRed: '#ff8e86',
  brightGreen: '#8be8a3',
  brightYellow: '#ffe252',
  brightBlue: '#8cc0ff',
  brightMagenta: '#e5b3ff',
  brightCyan: '#8ce3df',
  brightWhite: '#ffffff',
};

interface QuickKey {
  label: string;
  title: string;
  seq: string;
}

const QUICK_KEYS: readonly QuickKey[] = [
  { label: '^C', title: 'Interrupt (Ctrl+C)', seq: '\x03' },
  { label: 'Tab', title: 'Tab completion', seq: '\t' },
  { label: 'Esc', title: 'Escape', seq: '\x1b' },
  { label: '↑', title: 'Previous command (Up arrow)', seq: '\x1b[A' },
  { label: '↓', title: 'Next command (Down arrow)', seq: '\x1b[B' },
];

/** Safely parses a `terminal` artifact's JSON content without throwing on malformed input. */
export function parseTerminalPayload(content?: string): TerminalTarget | undefined {
  if (!content || typeof content !== 'string') return undefined;
  try {
    const raw = JSON.parse(content) as Partial<TerminalTarget> | null;
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
    const out: TerminalTarget = {};
    if (typeof raw.terminalId === 'string' && raw.terminalId.trim()) out.terminalId = raw.terminalId.trim();
    if (typeof raw.sessionId === 'string' && raw.sessionId.trim()) out.sessionId = raw.sessionId.trim();
    if (typeof raw.cwd === 'string' && raw.cwd.trim()) out.cwd = raw.cwd.trim();
    return out;
  } catch {
    return undefined;
  }
}

function isDarkAppearance(): boolean {
  if (typeof document === 'undefined') return false;
  const explicit = document.documentElement.dataset.theme;
  if (explicit === 'dark') return true;
  if (explicit === 'light') return false;
  return typeof window !== 'undefined' && window.matchMedia?.('(prefers-color-scheme: dark)').matches === true;
}

function pathBasename(path?: string): string {
  if (!path) return 'shell';
  const trimmed = path.replace(/\/+$/, '');
  if (!trimmed) return '/';
  const idx = trimmed.lastIndexOf('/');
  return idx >= 0 ? trimmed.slice(idx + 1) : trimmed;
}

function ClearIcon() {
  return (
    <svg width={13} height={13} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <path d="M3 6h18" />
      <path d="M8 6V4h8v2" />
      <path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6" />
    </svg>
  );
}

function RestartIcon() {
  return (
    <svg width={13} height={13} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <path d="M21 12a9 9 0 1 1-2.64-6.36" />
      <path d="M21 3v6h-6" />
    </svg>
  );
}

function KeypadIcon() {
  return (
    <svg width={13} height={13} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <rect x="3" y="5" width="18" height="14" rx="2.5" />
      <path d="M7 10h.01M12 10h.01M17 10h.01M8 14h8" />
    </svg>
  );
}

export function TerminalPane(props: TerminalPaneProps) {
  const [info, setInfo] = createSignal<TerminalInfo | null>(null);
  const [phase, setPhase] = createSignal<TerminalPhase>('connecting');
  const [connected, setConnected] = createSignal(true);
  const [errorMsg, setErrorMsg] = createSignal<string | undefined>(undefined);
  const [busy, setBusy] = createSignal(false);
  const [isNarrow, setIsNarrow] = createSignal(false);
  const [keysOverride, setKeysOverride] = createSignal<boolean | undefined>(undefined);
  const [islandReady, setIslandReady] = createSignal(false);

  const keysVisible = createMemo(() => keysOverride() ?? isNarrow());
  const cwdLabel = createMemo(() => pathBasename(info()?.cwd ?? props.cwd));
  const cwdTitle = createMemo(() => info()?.cwd ?? props.cwd ?? '');
  const shellLabel = createMemo(() => pathBasename(info()?.shell));

  // Imperative island references (never exposed to reactive JSX).
  let rootEl: HTMLDivElement | undefined;
  let viewportEl: HTMLDivElement | undefined;
  let term: Terminal | undefined;
  let fitAddon: FitAddon | undefined;
  let closeStream: (() => void) | undefined;
  let resizeTimer: ReturnType<typeof setTimeout> | undefined;
  let inputTimer: ReturnType<typeof setTimeout> | undefined;
  let reconnectTimer: ReturnType<typeof setTimeout> | undefined;

  let disposed = false;
  let connectSeq = 0;
  let activeId: string | undefined;
  let currentPhase: TerminalPhase = 'connecting';
  let lastSeq = 0;
  let lastSentCols = 0;
  let lastSentRows = 0;
  let pendingInput = '';
  let inputChain: Promise<void> = Promise.resolve();
  let exitBannerShown = false;

  const updatePhase = (next: TerminalPhase) => {
    currentPhase = next;
    setPhase(next);
  };

  const stopStream = () => {
    if (reconnectTimer) {
      clearTimeout(reconnectTimer);
      reconnectTimer = undefined;
    }
    if (closeStream) {
      closeStream();
      closeStream = undefined;
    }
  };

  const clearInputQueue = () => {
    if (inputTimer) {
      clearTimeout(inputTimer);
      inputTimer = undefined;
    }
    pendingInput = '';
  };

  const measureDims = (): { cols: number; rows: number } => {
    if (fitAddon) {
      try {
        const dims = fitAddon.proposeDimensions();
        if (dims && Number.isFinite(dims.cols) && Number.isFinite(dims.rows) && dims.cols > 0 && dims.rows > 0) {
          return { cols: dims.cols, rows: dims.rows };
        }
      } catch {
        // Container may be hidden or zero-sized momentarily.
      }
    }
    return { cols: term?.cols ?? 100, rows: term?.rows ?? 28 };
  };

  const safeFit = (): { cols: number; rows: number } | undefined => {
    if (!fitAddon || !term || !viewportEl) return undefined;
    if (viewportEl.clientWidth < 20 || viewportEl.clientHeight < 20) return undefined;
    try {
      fitAddon.fit();
      return { cols: term.cols, rows: term.rows };
    } catch {
      return undefined;
    }
  };

  const syncResize = (force = false) => {
    const id = activeId;
    if (!id || currentPhase !== 'running') return;
    const dims = safeFit();
    if (!dims) return;
    if (!force && dims.cols === lastSentCols && dims.rows === lastSentRows) return;
    lastSentCols = dims.cols;
    lastSentRows = dims.rows;
    void post<TerminalInfo>(`/api/terminals/${encodeURIComponent(id)}/resize`, {
      cols: dims.cols,
      rows: dims.rows,
    }).catch(() => {
      // Resize races against terminal exit are harmless.
    });
  };

  const scheduleResize = () => {
    if (resizeTimer) clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => {
      resizeTimer = undefined;
      syncResize(false);
    }, RESIZE_DEBOUNCE_MS);
  };

  const flushInput = () => {
    if (inputTimer) {
      clearTimeout(inputTimer);
      inputTimer = undefined;
    }
    const id = activeId;
    const batch = pendingInput;
    pendingInput = '';
    if (!id || !batch || disposed) return;

    // Serialize input POSTs so rapid typing & multi-chunk pastes never arrive out of order.
    inputChain = inputChain
      .then(async () => {
        if (disposed || activeId !== id) return;
        await post(`/api/terminals/${encodeURIComponent(id)}/input`, { data: batch });
      })
      .catch((err: unknown) => {
        if (disposed || activeId !== id) return;
        const msg = err instanceof Error ? err.message : 'Failed to send terminal input';
        if (currentPhase === 'running') setErrorMsg(msg);
      });
  };

  const queueInput = (data: string) => {
    if (!data || !activeId || currentPhase !== 'running') return;
    pendingInput += data;
    if (pendingInput.length >= INPUT_FLUSH_BYTES) {
      flushInput();
      return;
    }
    if (!inputTimer) {
      inputTimer = setTimeout(flushInput, INPUT_BATCH_MS);
    }
  };

  const writeExitNotice = (code: number | null, signal: string | null) => {
    if (!term || exitBannerShown) return;
    exitBannerShown = true;
    const detail = code !== null ? `code ${code}` : signal ? signal : 'closed';
    term.write(`\r\n\x1b[2m[Process exited · ${detail}]\x1b[0m\r\n`);
  };

  const applyStreamEvent = (id: string, ev: TerminalStreamEvent | undefined) => {
    if (disposed || activeId !== id || !ev || typeof ev !== 'object') return;
    if (ev.type === 'snapshot') {
      setInfo(ev.info);
      setErrorMsg(undefined);
      updatePhase(ev.info.running ? 'running' : 'exited');
      lastSentCols = ev.info.cols;
      lastSentRows = ev.info.rows;

      if (ev.truncated && lastSeq > 0) {
        term?.write('\r\n\x1b[2m[… earlier output truncated …]\x1b[0m\r\n');
      }
      for (const chunk of ev.chunks) {
        if (chunk.seq > lastSeq) {
          lastSeq = chunk.seq;
          term?.write(chunk.data);
        }
      }
      if (!ev.info.running) {
        writeExitNotice(ev.info.exitCode ?? null, ev.info.exitSignal ?? null);
      } else {
        scheduleResize();
      }
      return;
    }

    if (ev.type === 'output') {
      if (ev.chunk && ev.chunk.seq > lastSeq) {
        lastSeq = ev.chunk.seq;
        term?.write(ev.chunk.data);
      }
      return;
    }

    if (ev.type === 'exit') {
      setInfo((prev) =>
        prev ? { ...prev, running: false, exitCode: ev.code ?? null, exitSignal: ev.signal ?? null } : prev,
      );
      updatePhase('exited');
      writeExitNotice(ev.code ?? null, ev.signal ?? null);
    }
  };

  const attachStream = (id: string) => {
    stopStream();
    const url = `/api/terminals/${encodeURIComponent(id)}/stream?sinceSeq=${lastSeq}`;
    closeStream = openStream(
      url,
      {
        terminal: (ev: TerminalStreamEvent) => applyStreamEvent(id, ev),
        snapshot: (data: any) =>
          applyStreamEvent(id, data?.type === 'snapshot' ? data : { type: 'snapshot', ...data }),
        output: (data: any) =>
          applyStreamEvent(id, data?.type === 'output' ? data : { type: 'output', chunk: data?.chunk ?? data }),
        exit: (data: any) =>
          applyStreamEvent(
            id,
            data?.type === 'exit'
              ? data
              : { type: 'exit', code: data?.code ?? null, signal: data?.signal ?? null },
          ),
        message: (ev: TerminalStreamEvent) => applyStreamEvent(id, ev),
      },
      (isUp) => {
        if (disposed || activeId !== id) return;
        setConnected(isUp);
        if (isUp) {
          if (reconnectTimer) {
            clearTimeout(reconnectTimer);
            reconnectTimer = undefined;
          }
        } else if (currentPhase === 'running' && lastSeq > 0 && !reconnectTimer) {
          // Re-open SSE with the latest `sinceSeq` so reconnects replay only unseen delta chunks.
          reconnectTimer = setTimeout(() => {
            reconnectTimer = undefined;
            if (!disposed && activeId === id && currentPhase === 'running') {
              attachStream(id);
            }
          }, RECONNECT_DELTA_MS);
        }
      },
    );
  };

  const connectTarget = async (opts: { terminalId?: string; sessionId?: string; cwd?: string; forceNew?: boolean }) => {
    const mySeq = ++connectSeq;
    stopStream();
    clearInputQueue();
    activeId = undefined;
    lastSeq = 0;
    lastSentCols = 0;
    lastSentRows = 0;
    exitBannerShown = false;
    term?.reset();

    updatePhase('connecting');
    setConnected(true);
    setErrorMsg(undefined);

    try {
      let id = opts.forceNew ? undefined : opts.terminalId;
      if (!id) {
        const dims = safeFit() ?? measureDims();
        const created = await post<TerminalInfo>('/api/terminals', {
          sessionId: opts.sessionId,
          cwd: opts.cwd,
          cols: dims.cols,
          rows: dims.rows,
        });
        if (disposed || mySeq !== connectSeq) return;
        id = created.id;
        setInfo(created);
        lastSentCols = created.cols;
        lastSentRows = created.rows;
        props.onTerminalId?.(created.id);
      }

      if (disposed || mySeq !== connectSeq) return;
      activeId = id;
      attachStream(id);
    } catch (err: unknown) {
      if (disposed || mySeq !== connectSeq) return;
      updatePhase('error');
      setErrorMsg(err instanceof Error ? err.message : 'Could not open terminal.');
    }
  };

  const handleClear = () => {
    term?.clear();
    term?.focus();
  };

  const handleRestart = async () => {
    if (busy()) return;
    setBusy(true);
    const oldId = activeId;
    const prevInfo = info();
    stopStream();
    clearInputQueue();

    try {
      if (oldId) {
        const res = await fetch(`/api/terminals/${encodeURIComponent(oldId)}`, {
          method: 'DELETE',
          headers: postHeaders(),
        });
        if (res.status === 401) unpaired.set(true);
      }
    } catch {
      // Best-effort close before spawning a fresh shell.
    } finally {
      if (!disposed) {
        setBusy(false);
        await connectTarget({
          sessionId: props.sessionId ?? prevInfo?.sessionId,
          cwd: props.cwd ?? prevInfo?.cwd,
          forceNew: true,
        });
        term?.focus();
      }
    }
  };

  const handleQuickKey = (seq: string) => {
    queueInput(seq);
    flushInput();
    term?.focus();
  };

  // Mount xterm island, ResizeObserver, and theme observers once after initial settle.
  onSettled(() => {
    if (!viewportEl) return;

    const instance = new Terminal({
      fontFamily: "ui-monospace, 'SF Mono', Menlo, Monaco, Consolas, monospace",
      fontSize: props.compact ? 12 : 12.5,
      lineHeight: 1.35,
      cursorBlink: true,
      cursorStyle: 'bar',
      scrollback: 5000,
      theme: isDarkAppearance() ? DARK_THEME : LIGHT_THEME,
      allowProposedApi: false,
    });
    const fit = new FitAddon();
    instance.loadAddon(fit);
    instance.open(viewportEl);

    term = instance;
    fitAddon = fit;

    const dataSub = instance.onData((data) => queueInput(data));

    const syncTheme = () => {
      if (term) term.options.theme = isDarkAppearance() ? DARK_THEME : LIGHT_THEME;
    };

    const themeObserver = new MutationObserver(syncTheme);
    themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ['data-theme'],
    });

    const colorMedia = window.matchMedia?.('(prefers-color-scheme: dark)');
    colorMedia?.addEventListener('change', syncTheme);

    const resizeObserver = new ResizeObserver((entries) => {
      const width = rootEl?.clientWidth ?? entries[0]?.contentRect.width ?? 0;
      if (width > 0) setIsNarrow(width < NARROW_WIDTH_PX);
      scheduleResize();
    });
    if (rootEl) resizeObserver.observe(rootEl);
    resizeObserver.observe(viewportEl);

    if (rootEl && rootEl.clientWidth > 0) {
      setIsNarrow(rootEl.clientWidth < NARROW_WIDTH_PX);
    }
    safeFit();
    setIslandReady(true);

    return () => {
      disposed = true;
      connectSeq++;
      stopStream();
      clearInputQueue();
      if (resizeTimer) {
        clearTimeout(resizeTimer);
        resizeTimer = undefined;
      }
      dataSub.dispose();
      resizeObserver.disconnect();
      themeObserver.disconnect();
      colorMedia?.removeEventListener('change', syncTheme);
      fit.dispose();
      instance.dispose();
      term = undefined;
      fitAddon = undefined;
    };
  });

  // Update terminal font density cleanly when switching between compact and full layouts.
  createEffect(
    () => [islandReady(), Boolean(props.compact)] as const,
    ([ready, compact]) => {
      if (!ready || !term) return;
      const nextSize = compact ? 12 : 12.5;
      if (term.options.fontSize !== nextSize) {
        term.options.fontSize = nextSize;
        scheduleResize();
      }
    },
  );

  // Connect or re-attach whenever target props change after the xterm island is mounted.
  createEffect(
    () => [islandReady(), props.terminalId ?? '', props.sessionId ?? '', props.cwd ?? ''] as const,
    ([ready, terminalId, sessionId, cwd]) => {
      if (!ready) return;
      // Avoid tearing down an already-attached terminal when our own onTerminalId callback updates the prop.
      if (terminalId && terminalId === activeId) return;
      void connectTarget({
        terminalId: terminalId || undefined,
        sessionId: sessionId || undefined,
        cwd: cwd || undefined,
      });
    },
  );

  return (
    <div
      ref={(el) => {
        rootEl = el;
      }}
      class={['terminal-pane', { compact: Boolean(props.compact), narrow: isNarrow() }]}
      data-allow-scroll="true"
    >
      <div class="terminal-toolbar">
        <div class="terminal-meta">
          <span
            class={[
              'terminal-dot',
              {
                running: phase() === 'running',
                connecting: phase() === 'connecting',
                exited: phase() === 'exited',
                error: phase() === 'error',
              },
            ]}
            title={
              phase() === 'running'
                ? 'Terminal running'
                : phase() === 'connecting'
                  ? 'Connecting…'
                  : phase() === 'exited'
                    ? 'Shell exited'
                    : 'Terminal error'
            }
          />
          <span class="terminal-cwd-pill" title={cwdTitle()}>
            {cwdLabel()}
          </span>
          <span class="terminal-shell-name">{shellLabel()}</span>
          <Show when={!connected() && phase() === 'running'}>
            <span class="terminal-status-chip">Reconnecting…</span>
          </Show>
          <Show when={phase() === 'exited'}>
            <span class="terminal-status-chip muted">Exited</span>
          </Show>
        </div>

        <div class="terminal-actions">
          <button
            type="button"
            class={['terminal-btn', { active: keysVisible() }]}
            title={keysVisible() ? 'Hide quick keys' : 'Show quick keys'}
            aria-label="Toggle quick keys"
            aria-pressed={keysVisible() ? 'true' : 'false'}
            onClick={() => setKeysOverride(!keysVisible())}
          >
            <KeypadIcon />
          </button>
          <button
            type="button"
            class="terminal-btn"
            title="Clear terminal"
            aria-label="Clear terminal"
            onClick={handleClear}
          >
            <ClearIcon />
            <span class="terminal-btn-label">Clear</span>
          </button>
          <button
            type="button"
            class="terminal-btn"
            title="Restart shell"
            aria-label="Restart shell"
            disabled={busy()}
            onClick={() => void handleRestart()}
          >
            <RestartIcon />
            <span class="terminal-btn-label">Restart</span>
          </button>
        </div>
      </div>

      <Show when={errorMsg()}>
        {(msg) => (
          <div class="terminal-error-bar" role="alert">
            <span class="terminal-error-text">{msg()}</span>
            <button
              type="button"
              class="terminal-retry-btn"
              disabled={busy()}
              onClick={() => void handleRestart()}
            >
              Retry
            </button>
          </div>
        )}
      </Show>

      <div
        class="terminal-stage"
        onClick={() => term?.focus()}
      >
        <div
          ref={(el) => {
            viewportEl = el;
          }}
          class="terminal-viewport"
        />
      </div>

      <Show when={keysVisible()}>
        <div class="terminal-quick-keys" role="toolbar" aria-label="Terminal quick keys">
          <For each={QUICK_KEYS}>
            {(item) => (
              <button
                type="button"
                class="terminal-key-btn"
                title={item.title}
                disabled={phase() !== 'running'}
                onPointerDown={(e) => e.preventDefault()}
                onClick={() => handleQuickKey(item.seq)}
              >
                {item.label}
              </button>
            )}
          </For>
        </div>
      </Show>
    </div>
  );
}
