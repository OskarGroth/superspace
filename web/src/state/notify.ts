// Zero-content browser notifications for Superspace sessions and Goals that need Oskar.
//
// PRIVACY INVARIANT (AGENTS.md):
// Notifications NEVER include session titles, prompts, repo names, paths, commands, errors,
// waitingFor strings, goal objectives, check outputs, or pause reasons — only fixed generic
// wording so OS lock screens and paired devices receive zero session or goal content.

import type { GoalRecord, GoalStatus, SessionSummary } from '../../../shared/types.ts';
import { desktopBridge } from '../desktop.ts';
import { isGloballyActionable } from './sessionTree.ts';

const NOTIFICATION_TAG = 'superspace-needs-you';
const GOAL_NOTIFICATION_TAG = 'superspace-goal';

const supported = () => typeof Notification !== 'undefined';

export function canAsk(): boolean {
  return supported() && Notification.permission === 'default';
}

export async function ask(): Promise<void> {
  if (canAsk()) await Notification.requestPermission();
}

/** Builds a strictly zero-content OS notification payload from the actionable count alone. */
export function buildZeroContentNotification(
  waitingCount: number,
): { title: string; body: string; tag: string } | undefined {
  if (!Number.isFinite(waitingCount) || waitingCount <= 0) return undefined;
  return {
    title: 'Superspace',
    body: waitingCount === 1 ? 'An agent needs your input' : `${waitingCount} agents need your input`,
    tag: NOTIFICATION_TAG,
  };
}

/** Builds a strictly zero-content OS notification payload for a Goal status transition. */
export function buildZeroContentGoalNotification(
  status: GoalStatus,
): { title: string; body: string; tag: string } | undefined {
  if (status === 'needs_human' || status === 'exhausted') {
    return {
      title: 'Superspace',
      body: 'Goal needs your attention',
      tag: GOAL_NOTIFICATION_TAG,
    };
  }
  if (status === 'met') {
    return {
      title: 'Superspace',
      body: 'Goal finished',
      tag: GOAL_NOTIFICATION_TAG,
    };
  }
  return undefined;
}

/** Stable in-memory deduplication fingerprint for an actionable session state (never exposed in notifications). */
function attentionFingerprint(s: SessionSummary): string {
  const kind = s.attention ?? 'none';
  if ((s.pendingCount ?? 0) > 0 || s.pendingVersion) {
    return `${kind}::pending::${s.pendingVersion ?? s.pendingCount ?? 0}`;
  }
  if (kind === 'error' || s.error) return `error::${s.waitingFor ?? 'error'}`;
  if (kind === 'hold' || s.agentNote) return 'hold';
  if (s.status === 'waiting') return `waiting::${kind}::${s.waitingFor ?? ''}`;
  return kind;
}

export interface NotifyOptions {
  /** Returns true when the triage queue or Flow view itself is already visible in front of Oskar. */
  isTriageOpen?: () => boolean;
}

/**
 * Watches session lists; fires one coalesced zero-content notification whenever an actionable
 * session enters a new host-derived blocker state while not already in front of Oskar.
 */
export function watcher(openTriageQueue: () => void, options: NotifyOptions = {}) {
  let lastActionable = new Map<string, string>();
  let first = true;

  return (sessions: SessionSummary[], current: string | undefined) => {
    const nextActionable = new Map<string, string>();
    let hasNewBlocker = false;
    let firstNewSessionId: string | undefined;
    const focused = typeof document !== 'undefined' && document.visibilityState === 'visible' && document.hasFocus();
    const triageInFront = Boolean(focused && options.isTriageOpen?.());

    for (const s of sessions) {
      if (!isGloballyActionable(s)) continue;
      const fp = attentionFingerprint(s);
      nextActionable.set(s.id, fp);
      if (first) continue;
      if (lastActionable.get(s.id) === fp) continue;
      const sessionInFront = focused && s.id === current;
      if (!sessionInFront && !triageInFront) {
        hasNewBlocker = true;
        if (!firstNewSessionId) firstNewSessionId = s.id;
      }
    }

    lastActionable = nextActionable;
    if (first) {
      first = false;
      return;
    }

    if (!hasNewBlocker) return;
    const desktop = desktopBridge();
    if (desktop) {
      desktop.notify({
        waitingCount: nextActionable.size,
        targetSessionId: nextActionable.size === 1 ? firstNewSessionId : undefined,
      });
      return;
    }
    if (!supported() || Notification.permission !== 'granted') return;
    const payload = buildZeroContentNotification(nextActionable.size);
    if (!payload) return;

    try {
      const n = new Notification(payload.title, { body: payload.body, tag: payload.tag });
      n.onclick = () => {
        window.focus();
        openTriageQueue();
        n.close();
      };
    } catch {
      // Some browsers (Chrome on Android) only notify through a service worker.
    }
  };
}

