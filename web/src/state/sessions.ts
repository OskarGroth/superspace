// The session list, pushed by the host over /api/events.

import type { GoalRecord, SessionSummary } from '../../../shared/types.ts';
import { openStream } from '../stream.ts';
import { Store } from './store.ts';
import { applyGoalEvent } from './goals.ts';
import { applyPresenceEvent } from './presence.ts';

export interface SessionsState {
  sessions?: SessionSummary[];
  connected: boolean;
  /** Incremented on every full SSE `sessions` snapshot (initial connect + every reconnect, including visibility/online). */
  snapshotSeq: number;
}

export interface SpaceUpdateEvent {
  seq: number;
  spaceId?: string;
  artifactId?: string;
  sessionId?: string;
  kind?: string;
  fromAgent?: boolean;
}

export interface PreviewUpdateEvent {
  seq: number;
  activePort?: number;
  activeGen?: number;
  /** True when a pane is initiating a switch so sibling iframes unmount synchronously before activation. */
  switching?: boolean;
}

export interface MissionUpdateEvent {
  seq: number;
  spaceId?: string;
}

export interface WidgetUpdateEvent {
  seq: number;
  spaceId?: string;
}

export interface WorkspaceUpdateEvent {
  seq: number;
  spaceId?: string;
}

export interface FlowUpdateEvent {
  seq: number;
  at?: number;
  reason?: 'sse' | 'wake' | 'reconnect';
}

export interface RoutinesUpdateEvent {
  seq: number;
  at?: number;
}

export interface MentionsUpdateEvent {
  seq: number;
  sessionId?: string;
  mentionId?: string;
}

export const sessions = new Store<SessionsState>({ connected: true, snapshotSeq: 0 });
export const spaceUpdates = new Store<SpaceUpdateEvent>({ seq: 0 });
export const previewUpdates = new Store<PreviewUpdateEvent>({ seq: 0 });
export const missionUpdates = new Store<MissionUpdateEvent>({ seq: 0 });
export const widgetUpdates = new Store<WidgetUpdateEvent>({ seq: 0 });
export const workspaceUpdates = new Store<WorkspaceUpdateEvent>({ seq: 0 });
export const flowUpdates = new Store<FlowUpdateEvent>({ seq: 0 });
export const routinesUpdates = new Store<RoutinesUpdateEvent>({ seq: 0 });
export const mentionsUpdates = new Store<MentionsUpdateEvent>({ seq: 0 });

const previewChannel =
  typeof BroadcastChannel === 'function' ? new BroadcastChannel('superspace.preview') : undefined;
if (previewChannel) {
  previewChannel.addEventListener('message', (ev: MessageEvent) => {
    const d = ev.data as { activePort?: number; activeGen?: number; switching?: boolean } | null;
    if (!d || typeof d !== 'object') return;
    previewUpdates.update((cur) => ({
      seq: cur.seq + 1,
      activePort: d.activePort,
      activeGen: d.activeGen,
      switching: d.switching === true,
    }));
  });
}

/** Synchronously notifies all mounted PreviewPanes across this tab and sibling tabs before switching targets. */
export function notifyPreviewSwitching(targetPort?: number): void {
  previewUpdates.update((cur) => ({ seq: cur.seq + 1, activePort: targetPort, switching: true }));
  try {
    previewChannel?.postMessage({ activePort: targetPort, switching: true });
  } catch {
    // Ignore BroadcastChannel errors in restricted contexts.
  }
}

/** A list with changed summaries replaced or added and gone ones removed, newest first. */
export function applyDelta(list: SessionSummary[], d: { upsert: SessionSummary[]; remove: string[] }): SessionSummary[] {
  const gone = new Set([...d.remove, ...d.upsert.map((s) => s.id)]);
  return [...list.filter((s) => !gone.has(s.id)), ...d.upsert].sort((a, b) => b.lastActivity - a.lastActivity);
}

