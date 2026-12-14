// Calm, Apple-quiet Settings modal floating over the Living Surface.
// Opened via the sidebar gear button, Spaces bar / mobile header, or ⌘,.

import { createMemo, createSignal, For, Match, onSettled, Show, Switch } from 'solid-js';
import { PRIMARY_PERMISSION_MODES, type PrimaryPermissionMode } from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { post } from '../api.ts';
import { desktopBridge, type AppIconMode } from '../desktop.ts';
import { invalidateStartOptions, MODE_HINT, MODE_LABEL, startOptions } from '../settings.tsx';
import { defaultPermissionModeStore, saveDefaultPermissionMode } from '../state/permissionPrefs.ts';
import { disablePush, enablePush, getPushStatus, sendTestPush, type PushClientStatus } from '../state/push.ts';
import { fetchTranscribeStatus, type TranscribeStatusClient } from '../VoiceButton.tsx';
import {
  backgroundStore,
  COMPANION_EYE_COLORS,
  eyeColorStore,
  setBackgroundStyle,
  setCompanionEyeColor,
  setTheme,
  themeStore,
  type BackgroundStyle,
  type ThemePreference,
} from '../theme.ts';
import { LayersIcon, MonitorIcon, MoonIcon, SparklesIcon, SunIcon, XIcon } from './icons.tsx';
import { encodeQrMatrix, qrSvgPath } from './qrSvg.ts';
import { AccountsSection } from './AccountsSection.tsx';
import { WorktreesSection } from './WorktreesSection.tsx';

interface ActivePairTicket {
  id: string;
  displayCode: string;
  url: string;
  tailnetUrl?: string;
  remoteReachable: boolean;
  expiresAt: number;
}

export interface SettingsModalProps {
  connected: boolean;
  device?: string;
  onClose: () => void;
}

const THEME_OPTIONS: { id: ThemePreference; label: string; hint: string }[] = [
  { id: 'dark', label: 'Dark', hint: 'Volumetric obsidian' },
  { id: 'light', label: 'Light', hint: 'Studio daylight' },
  { id: 'system', label: 'System', hint: 'Match macOS / iOS' },
];

const APP_ICON_OPTIONS: { id: AppIconMode; label: string; hint: string }[] = [
  { id: 'system', label: 'System', hint: 'Match macOS' },
  { id: 'dark', label: 'Dark', hint: 'Obsidian glass' },
  { id: 'light', label: 'Light', hint: 'Porcelain glass' },
];

const BACKGROUND_OPTIONS: { id: BackgroundStyle; label: string; hint: string }[] = [
  { id: 'contours', label: 'Contours', hint: '3D sculpted relief' },
  { id: 'depth', label: 'Depth', hint: '3D shafts & bokeh' },
  { id: 'quiet', label: 'Quiet', hint: 'Soft silk aurora' },
  { id: 'solid', label: 'Solid', hint: 'Static calm canvas' },
];

const MODE_SHORT_HINT: Record<PrimaryPermissionMode, string> = {
  super: 'Full access, no prompts',
  auto: 'Workspace auto-approve',
  default: 'Ask before actions',
  plan: 'Read-only planning',
};

const SHORTCUTS: [string, string][] = [
  ['⌘K', 'Search & commands'],
  ['⌘N', 'New agent thread'],
  ['⌘⇧M', 'Cycle permission mode'],
  ['⌘B', 'Toggle sidebar'],
  ['⌘\\', 'Toggle Git Changes'],
  ['⌘,', 'Settings'],
];

