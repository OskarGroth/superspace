// Plain-TypeScript Adaptive Flow state store, pure reconciliation helpers, and Ari Voice Pulse.
// Zero Solid dependencies — components read through `fromStore(flowStore)` and derive with `createMemo`.
//
// Security & UX invariants:
// - Selection tracks stable `FlowItem.id` (NEVER list index) so withdrawals/reorders never shift under thumb.
// - Withdrawn banner fires ONLY when a decision artifact is confirmed `reviewState === 'withdrawn'` (or `withdrawnAt`).
// - Decision option & note drafts are strictly revision-bound (`${artifactId}#${revision}`) and auto-clear on revision change.
// - Snooze & unsnooze ALWAYS re-fetch `/api/flow` on completion or failure so client state never drifts from host truth.
// - Ari Voice Pulse is strictly read-only summary audio (20–55 words); it NEVER triggers approvals or mutations.

import type { Artifact, DecisionPayload, FlowItem, FlowSnapshot, FlowStream } from '../../../shared/types.ts';
import { fetchFlow, postHeaders, snoozeFlowItem, unsnoozeFlowItem } from '../api.ts';
import { Store } from './store.ts';

export const DEFAULT_FLOW_SNOOZE_MS = 15 * 60 * 1000;

export type FlowDisplayMode = 'focus' | 'overview';

export interface FlowWithdrawnBanner {
  id: string;
  title: string;
}

export interface FlowState {
  open: boolean;
  snapshot: FlowSnapshot | null;
  displayMode: FlowDisplayMode;
  /** Stable FlowItem.id of the focused item (NEVER a list index). */
  selectedItemId: string | null;
  showSnoozed: boolean;
  /** Shown ONLY when the currently viewed decision artifact is confirmed withdrawn by a worker. */
  withdrawnBanner: FlowWithdrawnBanner | null;
  loading: boolean;
  error: string | null;
  /** Revision-bound decision option draft map: `${artifactId}#${revision}` -> optionId. */
  decisionDrafts: Record<string, string>;
  /** Revision-bound decision note draft map: `${artifactId}#${revision}` -> note. */
  decisionNotes: Record<string, string>;
}

export function initialFlowState(): FlowState {
  return {
    open: false,
    snapshot: null,
    displayMode: 'focus',
    selectedItemId: null,
    showSnoozed: false,
    withdrawnBanner: null,
    loading: false,
    error: null,
    decisionDrafts: {},
    decisionNotes: {},
  };
}

/** True strictly for host-owned runtime needs-you items (NEVER agent-authored `decision` artifacts). */
export function isRuntimeNeedsYouItem(item: FlowItem): boolean {
  return item.kind === 'approval' || item.kind === 'plan' || item.kind === 'question' || item.kind === 'hold';
}

/** Revision-bound draft key for structured decision cards. */
export function decisionDraftKey(artifactId: string, revision: string | number): string {
  return `${artifactId}#${String(revision)}`;
}

/** True ONLY when an artifact is confirmed withdrawn by the host/worker (never assumed from mere disappearance). */
export function isConfirmedWithdrawnArtifact(artifact: Artifact | undefined): boolean {
  if (!artifact || artifact.kind !== 'decision') return false;
  if (artifact.reviewState === 'withdrawn') return true;
  if (!artifact.content) return false;
  try {
    const parsed = JSON.parse(artifact.content) as Partial<DecisionPayload> | null;
    return Boolean(parsed && typeof parsed === 'object' && typeof parsed.withdrawnAt === 'number');
  } catch {
    return false;
  }
}

/** Drops any decision draft keys whose `${artifactId}#${revision}` is no longer present in active or snoozed items. */
export function pruneDecisionDrafts(
  drafts: Record<string, string>,
  snapshot: FlowSnapshot | null,
): Record<string, string> {
  const keys = Object.keys(drafts);
  if (keys.length === 0) return drafts;
  if (!snapshot) return {};

  const validKeys = new Set<string>();
  for (const item of snapshot.decisions) {
    if (item.kind === 'decision' && item.artifactId) {
      validKeys.add(decisionDraftKey(item.artifactId, item.revision));
    }
  }
  for (const item of snapshot.snoozed) {
    if (item.kind === 'decision' && item.artifactId) {
      validKeys.add(decisionDraftKey(item.artifactId, item.revision));
    }
  }

  let changed = false;
  const next: Record<string, string> = {};
  for (const k of keys) {
    if (validKeys.has(k)) {
      next[k] = drafts[k]!;
    } else {
      changed = true;
    }
  }
  return changed ? next : drafts;
}

