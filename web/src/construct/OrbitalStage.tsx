// Default Projection: Unified Master-Stack Open Spatial Stage with Borderless Left Rail.
//
// Single Source of Truth (Milestone 13):
//   - No competing local companion/utility states! Every open surface (Chat, Mission Board,
//     Changes, Terminal, Preview, Widget, Note) lives in one unified `WorkspaceSpec.slots` list.
//   - Deterministic Master-Stack geometry solved by `solveStageSlots(slots, stageW, stageH, mode)`:
//     1 slot -> open focus, 2 -> side-by-side split, 3 -> Master left + 2 stacked right, 4 -> 2x2.
//   - Pinned slots (`pinned: true`) are protected from competing tools & narrow-viewport parking;
//     unpinned overflow parks cleanly into 1-click chips in `ParkedSlotsBar`.
//   - Clicking a chat in the left rail swaps ONLY the primary Master slot (slot 0) on frame 0
//     without disturbing pinned Mission Board or open Changes/Terminal slots.

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type {
  Artifact,
  ArtifactIntent,
  FlowProofRef,
  Placement,
  SessionSummary,
  WorkspaceEnvironment,
  WorkspaceMode,
  WorkspaceMutationPatch,
  WorkspaceSlot,
  WorkspaceStateResponse,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { ago, plainTitle } from '../format.ts';
import {
  ensureSpaceExpandedLoaded,
  expandRoot,
  isRootExpanded,
  pruneExpandedRoots,
  railGroupsStore,
  toggleRootExpanded,
} from '../state/railGroups.ts';
import { select } from '../state/route.ts';
import {
  buildRailTree,
  needsOskar,
  sortOrbitalItems,
  type OrbitalItem,
  type RailChildNode,
  type RailRootNode,
} from '../state/sessionTree.ts';
import { backgroundStore } from '../theme.ts';
import { clearTransientSlot, setTransientSlot, stageFocusStore } from '../state/stageFocus.ts';
import {
  enterImmersive,
  exitImmersive,
  handleImmersiveEscape,
  immersiveStore,
  pickImmersibleSlot,
} from '../state/immersive.ts';
import { closeFlow, flowStore, openFlow } from '../state/flow.ts';
import { closeTriage, triageStore } from '../state/triage.ts';
import {
  ephemeralSlotIdForSession,
  insertQuickFileSlot,
  mergeEphemeralPrimarySlot,
  resolvePrimarySlotSessionId,
  validatePreviewLineNumber,
} from '../state/codeSearch.ts';
import { FlowSurface } from './FlowSurface.tsx';
import { ImmersiveLayer } from './ImmersiveLayer.tsx';
import { TriageQueue } from './TriageQueue.tsx';
import {
  ArtifactGlyph,
  artifactTitle,
  type SurfaceMissionContext,
  type SurfaceWidgetContext,
} from './ArtifactSurface.tsx';
import { ContentBlurLayer } from './ContentBlurLayer.tsx';
import { DeclarativeStage } from './DeclarativeStage.tsx';
import {
  clampMasterRatio,
  DEFAULT_MASTER_RATIO,
  dismissStageSlot,
  focusPrimarySlot,
  pinSlotToStack,
  promoteSlotToPrimary,
  restoreParkedSlot,
  sameSlotTarget,
  solveStageSlots,
  toggleSlotPin,
  toggleStackSlot,
} from './layoutEngine.ts';
import { ParkedSlotsBar } from './ParkedSlotsBar.tsx';
import type { SplitMode } from './splitLayout.ts';
import { UserMenu } from './UserMenu.tsx';
import {
  ColumnsIcon,
  GitDiffIcon,
  LayersIcon,
  PanelLeftIcon,
  PlusIcon,
  SearchIcon,
  XIcon,
} from './icons.tsx';

const MASTER_RATIO_KEY = (spaceId: string) => `superspace.masterRatio:${spaceId}`;

function loadMasterRatio(spaceId: string): number {
  try {
    const raw = localStorage.getItem(MASTER_RATIO_KEY(spaceId));
    if (raw) {
      const parsed = Number(raw);
      if (Number.isFinite(parsed)) return clampMasterRatio(parsed);
    }
  } catch {
    // Ignore storage errors in restricted environments.
  }
  return DEFAULT_MASTER_RATIO;
}

function saveMasterRatio(spaceId: string, ratio: number): void {
  try {
    localStorage.setItem(MASTER_RATIO_KEY(spaceId), String(clampMasterRatio(ratio)));
  } catch {
    // Ignore storage errors.
  }
}

function sanitizeSlotSlug(raw: string): string {
  const cleaned = raw.replace(/[^a-zA-Z0-9_-]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 40);
  return cleaned && /^[a-zA-Z0-9]/.test(cleaned) ? cleaned : `s-${Date.now().toString(36)}`;
}

export interface OrbitalStageProps {
  activeSpaceId: string;
  placements: Placement[];
  artifacts: Map<string, Artifact>;
  sessions: Map<string, SessionSummary>;
  now: number;
  connected: boolean;
  snapshotSeq?: number;
  device?: string;
  owner?: string;
  selectedId?: string;
  /** Monotonic counter incremented on every explicit selection (including re-selecting the same ID). */
  selectionSeq?: number;
  /** Incremented on external navigation (⌘K, #/s/:id, ⌘J, New Agent, Preview) so primary slot swaps even when companion splits are open. */
  externalSelectSeq?: number;
  sidebarOpen: boolean;
  onToggleSidebar: () => void;
  /** Incremented by ⌘\ to toggle Git Changes via the exact same handler as the top-bar button. */
  changesToggleSeq?: number;
  /** Incremented by ⌘⇧F to toggle Immersive Mode for the active artifact/surface. */
  immersiveToggleSeq?: number;
  onSelect: (placementId: string) => void;
  onUpdateContent: (artifactId: string, content: string) => Promise<void>;
  onOpenSummon: (mode: 'search' | 'agent' | 'preview') => void;
  onOpenSettings: () => void;
  missionCtx?: SurfaceMissionContext;
  widgetCtx?: SurfaceWidgetContext;
  viewport?: { w: number; h: number };
  workspaceState?: WorkspaceStateResponse;
  onMutateWorkspace?: (patch: WorkspaceMutationPatch, animate?: boolean) => void;
  onResetWorkspace?: () => void;
  splitTrigger?: { seq: number; targetPlacementId?: string; mode?: SplitMode; ratio?: number };
  onSendIntent?: (sourceTitle: string, intent: ArtifactIntent, expectedTargetSessionId?: string) => void;
  targetSessionId?: string;
  targetSessionTitle?: string;
  onPrimarySessionChange?: (sessionId: string | undefined) => void;
  codeMatchTrigger?: { seq: number; sessionId: string; path: string; startLine?: number; endLine?: number };
}

interface QuickFileState {
  sessionId: string;
  path: string;
  startLine?: number;
  endLine?: number;
  viewSource?: boolean;
  seq: number;
}

const QUICK_FILE_SLOT_ID = 'quick-file';
const QUICK_FILE_ARTIFACT_ID = '__quick_file__';

function quickFileBasename(relPath: string): string {
  const parts = relPath.split('/');
  return parts[parts.length - 1] || relPath;
}

export function OrbitalStage(props: OrbitalStageProps) {
  let rootEl: HTMLDivElement | undefined;
  let quickFileSeq = 0;
  let lastCodeMatchSeq = 0;
  let preserveQuickFileOnNextRev = false;
  const [masterRatio, setMasterRatio] = createSignal(DEFAULT_MASTER_RATIO);
  const [ephemeralSessionId, setEphemeralSessionId] = createSignal<string | undefined>(undefined);
  const [quickFile, setQuickFile] = createSignal<QuickFileState | undefined>(undefined);
  const expandedState = fromStore(railGroupsStore);
  const focusState = fromStore(stageFocusStore);
  const triageState = fromStore(triageStore);
  const flowState = fromStore(flowStore);
  const bgStyle = fromStore(backgroundStore);
  const triageOpen = createMemo(() => triageState().open);
  const flowOpen = createMemo(() => flowState().open);
  const flowNeedsYouCount = createMemo(() => flowState().snapshot?.needsYouCount ?? 0);

  const openQuickFile = (req: {
    sessionId?: unknown;
    path?: unknown;
    startLine?: unknown;
    endLine?: unknown;
    viewSource?: boolean;
  }): boolean => {
    const sid = typeof req.sessionId === 'string' ? req.sessionId.trim() : '';
    const relPath = typeof req.path === 'string' ? req.path.trim() : '';
    if (!sid || !relPath || !props.sessions.has(sid)) return false;
    const startLine = validatePreviewLineNumber(req.startLine);
    const rawEnd = validatePreviewLineNumber(req.endLine);
    const endLine = startLine && rawEnd && rawEnd >= startLine ? rawEnd : startLine;

    const activeSid = primarySessionId();
    if (activeSid !== sid) {
      setEphemeralSessionId(sid);
    }
    closeFlow();
    closeTriage();
    closePhoneRailIfOpen();
    exitImmersive(true);
    const seq = ++quickFileSeq;
    const next: QuickFileState = {
      sessionId: sid,
      path: relPath,
      ...(startLine ? { startLine } : {}),
      ...(endLine ? { endLine } : {}),
      ...(req.viewSource ? { viewSource: true } : {}),
      seq,
    };
    setQuickFile(next);
    if (solved().capacity === 1) {
      setTransientSlot({
        id: QUICK_FILE_SLOT_ID,
        kind: 'artifact',
        artifactId: QUICK_FILE_ARTIFACT_ID,
        title: quickFileBasename(next.path),
        sessionId: next.sessionId,
      });
    }
    return true;
  };

  onSettled(() => {
    const onDocKeyDown = (e: KeyboardEvent) => {
      if (e.key !== 'Escape') return;
      const tag = (document.activeElement as HTMLElement | null)?.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return;
      if (handleImmersiveEscape()) return;
      if (focusState().transientSlot) {
        clearTransientSlot();
      }
    };
    const onOpenFilePreview = (ev: Event) => {
      const detail = (
        ev as CustomEvent<{
          sessionId?: unknown;
          path?: unknown;
          startLine?: unknown;
          endLine?: unknown;
        }>
      ).detail;
      if (!detail || typeof detail !== 'object') return;
      if (openQuickFile(detail)) {
        ev.preventDefault();
      }
    };
    const stageRoot = rootEl;
    document.addEventListener('keydown', onDocKeyDown);
    stageRoot?.addEventListener('superspace:open-file-preview', onOpenFilePreview);
    return () => {
      document.removeEventListener('keydown', onDocKeyDown);
      stageRoot?.removeEventListener('superspace:open-file-preview', onOpenFilePreview);
    };
  });

  createEffect(
    () => props.codeMatchTrigger,
    (trigger) => {
      if (!trigger || trigger.seq <= lastCodeMatchSeq) return;
      lastCodeMatchSeq = trigger.seq;
      openQuickFile({
        sessionId: trigger.sessionId,
        path: trigger.path,
        startLine: trigger.startLine,
        endLine: trigger.endLine,
        viewSource: true,
      });
    },
  );

  // Load persisted split ratio & expanded sidebar groups whenever the active workspace changes.
  createEffect(
    () => props.activeSpaceId,
    (sid) => {
      setEphemeralSessionId(undefined);
      setQuickFile(undefined);
      clearTransientSlot();
      exitImmersive(true);
      setMasterRatio(loadMasterRatio(sid));
      ensureSpaceExpandedLoaded(sid);
    },
  );

  const orbitalItems = createMemo<OrbitalItem[]>(() => {
    const out: OrbitalItem[] = [];
    for (const p of props.placements) {
      const a = props.artifacts.get(p.artifactId);
      if (!a || a.kind === 'diff') continue;
      const s = a.kind === 'thread' && a.sessionId ? props.sessions.get(a.sessionId) : undefined;
      out.push({ placement: p, artifact: a, session: s });
    }
    return sortOrbitalItems(out);
  });

  const threadItems = createMemo(() => orbitalItems().filter((i) => i.artifact.kind === 'thread'));
  const railTree = createMemo(() => buildRailTree(threadItems(), props.sessions));

  // Prune expanded keys only when their root session is gone/archived — never while a root's
  // children temporarily move into `Needs you`, so user expansion survives approval transitions.
  createEffect(
    () => {
      const sid = props.activeSpaceId;
      const count = props.sessions.size;
      const valid = railTree().liveSessionIds;
      return { sid, count, valid };
    },
    ({ sid, count, valid }) => {
      if (count > 0) pruneExpandedRoots(sid, valid);
    },
  );

  // Clear transient ephemeral focus on ANY external selection change, re-selection (⌘K), or clear.
  createEffect(
    () => `${props.selectedId ?? ''}::${props.selectionSeq ?? 0}`,
    () => {
      setEphemeralSessionId(undefined);
      clearTransientSlot();
    },
    { defer: true },
  );

  // Reveal a child's parent group ONCE per (selectedId, selectionSeq, rootKey), retrying cleanly
  // if parent lineage arrives after initial selection, while still allowing manual collapse afterward.
  let lastRevealKey = '';
  createEffect(
    () => {
      const selId = props.selectedId;
      const seq = props.selectionSeq ?? 0;
      const item = selId ? threadItems().find((i) => i.placement.id === selId) : undefined;
      const sessionId = item?.session?.id ?? item?.artifact.sessionId;
      const rootKey = sessionId ? railTree().childToRootKey.get(sessionId) : undefined;
      return { selId, seq, rootKey };
    },
    ({ selId, seq, rootKey }) => {
      if (!selId) {
        lastRevealKey = '';
        return;
      }
      if (!rootKey) return;
      const revealKey = `${selId}::${seq}::${rootKey}`;
      if (revealKey === lastRevealKey) return;
      lastRevealKey = revealKey;
      expandRoot(props.activeSpaceId, rootKey);
    },
  );

  const artifactItems = createMemo(() => orbitalItems().filter((i) => i.artifact.kind !== 'thread'));

  const activeSpec = createMemo(
    () =>
      props.workspaceState?.spec ?? {
        spaceId: props.activeSpaceId,
        revision: 0,
        mode: 'focus' as WorkspaceMode,
        environment: 'obsidian' as WorkspaceEnvironment,
        showRail: true,
        slots: [],
        updatedBy: 'default' as const,
        updatedAt: 0,
      },
  );

  // Clear transient ephemeral, capacity-1 inspection, and quick file viewer if workspace spec revision advances externally.
  createEffect(
    () => activeSpec().revision,
    () => {
      setEphemeralSessionId(undefined);
      if (preserveQuickFileOnNextRev) {
        preserveQuickFileOnNextRev = false;
      } else {
        setQuickFile(undefined);
      }
      clearTransientSlot();
    },
    { defer: true },
  );

  const buildSlotForItem = (item: OrbitalItem, idPrefix?: string): WorkspaceSlot => {
    const baseId = idPrefix ?? sanitizeSlotSlug(item.artifact.id);
    if (item.artifact.kind === 'thread' && item.artifact.sessionId) {
      return { id: baseId, kind: 'thread', sessionId: item.artifact.sessionId };
    }
    if (item.artifact.kind === 'mission') {
      return { id: 'mission', kind: 'mission', title: 'Mission Board', artifactId: item.artifact.id };
    }
    if (item.artifact.kind === 'widget') {
      let widgetId: string | undefined;
      if (item.artifact.content) {
        try {
          const parsed = JSON.parse(item.artifact.content) as { widgetId?: string };
          if (typeof parsed.widgetId === 'string') widgetId = parsed.widgetId;
        } catch {
          // Ignore malformed widget payload.
        }
      }
      return {
        id: baseId,
        kind: 'widget',
        title: item.artifact.title,
        artifactId: item.artifact.id,
        ...(widgetId ? { widgetId } : {}),
      };
    }
    if (item.artifact.kind === 'preview') {
      return { id: baseId, kind: 'preview', title: item.artifact.title, artifactId: item.artifact.id };
    }
    return { id: baseId, kind: 'artifact', title: item.artifact.title, artifactId: item.artifact.id };
  };

  const activeItem = createMemo<OrbitalItem | undefined>(() => {
    const list = orbitalItems();
    if (!list.length) return undefined;
    if (props.selectedId) {
      const hit = list.find((item) => item.placement.id === props.selectedId);
      if (hit) return hit;
    }
    // If the persisted spec has a primary slot (slot 0), prefer highlighting that matching item.
    const slot0 = activeSpec().slots[0];
    if (slot0) {
      const hit = list.find((item) => sameSlotTarget(buildSlotForItem(item), slot0));
      if (hit) return hit;
    }
    return list[0];
  });

  const primarySlot = createMemo<WorkspaceSlot | undefined>(() => {
    const eid = ephemeralSessionId();
    if (eid && props.sessions.has(eid)) {
      const target: WorkspaceSlot = { id: '', kind: 'thread', sessionId: eid };
      const existing = activeSpec().slots.find((s) => sameSlotTarget(s, target));
      if (existing) return existing.sessionId ? existing : { ...existing, sessionId: eid };
      const existingIds = new Set(activeSpec().slots.map((s) => s.id));
      return { id: ephemeralSlotIdForSession(eid, existingIds), kind: 'thread', sessionId: eid };
    }
    const item = activeItem();
    return item ? buildSlotForItem(item, 'primary') : undefined;
  });

  /**
   * Unified slot list:
   * - When the Space has explicit slots in `WorkspaceSpec`, use them directly.
   * - Otherwise synthesize a clean single `[primary]` focus slot from the active item.
   */
  const effectiveSlots = createMemo<WorkspaceSlot[]>(() => {
    const specSlots = activeSpec().slots;
    const mergedEphemeral = mergeEphemeralPrimarySlot(
      specSlots,
      ephemeralSessionId(),
      (id) => props.sessions.has(id),
    );
    if (mergedEphemeral) return mergedEphemeral;
    if (specSlots.length > 0) return specSlots;
    const p = primarySlot();
    return p ? [p] : [];
  });

  const isPhone = createMemo(() => (props.viewport?.w ?? 1440) < 768);

  const railVisible = createMemo(() => {
    if (isPhone()) return props.sidebarOpen;
    if (activeSpec().revision > 0 && activeSpec().showRail === false) return false;
    return props.sidebarOpen;
  });

  const stageViewport = createMemo(() => {
    const vp = props.viewport ?? { w: 1440, h: 900 };
    const railW = !isPhone() && railVisible() ? 236 : 0;
    return {
      w: Math.max(320, vp.w - railW - (isPhone() ? 16 : 42)),
      h: Math.max(300, vp.h - 74),
    };
  });

  const diffSessionId = createMemo(() => {
    const slots = effectiveSlots();
    for (const s of slots) {
      if (s.kind === 'thread') {
        const sid = resolvePrimarySlotSessionId(s, props.artifacts);
        if (sid) return sid;
      }
    }
    const cur = activeItem()?.artifact;
    if (cur?.sessionId) return cur.sessionId;
    return orbitalItems().find((item) => item.artifact.sessionId)?.artifact.sessionId;
  });

  const primarySessionId = createMemo<string | undefined>(() =>
    resolvePrimarySlotSessionId(effectiveSlots()[0], props.artifacts, diffSessionId()),
  );

  const activeQuickFile = createMemo<QuickFileState | undefined>(() => {
    const qf = quickFile();
    if (!qf) return undefined;
    const activeSid = primarySessionId();
    // Scope ephemeral Quick File preview strictly to the session that opened it.
    if (activeSid && qf.sessionId !== activeSid) return undefined;
    return qf;
  });

  const quickFileSlot = createMemo<WorkspaceSlot | undefined>(() => {
    const qf = activeQuickFile();
    if (!qf) return undefined;
    return {
      id: QUICK_FILE_SLOT_ID,
      kind: 'artifact',
      artifactId: QUICK_FILE_ARTIFACT_ID,
      title: quickFileBasename(qf.path),
      sessionId: qf.sessionId,
    };
  });

  const stageArtifacts = createMemo<Map<string, Artifact>>(() => {
    const qf = activeQuickFile();
    if (!qf) return props.artifacts;
    const merged = new Map(props.artifacts);
    merged.set(QUICK_FILE_ARTIFACT_ID, {
      id: QUICK_FILE_ARTIFACT_ID,
      kind: 'file',
      title: quickFileBasename(qf.path),
      sessionId: qf.sessionId,
      content: JSON.stringify({
        path: qf.path,
        ...(qf.startLine ? { startLine: qf.startLine } : {}),
        ...(qf.endLine ? { endLine: qf.endLine } : {}),
        ...(qf.viewSource ? { viewSource: true } : {}),
      }),
      createdAt: qf.seq,
      updatedAt: qf.seq,
      revision: qf.seq,
    });
    return merged;
  });

  /** Slots rendered on the stage (persisted workspace slots + ephemeral Quick File Viewer split if open). */
  const stageSlots = createMemo<WorkspaceSlot[]>(() => insertQuickFileSlot(effectiveSlots(), quickFileSlot()));

  // Deterministic Master-Stack layout solver (respects pinned slots, readable min-width budget,
  // and local-only capacity-1 transient inspection without mutating WorkspaceSpec or Undo).
  const solved = createMemo(() =>
    solveStageSlots(
      stageSlots(),
      stageViewport().w,
      stageViewport().h,
      activeSpec().mode,
      focusState().transientSlot,
    ),
  );

  const activeTransient = createMemo(() => (solved().capacity === 1 ? focusState().transientSlot : undefined));

  // Aligns SummonBar code search with the exact displayed slot — including capacity-1 iPhone
  // transient inspection of another session's Changes/Terminal/Artifact!
  const displayedSessionId = createMemo<string | undefined>(() => {
    const displayedSlot = activeTransient() ?? effectiveSlots()[0];
    return resolvePrimarySlotSessionId(displayedSlot, stageArtifacts(), diffSessionId());
  });

  createEffect(
    () => displayedSessionId(),
    (sid) => {
      props.onPrimarySessionChange?.(sid);
    },
  );

  // Clear stale transient inspection whenever the stage widens past capacity 1 or Triage/Flow opens.
  createEffect(
    () => ({ cap: solved().capacity, triage: triageOpen(), flow: flowOpen() }),
    ({ cap, triage, flow }) => {
      if (cap > 1 || triage || flow) clearTransientSlot();
    },
  );

  const changesOpen = createMemo(() =>
    solved().capacity === 1
      ? solved().visible.some((s) => s.kind === 'changes')
      : effectiveSlots().some((s) => s.kind === 'changes'),
  );
  const terminalOpen = createMemo(() =>
    solved().capacity === 1
      ? solved().visible.some((s) => s.kind === 'terminal')
      : effectiveSlots().some((s) => s.kind === 'terminal'),
  );

  const findPlacementForSlot = (slot: WorkspaceSlot): Placement | undefined => {
    const list = orbitalItems();
    return list.find((item) => sameSlotTarget(buildSlotForItem(item), slot))?.placement;
  };

  // Honor external Pin-to-Space requests (e.g. clicking "Pin to Space" in Mission Board / Widgets drawer).
  createEffect(
    () => props.splitTrigger?.seq ?? 0,
    (seq) => {
      if (seq === 0) return;
      const trig = props.splitTrigger;
      if (!trig) return;
      if (trig.mode === 'single') {
        props.onMutateWorkspace?.({ mode: 'focus', slots: [], title: null, note: null, showRail: true });
        return;
      }
      if (trig.targetPlacementId) {
        const targetItem = orbitalItems().find((i) => i.placement.id === trig.targetPlacementId);
        if (!targetItem) return;
        const targetSlot = buildSlotForItem(targetItem);
        const curPrimary = primarySlot();
        const fallbackItem = orbitalItems().find((i) => i.placement.id !== trig.targetPlacementId);
        const fallbackPrimary =
          curPrimary && !sameSlotTarget(curPrimary, targetSlot)
            ? curPrimary
            : fallbackItem
              ? buildSlotForItem(fallbackItem, 'primary')
              : undefined;
        // On cold start (before WorkspaceSpec has explicit slots), seed baseSlots with the non-target primary
        // so creating a brand-new Mission/Widget artifact doesn't hijack slot 0 away from the open doc/chat.
        const baseSlots =
          activeSpec().slots.length > 0
            ? activeSpec().slots
            : fallbackPrimary
              ? [fallbackPrimary]
              : [];
        if (!props.selectedId && fallbackItem) {
          props.onSelect(fallbackItem.placement.id);
        }
        const { slots, mode } = pinSlotToStack(baseSlots, targetSlot, fallbackPrimary, activeSpec().mode);
        props.onMutateWorkspace?.({ slots, mode });
      }
    },
  );

  // Honor external selections (⌘K, #/s/:id, ⌘J, New Agent, Preview) by updating the primary slot
  // via the exact same path as sidebar clicks, preserving open companions and closing triage.
  let lastExternalSelectSeq = 0;
  createEffect(
    () => props.externalSelectSeq ?? 0,
    (seq) => {
      if (seq === 0 || seq === lastExternalSelectSeq) return;
      lastExternalSelectSeq = seq;
      if (props.selectedId) {
        handleSelectPlacement(props.selectedId);
      }
    },
  );

  // Honor ⌘\ shortcut cleanly via the exact same toggle handler as the top-bar Changes button.
  let lastChangesToggleSeq = 0;
  createEffect(
    () => props.changesToggleSeq ?? 0,
    (seq) => {
      if (seq === 0 || seq === lastChangesToggleSeq) return;
      lastChangesToggleSeq = seq;
      handleToggleUtility('changes');
    },
  );

  // Honor ⌘⇧F shortcut to enter/exit Immersive Mode on the active non-thread surface.
  let lastImmersiveToggleSeq = 0;
  createEffect(
    () => props.immersiveToggleSeq ?? 0,
    (seq) => {
      if (seq === 0 || seq === lastImmersiveToggleSeq) return;
      lastImmersiveToggleSeq = seq;
      if (immersiveStore.get().slot) {
        exitImmersive();
        return;
      }
      const candidate = pickImmersibleSlot(solved().visible);
      if (candidate) enterImmersive(candidate);
    },
  );

  const closePhoneRailIfOpen = () => {
    if (isPhone() && props.sidebarOpen) {
      props.onToggleSidebar();
    }
  };

  const focusSession = (sessionId: string) => {
    closeFlow();
    closeTriage();
    clearTransientSlot();
    setQuickFile(undefined);
    const rootKey = railTree().childToRootKey.get(sessionId);
    if (rootKey) expandRoot(props.activeSpaceId, rootKey);
    const target = props.placements.find((p) => p.artifactId === `thread:${sessionId}`);
    if (target) {
      handleSelectPlacement(target.id);
    } else if (props.sessions.has(sessionId)) {
      // View unplaced or archived actionable session in place without moving Spaces or unarchiving.
      setEphemeralSessionId(sessionId);
      closePhoneRailIfOpen();
    } else {
      select(sessionId);
      closePhoneRailIfOpen();
    }
  };

  const handleOpenArtifact = (artifactId: string) => {
    closeFlow();
    closeTriage();
    const targetItem = orbitalItems().find((i) => i.artifact.id === artifactId);
    if (targetItem) {
      const slot = buildSlotForItem(targetItem);
      // Peek strictly without mutating durable WorkspaceSpec / Undo history or evicting companions.
      if (solved().capacity === 1) {
        setTransientSlot(slot);
      } else {
        enterImmersive(slot);
      }
      return;
    }
    const art = props.artifacts.get(artifactId);
    if (!art) return;
    const slot: WorkspaceSlot = {
      id: sanitizeSlotSlug(art.id),
      kind: art.kind === 'preview' ? 'preview' : art.kind === 'diff' ? 'changes' : 'artifact',
      title: art.title,
      artifactId: art.id,
      ...(art.sessionId ? { sessionId: art.sessionId } : {}),
    };
    if (solved().capacity === 1) {
      setTransientSlot(slot);
    } else {
      enterImmersive(slot);
    }
  };

  const handlePeekProof = (proof: FlowProofRef) => {
    closeFlow();
    closeTriage();
    if (proof.kind === 'diffs' && proof.sessionId) {
      const slot: WorkspaceSlot = {
        id: 'changes',
        kind: 'changes',
        title: proof.label || 'Changes',
        sessionId: proof.sessionId,
      };
      if (solved().capacity === 1) {
        setTransientSlot(slot);
      } else {
        enterImmersive(slot);
      }
      return;
    }
    if (proof.artifactId) {
      handleOpenArtifact(proof.artifactId);
      return;
    }
    if (proof.sessionId) {
      focusSession(proof.sessionId);
    }
  };

  /**
   * Clicking an item in the left rail swaps ONLY the Primary Focus (slot 0) without
   * disturbing pinned Mission Board, Changes, Terminal, or other stack surfaces!
   */
  const handleSelectPlacement = (placementId: string) => {
    closeFlow();
    closeTriage();
    clearTransientSlot();
    setQuickFile(undefined);
    setEphemeralSessionId(undefined);
    props.onSelect(placementId);
    closePhoneRailIfOpen();
    const targetItem = orbitalItems().find((i) => i.placement.id === placementId);
    if (!targetItem) return;
    const specSlots = activeSpec().slots;
    if (specSlots.length === 0) {
      // Plain single-focus chat switching: zero server mutation needed, pure 0ms frame-0 switch!
      return;
    }
    const nextPrimary = buildSlotForItem(targetItem, sanitizeSlotSlug(`p-${targetItem.artifact.id}`));
    const { slots, mode } = focusPrimarySlot(specSlots, nextPrimary, activeSpec().mode);
    // Update without View Transition blur so chat switching stays instant and grounded.
    props.onMutateWorkspace?.({ slots, mode }, false);
  };

  const handleOpenCompanionSession = (sessionId: string) => {
    const rootKey = railTree().childToRootKey.get(sessionId);
    if (rootKey) expandRoot(props.activeSpaceId, rootKey);
    if (isPhone()) {
      focusSession(sessionId);
      return;
    }
    const targetSlot: WorkspaceSlot = {
      id: sanitizeSlotSlug(`review-${sessionId}`),
      kind: 'thread',
      sessionId,
    };
    const { slots, mode } = toggleStackSlot(effectiveSlots(), targetSlot, primarySlot(), activeSpec().mode);
    props.onMutateWorkspace?.({ slots, mode });
  };

  /** Clicking Float beside (or ⌥-click) toggles the surface cleanly in the Master-Stack. */
  const handleFloatBeside = (placementId: string) => {
    const targetItem = orbitalItems().find((i) => i.placement.id === placementId);
    if (!targetItem) return;
    const targetSlot = buildSlotForItem(targetItem);
    const { slots, mode } = toggleStackSlot(effectiveSlots(), targetSlot, primarySlot(), activeSpec().mode);
    props.onMutateWorkspace?.({ slots, mode });
  };

  const handleToggleUtility = (kind: 'changes' | 'terminal') => {
    const sid = diffSessionId();
    if (solved().capacity === 1) {
      if (activeTransient()?.kind === kind) {
        clearTransientSlot();
        return;
      }
      setQuickFile(undefined);
      const existing = effectiveSlots().find((s) => s.kind === kind);
      if (existing) {
        setTransientSlot(existing);
        return;
      }
      if (!sid) return;
      setTransientSlot(
        kind === 'changes'
          ? { id: 'changes', kind: 'changes', title: 'Changes', sessionId: sid }
          : { id: 'terminal', kind: 'terminal', title: 'Terminal', sessionId: sid },
      );
      return;
    }
    const existing = effectiveSlots().find((s) => s.kind === kind);
    if (existing) {
      handleDismissSlot(existing.id);
      return;
    }
    if (!sid) return;
    // Opening Changes or Terminal yields the ephemeral Quick File slot cleanly so the utility always surfaces.
    setQuickFile(undefined);
    const target: WorkspaceSlot =
      kind === 'changes'
        ? { id: 'changes', kind: 'changes', title: 'Changes', sessionId: sid }
        : { id: 'terminal', kind: 'terminal', title: 'Terminal', sessionId: sid };
    const { slots, mode } = toggleStackSlot(effectiveSlots(), target, primarySlot(), activeSpec().mode);
    props.onMutateWorkspace?.({ slots, mode });
  };

  const handleTogglePin = (slotId: string) => {
    if (slotId === QUICK_FILE_SLOT_ID) return;
    const nextSlots = toggleSlotPin(effectiveSlots(), slotId);
    props.onMutateWorkspace?.({ slots: nextSlots }, false);
  };

  const handlePromoteSlot = (slotId: string) => {
    if (slotId === QUICK_FILE_SLOT_ID) return;
    setEphemeralSessionId(undefined);
    const nextSlots = promoteSlotToPrimary(effectiveSlots(), slotId);
    const promotedPlacement = nextSlots[0] ? findPlacementForSlot(nextSlots[0]) : undefined;
    if (promotedPlacement) props.onSelect(promotedPlacement.id);
    props.onMutateWorkspace?.({ slots: nextSlots });
  };

  const handleDismissSlot = (slotId: string) => {
    if (slotId === QUICK_FILE_SLOT_ID) {
      setQuickFile(undefined);
      if (activeTransient()?.id === QUICK_FILE_SLOT_ID) clearTransientSlot();
      return;
    }
    if (activeTransient()?.id === slotId) {
      clearTransientSlot();
      return;
    }
    if (slotId === 'ephemeral-thread') {
      setEphemeralSessionId(undefined);
      return;
    }
    const { slots, mode } = dismissStageSlot(effectiveSlots(), slotId, activeSpec().mode);
    if (slots.length === 0) {
      props.onResetWorkspace?.();
      return;
    }
    // If we dismissed back down to a single unpinned default focus slot, clear title/note cleanly.
    if (slots.length === 1 && !slots[0]?.pinned && activeSpec().updatedBy !== 'agent') {
      props.onMutateWorkspace?.({ slots: [], mode: 'focus', title: null, note: null, showRail: true });
      return;
    }
    props.onMutateWorkspace?.({ slots, mode });
  };

  const handleRestoreParked = (slotId: string) => {
    if (solved().capacity === 1) {
      const slots = stageSlots();
      const target = slots.find((s) => s.id === slotId);
      if (!target) {
        clearTransientSlot();
        return;
      }
      if (slotId !== QUICK_FILE_SLOT_ID) setQuickFile(undefined);
      if (slots[0] && target.id === slots[0].id) {
        clearTransientSlot();
        return;
      }
      setTransientSlot(target);
      return;
    }
    if (slotId === QUICK_FILE_SLOT_ID) {
      // Unpin the last pinned secondary slot if capacity is saturated so the parked Quick File surfaces cleanly.
      const lastPinned = [...effectiveSlots()].slice(1).reverse().find((s) => s.pinned);
      if (lastPinned) {
        preserveQuickFileOnNextRev = true;
        const unpinned = toggleSlotPin(effectiveSlots(), lastPinned.id);
        props.onMutateWorkspace?.({ slots: unpinned }, false);
      }
      return;
    }
    // Restoring another parked surface yields the ephemeral Quick File slot cleanly so the chosen surface wins.
    setQuickFile(undefined);
    const nextSlots = restoreParkedSlot(effectiveSlots(), slotId);
    props.onMutateWorkspace?.({ slots: nextSlots });
  };

  const renderRailItem = (
    item: OrbitalItem,
    opts?: {
      isChild?: boolean;
      childMeta?: RailChildNode;
      rootNode?: RailRootNode;
      inNeedsYou?: boolean;
    },
  ) => {
    const itemSlot = createMemo(() => buildSlotForItem(item));
    const isPrimary = createMemo(() => {
      if (ephemeralSessionId()) return false;
      const slot0 = effectiveSlots()[0];
      return slot0 ? sameSlotTarget(slot0, itemSlot()) : activeItem()?.placement.id === item.placement.id;
    });
    const inStack = createMemo(() =>
      effectiveSlots().slice(1).some((s) => sameSlotTarget(s, itemSlot())),
    );
    const isWaiting = createMemo(() => needsOskar(item.session));
    const isWorking = createMemo(() => item.session?.status === 'working');
    const title = createMemo(() => artifactTitle(item.artifact, item.session));
    const ts = createMemo(() =>
      !opts?.isChild && item.session ? ago(item.session.lastActivity, props.now) : undefined,
    );
    const childCount = () => opts?.rootNode?.children.length ?? 0;
    const expanded = createMemo(() =>
      opts?.rootNode ? isRootExpanded(expandedState(), props.activeSpaceId, opts.rootNode.key) : false,
    );
    const hasHiddenWorkingChild = createMemo(
      () => !expanded() && (opts?.rootNode?.workingChildCount ?? 0) > 0,
    );
    const groupDomId = () => (opts?.rootNode ? `rail-group-${sanitizeSlotSlug(opts.rootNode.key)}` : undefined);

    const submeta = createMemo(() => {
      if (opts?.inNeedsYou) {
        const parts: string[] = [];
        if (opts.rootNode?.parentTitle) parts.push(`under ${opts.rootNode.parentTitle}`);
        if (opts.rootNode?.archivedPending) parts.push('Archived');
        return parts.join(' · ') || undefined;
      }
      return undefined;
    });

    const tooltip = createMemo(() => {
      const parts = [title()];
      if (opts?.childMeta?.isReview) parts.push('Read-only second opinion');
      if (opts?.childMeta?.viaParentTitle) parts.push(`via ${opts.childMeta.viaParentTitle}`);
      if (opts?.childMeta?.crossProject && item.session?.project.name) parts.push(item.session.project.name);
      if (submeta()) parts.push(submeta()!);
      if (!isPhone()) parts.push('Option-click to open side-by-side');
      return parts.join(' · ');
    });

    return (
      <div
        class={[
          'orbital-rail-row',
          {
            'is-active': isPrimary(),
            'is-companion': inStack(),
            'is-child': Boolean(opts?.isChild),
            'has-group-toggle': childCount() > 0,
          },
        ]}
      >
        <button
          type="button"
          class={[
            'orbital-rail-item',
            {
              'is-active': isPrimary(),
              'is-companion': inStack(),
              'is-waiting': isWaiting(),
              'is-child': Boolean(opts?.isChild),
            },
          ]}
          title={tooltip()}
          onClick={(e) => {
            if (e.altKey || e.metaKey) {
              handleFloatBeside(item.placement.id);
              return;
            }
            handleSelectPlacement(item.placement.id);
          }}
        >
          <span class="orbital-rail-glyph" aria-hidden="true">
            <Show
              when={item.artifact.kind === 'thread' && (isWaiting() || isWorking() || hasHiddenWorkingChild())}
              fallback={<ArtifactGlyph artifact={item.artifact} session={item.session} size={13} />}
            >
              <span
                class={[
                  'orbital-orb',
                  {
                    'is-waiting': isWaiting(),
                    'is-working': !isWaiting() && isWorking(),
                    'has-working-children': !isWaiting() && !isWorking() && hasHiddenWorkingChild(),
                  },
                ]}
              />
            </Show>
          </span>
          <span class="orbital-rail-text">
            <span class="orbital-rail-title">{title()}</span>
            <Show when={submeta()}>
              {(meta) => <span class="orbital-rail-submeta">{meta()}</span>}
            </Show>
          </span>
          <Show when={ts() && childCount() === 0}>
            {(t) => <span class="orbital-rail-time">{t()}</span>}
          </Show>
        </button>
        <Show when={childCount() > 0 && opts?.rootNode}>
          {(root) => (
            <button
              type="button"
              class={['orbital-rail-count', { 'is-expanded': expanded(), 'is-working': hasHiddenWorkingChild() }]}
              aria-expanded={expanded() ? 'true' : 'false'}
              aria-controls={groupDomId()}
              aria-label={
                expanded()
                  ? `Collapse ${childCount()} worker ${childCount() === 1 ? 'session' : 'sessions'} under ${title()}`
                  : `Expand ${childCount()} worker ${childCount() === 1 ? 'session' : 'sessions'} under ${title()}`
              }
              title={
                expanded()
                  ? `Hide ${childCount()} grouped ${childCount() === 1 ? 'worker' : 'workers'}`
                  : `Show ${childCount()} grouped ${childCount() === 1 ? 'worker' : 'workers'}`
              }
              onClick={(e) => {
                e.stopPropagation();
                toggleRootExpanded(props.activeSpaceId, root().key);
              }}
            >
              <span class="orbital-rail-count-num">{childCount()}</span>
            </button>
          )}
        </Show>
        <Show when={!isPrimary() && !isPhone()}>
          <button
            type="button"
            class="orbital-rail-float-btn"
            title={inStack() ? 'Remove from stage' : 'Open side-by-side (⌥-click)'}
            aria-label={inStack() ? `Close ${title()} from stage` : `Open ${title()} side-by-side`}
            onClick={(e) => {
              e.stopPropagation();
              handleFloatBeside(item.placement.id);
            }}
          >
            <ColumnsIcon size={12} />
          </button>
        </Show>
      </div>
    );
  };

  const renderGlobalWaitingRow = (node: RailRootNode) => {
    const session = () => node.session!;
    const title = createMemo(() => plainTitle(session().title));
    const isPrimary = createMemo(() => ephemeralSessionId() === session().id);
    const ts = createMemo(() => ago(session().lastActivity, props.now));
    const submeta = createMemo(() => {
      const parts: string[] = [];
      if (node.parentTitle) parts.push(`under ${node.parentTitle}`);
      if (node.archivedPending) parts.push('Archived');
      else if (node.outsideSpace && session().project.name) parts.push(session().project.name);
      return parts.join(' · ') || undefined;
    });

    return (
      <div class={['orbital-rail-row', { 'is-active': isPrimary() }]}>
        <button
          type="button"
          class={['orbital-rail-item', 'is-waiting', { 'is-active': isPrimary() }]}
          title={submeta() ? `${title()} · ${submeta()}` : title()}
          onClick={() => focusSession(session().id)}
        >
          <span class="orbital-rail-glyph" aria-hidden="true">
            <span class="orbital-orb is-waiting" />
          </span>
          <span class="orbital-rail-text">
            <span class="orbital-rail-title">{title()}</span>
            <Show when={submeta()}>
              {(meta) => <span class="orbital-rail-submeta">{meta()}</span>}
            </Show>
          </span>
          <Show when={ts()}>
            {(t) => <span class="orbital-rail-time">{t()}</span>}
          </Show>
        </button>
      </div>
    );
  };

  const renderRootNode = (node: RailRootNode, inNeedsYou: boolean) => {
    const expanded = createMemo(() =>
      node.children.length > 0 && isRootExpanded(expandedState(), props.activeSpaceId, node.key),
    );
    const groupDomId = () => `rail-group-${sanitizeSlotSlug(node.key)}`;

    return (
      <>
        <Show when={node.item} fallback={renderGlobalWaitingRow(node)}>
          {(item) => renderRailItem(item(), { rootNode: node, inNeedsYou })}
        </Show>
        <Show when={expanded()}>
          <div
            id={groupDomId()}
            class="orbital-rail-children"
            role="group"
            aria-label={`Workers under ${node.item ? artifactTitle(node.item.artifact, node.session) : plainTitle(node.session?.title ?? 'session')}`}
          >
            <For each={node.children}>
              {(child) => renderRailItem(child.item, { isChild: true, childMeta: child })}
            </For>
          </div>
        </Show>
      </>
    );
  };

  return (
    <div
      ref={(el) => (rootEl = el)}
      class={[
        'orbital-root',
        'orbital-with-rail',
        {
          'is-phone': isPhone(),
          'is-phone-rail-open': isPhone() && railVisible(),
          'is-rail-hidden': !railVisible(),
        },
      ]}
    >
      {/* Optical blur runs only when Ambient background is active (zero overhead on Solid canvas). */}
      <Show when={bgStyle() !== 'solid'}>
        <ContentBlurLayer />
      </Show>

      {/* Borderless Left Sidebar — Threads grouped by urgency & project, plus agent-presented artifacts when present */}
      <Show when={railVisible()}>
        <aside class="orbital-rail" aria-label="Sidebar">
          <div class="orbital-rail-head">
            <div class="orbital-rail-head-actions">
              <button
                type="button"
                class="orbital-rail-icon"
                title="Search or command palette (⌘K)"
                aria-label="Search"
                onClick={() => props.onOpenSummon('search')}
              >
                <SearchIcon size={14} />
              </button>
              <button
                type="button"
                class="orbital-rail-icon"
                title="New Agent (⌘N)"
                aria-label="New Agent"
                onClick={() => props.onOpenSummon('agent')}
              >
                <PlusIcon size={15} />
              </button>
              <Show when={isPhone()}>
                <button
                  type="button"
                  class="orbital-rail-icon"
                  title="Close sidebar"
                  aria-label="Close sidebar"
                  onClick={() => props.onToggleSidebar()}
                >
                  <XIcon size={15} />
                </button>
              </Show>
            </div>
          </div>

          <div class="orbital-rail-scroll">
            <Show when={railTree().waiting.length > 0}>
              <div class="orbital-rail-section">
                <div class="orbital-rail-label-row">
                  <span class="orbital-rail-label">Needs you</span>
                  <button
                    type="button"
                    class={['orbital-rail-triage-btn', { 'is-active': flowOpen() || triageOpen() }]}
                    title="Open Adaptive Flow"
                    onClick={() => {
                      if (flowOpen() || triageOpen()) {
                        closeFlow();
                        closeTriage();
                      } else {
                        openFlow('focus');
                        closePhoneRailIfOpen();
                      }
                    }}
                  >
                    {flowOpen() || triageOpen() ? 'Close' : 'Flow'}
                  </button>
                </div>
                <For each={railTree().waiting}>{(node) => renderRootNode(node, true)}</For>
              </div>
            </Show>

            <For each={railTree().byProject}>
              {(group) => (
                <div class="orbital-rail-section">
                  <div class="orbital-rail-label">{group.label}</div>
                  <For each={group.nodes}>{(node) => renderRootNode(node, false)}</For>
                </div>
              )}
            </For>

            <Show when={artifactItems().length > 0}>
              <div class="orbital-rail-section">
                <div class="orbital-rail-label">Artifacts</div>
                <For each={artifactItems()}>{(item) => renderRailItem(item)}</For>
              </div>
            </Show>
          </div>
        </aside>
      </Show>

      {/* Main Workspace Area (or Transient Adaptive Flow / Triage Queue) */}
      <div class="orbital-workspace">
        <Show
          when={!flowOpen()}
          fallback={
            <FlowSurface
              sessions={props.sessions}
              artifacts={props.artifacts}
              now={props.now}
              connected={props.connected}
              snapshotSeq={props.snapshotSeq ?? 0}
              onOpenThread={(sessionId) => focusSession(sessionId)}
              onPeekProof={handlePeekProof}
              onOpenArtifact={handleOpenArtifact}
              onClose={() => closeFlow()}
            />
          }
        >
        <Show
          when={!triageOpen()}
          fallback={
            <TriageQueue
              sessions={props.sessions}
              now={props.now}
              connected={props.connected}
              snapshotSeq={props.snapshotSeq ?? 0}
              onOpenThread={(sessionId) => focusSession(sessionId)}
              onClose={() => closeTriage()}
            />
          }
        >
        <div class="orbital-topbar">
          <div class="orbital-topbar-left">
            <Show when={!railVisible()}>
              <button
                type="button"
                class="orbital-rail-icon orbital-rail-toggle-btn"
                title="Show sidebar (⌘B)"
                aria-label="Show sidebar"
                onClick={() => {
                  if (!isPhone() && activeSpec().revision > 0 && activeSpec().showRail === false) {
                    props.onMutateWorkspace?.({ showRail: true });
                  } else {
                    props.onToggleSidebar();
                  }
                }}
              >
                <PanelLeftIcon size={15} />
              </button>
              <Show when={railTree().waiting.length > 0}>
                <button
                  type="button"
                  class="orbital-triage-pill"
                  title={`Open Adaptive Flow (${railTree().waiting.length} waiting)`}
                  aria-label={`Needs you, ${railTree().waiting.length} ${railTree().waiting.length === 1 ? 'session' : 'sessions'} waiting`}
                  onClick={() => openFlow('focus')}
                >
                  <span class="orbital-triage-dot" aria-hidden="true" />
                  <span class="orbital-triage-label">Needs you</span>
                  <span class="orbital-triage-count">{railTree().waiting.length}</span>
                </button>
              </Show>
            </Show>
            <Show when={activeTransient()}>
              <button
                type="button"
                class="orbital-back-btn"
                title="Back to thread (Esc)"
                aria-label="Back to thread"
                onClick={() => clearTransientSlot()}
              >
                <span aria-hidden="true">‹</span>
                <span>Thread</span>
              </button>
            </Show>
            <ParkedSlotsBar
              parked={solved().parked}
              artifacts={stageArtifacts()}
              sessions={props.sessions}
              onRestore={handleRestoreParked}
              onDismiss={handleDismissSlot}
            />
          </div>
          <div class="orbital-topbar-right">
            <button
              type="button"
              class={['orbital-tool-btn', { 'is-active': flowOpen() }]}
              title="Open Adaptive Flow"
              aria-label="Open Adaptive Flow"
              onClick={() => {
                if (flowOpen()) closeFlow();
                else openFlow('focus');
              }}
            >
              <Show
                when={flowNeedsYouCount() > 0}
                fallback={<LayersIcon size={13} />}
              >
                <span class="orbital-triage-dot" aria-hidden="true" />
              </Show>
              <span class="orbital-tool-label">Flow</span>
            </button>
            <Show when={Boolean(diffSessionId())}>
              <button
                type="button"
                class={['orbital-tool-btn', { 'is-active': changesOpen() }]}
                title="Toggle Git Changes (⌘\)"
                aria-label="Toggle Git Changes"
                onClick={() => handleToggleUtility('changes')}
              >
                <GitDiffIcon size={13} />
                <span class="orbital-tool-label">Changes</span>
              </button>
              <Show when={!isPhone()}>
                <button
                  type="button"
                  class={['orbital-tool-btn', { 'is-active': terminalOpen() }]}
                  title="Toggle Worktree Terminal"
                  onClick={() => handleToggleUtility('terminal')}
                >
                  <span class="orbital-tool-label">Terminal</span>
                </button>
              </Show>
              <span class="orbital-sep" aria-hidden="true" />
            </Show>
            <UserMenu
              connected={props.connected}
              device={props.device}
              owner={props.owner}
              onOpenSettings={() => props.onOpenSettings()}
            />
          </div>
        </div>

        {/* Clean Single-Plane Stage (Thread + Optional Split) */}
        <div class="orbital-stage orbital-stage-rail orbital-stage-declarative">
          <Show
            when={solved().visible.length > 0}
            fallback={
              <div class="orbital-empty">
                <div class="orbital-empty-title">Superspace</div>
                <p class="orbital-empty-sub">
                  Start a Claude, Codex, or Antigravity session.
                </p>
                <div class="orbital-empty-actions">
                  <button
                    type="button"
                    class="strip-primary-btn"
                    onClick={() => props.onOpenSummon('agent')}
                  >
                    <PlusIcon size={14} />
                    <span>New Agent</span>
                    <kbd class="kbd">⌘N</kbd>
                  </button>
                </div>
              </div>
            }
          >
            <DeclarativeStage
              spec={activeSpec()}
              visibleSlots={solved().visible}
              resolvedLayout={solved().layout}
              masterRatio={masterRatio()}
              onMasterRatioChange={(ratio, committed) => {
                setMasterRatio(ratio);
                if (committed) saveMasterRatio(props.activeSpaceId, ratio);
              }}
              artifacts={stageArtifacts()}
              sessions={props.sessions}
              placements={props.placements}
              now={props.now}
              missionCtx={props.missionCtx}
              widgetCtx={props.widgetCtx}
              fallbackSessionId={diffSessionId()}
              onSelectSession={focusSession}
              onOpenCompanionSession={handleOpenCompanionSession}
              onPeekArtifact={handleOpenArtifact}
              onReturnToThread={activeTransient() ? () => clearTransientSlot() : undefined}
              onUpdateContent={(artId, content) => props.onUpdateContent(artId, content)}
              onTogglePin={handleTogglePin}
              onPromoteSlot={handlePromoteSlot}
              onImmerseSlot={(slot, rect) => enterImmersive(slot, rect)}
              onDismissSlot={handleDismissSlot}
              onExitTakeover={() => props.onMutateWorkspace?.({ mode: 'focus', showRail: true, slots: [], title: null })}
              onSendIntent={props.onSendIntent}
              targetSessionId={props.targetSessionId}
              targetSessionTitle={props.targetSessionTitle}
            />
          </Show>
        </div>
        </Show>
        </Show>
      </div>

      {/* Full-Bleed Immersive Artifact Mode + Auto-Receding Floating HUD */}
      <ImmersiveLayer
        artifacts={stageArtifacts()}
        sessions={props.sessions}
        now={props.now}
        missionCtx={props.missionCtx}
        widgetCtx={props.widgetCtx}
        fallbackSessionId={diffSessionId()}
        targetSessionId={props.targetSessionId}
        targetSessionTitle={props.targetSessionTitle}
        waitingCount={railTree().waiting.length}
        onSelectSession={focusSession}
        onOpenCompanionSession={handleOpenCompanionSession}
        onUpdateContent={(artId, content) => props.onUpdateContent(artId, content)}
        onSendIntent={props.onSendIntent}
        onOpenNewAgent={() => props.onOpenSummon('agent')}
      />
    </div>
  );
}