export function SettingsModal(props: SettingsModalProps) {
  const activeTheme = fromStore(themeStore);
  const activeBg = fromStore(backgroundStore);
  const activeEyeColor = fromStore(eyeColorStore);
  const activeDefaultMode = fromStore(defaultPermissionModeStore);
  const bridge = desktopBridge();
  const hasAppIconPicker = Boolean(bridge?.getAppIconMode && bridge?.setAppIconMode);
  const [appIconMode, setAppIconMode] = createSignal<AppIconMode>('system');
  const [modeBusy, setModeBusy] = createSignal(false);
  const [modeError, setModeError] = createSignal<string>();
  const [voiceStatus, setVoiceStatus] = createSignal<TranscribeStatusClient | undefined>(undefined);
  const [pushStatus, setPushStatus] = createSignal<PushClientStatus | undefined>(undefined);
  const [pushBusy, setPushBusy] = createSignal(false);
  const [pushNote, setPushNote] = createSignal<string | undefined>(undefined);
  const [pushError, setPushError] = createSignal<string | undefined>(undefined);
  const [pairTicket, setPairTicket] = createSignal<ActivePairTicket | undefined>(undefined);
  const [pairBusy, setPairBusy] = createSignal(false);
  const [pairError, setPairError] = createSignal<string | undefined>(undefined);
  const [pairCopied, setPairCopied] = createSignal(false);
  const [pairSecLeft, setPairSecLeft] = createSignal(0);
  let pairTimer: ReturnType<typeof setInterval> | undefined;
  let pairCopyTimer: ReturnType<typeof setTimeout> | undefined;
  let pairDisposed = false;
  let pairReqGen = 0;

  const qrSvg = createMemo(() => {
    const tk = pairTicket();
    if (!tk || !tk.remoteReachable) return undefined;
    try {
      return qrSvgPath(encodeQrMatrix(tk.url));
    } catch {
      return undefined;
    }
  });

  const stopPairTimers = () => {
    if (pairTimer !== undefined) {
      clearInterval(pairTimer);
      pairTimer = undefined;
    }
    if (pairCopyTimer !== undefined) {
      clearTimeout(pairCopyTimer);
      pairCopyTimer = undefined;
    }
  };

  const cancelPairing = (notifyServer = true) => {
    pairReqGen++;
    const cur = pairTicket();
    stopPairTimers();
    if (!pairDisposed) {
      setPairTicket(undefined);
      setPairSecLeft(0);
      setPairCopied(false);
      setPairError(undefined);
      setPairBusy(false);
    }
    if (notifyServer && cur) {
      void post('/api/pair/cancel', { id: cur.id }).catch(() => {});
    }
  };

  const startPairing = async () => {
    if (pairBusy() || pairDisposed) return;
    const prevId = pairTicket()?.id;
    const gen = ++pairReqGen;
    setPairBusy(true);
    setPairTicket(undefined);
    setPairSecLeft(0);
    setPairError(undefined);
    setPairCopied(false);
    stopPairTimers();
    try {
      const res = await post<ActivePairTicket>('/api/pair/create', prevId ? { replaceId: prevId } : {});
      if (pairDisposed || gen !== pairReqGen) {
        // Modal closed or superseded while create was in flight — cancel the newly minted ticket immediately.
        void post('/api/pair/cancel', { id: res.id }).catch(() => {});
        return;
      }
      setPairTicket(res);
      const tick = () => {
        if (pairDisposed || gen !== pairReqGen) {
          stopPairTimers();
          return;
        }
        const left = Math.max(0, Math.ceil((res.expiresAt - Date.now()) / 1000));
        setPairSecLeft(left);
        if (left === 0 && pairTimer !== undefined) {
          clearInterval(pairTimer);
          pairTimer = undefined;
        }
      };
      tick();
      pairTimer = setInterval(tick, 500);
    } catch (err) {
      if (!pairDisposed && gen === pairReqGen) {
        setPairError(err instanceof Error ? err.message : 'Could not create pairing code');
      }
    } finally {
      if (!pairDisposed && gen === pairReqGen) {
        setPairBusy(false);
      }
    }
  };

  const copyPairLink = () => {
    const url = pairTicket()?.url;
    if (!url) return;
    void navigator.clipboard?.writeText(url).catch(() => {});
    setPairCopied(true);
    if (pairCopyTimer !== undefined) clearTimeout(pairCopyTimer);
    pairCopyTimer = setTimeout(() => {
      pairCopyTimer = undefined;
      setPairCopied(false);
    }, 1500);
  };

  onSettled(() => {
    void startOptions(true).catch(() => {});
    void fetchTranscribeStatus(true).then((s) => setVoiceStatus(s));
    void getPushStatus().then((s) => setPushStatus(s));
    if (bridge?.getAppIconMode) {
      void bridge
        .getAppIconMode()
        .then((mode) => {
          if (!pairDisposed && (mode === 'system' || mode === 'dark' || mode === 'light')) {
            setAppIconMode(mode);
          }
        })
        .catch(() => {});
    }
    return () => {
      pairDisposed = true;
      cancelPairing(true);
    };
  });

  const pickAppIcon = async (mode: AppIconMode) => {
    setAppIconMode(mode);
    if (!bridge?.setAppIconMode) return;
    try {
      const saved = await bridge.setAppIconMode(mode);
      if (saved === 'system' || saved === 'dark' || saved === 'light') {
        setAppIconMode(saved);
      }
    } catch {
      // Ignore transient IPC error if window is closing.
    }
  };

  const handleTogglePush = async () => {
    if (pushBusy()) return;
    setPushBusy(true);
    setPushError(undefined);
    setPushNote(undefined);
    try {
      const next = pushStatus()?.subscribed ? await disablePush() : await enablePush();
      setPushStatus(next);
      if (next.subscribed) setPushNote('Enabled on this device');
    } catch (err) {
      setPushError(err instanceof Error ? err.message : 'Could not update push notifications');
    } finally {
      setPushBusy(false);
    }
  };

  const handleTestPush = async () => {
    if (pushBusy()) return;
    setPushBusy(true);
    setPushError(undefined);
    setPushNote(undefined);
    try {
      const res = await sendTestPush();
      setPushNote(res.sent > 0 ? 'Test ping sent' : 'Could not reach push service');
    } catch (err) {
      setPushError(err instanceof Error ? err.message : 'Failed to send test ping');
    } finally {
      setPushBusy(false);
    }
  };

  const pickDefaultMode = async (m: PrimaryPermissionMode) => {
    if (modeBusy() || activeDefaultMode() === m) return;
    setModeBusy(true);
    setModeError(undefined);
    try {
      await saveDefaultPermissionMode(m);
      invalidateStartOptions();
    } catch (err) {
      setModeError((err as Error).message || 'Could not update default mode');
    } finally {
      setModeBusy(false);
    }
  };

  return (
    <div
      class="settings-backdrop"
      onPointerDown={(e) => {
        if (e.target === e.currentTarget) props.onClose();
      }}
    >
      <div
        class="settings-modal"
        role="dialog"
        aria-modal="true"
        aria-labelledby="settings-modal-title"
      >
        <header class="settings-head">
          <div class="settings-head-left">
            <h2 id="settings-modal-title" class="settings-title">
              Settings
            </h2>
          </div>
          <button
            type="button"
            class="wb-icon-btn"
            title="Close settings (Esc)"
            aria-label="Close settings"
            onClick={() => props.onClose()}
          >
            <XIcon size={15} />
          </button>
        </header>

        <div class="settings-body">
          <section class="settings-section" aria-labelledby="settings-appearance-label">
            <div class="settings-section-head">
              <span id="settings-appearance-label" class="settings-section-title">
                Appearance
              </span>
              <span class="settings-section-note">Saved per browser</span>
            </div>

            <div class="settings-theme-grid" role="radiogroup" aria-label="Appearance">
              <For each={THEME_OPTIONS}>
                {(opt) => (
                  <button
                    type="button"
                    role="radio"
                    aria-checked={activeTheme() === opt.id ? 'true' : 'false'}
                    class={['settings-theme-card', { active: activeTheme() === opt.id }]}
                    onClick={() => setTheme(opt.id)}
                  >
                    <div class={['settings-theme-swatch', `swatch-${opt.id}`]} aria-hidden="true">
                      <div class="swatch-rail">
                        <span class="swatch-pill active" />
                        <span class="swatch-pill" />
                        <span class="swatch-pill short" />
                      </div>
                      <div class="swatch-stage">
                        <span class="swatch-line wide" />
                        <span class="swatch-line" />
                        <span class="swatch-composer" />
                      </div>
                    </div>
                    <div class="settings-theme-meta">
                      <span class="settings-theme-name">
                        <Switch fallback={<MonitorIcon size={13} />}>
                          <Match when={opt.id === 'dark'}>
                            <MoonIcon size={13} />
                          </Match>
                          <Match when={opt.id === 'light'}>
                            <SunIcon size={13} />
                          </Match>
                        </Switch>
                        <span>{opt.label}</span>
                      </span>
                      <span class="settings-theme-hint">{opt.hint}</span>
                    </div>
                  </button>
                )}
              </For>
            </div>
          </section>

          <section class="settings-section" aria-labelledby="settings-eye-color-label">
            <div class="settings-section-head">
              <span id="settings-eye-color-label" class="settings-section-title">
                Companion eyes
              </span>
              <span class="settings-eye-color-value">
                {COMPANION_EYE_COLORS.find((c) => c.id === activeEyeColor())?.label ?? 'Glacier'}
              </span>
            </div>

            <div class="settings-eye-color-row" role="radiogroup" aria-label="Companion eye color">
              <For each={COMPANION_EYE_COLORS}>
                {(opt, idx) => (
                  <button
                    type="button"
                    role="radio"
                    aria-checked={activeEyeColor() === opt.id ? 'true' : 'false'}
                    tabindex={activeEyeColor() === opt.id ? 0 : -1}
                    aria-label={opt.label}
                    title={opt.label}
                    class={['settings-eye-swatch', { active: activeEyeColor() === opt.id }]}
                    style={{ '--eye-swatch': opt.swatch }}
                    onClick={() => setCompanionEyeColor(opt.id)}
                    onKeyDown={(e) => {
                      const len = COMPANION_EYE_COLORS.length;
                      let nextIdx = -1;
                      if (e.key === 'ArrowRight' || e.key === 'ArrowDown') nextIdx = (idx() + 1) % len;
                      else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') nextIdx = (idx() - 1 + len) % len;
                      else if (e.key === 'Home') nextIdx = 0;
                      else if (e.key === 'End') nextIdx = len - 1;
                      if (nextIdx < 0) return;
                      e.preventDefault();
                      const nextOpt = COMPANION_EYE_COLORS[nextIdx];
                      if (!nextOpt) return;
                      setCompanionEyeColor(nextOpt.id);
                      const group = e.currentTarget.parentElement;
                      const radios = group?.querySelectorAll<HTMLButtonElement>('[role="radio"]');
                      radios?.[nextIdx]?.focus();
                    }}
                  >
                    <span class="settings-eye-swatch-dot" aria-hidden="true" />
                    <span class="settings-eye-swatch-label">{opt.label}</span>
                  </button>
                )}
              </For>
            </div>
          </section>

          <Show when={hasAppIconPicker}>
            <section class="settings-section" aria-labelledby="settings-app-icon-label">
              <div class="settings-section-head">
                <span id="settings-app-icon-label" class="settings-section-title">
                  App icon
                </span>
                <span class="settings-section-note">Saved on this Mac</span>
              </div>

              <div class="settings-theme-grid" role="radiogroup" aria-label="App icon">
                <For each={APP_ICON_OPTIONS}>
                  {(opt) => (
                    <button
                      type="button"
                      role="radio"
                      aria-checked={appIconMode() === opt.id ? 'true' : 'false'}
                      class={['settings-theme-card', { active: appIconMode() === opt.id }]}
                      onClick={() => void pickAppIcon(opt.id)}
                    >
                      <div class={['settings-theme-swatch', 'settings-icon-swatch', `swatch-icon-${opt.id}`]} aria-hidden="true">
                        <Show
                          when={opt.id === 'system'}
                          fallback={
                            <img
                              class="settings-app-icon-img"
                              src={opt.id === 'dark' ? '/icon-dark.png' : '/icon-light.png'}
                              alt=""
                            />
                          }
                        >
                          <div class="settings-app-icon-split">
                            <img class="settings-app-icon-img split-dark" src="/icon-dark.png" alt="" />
                            <img class="settings-app-icon-img split-light" src="/icon-light.png" alt="" />
                          </div>
                        </Show>
                      </div>
                      <div class="settings-theme-meta">
                        <span class="settings-theme-name">
                          <Switch fallback={<MonitorIcon size={13} />}>
                            <Match when={opt.id === 'dark'}>
                              <MoonIcon size={13} />
                            </Match>
                            <Match when={opt.id === 'light'}>
                              <SunIcon size={13} />
                            </Match>
                          </Switch>
                          <span>{opt.label}</span>
                        </span>
                        <span class="settings-theme-hint">{opt.hint}</span>
                      </div>
                    </button>
                  )}
                </For>
              </div>
            </section>
          </Show>

          <section class="settings-section" aria-labelledby="settings-background-label">
            <div class="settings-section-head">
              <span id="settings-background-label" class="settings-section-title">
                Background
              </span>
              <span class="settings-section-note">Saved per browser</span>
            </div>

            <div class="settings-bg-grid" role="radiogroup" aria-label="Background">
              <For each={BACKGROUND_OPTIONS}>
                {(opt) => (
                  <button
                    type="button"
                    role="radio"
                    aria-checked={activeBg() === opt.id ? 'true' : 'false'}
                    class={['settings-theme-card', { active: activeBg() === opt.id }]}
                    onClick={() => setBackgroundStyle(opt.id)}
                  >
                    <div class={['settings-theme-swatch', 'settings-bg-swatch', `swatch-bg-${opt.id}`]} aria-hidden="true">
                      <span class="swatch-bg-blur-pill" />
                    </div>
                    <div class="settings-theme-meta">
                      <span class="settings-theme-name">
                        <Switch fallback={<SparklesIcon size={13} />}>
                          <Match when={opt.id === 'contours' || opt.id === 'depth'}>
                            <LayersIcon size={13} />
                          </Match>
                          <Match when={opt.id === 'solid'}>
                            <MoonIcon size={13} />
                          </Match>
                        </Switch>
                        <span>{opt.label}</span>
                      </span>
                      <span class="settings-theme-hint">{opt.hint}</span>
                    </div>
                  </button>
                )}
              </For>
            </div>
          </section>

          <section class="settings-section" aria-labelledby="settings-default-mode-label">
            <div class="settings-section-head">
              <span id="settings-default-mode-label" class="settings-section-title">
                Default Permission Mode
              </span>
              <span class="settings-section-note">New threads · synced across devices</span>
            </div>

            <div class="settings-mode-grid" role="radiogroup" aria-label="Default permission mode">
              <For each={PRIMARY_PERMISSION_MODES}>
                {(m) => (
                  <button
                    type="button"
                    role="radio"
                    disabled={modeBusy()}
                    aria-checked={activeDefaultMode() === m ? 'true' : 'false'}
                    title={MODE_HINT[m]}
                    class={['settings-mode-card', { active: activeDefaultMode() === m, 'is-super': m === 'super' }]}
                    onClick={() => void pickDefaultMode(m)}
                  >
                    <span class="settings-mode-name">
                      <Show when={m === 'super'}>
                        <span class="settings-super-dot" aria-hidden="true" />
                      </Show>
                      <span>{MODE_LABEL[m]}</span>
                    </span>
                    <span class="settings-mode-hint">{MODE_SHORT_HINT[m]}</span>
                  </button>
                )}
              </For>
            </div>
            <p class="settings-mode-footnote">
              Host secrets, pairing keys, and LaunchAgents stay kernel-protected in every mode. Second-opinion audits always stay read-only.
            </p>
            <Show when={modeError()}>
              <div class="card-error">{modeError()}</div>
            </Show>
          </section>

          <section class="settings-section settings-section-subtle">
            <div class="settings-section-head">
              <span class="settings-section-title">Voice & Notifications</span>
              <span class="settings-section-note">Local-first · zero content leaked</span>
            </div>
            <div class="settings-row">
              <span class="settings-row-label">Voice Dictation</span>
              <span class="settings-row-val">
                <span class={['wb-conn-dot', { off: !voiceStatus()?.available }]} />
                <span>
                  {voiceStatus()?.available
                    ? `Local Metal Whisper (${voiceStatus()!.model})`
                    : 'Not configured (local-only)'}
                </span>
              </span>
            </div>
            <div class="settings-row" style={{ 'margin-top': '10px' }}>
              <span class="settings-row-label">Push Notifications</span>
              <span class="settings-row-val">
                <Show when={pushStatus()?.subscribed}>
                  <button
                    type="button"
                    class="settings-inline-btn"
                    disabled={pushBusy()}
                    onClick={() => void handleTestPush()}
                  >
                    Send test
                  </button>
                </Show>
                <button
                  type="button"
                  class={['settings-inline-btn', { primary: !pushStatus()?.subscribed }]}
                  disabled={pushBusy() || (pushStatus() !== undefined && !pushStatus()!.supported)}
                  onClick={() => void handleTogglePush()}
                >
                  {pushBusy()
                    ? 'Working…'
                    : pushStatus()?.subscribed
                      ? 'Disable'
                      : pushStatus()?.iosNeedsHomeScreen
                        ? 'Add to Home Screen'
                        : 'Enable'}
                </button>
              </span>
            </div>
            <p class="settings-mode-footnote">
              Push alerts carry zero session text — only that an agent needs your input. On iPhone, add Superspace to Home Screen in Safari first.
            </p>
            <Show when={pushNote()}>
              {(n) => <div class="settings-inline-note">{n()}</div>}
            </Show>
            <Show when={pushError()}>
              {(e) => <div class="card-error">{e()}</div>}
            </Show>
          </section>

          <section class="settings-section settings-section-subtle">
            <div class="settings-row">
              <span class="settings-row-label">Connection</span>
              <span class="settings-row-val">
                <span class={['wb-conn-dot', { off: !props.connected }]} />
                <span>{props.connected ? (props.device ?? 'Local') : 'Reconnecting…'}</span>
              </span>
            </div>
            <div class="settings-row" style={{ 'margin-top': '10px' }}>
              <span class="settings-row-label">Pair a device</span>
              <span class="settings-row-val">
                <Show
                  when={!pairTicket()}
                  fallback={
                    <button type="button" class="settings-inline-btn" onClick={() => cancelPairing(true)}>
                      Close
                    </button>
                  }
                >
                  <button
                    type="button"
                    class="settings-inline-btn primary"
                    disabled={pairBusy()}
                    onClick={() => void startPairing()}
                  >
                    {pairBusy() ? 'Generating…' : 'Show QR & code'}
                  </button>
                </Show>
              </span>
            </div>
            <Show when={pairTicket()}>
              {(tk) => (
                <div class="settings-pair-card">
                  <Show when={pairSecLeft() > 0 ? qrSvg() : undefined}>
                    {(qr) => (
                      <div class="settings-qr-frame" aria-label="Device pairing QR code">
                        <svg
                          viewBox={`0 0 ${qr().viewBoxSize} ${qr().viewBoxSize}`}
                          width="176"
                          height="176"
                          shape-rendering="crispEdges"
                          role="img"
                          aria-label="Scan with your iPhone camera to pair Superspace"
                        >
                          <rect width={qr().viewBoxSize} height={qr().viewBoxSize} fill="#ffffff" />
                          <path d={qr().path} fill="#09090b" />
                        </svg>
                      </div>
                    )}
                  </Show>
                  <div class="settings-pair-meta">
                    <Show
                      when={pairSecLeft() > 0}
                      fallback={
                        <div class="settings-pair-expired">
                          <span>Code expired</span>
                          <button type="button" class="settings-inline-btn primary" onClick={() => void startPairing()}>
                            New code
                          </button>
                        </div>
                      }
                    >
                      <div class="settings-pair-code" aria-label="6-digit pairing code">
                        {tk().displayCode}
                      </div>
                      <div class="settings-pair-hint">
                        {tk().remoteReachable
                          ? `Scan with iPhone Camera or type the 6 digits · single-use · expires in ${pairSecLeft()}s`
                          : `Tailscale Serve isn’t active on this host (phone QR unavailable). Use the 6-digit code or Copy link on this Mac · single-use · expires in ${pairSecLeft()}s`}
                      </div>
                      <div class="settings-pair-actions">
                        <button type="button" class="settings-inline-btn" onClick={copyPairLink}>
                          {pairCopied() ? 'Copied' : 'Copy link'}
                        </button>
                        <button type="button" class="settings-inline-btn" onClick={() => void startPairing()}>
                          New code
                        </button>
                      </div>
                    </Show>
                  </div>
                </div>
              )}
            </Show>
            <Show when={pairError()}>
              {(e) => <div class="card-error">{e()}</div>}
            </Show>
          </section>

          <AccountsSection />

          <WorktreesSection />

          <section class="settings-section settings-section-subtle">
            <div class="settings-section-head">
              <span class="settings-section-title">Shortcuts</span>
            </div>
            <div class="settings-shortcuts">
              <For each={SHORTCUTS}>
                {(item) => (
                  <div class="settings-shortcut">
                    <span class="settings-shortcut-desc">{item[1]}</span>
                    <kbd class="kbd">{item[0]}</kbd>
                  </div>
                )}
              </For>
            </div>
          </section>
        </div>
      </div>
    </div>
  );
}