/**
 * Resolves the focused Flow item strictly by stable item ID (never list index).
 * - If `prevSelectedId` still exists in `nextSnapshot.decisions`, keep it even if items reordered or prepended.
 * - If it disappeared, walk forward (then backward) from its previous position in `prevSnapshot.decisions`
 *   to land on the nearest surviving stable ID, falling back to `nextSnapshot.focus?.id ?? nextSnapshot.decisions[0]?.id ?? null`.
 */
export function resolveSelectedFlowItemId(
  prevSelectedId: string | null,
  prevSnapshot: FlowSnapshot | null,
  nextSnapshot: FlowSnapshot,
): string | null {
  const nextItems = nextSnapshot.decisions;
  if (nextItems.length === 0) return null;

  const nextIds = new Set(nextItems.map((i) => i.id));
  if (prevSelectedId && nextIds.has(prevSelectedId)) {
    return prevSelectedId;
  }

  if (prevSelectedId && prevSnapshot?.decisions.length) {
    const prevIdx = prevSnapshot.decisions.findIndex((i) => i.id === prevSelectedId);
    if (prevIdx >= 0) {
      for (let i = prevIdx + 1; i < prevSnapshot.decisions.length; i++) {
        const candidate = prevSnapshot.decisions[i]!;
        if (nextIds.has(candidate.id)) return candidate.id;
      }
      for (let i = prevIdx - 1; i >= 0; i--) {
        const candidate = prevSnapshot.decisions[i]!;
        if (nextIds.has(candidate.id)) return candidate.id;
      }
    }
  }

  if (nextSnapshot.focus && nextIds.has(nextSnapshot.focus.id)) {
    return nextSnapshot.focus.id;
  }
  return nextItems[0]?.id ?? null;
}

/**
 * Emits a calm withdrawn banner ONLY when the currently focused structured `decision` item left
 * `nextSnapshot.decisions`, was NOT snoozed, AND `artifactsById` confirms `reviewState === 'withdrawn'`
 * (or `withdrawnAt` in payload). Never emits on user approval, snooze, or unconfirmed removal.
 */
export function detectWithdrawnDecisionBanner(
  prevSnapshot: FlowSnapshot | null,
  prevSelectedId: string | null,
  nextSnapshot: FlowSnapshot,
  artifactsById?: ReadonlyMap<string, Artifact>,
): FlowWithdrawnBanner | null {
  if (!prevSnapshot || !prevSelectedId || !artifactsById) return null;
  const prevItem = prevSnapshot.decisions.find((i) => i.id === prevSelectedId);
  if (!prevItem || prevItem.kind !== 'decision' || !prevItem.artifactId) return null;

  const stillActive = nextSnapshot.decisions.some((i) => i.id === prevItem.id);
  if (stillActive) return null;

  const nowSnoozed = nextSnapshot.snoozed.some((i) => i.id === prevItem.id);
  if (nowSnoozed) return null;

  const artifact = artifactsById.get(prevItem.artifactId);
  if (!isConfirmedWithdrawnArtifact(artifact)) return null;

  return {
    id: prevItem.id,
    title: prevItem.title || prevItem.sessionTitle || 'Decision',
  };
}

/** Pure stable-ID stepping across actionable Flow items (`delta: 1` next, `-1` prev). */
export function stepFlowItemId(
  items: readonly FlowItem[],
  currentId: string | null,
  delta: 1 | -1,
): string | null {
  if (items.length === 0) return null;
  const idx = currentId ? items.findIndex((i) => i.id === currentId) : -1;
  if (idx < 0) return items[0]?.id ?? null;
  const target = idx + delta;
  if (target < 0 || target >= items.length) return null;
  return items[target]?.id ?? null;
}

