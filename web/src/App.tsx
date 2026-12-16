import { createEffect, createMemo, createSignal, onSettled } from 'solid-js';
import { desktopBridge } from './desktop.ts';
import { plainTitle } from './format.ts';
import { fromStore } from './adapter.ts';
import { followSessions, sessions as sessionsState } from './state/sessions.ts';
import { CONSTRUCT, IMPORT, TRIAGE, route, select } from './state/route.ts';
import { goalWatcher, watcher } from './state/notify.ts';
import { flowStore, openFlow } from './state/flow.ts';
import { goalsStore } from './state/goals.ts';
import { openTriage, triageStore } from './state/triage.ts';
import { isGloballyActionable } from './state/sessionTree.ts';
import { startOutboxes } from './state/outbox.ts';
import { Construct } from './construct/Construct.tsx';

export { StatusDot } from './StatusDot.tsx';

/** The shell: the session list, notifications and the tab title, around the Living Surface. */
export function App() {
  onSettled(followSessions);
  // Messages waiting to send keep going whichever thread is open.
  onSettled(startOutboxes);
  const feed = fromStore(sessionsState);
  const selected = fromStore(route);
  // Relative times refresh every 30 s.
  const [now, setNow] = createSignal(Date.now());
  onSettled(() => {
    const t = setInterval(() => setNow(Date.now()), 30_000);
    return () => clearInterval(t);
  });

  // The Tailscale device and host owner name reported by /api/whoami.
  const [device, setDevice] = createSignal<string>();
  const [owner, setOwner] = createSignal<string>();
  onSettled(() => {
    fetch('/api/whoami')
      .then((r) => r.json())
      .then((w) => {
        setDevice(w.device);
        if (typeof w.owner === 'string' && w.owner) setOwner(w.owner);
      }, () => {});
  });

  const sessions = createMemo(() => feed().sessions);
  const selectedSessionId = createMemo(() => {
    const r = selected();
    return r && r !== CONSTRUCT && r !== IMPORT && r !== TRIAGE ? r : undefined;
  });
  const [activeVisibleSessionId, setActiveVisibleSessionId] = createSignal<string | undefined>(undefined);
  const visibleSessionId = createMemo(() => activeVisibleSessionId() ?? selectedSessionId());
  const importOpen = createMemo(() => selected() === IMPORT);

  const triageState = fromStore(triageStore);
  // Directional `#/triage` sync:
  // 1. Navigating to `#/triage` opens triage (tracks ONLY the hash, never `triageState().open`,
  //    so clicking Back can never immediately re-trigger opening!).
  createEffect(
    () => selected() === TRIAGE,
    (isTriageHash) => {
      if (isTriageHash && !triageStore.get().open) {
        openTriage(sessionsState.get().sessions ?? []);
      }
    },
  );
  // 2. Closing triage clears `#/triage` cleanly back to the Living Surface.
  createEffect(
    () => triageState().open,
    (isOpen) => {
      if (!isOpen && route.get() === TRIAGE) {
        select(CONSTRUCT);
      }
    },
    { defer: true },
  );

  // Actionable sessions needing Oskar (global, matching rail & triage queue).
  const needsYou = createMemo(() => (sessions() ?? []).filter((s) => isGloballyActionable(s)));
  const goalsFeed = fromStore(goalsStore);
  const notify = watcher(
    () => openTriage(sessionsState.get().sessions ?? []),
    { isTriageOpen: () => triageStore.get().open || flowStore.get().open },
  );
  const notifyGoal = goalWatcher(
    () => openFlow('focus'),
    { isTriageOpen: () => triageStore.get().open || flowStore.get().open },
  );
  createEffect(
    () => sessions(),
    (list) => list && notify(list, visibleSessionId() ?? ''),
  );
  createEffect(
    () => goalsFeed(),
    (g) => notifyGoal(g.bySession, visibleSessionId() ?? '', { hydrated: g.hydrated, seededKeys: g.hydratedFingerprints }),
  );
  const current = createMemo(() => sessions()?.find((s) => s.id === visibleSessionId()));
  createEffect(
    () => [current()?.title, needsYou().length] as const,
    ([title, waiting]) => {
      document.title = `${waiting ? `(${waiting}) ` : ''}${title ? `${plainTitle(title)} · Superspace` : 'Superspace'}`;
      desktopBridge()?.setAttentionCount(waiting);
    },
  );

  onSettled(() => {
    const desktop = desktopBridge();
    if (!desktop) return;
    return desktop.onFocusTarget(({ sessionId }) => {
      if (sessionId) {
        select(sessionId);
      } else {
        openTriage(sessionsState.get().sessions ?? []);
      }
    });
  });

  return (
    <Construct
      sessions={sessions()}
      now={now()}
      connected={feed().connected}
      snapshotSeq={feed().snapshotSeq}
      device={device()}
      owner={owner()}
      selectedSessionId={selectedSessionId()}
      onActiveSessionChange={setActiveVisibleSessionId}
      importOpen={importOpen()}
      onCloseImport={() => select(CONSTRUCT)}
    />
  );
}
