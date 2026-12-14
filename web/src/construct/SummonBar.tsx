// Layer 3 Screen-Space Summon Bar & ⌘K Command / Agent Launch Sheet.
// Always renders crisp 1:1 macOS pixels above the spatial canvas — jump to any artifact,
// summon a new Claude/Codex/Antigravity session directly into the Construct, or drop a note/visual.

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import {
  BACKENDS,
  type Artifact,
  type BackendId,
  type BackendOption,
  type DetectedPort,
  type Effort,
  type ModelOption,
  type PermissionMode,
  type Placement,
  type PreviewStatus,
  type ProfileOption,
  type SessionSummary,
  type StartOptions,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { post, requestIds } from '../api.ts';
import { backendLabel, MAIN_PROFILE, plainTitle } from '../format.ts';
import { Settings, startOptions } from '../settings.tsx';
import { codeSearchStore, resetWebCodeSearch, scheduleWebCodeSearch } from '../state/codeSearch.ts';
import { pairingGeneration, unpaired } from '../state/key.ts';
import { defaultPermissionModeStore, nextPrimaryPermissionMode } from '../state/permissionPrefs.ts';
import { setTheme, themeStore } from '../theme.ts';
import { StatusDot } from '../StatusDot.tsx';
import {
  GlobeIcon,
  PlusIcon,
  SearchIcon,
  SettingsIcon,
  SparklesIcon,
  XIcon,
} from './icons.tsx';

export type SummonMode = 'closed' | 'search' | 'code' | 'agent' | 'preview';

interface SummonBarProps {
  mode: SummonMode;
  artifacts: Artifact[];
  placements: Placement[];
  sessions: SessionSummary[];
  activeSessionId?: string;
  onOpen: (mode: SummonMode) => void;
  onClose: () => void;
  onJumpToPlacement: (placementId: string) => void;
  onSummonSession: (sessionId: string) => void;
  onCreatePreview: (port: number, path?: string, title?: string) => void;
  onOpenSettings?: () => void;
  onOpenCodeMatch?: (sessionId: string, path: string, line: number) => void;
}

export function SummonBar(props: SummonBarProps) {
  const [query, setQuery] = createSignal('');
  const [codeQuery, setCodeQuery] = createSignal('');
  const [selectedIdx, setSelectedIdx] = createSignal(0);
  const [codeSelectedIdx, setCodeSelectedIdx] = createSignal(0);
  const activeTheme = fromStore(themeStore);
  const codeSearchState = fromStore(codeSearchStore);
  const isUnpaired = fromStore(unpaired);
  const pairGen = fromStore(pairingGeneration);

  // Agent launcher state (loaded lazily on first open).
  const [folders, setFolders] = createSignal<StartOptions['folders']>([]);
  const [backends, setBackends] = createSignal<BackendOption[]>([]);
  const [fallbackModels, setFallbackModels] = createSignal<ModelOption[]>([]);
  const [profiles, setProfiles] = createSignal<ProfileOption[]>([]);
  const [backend, setBackend] = createSignal<BackendId>('claude');
  const [cwd, setCwd] = createSignal('');
  const [mode, setModeRaw] = createSignal<PermissionMode>(defaultPermissionModeStore.get());
  const [modeTouched, setModeTouched] = createSignal(false);
  const setMode = (next: PermissionMode) => {
    setModeTouched(true);
    setModeRaw(next);
  };
  const [model, setModel] = createSignal('default');
  const [effort, setEffort] = createSignal<Effort | ''>('');
  const [worktree, setWorktree] = createSignal(true);
  const [promptText, setPromptText] = createSignal('');
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string>();

  // Preview inputs.
  const [previewPort, setPreviewPort] = createSignal('');
  const [previewPath, setPreviewPath] = createSignal('/');
  const [previewTitle, setPreviewTitle] = createSignal('');
  const [detectedPorts, setDetectedPorts] = createSignal<DetectedPort[]>([]);
  const [loadingPorts, setLoadingPorts] = createSignal(false);

  let searchInput: HTMLInputElement | undefined;
  let codeSearchInput: HTMLInputElement | undefined;
  let codeResultsEl: HTMLDivElement | undefined;
  let promptInput: HTMLTextAreaElement | undefined;
  const idFor = requestIds();

  onSettled(() => {
    void startOptions(false).then((o) => {
      setFolders(o.folders);
      setBackends(o.backends ?? []);
      setFallbackModels(o.models);
      setProfiles(o.profiles);
      setCwd((c) => c || (o.folders[0]?.path ?? ''));
      if (!modeTouched()) setModeRaw(o.defaultPermissionMode ?? defaultPermissionModeStore.get());
    }, () => {});
    const onCycle = (e: KeyboardEvent) => {
      if (props.mode !== 'agent') return;
      if ((e.metaKey || e.ctrlKey) && e.shiftKey && e.key.toLowerCase() === 'm') {
        e.preventDefault();
        setMode(nextPrimaryPermissionMode(mode()));
      }
    };
    window.addEventListener('keydown', onCycle);
    return () => {
      window.removeEventListener('keydown', onCycle);
      resetWebCodeSearch();
    };
  });

  createEffect(
    () => props.mode,
    (m) => {
      setError(undefined);
      if (m !== 'code') {
        resetWebCodeSearch();
      }
      if (m === 'search') {
        setQuery('');
        setSelectedIdx(0);
        queueMicrotask(() => searchInput?.focus());
      } else if (m === 'code') {
        setCodeQuery('');
        setCodeSelectedIdx(0);
        resetWebCodeSearch();
        queueMicrotask(() => codeSearchInput?.focus());
      } else if (m === 'agent') {
        setModeTouched(false);
        setModeRaw(defaultPermissionModeStore.get());
        void startOptions(true).then((o) => {
          setFolders(o.folders);
          setBackends(o.backends ?? []);
          setFallbackModels(o.models);
          setProfiles(o.profiles);
          setCwd((c) => c || (o.folders[0]?.path ?? ''));
          if (!modeTouched()) setModeRaw(o.defaultPermissionMode ?? defaultPermissionModeStore.get());
        }, () => {});
        queueMicrotask(() => promptInput?.focus());
      } else if (m === 'preview') {
        setLoadingPorts(true);
        const ac = new AbortController();
        const SYSTEM_DAEMON_RE = /^(controlce|rapportd|sharingd|airplayxp|identitys|commcente|userevent|mdnsrespo|language_|claude$|codex$)/i;
        const DEV_SERVER_RE = /^(node|vite|bun|deno|python|ruby|go|next|astro|php|java|caddy|nginx|cargo|esbuild|webpack|parcel|hugo|jekyll|flask|uvicorn|gunicorn)/i;
        void fetch('/api/previews', { signal: ac.signal })
          .then((r) => (r.ok ? (r.json() as Promise<PreviewStatus>) : undefined))
          .then(
            (st) => {
              if (ac.signal.aborted) return;
              const raw = st?.ports ?? [];
              const filtered = raw.filter((p) => p.sessionId || !SYSTEM_DAEMON_RE.test(p.command));
              const sorted = [...filtered].sort((a, b) => {
                const aScore = (a.sessionId ? 2 : 0) + (DEV_SERVER_RE.test(a.command) ? 1 : 0);
                const bScore = (b.sessionId ? 2 : 0) + (DEV_SERVER_RE.test(b.command) ? 1 : 0);
                if (aScore !== bScore) return bScore - aScore;
                return a.port - b.port;
              });
              setDetectedPorts(sorted);
              if (!previewPort() && sorted[0]) setPreviewPort(String(sorted[0].port));
            },
            () => {},
          )
          .finally(() => {
            if (!ac.signal.aborted) setLoadingPorts(false);
          });
        return () => ac.abort();
      }
    },
  );

  // Reset code search state cleanly if the target session or pairing state changes while the Code tab is open.
  createEffect(
    () => (props.mode === 'code' ? `${props.activeSessionId ?? ''}::${pairGen()}::${isUnpaired() ? '1' : '0'}` : undefined),
    (key) => {
      if (key === undefined) return;
      setCodeQuery('');
      setCodeSelectedIdx(0);
      resetWebCodeSearch();
    },
  );

  // Keep the keyboard-selected code match scrolled into view inside the 360px scroll container.
  createEffect(
    () => (props.mode === 'code' ? [activeCodeIdx(), codeMatches().length] as const : undefined),
    (sel) => {
      if (!sel || sel[1] === 0) return;
      queueMicrotask(() => {
        const activeBtn = codeResultsEl?.querySelector<HTMLElement>('.summon-item.on');
        activeBtn?.scrollIntoView({ block: 'nearest' });
      });
    },
  );

  const activeBackend = createMemo(() => backends().find((b) => b.id === backend()));
  const models = createMemo(() => activeBackend()?.models ?? fallbackModels());
  const isGit = createMemo(() => folders().find((f) => f.path === cwd())?.git ?? false);
  const chosenProfile = createMemo(() => profiles().find((p) => p.name === MAIN_PROFILE));
  const backendReady = createMemo(() => (backend() === 'claude' ? chosenProfile()?.ready !== false : activeBackend()?.ready !== false));
  const canLaunch = createMemo(() => !!cwd() && !!promptText().trim() && backendReady() && !busy());

  const launchAgent = async () => {
    if (!canLaunch()) return;
    setBusy(true);
    setError(undefined);
    const body = {
      cwd: cwd(),
      prompt: promptText().trim(),
      backend: backend(),
      permissionMode: mode(),
      model: model(),
      effort: effort() || undefined,
      worktree: worktree() && isGit(),
      ...(backend() === 'claude' ? { profile: MAIN_PROFILE } : {}),
    };
    try {
      const { id } = await post<{ id: string }>('/api/sessions', { ...body, clientId: idFor(body) });
      setPromptText('');
      props.onClose();
      props.onSummonSession(id);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBusy(false);
    }
  };

  interface PaletteItem {
    id: string;
    label: string;
    detail?: string;
    badge?: string;
    status?: SessionSummary['status'];
    kind: 'action' | 'placement' | 'session';
    run: () => void;
  }

  const items = createMemo<PaletteItem[]>(() => {
    const q = query().trim().toLowerCase();
    const out: PaletteItem[] = [];
    const sessById = new Map(props.sessions.map((s) => [s.id, s]));
    const artById = new Map(props.artifacts.map((a) => [a.id, a]));
    const placedSessions = new Set<string>();

    // Placed artifacts first, ordered by urgency (Needs You -> Working -> recent activity).
    const statusOrder = (st?: SessionSummary['status']): number =>
      st === 'waiting' ? 0 : st === 'working' ? 1 : st === 'idle' ? 2 : 3;
    const sortedPlacements = [...props.placements].sort((a, b) => {
      const artA = artById.get(a.artifactId);
      const artB = artById.get(b.artifactId);
      const sA = artA?.kind === 'thread' && artA.sessionId ? sessById.get(artA.sessionId) : undefined;
      const sB = artB?.kind === 'thread' && artB.sessionId ? sessById.get(artB.sessionId) : undefined;
      const rankDiff = statusOrder(sA?.status) - statusOrder(sB?.status);
      if (rankDiff !== 0) return rankDiff;
      return (sB?.lastActivity ?? artB?.updatedAt ?? 0) - (sA?.lastActivity ?? artA?.updatedAt ?? 0);
    });
    for (const p of sortedPlacements) {
      const art = artById.get(p.artifactId);
      if (!art) continue;
      const isThread = art.kind === 'thread';
      if (isThread && art.sessionId) placedSessions.add(art.sessionId);
      const s = isThread && art.sessionId ? sessById.get(art.sessionId) : undefined;
      const label = plainTitle((isThread ? s?.title : undefined) || art.title);
      const detail = s ? s.project.name : art.kind;
      if (
        !q ||
        label.toLowerCase().includes(q) ||
        detail.toLowerCase().includes(q) ||
        (s && (backendLabel(s.backend).toLowerCase().includes(q) || (s.backend === 'antigravity' && 'gemini'.includes(q))))
      ) {
        out.push({
          id: `p:${p.id}`,
          label,
          detail,
          badge: s ? backendLabel(s.backend) : art.kind,
          status: s?.status,
          kind: 'placement',
          run: () => {
            props.onClose();
            props.onJumpToPlacement(p.id);
          },
        });
      }
    }

    // Sessions not currently placed in this Space (sorted by urgency + recency).
    const sortedUnplaced = [...props.sessions]
      .filter((s) => !placedSessions.has(s.id))
      .sort((a, b) => statusOrder(a.status) - statusOrder(b.status) || b.lastActivity - a.lastActivity);
    for (const s of sortedUnplaced) {
      const label = plainTitle(s.title);
      const detail = `Summon from ${s.project.name}`;
      if (
        !q ||
        label.toLowerCase().includes(q) ||
        s.project.name.toLowerCase().includes(q) ||
        backendLabel(s.backend).toLowerCase().includes(q) ||
        (s.backend === 'antigravity' && 'gemini'.includes(q))
      ) {
        out.push({
          id: `s:${s.id}`,
          label,
          detail,
          badge: backendLabel(s.backend),
          status: s.status,
          kind: 'session',
          run: () => {
            props.onClose();
            props.onSummonSession(s.id);
          },
        });
      }
    }

    // Commands / actions.
    const actions: PaletteItem[] = [
      {
        id: 'act:agent',
        label: q ? `New agent: “${query().trim()}”` : 'New agent session…',
        detail: 'Claude Code, Codex, or Antigravity (optional git worktree)',
        badge: '⌘N',
        kind: 'action',
        run: () => {
          if (query().trim()) setPromptText(query().trim());
          props.onOpen('agent');
        },
      },
      {
        id: 'act:preview',
        label: 'Open live preview…',
        detail: 'Preview a local dev server over a separate origin (localhost or Tailscale)',
        kind: 'action',
        run: () => props.onOpen('preview'),
      },
      {
        id: 'act:theme',
        label: activeTheme() === 'light' ? 'Switch to Dark theme' : 'Switch to Light theme',
        detail: 'Toggle appearance between obsidian dark and studio daylight',
        kind: 'action',
        run: () => {
          setTheme(activeTheme() === 'light' ? 'dark' : 'light');
          props.onClose();
        },
      },
      ...(props.activeSessionId
        ? [
            {
              id: 'act:code-search',
              label: 'Search workspace code',
              detail: 'Find text across session files and jump to line',
              badge: '⌘⌥F',
              kind: 'action' as const,
              run: () => props.onOpen('code'),
            },
          ]
        : []),
      ...(props.onOpenSettings
        ? [
            {
              id: 'act:settings',
              label: 'Open Settings',
              detail: 'Appearance, background, default permission mode, accounts & worktrees',
              badge: '⌘,',
              kind: 'action' as const,
              run: () => {
                props.onClose();
                props.onOpenSettings?.();
              },
            },
          ]
        : []),
    ];

    for (const a of actions) {
      if (!q || a.label.toLowerCase().includes(q) || (a.detail ?? '').toLowerCase().includes(q) || a.id === 'act:agent') {
        out.push(a);
      }
    }
    return out.slice(0, 24);
  });

  const activeIdx = createMemo(() => Math.min(selectedIdx(), Math.max(0, items().length - 1)));
  const codeMatches = createMemo(() => codeSearchState().matches.slice(0, 20));
  const activeCodeIdx = createMemo(() => Math.min(codeSelectedIdx(), Math.max(0, codeMatches().length - 1)));

  const compactMatchDir = (relPath: string): string => {
    const slash = relPath.lastIndexOf('/');
    if (slash <= 0) return 'Code';
    const parts = relPath.slice(0, slash).split('/').filter(Boolean);
    return parts.length <= 2 ? parts.join('/') : parts.slice(-2).join('/');
  };

  const matchBasename = (relPath: string): string => {
    const slash = relPath.lastIndexOf('/');
    return slash >= 0 ? relPath.slice(slash + 1) : relPath;
  };

  const openCodeMatchRow = (relPath: string, line: number) => {
    const sid = props.activeSessionId;
    if (!sid) return;
    resetWebCodeSearch();
    props.onClose();
    props.onOpenCodeMatch?.(sid, relPath, line);
  };

  return (
    <Show when={props.mode !== 'closed'}>
        <div
          class="summon-backdrop"
          onPointerDown={(e) => {
            if (e.target === e.currentTarget) props.onClose();
          }}
        >
          <div class="summon-sheet" role="dialog" aria-modal="true" aria-label="Command palette">
            <div class="summon-tabs">
              <button class={['summon-tab', { on: props.mode === 'search' }]} onClick={() => props.onOpen('search')}>
                <SearchIcon size={13} />
                <span>Search</span>
              </button>
              <Show when={props.activeSessionId}>
                <button class={['summon-tab', { on: props.mode === 'code' }]} onClick={() => props.onOpen('code')}>
                  <SearchIcon size={13} />
                  <span>Code</span>
                </button>
              </Show>
              <button class={['summon-tab', { on: props.mode === 'agent' }]} onClick={() => props.onOpen('agent')}>
                <PlusIcon size={13} />
                <span>New Agent</span>
              </button>
              <button class={['summon-tab', { on: props.mode === 'preview' }]} onClick={() => props.onOpen('preview')}>
                <GlobeIcon size={13} />
                <span>Preview</span>
              </button>
              <button class="summon-close" aria-label="Close" onClick={() => props.onClose()}>
                <XIcon size={14} />
              </button>
            </div>

            {/* Search / Jump / Commands */}
            <Show when={props.mode === 'search'}>
              <div class="summon-search-row">
                <SearchIcon size={15} class="muted" />
                <input
                  ref={(el) => (searchInput = el)}
                  class="summon-input"
                  placeholder="Jump to a thread, or type a prompt…"
                  value={query()}
                  onInput={(e) => {
                    setQuery(e.currentTarget.value);
                    setSelectedIdx(0);
                  }}
                  onKeyDown={(e) => {
                    const list = items();
                    if (e.key === 'ArrowDown') {
                      e.preventDefault();
                      setSelectedIdx((i) => (list.length ? (i + 1) % list.length : 0));
                    } else if (e.key === 'ArrowUp') {
                      e.preventDefault();
                      setSelectedIdx((i) => (list.length ? (i - 1 + list.length) % list.length : 0));
                    } else if (e.key === 'Enter' && list[activeIdx()]) {
                      e.preventDefault();
                      list[activeIdx()]!.run();
                    } else if (e.key === 'Escape') {
                      e.preventDefault();
                      props.onClose();
                    }
                  }}
                />
              </div>
              <div class="summon-results">
                <For each={items()}>
                  {(item, idx) => (
                    <button
                      class={['summon-item', { on: idx() === activeIdx() }]}
                      onMouseEnter={() => setSelectedIdx(idx())}
                      onClick={item.run}
                    >
                      <span class="summon-item-left">
                        <Show
                          when={item.status}
                          fallback={
                            <Show
                              when={item.id === 'act:agent'}
                              fallback={
                                <Show
                                  when={item.id === 'act:preview'}
                                  fallback={
                                    <Show when={item.id === 'act:settings'} fallback={<SparklesIcon size={14} class="muted" />}>
                                      <SettingsIcon size={14} class="muted" />
                                    </Show>
                                  }
                                >
                                  <GlobeIcon size={14} class="muted" />
                                </Show>
                              }
                            >
                              <PlusIcon size={14} class="muted" />
                            </Show>
                          }
                        >
                          {(st) => <StatusDot status={st()} />}
                        </Show>
                        <span class="summon-item-text">
                          <span class="summon-item-label">{item.label}</span>
                          <Show when={item.detail}>
                            <span class="summon-item-detail">{item.detail}</span>
                          </Show>
                        </span>
                      </span>
                      <Show when={item.badge}>
                        <span class="acard-pill subtle">{item.badge}</span>
                      </Show>
                    </button>
                  )}
                </For>
              </div>
            </Show>

            {/* Instant Workspace Code Search (`GET /api/sessions/:id/search` -> Jump-to-Line) */}
            <Show when={props.mode === 'code'}>
              <div class="summon-search-row">
                <SearchIcon size={15} class="muted" />
                <input
                  ref={(el) => (codeSearchInput = el)}
                  class="summon-input"
                  aria-label="Search workspace code"
                  placeholder="Search code across workspace…"
                  value={codeQuery()}
                  onInput={(e) => {
                    const next = e.currentTarget.value;
                    setCodeQuery(next);
                    setCodeSelectedIdx(0);
                    scheduleWebCodeSearch(props.activeSessionId ?? '', next);
                  }}
                  onKeyDown={(e) => {
                    if (e.isComposing) return;
                    const list = codeMatches();
                    if (e.key === 'ArrowDown') {
                      e.preventDefault();
                      setCodeSelectedIdx((i) => (list.length ? (i + 1) % list.length : 0));
                    } else if (e.key === 'ArrowUp') {
                      e.preventDefault();
                      setCodeSelectedIdx((i) => (list.length ? (i - 1 + list.length) % list.length : 0));
                    } else if (e.key === 'Enter' && list[activeCodeIdx()]) {
                      e.preventDefault();
                      const hit = list[activeCodeIdx()]!;
                      openCodeMatchRow(hit.path, hit.line);
                    } else if (e.key === 'Escape') {
                      e.preventDefault();
                      props.onClose();
                    }
                  }}
                />
              </div>
              <div ref={(el) => (codeResultsEl = el)} class="summon-results" role="listbox" aria-label="Workspace code matches">
                <Show
                  when={codeMatches().length > 0}
                  fallback={
                    <div class="summon-empty" role="status">
                      {isUnpaired()
                        ? 'Pair device to search workspace code'
                        : !props.activeSessionId
                          ? 'Select a session to search workspace code'
                          : codeSearchState().error
                            ? codeSearchState().error
                            : codeQuery().trim().length < 2
                              ? 'Type 2+ characters to search code across workspace…'
                              : codeSearchState().loading
                                ? 'Searching workspace…'
                                : codeSearchState().truncated
                                  ? 'Search incomplete — try again or narrow your query'
                                  : 'No code matches found'}
                    </div>
                  }
                >
                  <For each={codeMatches()}>
                    {(hit, idx) => (
                      <button
                        type="button"
                        role="option"
                        aria-selected={idx() === activeCodeIdx() ? 'true' : 'false'}
                        class={['summon-item', { on: idx() === activeCodeIdx() }]}
                        aria-label={`${hit.path} line ${hit.line}`}
                        onMouseEnter={() => setCodeSelectedIdx(idx())}
                        onClick={() => openCodeMatchRow(hit.path, hit.line)}
                      >
                        <span class="summon-item-left">
                          <span class="summon-item-text">
                            <span class="summon-item-label">
                              {matchBasename(hit.path)}:L{hit.line}
                            </span>
                            <span class="summon-item-detail">{hit.preview || hit.path}</span>
                          </span>
                        </span>
                        <span class="acard-pill subtle">{compactMatchDir(hit.path)}</span>
                      </button>
                    )}
                  </For>
                  <Show when={codeSearchState().truncated || codeSearchState().matches.length > 20}>
                    <div class="summon-empty" role="status">
                      {codeSearchState().truncated
                        ? 'Search reached limit — type more to narrow'
                        : 'Showing top 20 matches — type more to narrow'}
                    </div>
                  </Show>
                </Show>
              </div>
            </Show>

            {/* Launch Agent directly onto Construct */}
            <Show when={props.mode === 'agent'}>
              <div class="summon-form">
                <div class="summon-agent-row">
                  <div class="backend-switch" role="radiogroup" aria-label="Agent">
                    <For each={backends().length ? backends() : BACKENDS.map((id) => ({ id, label: backendLabel(id), ready: true, models: [] }))}>
                      {(b) => (
                        <button
                          type="button"
                          role="radio"
                          aria-checked={backend() === b.id ? 'true' : 'false'}
                          class={['backend-tab', { on: backend() === b.id }]}
                          onClick={() => {
                            setBackend(b.id);
                            setModel('default');
                          }}
                        >
                          {b.label}
                        </button>
                      )}
                    </For>
                  </div>
                  <select class="summon-select" aria-label="Folder" onChange={(e) => setCwd(e.currentTarget.value)} disabled={!folders().length}>
                    <For each={folders()}>
                      {(f) => (
                        <option value={f.path} selected={f.path === cwd()}>
                          {f.path.split('/').slice(-2).join('/')}
                        </option>
                      )}
                    </For>
                  </select>
                </div>

                <textarea
                  ref={(el) => (promptInput = el)}
                  class="summon-textarea"
                  rows={4}
                  placeholder={`What should ${backendLabel(backend())} work on? (⌘Enter to summon)`}
                  value={promptText()}
                  onInput={(e) => setPromptText(e.currentTarget.value)}
                  onKeyDown={(e) => {
                    if (e.key === 'Escape') props.onClose();
                    if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) void launchAgent();
                  }}
                />

                <div class="summon-form-foot">
                  <div class="summon-form-opts">
                    <Settings
                      mode={mode()}
                      model={model()}
                      effort={effort()}
                      models={models()}
                      onMode={setMode}
                      onModel={setModel}
                      onEffort={(e) => void setEffort(e as Effort | '')}
                    />
                    <label class="summon-check">
                      <input type="checkbox" checked={worktree() && isGit()} disabled={!isGit()} onChange={(e) => setWorktree(e.currentTarget.checked)} />
                      <span>Worktree</span>
                    </label>
                  </div>
                  <button class="btn primary small" disabled={!canLaunch()} onClick={() => void launchAgent()}>
                    {busy() ? 'Summoning…' : 'Summon'}
                  </button>
                </div>
                <Show when={error()}>
                  <div class="card-error">{error()}</div>
                </Show>
              </div>
            </Show>

            {/* Open a Live Website / Dev-Server Preview */}
            <Show when={props.mode === 'preview'}>
              <div class="summon-form">
                <Show when={detectedPorts().length > 0}>
                  <div class="summon-ports-list">
                    <For each={detectedPorts()}>
                      {(p) => (
                        <button
                          type="button"
                          class="summon-item"
                          onClick={() => {
                            props.onClose();
                            const label = p.sessionTitle
                              ? `Preview · ${plainTitle(p.sessionTitle)} (:${p.port})`
                              : `${p.command} :${p.port}`;
                            props.onCreatePreview(p.port, '/', label);
                          }}
                        >
                          <span class="summon-item-left">
                            <GlobeIcon size={14} class="muted" />
                            <span class="summon-item-text">
                              <span class="summon-item-label">localhost:{p.port}</span>
                              <span class="summon-item-detail">
                                {p.command}
                                {p.sessionTitle ? ` · ${plainTitle(p.sessionTitle)}` : ''}
                              </span>
                            </span>
                          </span>
                          <span class="acard-pill subtle">Open</span>
                        </button>
                      )}
                    </For>
                  </div>
                </Show>
                <Show when={!loadingPorts() && detectedPorts().length === 0}>
                  <p class="muted small">No local dev servers detected right now. Start one (e.g. Vite/Next.js) or enter a port below.</p>
                </Show>
                <div class="summon-agent-row">
                  <input
                    class="summon-field"
                    type="number"
                    min={1024}
                    max={65535}
                    placeholder="Port (e.g. 5173)"
                    value={previewPort()}
                    onInput={(e) => setPreviewPort(e.currentTarget.value)}
                  />
                  <input
                    class="summon-field"
                    placeholder="Path (e.g. /)"
                    value={previewPath()}
                    onInput={(e) => setPreviewPath(e.currentTarget.value)}
                  />
                </div>
                <input
                  class="summon-field"
                  placeholder="Optional title (defaults to Preview :port)"
                  value={previewTitle()}
                  onInput={(e) => setPreviewTitle(e.currentTarget.value)}
                />
                <div class="summon-form-foot">
                  <span class="muted small">Served over a separate origin with zero access to Superspace’s keys.</span>
                  <button
                    class="btn primary small"
                    disabled={(() => {
                      const n = Number(previewPort());
                      return !Number.isInteger(n) || n < 1024 || n > 65535;
                    })()}
                    onClick={() => {
                      const port = Number(previewPort());
                      if (!Number.isInteger(port) || port < 1024 || port > 65535) return;
                      const rawPath = previewPath().trim();
                      const path = rawPath.startsWith('/') ? rawPath : '/';
                      const title = previewTitle().trim() || `Preview :${port}`;
                      props.onClose();
                      props.onCreatePreview(port, path, title);
                    }}
                  >
                    Open Preview
                  </button>
                </div>
              </div>
            </Show>
          </div>
        </div>
      </Show>
  );
}