/** Reconciles a fresh host `FlowSnapshot` into `FlowState` without losing stable cursor or leaving stale drafts. */
export function reconcileFlowSnapshot(
  prev: FlowState,
  nextSnapshot: FlowSnapshot,
  artifactsById?: ReadonlyMap<string, Artifact>,
): FlowState {
  const nextSelectedId = resolveSelectedFlowItemId(prev.selectedItemId, prev.snapshot, nextSnapshot);
  const newlyWithdrawn = detectWithdrawnDecisionBanner(
    prev.snapshot,
    prev.selectedItemId,
    nextSnapshot,
    artifactsById,
  );
  const nextDrafts = pruneDecisionDrafts(prev.decisionDrafts, nextSnapshot);
  const nextNotes = pruneDecisionDrafts(prev.decisionNotes, nextSnapshot);

  return {
    ...prev,
    snapshot: nextSnapshot,
    selectedItemId: nextSelectedId,
    withdrawnBanner: newlyWithdrawn ?? prev.withdrawnBanner,
    loading: false,
    error: null,
    decisionDrafts: nextDrafts,
    decisionNotes: nextNotes,
  };
}

/** Optimistically moves an item from `decisions` into `snoozed` while preserving stable-ID cursor survival. */
export function applyOptimisticSnooze(
  prev: FlowState,
  itemId: string,
  durationMs = DEFAULT_FLOW_SNOOZE_MS,
  now = Date.now(),
): FlowState {
  const snap = prev.snapshot;
  if (!snap) return prev;
  const target = snap.decisions.find((i) => i.id === itemId);
  if (!target) return prev;

  const remaining = snap.decisions.filter((i) => i.id !== itemId);
  const snoozedEntry: FlowItem = { ...target, snoozedUntil: now + durationMs };
  const nextSnoozed = [...snap.snoozed.filter((i) => i.id !== itemId), snoozedEntry];

  const nextSnap: FlowSnapshot = {
    ...snap,
    ...(remaining[0] ? { focus: remaining[0] } : { focus: undefined }),
    decisions: remaining,
    snoozed: nextSnoozed,
    needsYouCount: Math.max(0, snap.needsYouCount - (isRuntimeNeedsYouItem(target) ? 1 : 0)),
    openDecisionCount: Math.max(0, snap.openDecisionCount - (target.kind === 'decision' ? 1 : 0)),
  };

  return {
    ...prev,
    snapshot: nextSnap,
    selectedItemId: resolveSelectedFlowItemId(prev.selectedItemId, snap, nextSnap),
    error: null,
  };
}

/** Optimistically restores a snoozed item back into `decisions` and focuses it cleanly. */
export function applyOptimisticUnsnooze(prev: FlowState, itemId: string): FlowState {
  const snap = prev.snapshot;
  if (!snap) return prev;
  const target = snap.snoozed.find((i) => i.id === itemId);
  if (!target) return prev;

  const { snoozedUntil: _ignored, ...restored } = target;
  const nextSnoozed = snap.snoozed.filter((i) => i.id !== itemId);
  const nextDecisions = [...snap.decisions.filter((i) => i.id !== itemId), restored];

  const nextSnap: FlowSnapshot = {
    ...snap,
    ...(nextDecisions[0] ? { focus: nextDecisions[0] } : { focus: undefined }),
    decisions: nextDecisions,
    snoozed: nextSnoozed,
    needsYouCount: snap.needsYouCount + (isRuntimeNeedsYouItem(restored) ? 1 : 0),
    openDecisionCount: snap.openDecisionCount + (restored.kind === 'decision' ? 1 : 0),
  };

  return {
    ...prev,
    snapshot: nextSnap,
    selectedItemId: restored.id,
    error: null,
  };
}

export interface GroupedOverviewStreams {
  needsYou: FlowStream[];
  working: FlowStream[];
  ready: FlowStream[];
  idle: FlowStream[];
}

/** Groups host workstreams into calm Linear-grade Overview lanes. */
export function groupOverviewStreams(streams: readonly FlowStream[]): GroupedOverviewStreams {
  const needsYou: FlowStream[] = [];
  const working: FlowStream[] = [];
  const ready: FlowStream[] = [];
  const idle: FlowStream[] = [];
  for (const s of streams) {
    if (s.state === 'needs_you') needsYou.push(s);
    else if (s.state === 'working') working.push(s);
    else if (s.state === 'ready') ready.push(s);
    else idle.push(s);
  }
  return { needsYou, working, ready, idle };
}