/**
 * Stable in-memory deduplication fingerprint for Goal transitions (NEVER exposed in notifications).
 * Strictly keyed by status (+ pauseReason for `needs_human`) — NEVER by `revision`, so live edits
 * to a `needs_human` Goal (reviewer swap, check command update, `+5 turns`) never fire duplicate alerts.
 */
export function goalAlertFingerprint(goal: Pick<GoalRecord, 'status' | 'pauseReason'>): string {
  if (goal.status === 'needs_human') {
    return `needs_human::${goal.pauseReason ?? ''}`;
  }
  return goal.status;
}

export interface GoalNotifyMeta {
  /** Must be true before `goalWatcher` seeds its initial baseline (prevents false alerts from empty startup store). */
  hydrated?: boolean;
  /** Passively hydrated Goal fingerprints (`goalId -> fingerprint`) that should seed silently without alerting. */
  seededKeys?: Readonly<Record<string, string>>;
}

/**
 * Watches Goal updates per session and fires a strictly zero-content browser notification
 * when a Goal transitions into `needs_human`, `exhausted`, or `met` while not focused in front.
 * Seeds its baseline from the first hydrated snapshot, deduplicates by `(goal.id, status)` (never revision),
 * and never exposes objective, check output, pause reason, or session title.
 */
export function goalWatcher(openFlowSurface: () => void, options: NotifyOptions = {}) {
  const seen = new Map<string, string>();
  let first = true;

  return (
    bySession: Record<string, GoalRecord | null>,
    current: string | undefined,
    meta?: GoalNotifyMeta,
  ) => {
    if (meta?.hydrated === false) return;

    const focused = typeof document !== 'undefined' && document.visibilityState === 'visible' && document.hasFocus();
    const triageInFront = Boolean(focused && options.isTriageOpen?.());
    let pendingPayload: { title: string; body: string; tag: string } | undefined;

    for (const goal of Object.values(bySession)) {
      if (!goal) continue;
      const fp = goalAlertFingerprint(goal);
      const prev = seen.get(goal.id);
      seen.set(goal.id, fp);

      if (first) continue;
      if (prev === fp) continue;
      // Passive HTTP hydration of a previously unseen historical Goal seeds silently without firing.
      if (prev === undefined && meta?.seededKeys?.[goal.id] === fp) continue;

      const payload = buildZeroContentGoalNotification(goal.status);
      if (!payload) continue;
      const sessionInFront = focused && goal.sessionId === current;
      if (sessionInFront || triageInFront) continue;

      // Attention transitions take precedence over finished notices when coalescing.
      if (!pendingPayload || payload.body === 'Goal needs your attention') {
        pendingPayload = payload;
      }
    }

    if (first) {
      first = false;
      return;
    }
    if (!pendingPayload) return;
    if (!supported() || Notification.permission !== 'granted') return;

    try {
      const n = new Notification(pendingPayload.title, {
        body: pendingPayload.body,
        tag: pendingPayload.tag,
      });
      n.onclick = () => {
        window.focus();
        openFlowSurface();
        n.close();
      };
    } catch {
      // Some browsers (Chrome on Android) only notify through a service worker.
    }
  };
}
