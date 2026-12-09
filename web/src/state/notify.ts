// Zero-content browser notifications for Superspace sessions that need Oskar.
//
// PRIVACY INVARIANT (AGENTS.md):
// Notifications NEVER include session titles, prompts, repo names, paths, commands, errors,
// or waitingFor strings — only fixed generic wording so OS lock screens and paired devices
// receive zero session content. Clicking opens the triage queue directly.

import type { SessionSummary } from '../../../shared/types.ts';
import { desktopBridge } from '../desktop.ts';
import { isGloballyActionable } from './sessionTree.ts';

const NOTIFICATION_TAG = 'superspace-needs-you';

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

/** Stable host-derived identity for an actionable session state (distinguishes consecutive prompts). */
function attentionFingerprint(s: SessionSummary): string {
  const kind = s.attention ?? 'none';
  if ((s.pendingCount ?? 0) > 0 || s.pendingVersion) {
    return `${kind}::pending::${s.pendingVersion ?? s.pendingCount ?? 0}`;
  }
  if (kind === 'error' || s.error) return `error::${s.waitingFor ?? 'error'}`;
  if (kind === 'hold' || s.agentNote) return 'hold';
  return kind;
}

export interface NotifyOptions {
  /** Returns true when the triage queue itself is already visible in front of Oskar. */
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