// ---- Ari Voice Pulse Brief Composer (20–55 words, strictly read-only) ------------------

const SPOKEN_NUMBERS = ['zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten'];

function spokenNumber(n: number, capitalized = false): string {
  const clamped = Math.max(0, Math.floor(n));
  const word = clamped <= 10 ? SPOKEN_NUMBERS[clamped]! : String(clamped);
  if (capitalized && word.length > 0) {
    return word[0]!.toUpperCase() + word.slice(1);
  }
  return word;
}

function cleanPhrase(raw: string | undefined, maxWords: number): string {
  if (!raw) return '';
  const words = raw
    .replace(/[\r\n\t]+/g, ' ')
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, maxWords);
  return words.join(' ').replace(/^[ .,:;!?–—-]+|[ .,:;!?–—-]+$/g, '');
}

function formatProjectName(raw: string | undefined): string {
  const trimmed = (raw ?? '').trim();
  if (!trimmed) return 'your workspace';
  if (trimmed === trimmed.toLowerCase()) {
    return trimmed[0]!.toUpperCase() + trimmed.slice(1);
  }
  return trimmed;
}

/**
 * Composes the concise Ari Voice Pulse spoken brief (20–55 words, read-only summary).
 * Mirrors the native macOS Voice Pulse brief format and NEVER suggests approving by voice.
 */
export function composeWebVoicePulse(snapshot: FlowSnapshot): string {
  const approvals = Math.max(0, snapshot.needsYouCount);
  const openDecisions = Math.max(0, snapshot.openDecisionCount);
  const working = Math.max(0, snapshot.workingCount);
  const topItem = snapshot.focus ?? snapshot.decisions[0];

  const parts: string[] = [];

  if (approvals > 0 || openDecisions > 0) {
    if (approvals > 0 && openDecisions > 0) {
      const appNoun = approvals === 1 ? 'approval' : 'approvals';
      const decNoun = openDecisions === 1 ? 'decision' : 'decisions';
      parts.push(
        `${spokenNumber(approvals, true)} ${appNoun} and ${spokenNumber(openDecisions)} ${decNoun} are waiting for you.`,
      );
    } else if (approvals > 0) {
      const appPhrase = approvals === 1 ? 'approval is' : 'approvals are';
      parts.push(`${spokenNumber(approvals, true)} ${appPhrase} waiting for your review.`);
    } else {
      const decPhrase = openDecisions === 1 ? 'decision is' : 'decisions are';
      parts.push(`${spokenNumber(openDecisions, true)} ${decPhrase} waiting for your call.`);
    }

    if (topItem) {
      const topTitle = cleanPhrase(topItem.title || topItem.sessionTitle, 10);
      if (topTitle) {
        parts.push(`First up: ${topTitle}.`);
      }
    }

    if (working > 0) {
      const agentPhrase = working === 1 ? 'agent is' : 'agents are';
      parts.push(`${spokenNumber(working, true)} ${agentPhrase} still working quietly in the background.`);
    } else {
      parts.push('No other agents are running right now.');
    }

    if (topItem?.proof) {
      parts.push('Tap peek proof, snooze, or open thread when ready.');
    } else {
      parts.push('Tap snooze or open thread whenever you are ready.');
    }
  } else if (working > 0) {
    const activeStreams = snapshot.streams.filter((s) => s.state === 'working');
    const projectSource = activeStreams[0]?.projectName ?? snapshot.streams[0]?.projectName ?? 'Superspace';
    const projectName = formatProjectName(projectSource);
    const agentPhrase = working === 1 ? 'agent is' : 'agents are';
    parts.push(`All clear. ${spokenNumber(working, true)} ${agentPhrase} working quietly on ${projectName}.`);

    const step = cleanPhrase(activeStreams[0]?.ephemeralStep, 8);
    const streamTitle = cleanPhrase(activeStreams[0]?.title, 8);
    if (step) {
      parts.push(`Current focus: ${step}.`);
    } else if (streamTitle) {
      parts.push(`Active thread: ${streamTitle}.`);
    }

    const latestOutcome = snapshot.outcomes[0];
    const outTitle = cleanPhrase(latestOutcome?.title, 8);
    if (outTitle) {
      parts.push(`Latest finished: ${outTitle}.`);
    } else {
      parts.push('No approvals or decisions are waiting right now.');
    }
  } else if (snapshot.outcomes.length > 0) {
    const outTitle = cleanPhrase(snapshot.outcomes[0]?.title, 10);
    if (outTitle) {
      parts.push(
        `All clear and quiet right now. Most recent outcome: ${outTitle}. Open the thread to inspect or start something new whenever you are ready.`,
      );
    } else {
      parts.push(
        'All clear and quiet right now. No approvals or decisions are waiting, and no agents are running. Start a new thread whenever you are ready.',
      );
    }
  } else {
    parts.push(
      'All clear. No approvals or decisions are waiting, and no agents are running right now. Whenever you are ready, open a thread or start something new.',
    );
  }

  const joined = parts.join(' ').replace(/\s+/g, ' ').trim();
  const words = joined.split(' ');
  if (words.length <= 55) return joined;

  const trimmed = words
    .slice(0, 55)
    .join(' ')
    .replace(/[,:;\-–—]+$/, '');
  return /[.!?]$/.test(trimmed) ? trimmed : `${trimmed}.`;
}

