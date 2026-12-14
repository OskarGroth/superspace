// Superspace App Shell — Apple-quiet Sidebar + Agent Thread + Optional Right Split.
// Keeps 100% of host/runner power (Claude, Codex, Antigravity, Goal Contract, Council,
// Changes/Diffs, Terminal, Triage, and agent-presented Artifacts/Previews) with zero Spaces,
// Canvas graph, Mission Control, or Widget chrome clutter.

import { createEffect, createMemo, createSignal, onSettled, Show } from 'solid-js';
import type {
  ArtifactIntent,
  MissionSnapshot,
  MissionTaskStatus,
  SessionSummary,
  WidgetManifest,
  WidgetProjection,
  WorkspaceMutationPatch,
  WorkspaceStateResponse,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { post } from '../api.ts';
import { desktopBridge, type DesktopCommand } from '../desktop.ts';
import { PairBanner } from '../PairBanner.tsx';
import { Import } from '../Import.tsx';
import { formatArtifactIntentMessage } from '../sandbox.ts';
import { plainTitle } from '../format.ts';
import { closeFlow, flowStore, refreshFlow } from '../state/flow.ts';
import { outboxFor } from '../state/outbox.ts';
import { initPushListener } from '../state/push.ts';
import { flowUpdates, missionUpdates, spaceUpdates, widgetUpdates, workspaceUpdates } from '../state/sessions.ts';
import { backgroundStore } from '../theme.ts';
import { construct } from './store.ts';
import type { SurfaceMissionContext, SurfaceWidgetContext } from './ArtifactSurface.tsx';
import { SpatialAtmosphere, type AtmosphereMood } from './SpatialAtmosphere.tsx';
import { runSpatialTransition } from './viewTransitions.ts';
import { OrbitalStage } from './OrbitalStage.tsx';
import { SettingsModal } from './SettingsModal.tsx';
import { SummonBar, type SummonMode } from './SummonBar.tsx';
import { XIcon } from './icons.tsx';

export interface ConstructProps {
  sessions: SessionSummary[] | undefined;
  now: number;
  connected: boolean;
  /** Monotonic counter incremented on every SSE `sessions` snapshot (initial + all reconnects). */
  snapshotSeq: number;
  device?: string;
  owner?: string;
  /** Deep-linked session id from `#/s/<id>`. */
  selectedSessionId?: string;
  /** True when `#/import` modal is open. */
  importOpen?: boolean;
  onCloseImport?: () => void;
}

export function Construct(props: ConstructProps) {
  const spaceState = fromStore(construct.store);
  const spaceEv = fromStore(spaceUpdates);
  const missionEv = fromStore(missionUpdates);
  const widgetEv = fromStore(widgetUpdates);
  const workspaceEv = fromStore(workspaceUpdates);
  const flowEv = fromStore(flowUpdates);
  const flowState = fromStore(flowStore);
  const backgroundStyle = fromStore(backgroundStore);

  const [viewport, setViewport] = createSignal({ w: window.innerWidth, h: window.innerHeight });
  const [sidebarOpen, setSidebarOpen] = createSignal(typeof window === 'undefined' ? true : window.innerWidth >= 768);
  const [changesToggleSeq, setChangesToggleSeq] = createSignal(0);
  const [immersiveToggleSeq, setImmersiveToggleSeq] = createSignal(0);
  const [missionSnap, setMissionSnap] = createSignal<MissionSnapshot>({ tasks: [], cohorts: [], alerts: [] });
  const [widgetList, setWidgetList] = createSignal<WidgetManifest[]>([]);
  const [widgetProjections, setWidgetProjections] = createSignal<Record<string, WidgetProjection>>({});
  const [workspaceState, setWorkspaceState] = createSignal<WorkspaceStateResponse>({
    spec: {
      spaceId: 'main',
      revision: 0,
      mode: 'focus',
      environment: 'obsidian',
      showRail: true,
      slots: [],
      updatedBy: 'default',
      updatedAt: 0,
    },
    canUndo: false,
    historyCount: 0,
  });
  const [selectedId, setSelectedId] = createSignal<string>();
  const [selectionSeq, setSelectionSeq] = createSignal(0);
  const [externalSelectSeq, setExternalSelectSeq] = createSignal(0);
  const [summonMode, setSummonMode] = createSignal<SummonMode>('closed');
  const [settingsOpen, setSettingsOpen] = createSignal(false);
  const [stageSessionId, setStageSessionId] = createSignal<string | undefined>(undefined);
  const [codeMatchTrigger, setCodeMatchTrigger] = createSignal<
    { seq: number; sessionId: string; path: string; startLine?: number; endLine?: number } | undefined
  >(undefined);

  let lastSnapshotSeq = 0;

  const sessions = createMemo(() => props.sessions ?? []);
  const sessionById = createMemo(() => new Map(sessions().map((s) => [s.id, s])));
  const artifactById = createMemo(() => new Map(spaceState().artifacts.map((a) => [a.id, a])));
  const placementById = createMemo(() => new Map(spaceState().placements.map((p) => [p.id, p])));
  const activeSpaceId = createMemo(() => spaceState().spaceId);

  // Load & resync workspace placements whenever live session topology changes.
  const sessionSyncKey = createMemo(() =>
    sessions()
      .filter((s) => !s.archived)
      .map((s) => `${s.id}:${s.parent ?? ''}:${s.handoffFrom ?? ''}`)
      .join('|'),
  );

  createEffect(
    () => `${activeSpaceId()}::${sessionSyncKey()}`,
    () => {
      void construct.load(activeSpaceId());
    },
  );

  const loadMissions = async (spaceId = activeSpaceId()) => {
    try {
      const res = await fetch(`/api/missions?space=${encodeURIComponent(spaceId)}`, { cache: 'no-store' });
      if (res.ok) setMissionSnap((await res.json()) as MissionSnapshot);
    } catch {
      // Non-fatal: retries on next SSE update.
    }
  };

  const handleCreateMissionTask = async (input: { title: string; description?: string; ownerSession?: string }) => {
    const spaceId = activeSpaceId();
    await post('/api/missions/tasks', { ...input, spaceId });
    await loadMissions(spaceId);
  };
  const handleUpdateMissionTask = async (id: string, patch: { status?: MissionTaskStatus; outcomeNote?: string }) => {
    await post(`/api/missions/tasks/${encodeURIComponent(id)}`, patch);
    await loadMissions(activeSpaceId());
  };
  const handleDeleteMissionTask = async (id: string) => {
    await post(`/api/missions/tasks/${encodeURIComponent(id)}/delete`, {});
    await loadMissions(activeSpaceId());
  };
  const handleDismissMissionAlert = async (id: string) => {
    await post(`/api/missions/alerts/${encodeURIComponent(id)}/dismiss`, {});
    await loadMissions(activeSpaceId());
  };

  const loadWidgets = async (spaceId = activeSpaceId()) => {
    try {
      const res = await fetch(`/api/widgets?space=${encodeURIComponent(spaceId)}`, { cache: 'no-store' });
      if (res.ok) {
        const data = (await res.json()) as {
          widgets: WidgetManifest[];
          projections: Record<string, WidgetProjection>;
        };
        setWidgetList(data.widgets ?? []);
        setWidgetProjections(data.projections ?? {});
      }
    } catch {
      // Non-fatal: retries on next SSE update.
    }
  };

  const handleSetWidgetEnabled = async (id: string, enabled: boolean) => {
    await post(`/api/widgets/${encodeURIComponent(id)}/enable`, { enabled });
    await loadWidgets(activeSpaceId());
  };
  const handleRollbackWidget = async (id: string) => {
    await post(`/api/widgets/${encodeURIComponent(id)}/rollback`, {});
    await loadWidgets(activeSpaceId());
  };
  const handleDeleteWidget = async (id: string) => {
    await post(`/api/widgets/${encodeURIComponent(id)}/delete`, {});
    await loadWidgets(activeSpaceId());
  };

  const missionSurfaceCtx = createMemo<SurfaceMissionContext>(() => ({
    snapshot: missionSnap(),
    spaceId: activeSpaceId(),
    onCreateTask: handleCreateMissionTask,
    onUpdateTask: handleUpdateMissionTask,
    onDeleteTask: handleDeleteMissionTask,
    onDismissAlert: handleDismissMissionAlert,
  }));

  const widgetSurfaceCtx = createMemo<SurfaceWidgetContext>(() => ({
    widgets: widgetList(),
    projections: widgetProjections(),
    safeMode: false,
    onSetEnabled: handleSetWidgetEnabled,
    onRollback: handleRollbackWidget,
    onDelete: handleDeleteWidget,
  }));

  const slotsLayoutSig = (spec: WorkspaceStateResponse['spec']): string =>
    `${spec.mode}|${spec.showRail ? '1' : '0'}|${spec.environment}|${spec.slots
      .map((s) => `${s.kind}:${s.sessionId ?? ''}:${s.artifactId ?? ''}:${s.widgetId ?? ''}:${s.weight ?? ''}`)
      .join(',')}`;

  const loadWorkspace = async (spaceId = activeSpaceId(), animate = false) => {
    try {
      const res = await fetch(`/api/workspace?space=${encodeURIComponent(spaceId)}`, { cache: 'no-store' });
      if (!res.ok) return;
      const data = (await res.json()) as WorkspaceStateResponse;
      if (!data?.spec) return;

      const loadedArtifactIds = new Set(spaceState().artifacts.map((a) => a.id));
      const needsSpaceReload = data.spec.slots.some(
        (s) => s.artifactId && !loadedArtifactIds.has(s.artifactId),
      );
      const loadedWidgetIds = new Set(widgetList().map((w) => w.id));
      const needsWidgetReload = data.spec.slots.some(
        (s) => s.kind === 'widget' && s.widgetId && !loadedWidgetIds.has(s.widgetId),
      );
      if (needsSpaceReload || needsWidgetReload) {
        await Promise.all([
          needsSpaceReload ? construct.load(spaceId) : Promise.resolve(),
          needsWidgetReload ? loadWidgets(spaceId) : Promise.resolve(),
        ]);
      }

      const cur = workspaceState().spec;
      const layoutChanged = slotsLayoutSig(data.spec) !== slotsLayoutSig(cur);
      if (animate && layoutChanged) {
        runSpatialTransition('split-morph', () => {
          setWorkspaceState(data);
        });
      } else {
        setWorkspaceState(data);
      }
    } catch {
      // Non-fatal: retries on next SSE workspace event.
    }
  };

  const handleMutateWorkspace = async (patch: WorkspaceMutationPatch, animate = true) => {
    const initialSpaceId = activeSpaceId();
    const applyOptimistic = () => {
      setWorkspaceState((cur) => {
        const nextSpec = {
          ...cur.spec,
          spaceId: initialSpaceId,
          revision: cur.spec.revision + 1,
          ...(patch.title !== undefined ? { title: patch.title ?? undefined } : {}),
          ...(patch.mode !== undefined ? { mode: patch.mode } : {}),
          ...(patch.environment !== undefined ? { environment: patch.environment } : {}),
          ...(patch.showRail !== undefined ? { showRail: patch.showRail } : {}),
          ...(patch.slots !== undefined ? { slots: patch.slots } : {}),
          ...(patch.note !== undefined ? { note: patch.note ?? undefined } : {}),
          updatedBy: 'human' as const,
          updatedBySession: undefined,
          updatedAt: Date.now(),
        };
        return { spec: nextSpec, canUndo: true, historyCount: cur.historyCount + 1 };
      });
    };
    if (animate) runSpatialTransition('split-morph', applyOptimistic);
    else applyOptimistic();
    try {
      const res = await post<WorkspaceStateResponse>('/api/workspace/mutate', { spaceId: initialSpaceId, patch });
      if (res?.spec) setWorkspaceState(res);
    } catch {
      void loadWorkspace(initialSpaceId);
    }
  };

  const handleResetWorkspace = async () => {
    const spaceId = activeSpaceId();
    const res = await post<WorkspaceStateResponse>('/api/workspace/reset', { spaceId });
    if (res?.spec) {
      runSpatialTransition('split-morph', () => {
        setWorkspaceState(res);
      });
    }
  };

  const intentTargetSession = createMemo<SessionSummary | undefined>(() => {
    const sMap = sessionById();
    const aMap = artifactById();
    const slots = workspaceState().spec.slots;

    for (const slot of slots) {
      if (slot.kind !== 'thread') continue;
      if (slot.sessionId) {
        const direct = sMap.get(slot.sessionId);
        if (direct) return direct;
      }
      if (slot.artifactId) {
        const art = aMap.get(slot.artifactId);
        if (art?.sessionId) {
          const hit = sMap.get(art.sessionId);
          if (hit) return hit;
        }
      }
    }

    const selId = selectedId();
    if (selId) {
      const selPlacement = placementById().get(selId);
      const selArt = selPlacement ? aMap.get(selPlacement.artifactId) : undefined;
      if (selArt?.kind === 'thread' && selArt.sessionId) {
        const hit = sMap.get(selArt.sessionId);
        if (hit) return hit;
      }
    }
    if (props.selectedSessionId) {
      const hit = sMap.get(props.selectedSessionId);
      if (hit) return hit;
    }

    let best: SessionSummary | undefined;
    let bestTs = -1;
    for (const art of spaceState().artifacts) {
      if (art.kind !== 'thread' || !art.sessionId) continue;
      const sess = sMap.get(art.sessionId);
      if (!sess) continue;
      const ts = Math.max(sess.lastActivity ?? 0, art.updatedAt ?? 0);
      if (ts >= bestTs) {
        bestTs = ts;
        best = sess;
      }
    }
    return best;
  });

  const handleSendArtifactIntent = (sourceTitle: string, intent: ArtifactIntent, expectedTargetSessionId?: string) => {
    const target = intentTargetSession();
    if (!target) return;
    if (expectedTargetSessionId !== undefined && target.id !== expectedTargetSessionId) return;
    outboxFor(target.id).send(formatArtifactIntentMessage(sourceTitle, intent));
  };

  createEffect(
    () => `${activeSpaceId()}::${missionEv().seq}`,
    () => {
      void loadMissions(activeSpaceId());
    },
  );

  createEffect(
    () => `${activeSpaceId()}::${widgetEv().seq}::${missionEv().seq}`,
    () => {
      void loadWidgets(activeSpaceId());
    },
  );

  createEffect(
    () => [activeSpaceId(), workspaceEv().seq] as const,
    ([spaceId, seq]) => {
      void loadWorkspace(spaceId, seq > 0);
    },
  );

  // Live refresh whenever an agent presents an artifact over SSE.
  createEffect(
    () => spaceEv().seq,
    (seq) => {
      if (seq === 0) return;
      const ev = spaceEv();
      void construct.load(ev.spaceId ?? activeSpaceId());
    },
  );

  // Live refresh of Adaptive Flow on initial load, SSE `flow` events, wake re-sync, and reconnect snapshots.
  createEffect(
    () => [flowEv().seq, props.snapshotSeq, spaceState().artifacts] as const,
    () => {
      void refreshFlow(artifactById());
    },
  );

  // Revalidate on SSE reconnect snapshots.
  createEffect(
    () => props.snapshotSeq,
    (seq) => {
      if (seq > 0 && lastSnapshotSeq > 0 && seq !== lastSnapshotSeq) {
        void construct.load(activeSpaceId());
      }
      if (seq > 0) lastSnapshotSeq = seq;
    },
  );

  const focusPlacement = (placementId: string) => {
    if (!placementById().has(placementId)) return;
    setSelectedId(placementId);
    setSelectionSeq((n) => n + 1);
    setExternalSelectSeq((n) => n + 1);
  };

  const summonSession = async (sessionId: string) => {
    const s = sessionById().get(sessionId);
    const res = await construct.summonArtifact({
      kind: 'thread',
      title: s?.title ?? 'New session',
      sessionId,
    });
    focusPlacement(res.placement.id);
  };

  const createPreview = async (port: number, path?: string, title?: string) => {
    await post('/api/previews/activate', { port }).catch(() => {});
    const res = await construct.summonArtifact({
      kind: 'preview',
      title: title || `Preview :${port}`,
      preview: { port, ...(path && path !== '/' ? { path } : {}) },
    });
    focusPlacement(res.placement.id);
  };

  // Handle `#/s/<id>` deep links by focusing (or placing) that session.
  createEffect(
    () => `${props.selectedSessionId ?? ''}::${spaceState().loaded ? 1 : 0}`,
    () => {
      const sid = props.selectedSessionId;
      if (!sid || !spaceState().loaded) return;
      const existing = spaceState().placements.find((p) => p.artifactId === `thread:${sid}`);
      if (existing) {
        focusPlacement(existing.id);
      } else if (sessionById().has(sid)) {
        void summonSession(sid);
      }
    },
  );

  const waitingPlacements = createMemo(() => {
    const sMap = sessionById();
    const aMap = artifactById();
    return spaceState().placements.filter((p) => {
      const a = aMap.get(p.artifactId);
      const s = a?.kind === 'thread' && a.sessionId ? sMap.get(a.sessionId) : undefined;
      return s?.status === 'waiting';
    });
  });

  const spatialMood = createMemo<AtmosphereMood>(() => {
    if (waitingPlacements().length > 0) return 'needs-you';
    const sel = selectedId() ? placementById().get(selectedId()!) : undefined;
    const art = sel ? artifactById().get(sel.artifactId) : undefined;
    const sess = art?.kind === 'thread' && art.sessionId ? sessionById().get(art.sessionId) : undefined;
    if (sess?.backend === 'codex') return 'codex';
    if (sess?.backend === 'antigravity') return 'antigravity';
    if (sess?.status === 'working' || sess?.backend === 'claude') return 'claude';
    return 'calm';
  });

  const jumpNextWaiting = () => {
    const list = waitingPlacements();
    if (!list.length) return;
    const cur = selectedId();
    const idx = list.findIndex((p) => p.id === cur);
    const next = list[(idx + 1) % list.length]!;
    focusPlacement(next.id);
  };

  // Global keyboard shortcuts, push notification click listener & window resize listener.
  onSettled(() => {
    initPushListener();
    let lastWasPhone = window.innerWidth < 768;
    const onResize = () => {
      const w = window.innerWidth;
      const h = window.innerHeight;
      setViewport({ w, h });
      const nowPhone = w < 768;
      if (nowPhone !== lastWasPhone) {
        lastWasPhone = nowPhone;
        if (nowPhone) setSidebarOpen(false);
      }
    };
    const onKeyDown = (e: KeyboardEvent) => {
      const inInput = e.target instanceof HTMLElement && !!e.target.closest('input, textarea, select, [contenteditable]');
      const mod = e.metaKey || e.ctrlKey;
      if (mod && e.key === ',') {
        e.preventDefault();
        setSummonMode('closed');
        setSettingsOpen((v) => !v);
        return;
      }
      if (mod && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        setSettingsOpen(false);
        setSummonMode((m) => (m === 'closed' ? 'search' : 'closed'));
        return;
      }
      if (mod && e.key.toLowerCase() === 'n') {
        e.preventDefault();
        setSettingsOpen(false);
        setSummonMode('agent');
        return;
      }
      if (mod && e.shiftKey && e.key.toLowerCase() === 'm' && summonMode() === 'closed' && !settingsOpen()) {
        const target = intentTargetSession();
        if (target && !target.reviewOf) {
          e.preventDefault();
          window.dispatchEvent(new CustomEvent('superspace:cycle-mode', { detail: { sessionId: target.id } }));
        }
        return;
      }
      if (mod && e.key.toLowerCase() === 'b' && !inInput) {
        e.preventDefault();
        setSidebarOpen((v) => !v);
        return;
      }
      if (mod && e.key === '\\') {
        e.preventDefault();
        setChangesToggleSeq((n) => n + 1);
        return;
      }
      if (
        mod &&
        e.altKey &&
        !e.shiftKey &&
        !e.defaultPrevented &&
        (e.code === 'KeyF' || e.key.toLowerCase() === 'f') &&
        !settingsOpen() &&
        !props.importOpen
      ) {
        if (summonMode() === 'code') {
          e.preventDefault();
          setSummonMode('closed');
          return;
        }
        if (!inInput && (stageSessionId() ?? intentTargetSession()?.id)) {
          e.preventDefault();
          setSummonMode('code');
        }
        return;
      }
      if (mod && e.shiftKey && e.key.toLowerCase() === 'f' && summonMode() === 'closed' && !settingsOpen()) {
        e.preventDefault();
        setImmersiveToggleSeq((n) => n + 1);
        return;
      }
      if (mod && e.key.toLowerCase() === 'j') {
        e.preventDefault();
        jumpNextWaiting();
        return;
      }
      if (e.key === 'Escape' && !e.isComposing) {
        if (props.importOpen) props.onCloseImport?.();
        else if (settingsOpen()) setSettingsOpen(false);
        else if (summonMode() !== 'closed') setSummonMode('closed');
        else if (flowState().open) closeFlow();
      }
    };
    const stopDesktopCommands = desktopBridge()?.onCommand((cmd: DesktopCommand) => {
      const active = document.activeElement;
      const inEditable = active instanceof HTMLElement && !!active.closest('input, textarea, select, [contenteditable]');
      const inForeignFrame = active instanceof HTMLIFrameElement;
      if (cmd === 'settings') {
        setSummonMode('closed');
        setSettingsOpen((v) => !v);
      } else if (cmd === 'command-palette') {
        if (inForeignFrame) return;
        setSettingsOpen(false);
        setSummonMode((m) => (m === 'closed' ? 'search' : 'closed'));
      } else if (cmd === 'new-thread') {
        if (inForeignFrame) return;
        setSettingsOpen(false);
        setSummonMode('agent');
      } else if (cmd === 'toggle-sidebar') {
        if (inEditable || inForeignFrame) return;
        setSidebarOpen((v) => !v);
      } else if (cmd === 'toggle-changes') {
        if (inForeignFrame) return;
        setChangesToggleSeq((n) => n + 1);
      } else if (cmd === 'toggle-immersive') {
        setSettingsOpen(false);
        setSummonMode('closed');
        setImmersiveToggleSeq((n) => n + 1);
      }
    });
    window.addEventListener('resize', onResize);
    window.addEventListener('keydown', onKeyDown);
    return () => {
      stopDesktopCommands?.();
      window.removeEventListener('resize', onResize);
      window.removeEventListener('keydown', onKeyDown);
    };
  });

  return (
    <div class={['construct-root', { 'bg-solid': backgroundStyle() === 'solid' }]}>
      {/* Optional ambient aurora only when user selects Ambient in Settings (zero WebGL canvas in default Solid mode). */}
      <Show when={backgroundStyle() !== 'solid'}>
        <SpatialAtmosphere
          mood={spatialMood()}
          depth="workbench"
          spaceIndex={0}
          environment={workspaceState().spec.environment}
          backgroundStyle={backgroundStyle()}
          recessed={summonMode() !== 'closed' || settingsOpen()}
        />
      </Show>

      <div class="app-shell">
        <PairBanner />

        <main class="app-stage">
          <OrbitalStage
            activeSpaceId={spaceState().spaceId}
            placements={spaceState().placements}
            artifacts={artifactById()}
            sessions={sessionById()}
            now={props.now}
            connected={props.connected}
            snapshotSeq={props.snapshotSeq}
            device={props.device}
            owner={props.owner}
            selectedId={selectedId()}
            selectionSeq={selectionSeq()}
            externalSelectSeq={externalSelectSeq()}
            sidebarOpen={sidebarOpen()}
            onToggleSidebar={() => setSidebarOpen((v) => !v)}
            changesToggleSeq={changesToggleSeq()}
            immersiveToggleSeq={immersiveToggleSeq()}
            onSelect={(id) => {
              setSelectedId(id);
              setSelectionSeq((n) => n + 1);
            }}
            onUpdateContent={(artId, content) => construct.updateArtifact(artId, { content }).then(() => undefined)}
            onOpenSummon={(m) => setSummonMode(m)}
            onOpenSettings={() => setSettingsOpen(true)}
            missionCtx={missionSurfaceCtx()}
            widgetCtx={widgetSurfaceCtx()}
            viewport={viewport()}
            workspaceState={workspaceState()}
            onMutateWorkspace={(patch, animate) => void handleMutateWorkspace(patch, animate)}
            onResetWorkspace={() => void handleResetWorkspace()}
            onSendIntent={intentTargetSession() ? handleSendArtifactIntent : undefined}
            targetSessionId={intentTargetSession()?.id}
            targetSessionTitle={intentTargetSession() ? plainTitle(intentTargetSession()!.title) : undefined}
            onPrimarySessionChange={setStageSessionId}
            codeMatchTrigger={codeMatchTrigger()}
          />
        </main>
      </div>

      {/* Command Palette & New Agent Modal (⌘K / ⌘N / ⌘⌥F) */}
      <SummonBar
        mode={summonMode()}
        artifacts={spaceState().artifacts}
        placements={spaceState().placements}
        sessions={sessions()}
        activeSessionId={stageSessionId() ?? intentTargetSession()?.id}
        onOpenCodeMatch={(sessionId, path, line) =>
          setCodeMatchTrigger((prev) => ({
            seq: (prev?.seq ?? 0) + 1,
            sessionId,
            path,
            startLine: line,
            endLine: line,
          }))
        }
        onOpen={setSummonMode}
        onClose={() => setSummonMode('closed')}
        onJumpToPlacement={(id) => focusPlacement(id)}
        onSummonSession={(sid) => void summonSession(sid)}
        onCreatePreview={(port, path, title) => void createPreview(port, path, title)}
        onOpenSettings={() => setSettingsOpen(true)}
      />

      {/* Settings Modal (⌘,) */}
      <Show when={settingsOpen()}>
        <SettingsModal
          connected={props.connected}
          device={props.device}
          onClose={() => setSettingsOpen(false)}
        />
      </Show>

      {/* Import Claude Conversation Modal (#/import) */}
      <Show when={props.importOpen}>
        <div
          class="settings-backdrop"
          onPointerDown={(e) => {
            if (e.target === e.currentTarget) props.onCloseImport?.();
          }}
        >
          <div class="settings-modal import-modal" role="dialog" aria-modal="true" aria-label="Import conversation">
            <header class="settings-head">
              <div class="settings-head-left">
                <h2 class="settings-title">Import conversation</h2>
              </div>
              <button
                type="button"
                class="wb-icon-btn"
                title="Close (Esc)"
                aria-label="Close"
                onClick={() => props.onCloseImport?.()}
              >
                <XIcon size={15} />
              </button>
            </header>
            <div class="settings-body">
              <Import />
            </div>
          </div>
        </div>
      </Show>
    </div>
  );
}