/** Starts following the host's session list; returns the function that stops it. */
export function followSessions(): () => void {
  return openStream(
    '/api/events',
    {
      // The whole list on every (re)connect, then only what changed.
      sessions: (list: SessionSummary[]) => {
        sessions.update((s) => ({ sessions: list, connected: true, snapshotSeq: s.snapshotSeq + 1 }));
        routinesUpdates.update((cur) => ({ seq: cur.seq + 1, at: Date.now() }));
        mentionsUpdates.update((cur) => ({ seq: cur.seq + 1 }));
      },
      // A change only means something on top of a whole list.
      'sessions-delta': (d: { upsert: SessionSummary[]; remove: string[] }) => sessions.update((s) => (s.sessions ? { ...s, sessions: applyDelta(s.sessions, d) } : s)),
      // Live Space artifact updates (e.g., an agent called superspace.present_artifact or another device edited a Space).
      space: (ev: { spaceId?: string; artifactId?: string; sessionId?: string; kind?: string; fromAgent?: boolean }) =>
        spaceUpdates.update((cur) => ({ seq: cur.seq + 1, ...ev })),
      // Live preview proxy target changes (immediately unmounts stale iframes in all open windows).
      preview: (ev: { activePort?: number; activeGen?: number }) =>
        previewUpdates.update((cur) => ({ seq: cur.seq + 1, activePort: ev.activePort, activeGen: ev.activeGen })),
      // Live Mission Reliability Engine updates (tasks, cohorts, stall/loop alerts).
      missions: (ev: { spaceId?: string }) =>
        missionUpdates.update((cur) => ({ seq: cur.seq + 1, spaceId: ev.spaceId })),
      // Live Sandboxed Widget Registry updates (proposals, enable/disable, rollbacks).
      widgets: (ev: { spaceId?: string }) =>
        widgetUpdates.update((cur) => ({ seq: cur.seq + 1, spaceId: ev.spaceId })),
      // Live Declarative Workspace Spec updates (agent mutate_workspace, undo, reset).
      workspace: (ev: { spaceId?: string }) =>
        workspaceUpdates.update((cur) => ({ seq: cur.seq + 1, spaceId: ev.spaceId })),
      // Live host-owned Goal Contract updates (turns, pause/resume/stop, blind audit verdicts).
      goal: (ev: { sessionId?: string; goal?: GoalRecord | null }) => applyGoalEvent(ev),
      // Live ephemeral Living Glass Companion presence updates (`set_presence` MCP -> SSE `presence`).
      presence: (ev: unknown) => applyPresenceEvent(ev),
      // Live host-derived Adaptive Flow updates (pending approvals, decisions, snoozes, briefs, goals).
      flow: (ev?: { at?: number }) =>
        flowUpdates.update((cur) => ({ seq: cur.seq + 1, at: ev?.at ?? Date.now(), reason: 'sse' })),
      // Live host-owned Scheduled Routines updates (creates, toggles, runs, quiet/surfaced outcomes).
      routines_updated: (ev?: { at?: number }) =>
        routinesUpdates.update((cur) => ({ seq: cur.seq + 1, at: ev?.at ?? Date.now() })),
      // Live host-owned Inline Cross-Model @Mentions updates (create, stream, settle, forward, dismiss).
      mentions_updated: (ev?: { sessionId?: string; mentionId?: string }) =>
        mentionsUpdates.update((cur) => ({
          seq: cur.seq + 1,
          sessionId: ev?.sessionId,
          mentionId: ev?.mentionId,
        })),
    },
    (connected) => sessions.update((s) => (s.connected === connected ? s : { ...s, connected })),
    () => {
      const now = Date.now();
      flowUpdates.update((cur) => ({ seq: cur.seq + 1, at: now, reason: 'wake' }));
      routinesUpdates.update((cur) => ({ seq: cur.seq + 1, at: now }));
      mentionsUpdates.update((cur) => ({ seq: cur.seq + 1 }));
    },
  );
}