// ---- Live Flow Store & Actions ---------------------------------------------------------

export const flowStore = new Store<FlowState>(initialFlowState());

let refreshSeq = 0;

export function openFlow(mode?: FlowDisplayMode): void {
  flowStore.update((cur) => ({
    ...cur,
    open: true,
    displayMode: mode ?? cur.displayMode,
    error: null,
  }));
}

export function closeFlow(): void {
  stopWebVoicePulse();
  flowStore.update((cur) => (cur.open ? { ...cur, open: false, withdrawnBanner: null } : cur));
}

export function setFlowDisplayMode(displayMode: FlowDisplayMode): void {
  flowStore.update((cur) => (cur.displayMode === displayMode ? cur : { ...cur, displayMode }));
}

export function selectFlowItem(itemId: string | null): void {
  flowStore.update((cur) =>
    cur.selectedItemId === itemId ? cur : { ...cur, selectedItemId: itemId, withdrawnBanner: null },
  );
}

export function nextFlowItem(): string | null {
  const cur = flowStore.get();
  const items = cur.snapshot?.decisions ?? [];
  const nextId = stepFlowItemId(items, cur.selectedItemId, 1);
  if (nextId) selectFlowItem(nextId);
  return nextId;
}

export function prevFlowItem(): string | null {
  const cur = flowStore.get();
  const items = cur.snapshot?.decisions ?? [];
  const prevId = stepFlowItemId(items, cur.selectedItemId, -1);
  if (prevId) selectFlowItem(prevId);
  return prevId;
}

export function toggleShowSnoozed(): void {
  flowStore.update((cur) => ({ ...cur, showSnoozed: !cur.showSnoozed }));
}

export function dismissWithdrawnBanner(): void {
  flowStore.update((cur) => (cur.withdrawnBanner ? { ...cur, withdrawnBanner: null } : cur));
}

export function setDecisionDraft(artifactId: string, revision: string | number, optionId: string): void {
  const key = decisionDraftKey(artifactId, revision);
  flowStore.update((cur) => {
    if (cur.decisionDrafts[key] === optionId) return cur;
    return { ...cur, decisionDrafts: { ...cur.decisionDrafts, [key]: optionId } };
  });
}

export function setDecisionNote(artifactId: string, revision: string | number, note: string): void {
  const key = decisionDraftKey(artifactId, revision);
  flowStore.update((cur) => {
    if (cur.decisionNotes[key] === note) return cur;
    return { ...cur, decisionNotes: { ...cur.decisionNotes, [key]: note } };
  });
}

export function clearDecisionDraft(artifactId: string, revision: string | number): void {
  const key = decisionDraftKey(artifactId, revision);
  flowStore.update((cur) => {
    const hasOpt = key in cur.decisionDrafts;
    const hasNote = key in cur.decisionNotes;
    if (!hasOpt && !hasNote) return cur;
    const { [key]: _o, ...nextDrafts } = cur.decisionDrafts;
    const { [key]: _n, ...nextNotes } = cur.decisionNotes;
    return { ...cur, decisionDrafts: nextDrafts, decisionNotes: nextNotes };
  });
}

/** Refreshes `/api/flow` with sequence gating so stale responses never overwrite newer state. */
export async function refreshFlow(
  artifactsById?: ReadonlyMap<string, Artifact>,
): Promise<FlowSnapshot | null> {
  const seq = ++refreshSeq;
  flowStore.update((cur) => (cur.snapshot ? cur : { ...cur, loading: true, error: null }));
  try {
    const snapshot = await fetchFlow();
    if (seq !== refreshSeq) return snapshot;
    flowStore.update((cur) => reconcileFlowSnapshot(cur, snapshot, artifactsById));
    return snapshot;
  } catch (err) {
    if (seq !== refreshSeq) return null;
    const message = err instanceof Error ? err.message : 'Could not load flow';
    flowStore.update((cur) => ({ ...cur, loading: false, error: message }));
    return null;
  }
}

/** Non-destructively snoozes a Flow item and ALWAYS reconciles against `/api/flow` so UI never drifts. */
export async function snoozeFlow(
  item: FlowItem,
  durationMs = DEFAULT_FLOW_SNOOZE_MS,
  artifactsById?: ReadonlyMap<string, Artifact>,
): Promise<boolean> {
  flowStore.update((cur) => applyOptimisticSnooze(cur, item.id, durationMs));
  try {
    await snoozeFlowItem(item.id, item.revision, durationMs);
    await refreshFlow(artifactsById);
    return true;
  } catch (err) {
    const message = err instanceof Error ? err.message : 'Could not snooze item';
    await refreshFlow(artifactsById);
    flowStore.update((cur) => ({ ...cur, error: message }));
    return false;
  }
}

/** Restores a snoozed Flow item and ALWAYS reconciles against `/api/flow` so UI never drifts. */
export async function unsnoozeFlow(
  itemId: string,
  artifactsById?: ReadonlyMap<string, Artifact>,
): Promise<boolean> {
  flowStore.update((cur) => applyOptimisticUnsnooze(cur, itemId));
  try {
    await unsnoozeFlowItem(itemId);
    await refreshFlow(artifactsById);
    return true;
  } catch (err) {
    const message = err instanceof Error ? err.message : 'Could not restore snoozed item';
    await refreshFlow(artifactsById);
    flowStore.update((cur) => ({ ...cur, error: message }));
    return false;
  }
}

// ---- Web Audio + SpeechSynthesis 1-Tap Ari Voice Pulse Playback ------------------------

let activePulseAbort: AbortController | null = null;
let activePulseAudioCtx: AudioContext | null = null;

/** Immediately stops any in-flight Ari Voice Pulse audio (instant barge-in). */
export function stopWebVoicePulse(): void {
  if (activePulseAbort) {
    activePulseAbort.abort();
    activePulseAbort = null;
  }
  if (activePulseAudioCtx) {
    const ctx = activePulseAudioCtx;
    activePulseAudioCtx = null;
    void ctx.close().catch(() => {});
  }
  if (typeof window !== 'undefined' && 'speechSynthesis' in window) {
    try {
      window.speechSynthesis.cancel();
    } catch {
      // Ignore restricted speech synthesis environments.
    }
  }
}

function speakWithBrowserSpeech(text: string, signal: AbortSignal): Promise<boolean> {
  return new Promise((resolve) => {
    if (typeof window === 'undefined' || !('speechSynthesis' in window) || typeof SpeechSynthesisUtterance === 'undefined') {
      resolve(false);
      return;
    }
    if (signal.aborted) {
      resolve(false);
      return;
    }
    try {
      window.speechSynthesis.cancel();
      const utterance = new SpeechSynthesisUtterance(text);
      utterance.rate = 1.0;
      const onAbort = () => {
        try {
          window.speechSynthesis.cancel();
        } catch {
          // Ignore.
        }
        resolve(false);
      };
      signal.addEventListener('abort', onAbort, { once: true });
      utterance.onend = () => {
        signal.removeEventListener('abort', onAbort);
        resolve(true);
      };
      utterance.onerror = () => {
        signal.removeEventListener('abort', onAbort);
        resolve(false);
      };
      window.speechSynthesis.speak(utterance);
    } catch {
      resolve(false);
    }
  });
}

async function playHostTtsStream(text: string, signal: AbortSignal): Promise<boolean> {
  const AudioCtx =
    typeof window !== 'undefined'
      ? (window.AudioContext ?? (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext)
      : undefined;
  if (!AudioCtx) return false;

  const res = await fetch('/api/tts/stream', {
    method: 'POST',
    headers: postHeaders(),
    body: JSON.stringify({ text, voice: 'ari', sanitize: false }),
    signal,
  });
  if (!res.ok || res.status === 204 || !res.body) return false;

  const headerRate = Number(res.headers.get('x-superspace-tts-sample-rate') ?? '24000');
  const sampleRate = Number.isFinite(headerRate) && headerRate >= 8000 && headerRate <= 96000 ? headerRate : 24000;

  const ctx = new AudioCtx({ sampleRate });
  activePulseAudioCtx = ctx;
  if (ctx.state === 'suspended') {
    await ctx.resume().catch(() => {});
  }

  const reader = res.body.getReader();
  let carry: number | null = null;
  let nextPlayAt = ctx.currentTime + 0.04;
  let scheduledAny = false;

  try {
    while (!signal.aborted) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value || value.length === 0) continue;

      let bytes: Uint8Array;
      if (carry !== null) {
        bytes = new Uint8Array(value.length + 1);
        bytes[0] = carry;
        bytes.set(value, 1);
        carry = null;
      } else {
        bytes = value;
      }

      const usableBytes = bytes.length - (bytes.length % 2);
      if (bytes.length % 2 === 1) {
        carry = bytes[bytes.length - 1]!;
      }
      if (usableBytes < 2) continue;

      const sampleCount = usableBytes / 2;
      const view = new DataView(bytes.buffer, bytes.byteOffset, usableBytes);
      const buffer = ctx.createBuffer(1, sampleCount, sampleRate);
      const channel = buffer.getChannelData(0);
      for (let i = 0; i < sampleCount; i++) {
        channel[i] = view.getInt16(i * 2, true) / 32768;
      }

      const source = ctx.createBufferSource();
      source.buffer = buffer;
      source.connect(ctx.destination);
      const startAt = Math.max(ctx.currentTime + 0.01, nextPlayAt);
      source.start(startAt);
      nextPlayAt = startAt + buffer.duration;
      scheduledAny = true;
    }
  } finally {
    try {
      reader.releaseLock();
    } catch {
      // Ignore release errors.
    }
  }

  if (!scheduledAny || signal.aborted) {
    if (activePulseAudioCtx === ctx) {
      activePulseAudioCtx = null;
      void ctx.close().catch(() => {});
    }
    return false;
  }

  const waitMs = Math.max(0, Math.ceil((nextPlayAt - ctx.currentTime) * 1000) + 40);
  await new Promise<void>((resolve) => {
    const t = setTimeout(resolve, waitMs);
    signal.addEventListener(
      'abort',
      () => {
        clearTimeout(t);
        resolve();
      },
      { once: true },
    );
  });

  if (activePulseAudioCtx === ctx) {
    activePulseAudioCtx = null;
    void ctx.close().catch(() => {});
  }
  return !signal.aborted;
}

/**
 * Speaks the concise read-only Ari Voice Pulse brief aloud using the local host `/api/tts/stream`
 * bridge first, falling back cleanly to browser `speechSynthesis` when host TTS is unavailable.
 */
export async function speakWebVoicePulse(
  text: string,
): Promise<'host-tts' | 'speech-synthesis' | 'unavailable'> {
  const clean = text.trim();
  if (!clean) return 'unavailable';
  stopWebVoicePulse();
  const ac = new AbortController();
  activePulseAbort = ac;

  try {
    const playedHost = await playHostTtsStream(clean, ac.signal).catch(() => false);
    if (playedHost) return 'host-tts';
    if (ac.signal.aborted) return 'unavailable';

    const playedSpeech = await speakWithBrowserSpeech(clean, ac.signal);
    return playedSpeech ? 'speech-synthesis' : 'unavailable';
  } finally {
    if (activePulseAbort === ac) activePulseAbort = null;
  }
}
