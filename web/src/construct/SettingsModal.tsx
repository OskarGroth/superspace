// Apple/Linear-grade 2-Tier Searchable Settings modal floating over the Living Surface.
// Opened via the sidebar gear button, Spaces bar / mobile header, or ⌘,.

import { createEffect, createMemo, createSignal, For, Match, onSettled, Show, Switch } from 'solid-js';
import {
  PRIMARY_PERMISSION_MODES,
  type PresenceEmote,
  type PrimaryPermissionMode,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { post } from '../api.ts';
import { desktopBridge, type AppIconMode } from '../desktop.ts';
import { LivingOrb } from '../LivingOrb.tsx';
import { invalidateStartOptions, MODE_HINT, MODE_LABEL, startOptions } from '../settings.tsx';
import { defaultPermissionModeStore, saveDefaultPermissionMode } from '../state/permissionPrefs.ts';
import { disablePush, enablePush, getPushStatus, sendTestPush, type PushClientStatus } from '../state/push.ts';
import {
  filterSettings,
  groupSettingsByCategory,
  SETTINGS_CATEGORIES,
  type SettingsCategoryId,
  type SettingsItemId,
} from '../state/settingsSearch.ts';
import { fetchTranscribeStatus, type TranscribeStatusClient } from '../VoiceButton.tsx';
import {
  applyCompanionPreset,
  backgroundStore,
  COMPANION_EXPRESSIVITY_LEVELS,
  COMPANION_EYE_COLORS,
  COMPANION_IDLE_STYLES,
  COMPANION_PRESETS,
  COMPANION_VESSEL_FINISHES,
  expressivityStore,
  eyeColorStore,
  matchingCompanionPreset,
  orbIdleStyleStore,
  setBackgroundStyle,
  setCompanionExpressivity,
  setCompanionEyeColor,
  setCompanionVesselFinish,
  setOrbIdleStyle,
  setTheme,
  themeStore,
  vesselFinishStore,
  type BackgroundStyle,
  type ThemePreference,
} from '../theme.ts';
import {
  BellIcon,
  GlobeIcon,
  LayersIcon,
  MonitorIcon,
  MoonIcon,
  SearchIcon,
  SettingsIcon,
  SparklesIcon,
  SunIcon,
  UserIcon,
  XIcon,
} from './icons.tsx';
import { encodeQrMatrix, qrSvgPath } from './qrSvg.ts';
import { AccountsSection } from './AccountsSection.tsx';
import { WorktreesSection } from './WorktreesSection.tsx';
import './settingsModal.css';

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

const THEME_OPTIONS: readonly { id: ThemePreference; label: string; hint: string }[] = [
  { id: 'dark', label: 'Dark', hint: 'Obsidian' },
  { id: 'light', label: 'Light', hint: 'Light Opal' },
  { id: 'system', label: 'System', hint: 'Match OS' },
];

const APP_ICON_OPTIONS: readonly { id: AppIconMode; label: string; hint: string }[] = [
  { id: 'system', label: 'System', hint: 'Match macOS' },
  { id: 'dark', label: 'Dark', hint: 'Obsidian glass' },
  { id: 'light', label: 'Light', hint: 'Porcelain glass' },
];

const BACKGROUND_OPTIONS: readonly { id: BackgroundStyle; label: string; hint: string }[] = [
  { id: 'contours', label: 'Contours', hint: '3D sculpted relief' },
  { id: 'depth', label: 'Depth', hint: '3D shafts & bokeh' },
  { id: 'quiet', label: 'Quiet', hint: 'Soft silk aurora' },
  { id: 'solid', label: 'Solid', hint: 'Static calm canvas' },
];

const PREVIEW_EMOTES: readonly { id: PresenceEmote; label: string }[] = [
  { id: 'curious', label: 'Curious' },
  { id: 'happy', label: 'Happy' },
  { id: 'proud', label: 'Proud' },
  { id: 'thinking', label: 'Thinking' },
];

const SHORTCUTS: readonly [string, string][] = [
  ['⌘K', 'Search & commands'],
  ['⌘N', 'New agent thread'],
  ['⌘⇧M', 'Cycle permission mode'],
  ['⌘B', 'Toggle sidebar'],
  ['⌘\\', 'Toggle Git Changes'],
  ['⌘,', 'Open settings'],
  ['⌘F', 'Search inside settings'],
];

function CategoryIcon(props: { id: SettingsCategoryId }) {
  return (
    <Switch fallback={<SettingsIcon size={14} class="smodal-rail-icon" />}>
      <Match when={props.id === 'appearance'}>
        <SunIcon size={14} class="smodal-rail-icon" />
      </Match>
      <Match when={props.id === 'companion'}>
        <SparklesIcon size={14} class="smodal-rail-icon" />
      </Match>
      <Match when={props.id === 'voice'}>
        <BellIcon size={14} class="smodal-rail-icon" />
      </Match>
      <Match when={props.id === 'workspaces'}>
        <UserIcon size={14} class="smodal-rail-icon" />
      </Match>
      <Match when={props.id === 'remote'}>
        <GlobeIcon size={14} class="smodal-rail-icon" />
      </Match>
    </Switch>
  );
}

export function SettingsModal(props: SettingsModalProps) {
  const activeTheme = fromStore(themeStore);
  const activeBg = fromStore(backgroundStore);
  const activeEyeColor = fromStore(eyeColorStore);
  const activeVesselFinish = fromStore(vesselFinishStore);
  const activeExpressivity = fromStore(expressivityStore);
  const activeIdleStyle = fromStore(orbIdleStyleStore);
  const activeDefaultMode = fromStore(defaultPermissionModeStore);

  const bridge = desktopBridge();
  const hasAppIconPicker = Boolean(bridge?.getAppIconMode && bridge?.setAppIconMode);

  const [activeCategory, setActiveCategory] = createSignal<SettingsCategoryId>('general');
  const [searchQuery, setSearchQuery] = createSignal('');
  const [previewEmote, setPreviewEmote] = createSignal<PresenceEmote>('curious');
  const [previewOverrideEyes, setPreviewOverrideEyes] = createSignal(false);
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
  const [confirmingSuper, setConfirmingSuper] = createSignal(false);

  let dialogRef: HTMLDivElement | undefined;
  let searchInputRef: HTMLInputElement | undefined;
  let pairTimer: ReturnType<typeof setInterval> | undefined;
  let pairCopyTimer: ReturnType<typeof setTimeout> | undefined;
  let pairDisposed = false;
  let pairReqGen = 0;
  let pushReqGen = 0;

  const focusableInDialog = (): HTMLElement[] => {
    if (!dialogRef) return [];
    const nodes = dialogRef.querySelectorAll<HTMLElement>(
      'a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])',
    );
    return Array.from(nodes).filter((el) => el.offsetParent !== null && el.tabIndex >= 0);
  };

  const handleRadioGroupKeyDown = <T extends string>(
    e: KeyboardEvent,
    items: readonly T[],
    current: T,
    onSelect: (next: T) => void,
  ) => {
    let delta = 0;
    if (e.key === 'ArrowRight' || e.key === 'ArrowDown') delta = 1;
    else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') delta = -1;
    else if (e.key === 'Home') delta = -items.length;
    else if (e.key === 'End') delta = items.length;
    else return;
    e.preventDefault();
    const curIdx = Math.max(0, items.indexOf(current));
    const nextIdx =
      e.key === 'Home'
        ? 0
        : e.key === 'End'
          ? items.length - 1
          : (curIdx + delta + items.length) % items.length;
    const nextVal = items[nextIdx];
    if (nextVal === undefined) return;
    onSelect(nextVal);
    const group = (e.currentTarget as HTMLElement | null)?.closest('[role="radiogroup"]');
    const radios = group?.querySelectorAll<HTMLElement>('[role="radio"]');
    radios?.[nextIdx]?.focus();
  };

  const searchResult = createMemo(() =>
    filterSettings(searchQuery(), { hasAppIconPicker }),
  );

  const groupedSearchResults = createMemo(() =>
    groupSettingsByCategory(searchResult().matchingItems),
  );

  const activeCategoryMeta = createMemo(
    () => SETTINGS_CATEGORIES.find((c) => c.id === activeCategory()) ?? SETTINGS_CATEGORIES[0]!,
  );

  const activeEyeLabel = createMemo(
    () => COMPANION_EYE_COLORS.find((c) => c.id === activeEyeColor())?.label ?? 'Glacier',
  );

  const activeVesselLabel = createMemo(
    () => COMPANION_VESSEL_FINISHES.find((f) => f.id === activeVesselFinish())?.label ?? 'Obsidian',
  );

  const activeExpressivityLabel = createMemo(
    () => COMPANION_EXPRESSIVITY_LEVELS.find((e) => e.id === activeExpressivity())?.label ?? 'Balanced',
  );

  const activeIdleStyleMeta = createMemo(
    () => COMPANION_IDLE_STYLES.find((s) => s.id === activeIdleStyle()) ?? COMPANION_IDLE_STYLES[0]!,
  );

  const activePreset = createMemo(() =>
    matchingCompanionPreset(activeVesselFinish(), activeIdleStyle(), activeExpressivity()),
  );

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

  const pairingSurfaceVisible = createMemo(() => {
    const res = searchResult();
    if (res.isSearching) {
      return res.matchingItems.some((item) => item.id === 'pair-device');
    }
    return activeCategory() === 'remote';
  });

  // Cancel any active or in-flight pairing ticket immediately when the pairing surface becomes hidden.
  createEffect(
    () => pairingSurfaceVisible(),
    (visible) => {
      if (!visible && (pairTicket() !== undefined || pairBusy())) {
        cancelPairing(true);
      }
    },
  );

  onSettled(() => {
    const previouslyFocused =
      typeof document !== 'undefined' ? (document.activeElement as HTMLElement | null) : null;
    queueMicrotask(() => {
      if (pairDisposed) return;
      (searchInputRef ?? dialogRef)?.focus();
    });

    void startOptions(true).catch(() => {});
    void fetchTranscribeStatus(true).then((s) => {
      if (!pairDisposed) setVoiceStatus(s);
    });
    const initPushGen = ++pushReqGen;
    void getPushStatus().then((s) => {
      if (!pairDisposed && initPushGen === pushReqGen) setPushStatus(s);
    });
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

    const onWindowKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Tab') {
        const focusables = focusableInDialog();
        if (focusables.length === 0) {
          e.preventDefault();
          dialogRef?.focus();
          return;
        }
        const first = focusables[0]!;
        const last = focusables[focusables.length - 1]!;
        const active = document.activeElement as HTMLElement | null;
        const inside = Boolean(active && dialogRef?.contains(active));
        if (!inside) {
          e.preventDefault();
          (e.shiftKey ? last : first).focus();
          return;
        }
        if (e.shiftKey && active === first) {
          e.preventDefault();
          last.focus();
          return;
        }
        if (!e.shiftKey && active === last) {
          e.preventDefault();
          first.focus();
          return;
        }
      }
      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === 'f') {
        e.preventDefault();
        searchInputRef?.focus();
        searchInputRef?.select();
        return;
      }
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        if (confirmingSuper()) {
          setConfirmingSuper(false);
        } else if (searchQuery().trim().length > 0) {
          setSearchQuery('');
        } else {
          props.onClose();
        }
      }
    };
    window.addEventListener('keydown', onWindowKeyDown, true);

    return () => {
      pairDisposed = true;
      window.removeEventListener('keydown', onWindowKeyDown, true);
      cancelPairing(true);
      if (previouslyFocused && typeof previouslyFocused.focus === 'function') {
        previouslyFocused.focus();
      }
    };
  });

  const pickAppIcon = async (mode: AppIconMode) => {
    setAppIconMode(mode);
    if (!bridge?.setAppIconMode) return;
    try {
      const saved = await bridge.setAppIconMode(mode);
      if (!pairDisposed && (saved === 'system' || saved === 'dark' || saved === 'light')) {
        setAppIconMode(saved);
      }
    } catch {
      // Ignore transient IPC error if window is closing.
    }
  };

  const handleTogglePush = async () => {
    if (pushBusy() || pushStatus() === undefined) return;
    const gen = ++pushReqGen;
    setPushBusy(true);
    setPushError(undefined);
    setPushNote(undefined);
    try {
      const next = pushStatus()?.subscribed ? await disablePush() : await enablePush();
      if (!pairDisposed && gen === pushReqGen) {
        setPushStatus(next);
        if (next.subscribed) setPushNote('Enabled on this device');
      }
    } catch (err) {
      if (!pairDisposed && gen === pushReqGen) {
        setPushError(err instanceof Error ? err.message : 'Could not update push notifications');
      }
    } finally {
      if (!pairDisposed && gen === pushReqGen) setPushBusy(false);
    }
  };

  const handleTestPush = async () => {
    if (pushBusy() || pushStatus() === undefined) return;
    const gen = ++pushReqGen;
    setPushBusy(true);
    setPushError(undefined);
    setPushNote(undefined);
    try {
      const res = await sendTestPush();
      if (!pairDisposed && gen === pushReqGen) {
        setPushNote(res.sent > 0 ? 'Test ping sent' : 'Could not reach push service');
      }
    } catch (err) {
      if (!pairDisposed && gen === pushReqGen) {
        setPushError(err instanceof Error ? err.message : 'Failed to send test ping');
      }
    } finally {
      if (!pairDisposed && gen === pushReqGen) setPushBusy(false);
    }
  };

  const commitDefaultMode = async (m: PrimaryPermissionMode) => {
    if (modeBusy() || activeDefaultMode() === m) return;
    setModeBusy(true);
    setModeError(undefined);
    setConfirmingSuper(false);
    try {
      await saveDefaultPermissionMode(m);
      invalidateStartOptions();
    } catch (err) {
      if (!pairDisposed) {
        setModeError((err as Error).message || 'Could not update default mode');
      }
    } finally {
      if (!pairDisposed) setModeBusy(false);
    }
  };

  const pickDefaultMode = (m: PrimaryPermissionMode) => {
    if (modeBusy()) return;
    if (m === 'super' && activeDefaultMode() !== 'super') {
      // Explicit advance disclosure before persisting cross-device Super default (no prompts).
      setConfirmingSuper(true);
      setModeError(undefined);
      return;
    }
    setConfirmingSuper(false);
    void commitDefaultMode(m);
  };

  const selectCategory = (id: SettingsCategoryId) => {
    setActiveCategory(id);
    if (searchResult().isSearching) {
      setSearchQuery('');
    }
  };

  const renderOrbPreviewStage = () => (
    <div class="smodal-card">
      <div class="smodal-orb-stage">
        <div class="smodal-orb-well" aria-label="Live Companion Orb preview">
          <LivingOrb
            projection={previewOverrideEyes() ? 'eyes' : 'calm'}
            restingIdle={!previewOverrideEyes()}
            emote={previewEmote()}
            size={72}
          />
        </div>
        <div class="smodal-orb-meta">
          <div>
            <div class="smodal-orb-heading">Living Glass Companion</div>
            <div class="smodal-orb-spec">
              {`${activeVesselLabel()} · ${activeIdleStyleMeta().label} · ${activeEyeLabel()} · ${activeExpressivityLabel()}`}
            </div>
          </div>
          <div class="smodal-emote-row" role="radiogroup" aria-label="Preview companion expression">
            <Show when={activeIdleStyle() !== 'eyes'}>
              <button
                type="button"
                role="radio"
                tabindex={!previewOverrideEyes() ? 0 : -1}
                aria-checked={!previewOverrideEyes() ? 'true' : 'false'}
                class={['smodal-emote-chip', { 'is-active': !previewOverrideEyes() }]}
                onClick={() => setPreviewOverrideEyes(false)}
                onKeyDown={(e) => {
                  const items = ['rest', ...PREVIEW_EMOTES.map((x) => x.id)];
                  handleRadioGroupKeyDown(e, items, 'rest', (next) => {
                    if (next === 'rest') {
                      setPreviewOverrideEyes(false);
                    } else {
                      setPreviewEmote(next as PresenceEmote);
                      setPreviewOverrideEyes(true);
                    }
                  });
                }}
              >
                At rest
              </button>
            </Show>
            <For each={PREVIEW_EMOTES}>
              {(em) => {
                const isSelected = () =>
                  (activeIdleStyle() === 'eyes' || previewOverrideEyes()) &&
                  previewEmote() === em.id;
                return (
                  <button
                    type="button"
                    role="radio"
                    tabindex={isSelected() ? 0 : -1}
                    aria-checked={isSelected() ? 'true' : 'false'}
                    class={['smodal-emote-chip', { 'is-active': isSelected() }]}
                    onClick={() => {
                      setPreviewEmote(em.id);
                      if (activeIdleStyle() !== 'eyes') setPreviewOverrideEyes(true);
                    }}
                    onKeyDown={(e) => {
                      if (activeIdleStyle() !== 'eyes') {
                        const items = ['rest', ...PREVIEW_EMOTES.map((x) => x.id)];
                        handleRadioGroupKeyDown(
                          e,
                          items,
                          previewOverrideEyes() ? previewEmote() : 'rest',
                          (next) => {
                            if (next === 'rest') {
                              setPreviewOverrideEyes(false);
                            } else {
                              setPreviewEmote(next as PresenceEmote);
                              setPreviewOverrideEyes(true);
                            }
                          },
                        );
                        return;
                      }
                      handleRadioGroupKeyDown(
                        e,
                        PREVIEW_EMOTES.map((x) => x.id),
                        previewEmote(),
                        (next) => setPreviewEmote(next),
                      );
                    }}
                  >
                    {em.label}
                  </button>
                );
              }}
            </For>
          </div>
        </div>
      </div>
    </div>
  );

  const renderSettingItem = (id: SettingsItemId) => (
    <Switch>
      <Match when={id === 'default-permission-mode'}>
        <div class="smodal-row-stacked">
          <div class="smodal-row-head">
            <div class="smodal-row-copy">
              <span id="settings-default-mode-label" class="smodal-row-title">
                Default Permission Mode
              </span>
              <span class="smodal-row-desc">
                Applies to new threads and syncs across your devices
              </span>
            </div>
          </div>
          <div
            class="smodal-segmented is-full"
            role="radiogroup"
            aria-labelledby="settings-default-mode-label"
          >
            <For each={PRIMARY_PERMISSION_MODES}>
              {(m) => (
                <button
                  type="button"
                  role="radio"
                  tabindex={activeDefaultMode() === m ? 0 : -1}
                  disabled={modeBusy()}
                  aria-checked={activeDefaultMode() === m ? 'true' : 'false'}
                  title={MODE_HINT[m]}
                  class={[
                    'smodal-seg-btn',
                    { 'is-active': activeDefaultMode() === m, 'is-super': m === 'super' },
                  ]}
                  onClick={() => pickDefaultMode(m)}
                  onKeyDown={(e) =>
                    handleRadioGroupKeyDown(e, PRIMARY_PERMISSION_MODES, activeDefaultMode(), (next) =>
                      pickDefaultMode(next),
                    )
                  }
                >
                  <Show when={m === 'super'}>
                    <span class="settings-super-dot" aria-hidden="true" />
                  </Show>
                  <span>{MODE_LABEL[m]}</span>
                </button>
              )}
            </For>
          </div>
          <Show when={confirmingSuper()}>
            <div class="smodal-super-confirm" role="region" aria-label="Confirm Super default mode">
              <p class="smodal-footnote">
                <strong>Super — Full access, no prompts:</strong> new threads across your devices will run workspace tools without asking first. Host secrets, pairing keys, and LaunchAgents remain kernel-protected.
              </p>
              <div class="smodal-row-control">
                <button
                  type="button"
                  class="smodal-btn is-primary"
                  disabled={modeBusy()}
                  onClick={() => void commitDefaultMode('super')}
                >
                  Enable Super default
                </button>
                <button
                  type="button"
                  class="smodal-btn"
                  disabled={modeBusy()}
                  onClick={() => setConfirmingSuper(false)}
                >
                  Cancel
                </button>
              </div>
            </div>
          </Show>
          <p class="smodal-footnote">
            {MODE_HINT[activeDefaultMode()]} · Super runs with full workspace access and no prompts; host secrets stay protected in every mode.
          </p>
          <Show when={modeError()}>
            {(err) => <div class="card-error">{err()}</div>}
          </Show>
        </div>
      </Match>

      <Match when={id === 'app-icon'}>
        <div class="smodal-row-stacked">
          <div class="smodal-row-head">
            <div class="smodal-row-copy">
              <span id="settings-app-icon-label" class="smodal-row-title">
                App icon
              </span>
              <span class="smodal-row-desc">Choose the dock icon appearance saved on this Mac</span>
            </div>
          </div>
          <div class="smodal-visual-grid-3" role="radiogroup" aria-labelledby="settings-app-icon-label">
            <For each={APP_ICON_OPTIONS}>
              {(opt) => (
                <button
                  type="button"
                  role="radio"
                  aria-checked={appIconMode() === opt.id ? 'true' : 'false'}
                  class={['smodal-visual-card', { 'is-active': appIconMode() === opt.id }]}
                  onClick={() => void pickAppIcon(opt.id)}
                >
                  <div
                    class={['smodal-swatch-preview', 'swatch-icon', `swatch-icon-${opt.id}`]}
                    aria-hidden="true"
                  >
                    <Show
                      when={opt.id === 'system'}
                      fallback={
                        <img
                          class="smodal-app-icon-img"
                          src={opt.id === 'dark' ? '/icon-dark.png' : '/icon-light.png'}
                          alt=""
                        />
                      }
                    >
                      <div class="smodal-app-icon-split">
                        <img class="smodal-app-icon-img split-dark" src="/icon-dark.png" alt="" />
                        <img class="smodal-app-icon-img split-light" src="/icon-light.png" alt="" />
                      </div>
                    </Show>
                  </div>
                  <div class="smodal-visual-meta">
                    <span class="smodal-visual-name">
                      <Switch fallback={<MonitorIcon size={12} />}>
                        <Match when={opt.id === 'dark'}>
                          <MoonIcon size={12} />
                        </Match>
                        <Match when={opt.id === 'light'}>
                          <SunIcon size={12} />
                        </Match>
                      </Switch>
                      <span>{opt.label}</span>
                    </span>
                    <span class="smodal-visual-hint">{opt.hint}</span>
                  </div>
                </button>
              )}
            </For>
          </div>
        </div>
      </Match>

      <Match when={id === 'shortcuts'}>
        <div>
          <div class="smodal-row-stacked" style={{ 'padding-bottom': '6px' }}>
            <div class="smodal-row-copy">
              <span class="smodal-row-title">Keyboard shortcuts</span>
              <span class="smodal-row-desc">Navigation and mode cycling across Superspace</span>
            </div>
          </div>
          <For each={SHORTCUTS}>
            {(item, idx) => (
              <>
                <Show when={idx() > 0}>
                  <div class="smodal-divider" />
                </Show>
                <div class="smodal-shortcut-row">
                  <span class="smodal-shortcut-desc">{item[1]}</span>
                  <span class="smodal-shortcut-keys">{item[0]}</span>
                </div>
              </>
            )}
          </For>
        </div>
      </Match>

      <Match when={id === 'theme'}>
        <div class="smodal-row-stacked">
          <div class="smodal-row-head">
            <div class="smodal-row-copy">
              <span id="settings-appearance-label" class="smodal-row-title">
                Theme
              </span>
              <span class="smodal-row-desc">
                Switches between Dark Obsidian, Light Opal, and system appearance
              </span>
            </div>
            <span class="smodal-row-meta">Saved per browser</span>
          </div>
          <div class="smodal-visual-grid-3" role="radiogroup" aria-labelledby="settings-appearance-label">
            <For each={THEME_OPTIONS}>
              {(opt) => (
                <button
                  type="button"
                  role="radio"
                  tabindex={activeTheme() === opt.id ? 0 : -1}
                  aria-checked={activeTheme() === opt.id ? 'true' : 'false'}
                  class={['smodal-visual-card', { 'is-active': activeTheme() === opt.id }]}
                  onClick={() => setTheme(opt.id)}
                  onKeyDown={(e) =>
                    handleRadioGroupKeyDown(
                      e,
                      THEME_OPTIONS.map((x) => x.id),
                      activeTheme(),
                      (next) => setTheme(next),
                    )
                  }
                >
                  <div class={['smodal-swatch-preview', `swatch-${opt.id}`]} aria-hidden="true">
                    <div class="smodal-swatch-rail">
                      <span class="smodal-swatch-pill is-active" />
                      <span class="smodal-swatch-pill" />
                      <span class="smodal-swatch-pill is-short" />
                    </div>
                    <div class="smodal-swatch-stage">
                      <span class="smodal-swatch-line is-wide" />
                      <span class="smodal-swatch-line" />
                      <span class="smodal-swatch-composer" />
                    </div>
                  </div>
                  <div class="smodal-visual-meta">
                    <span class="smodal-visual-name">
                      <Switch fallback={<MonitorIcon size={12} />}>
                        <Match when={opt.id === 'dark'}>
                          <MoonIcon size={12} />
                        </Match>
                        <Match when={opt.id === 'light'}>
                          <SunIcon size={12} />
                        </Match>
                      </Switch>
                      <span>{opt.label}</span>
                    </span>
                    <span class="smodal-visual-hint">{opt.hint}</span>
                  </div>
                </button>
              )}
            </For>
          </div>
        </div>
      </Match>

      <Match when={id === 'background'}>
        <div class="smodal-row-stacked">
          <div class="smodal-row-head">
            <div class="smodal-row-copy">
              <span id="settings-background-label" class="smodal-row-title">
                Backdrop style
              </span>
              <span class="smodal-row-desc">
                Living shader atmosphere rendered behind open canvas surfaces
              </span>
            </div>
            <span class="smodal-row-meta">Saved per browser</span>
          </div>
          <div class="smodal-visual-grid-2" role="radiogroup" aria-labelledby="settings-background-label">
            <For each={BACKGROUND_OPTIONS}>
              {(opt) => (
                <button
                  type="button"
                  role="radio"
                  tabindex={activeBg() === opt.id ? 0 : -1}
                  aria-checked={activeBg() === opt.id ? 'true' : 'false'}
                  class={['smodal-visual-card', { 'is-active': activeBg() === opt.id }]}
                  onClick={() => setBackgroundStyle(opt.id)}
                  onKeyDown={(e) =>
                    handleRadioGroupKeyDown(
                      e,
                      BACKGROUND_OPTIONS.map((x) => x.id),
                      activeBg(),
                      (next) => setBackgroundStyle(next),
                    )
                  }
                >
                  <div
                    class={['smodal-swatch-preview', 'swatch-bg', `swatch-bg-${opt.id}`]}
                    aria-hidden="true"
                  >
                    <span class="smodal-bg-blur-pill" />
                  </div>
                  <div class="smodal-visual-meta">
                    <span class="smodal-visual-name">
                      <Switch fallback={<SparklesIcon size={12} />}>
                        <Match when={opt.id === 'contours' || opt.id === 'depth'}>
                          <LayersIcon size={12} />
                        </Match>
                        <Match when={opt.id === 'solid'}>
                          <MoonIcon size={12} />
                        </Match>
                      </Switch>
                      <span>{opt.label}</span>
                    </span>
                    <span class="smodal-visual-hint">{opt.hint}</span>
                  </div>
                </button>
              )}
            </For>
          </div>
        </div>
      </Match>

      <Match when={id === 'companion-presets'}>
        <div class="smodal-row-stacked">
          <div class="smodal-row-head">
            <div class="smodal-row-copy">
              <span id="settings-presets-label" class="smodal-row-title">
                Presets
              </span>
              <span class="smodal-row-desc">
                Curated vessel, idle style, and expressivity combinations
              </span>
            </div>
            <span class="smodal-row-meta">{activePreset()?.label ?? 'Custom'}</span>
          </div>
          <div
            class="smodal-preset-grid"
            role="radiogroup"
            aria-labelledby="settings-presets-label"
          >
            <For each={COMPANION_PRESETS}>
              {(preset, idx) => {
                const isSelected = () => activePreset()?.id === preset.id;
                return (
                  <button
                    type="button"
                    role="radio"
                    aria-checked={isSelected() ? 'true' : 'false'}
                    tabindex={isSelected() || (!activePreset() && idx() === 0) ? 0 : -1}
                    class={['smodal-preset-pill', { 'is-active': isSelected() }]}
                    style={{ '--preset-swatch': preset.swatch }}
                    onClick={() => {
                      applyCompanionPreset(preset.id);
                      setPreviewOverrideEyes(false);
                    }}
                    onKeyDown={(e) => {
                      const len = COMPANION_PRESETS.length;
                      let nextIdx = -1;
                      if (e.key === 'ArrowRight' || e.key === 'ArrowDown') nextIdx = (idx() + 1) % len;
                      else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') nextIdx = (idx() - 1 + len) % len;
                      else if (e.key === 'Home') nextIdx = 0;
                      else if (e.key === 'End') nextIdx = len - 1;
                      if (nextIdx < 0) return;
                      e.preventDefault();
                      const nextPreset = COMPANION_PRESETS[nextIdx];
                      if (!nextPreset) return;
                      applyCompanionPreset(nextPreset.id);
                      setPreviewOverrideEyes(false);
                      const radios =
                        e.currentTarget.parentElement?.querySelectorAll<HTMLButtonElement>('[role="radio"]');
                      radios?.[nextIdx]?.focus();
                    }}
                  >
                    <span class="smodal-preset-dot" aria-hidden="true" />
                    <span class="smodal-preset-copy">
                      <span class="smodal-preset-name">{preset.label}</span>
                      <span class="smodal-preset-sub">{preset.description}</span>
                    </span>
                  </button>
                );
              }}
            </For>
          </div>
        </div>
      </Match>

      <Match when={id === 'companion-idle-style'}>
        <div class="smodal-row">
          <div class="smodal-row-copy">
            <span id="settings-idle-style-label" class="smodal-row-title">
              Idle style
            </span>
            <span class="smodal-row-desc">{activeIdleStyleMeta().description}</span>
          </div>
          <div
            class="smodal-row-control smodal-segmented"
            role="radiogroup"
            aria-labelledby="settings-idle-style-label"
          >
            <For each={COMPANION_IDLE_STYLES}>
              {(style) => (
                <button
                  type="button"
                  role="radio"
                  tabindex={activeIdleStyle() === style.id ? 0 : -1}
                  aria-checked={activeIdleStyle() === style.id ? 'true' : 'false'}
                  class={['smodal-seg-btn', { 'is-active': activeIdleStyle() === style.id }]}
                  onClick={() => {
                    setOrbIdleStyle(style.id);
                    setPreviewOverrideEyes(false);
                  }}
                  onKeyDown={(e) =>
                    handleRadioGroupKeyDown(
                      e,
                      COMPANION_IDLE_STYLES.map((x) => x.id),
                      activeIdleStyle(),
                      (next) => {
                        setOrbIdleStyle(next);
                        setPreviewOverrideEyes(false);
                      },
                    )
                  }
                >
                  {style.label}
                </button>
              )}
            </For>
          </div>
        </div>
      </Match>

      <Match when={id === 'companion-eye-color'}>
        <div class="smodal-row-stacked">
          <div class="smodal-row-head">
            <div class="smodal-row-copy">
              <span id="settings-eye-color-label" class="smodal-row-title">
                Eye color
              </span>
              <span class="smodal-row-desc">
                Cabochon eye tint; never alters semantic amber needs-you beacons
              </span>
            </div>
            <span class="smodal-row-meta">{activeEyeLabel()}</span>
          </div>
          <div class="smodal-eye-row" role="radiogroup" aria-labelledby="settings-eye-color-label">
            <For each={COMPANION_EYE_COLORS}>
              {(opt, idx) => (
                <button
                  type="button"
                  role="radio"
                  aria-checked={activeEyeColor() === opt.id ? 'true' : 'false'}
                  tabindex={activeEyeColor() === opt.id ? 0 : -1}
                  aria-label={opt.label}
                  class={['smodal-eye-swatch', { 'is-active': activeEyeColor() === opt.id }]}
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
                    const radios = e.currentTarget.parentElement?.querySelectorAll<HTMLButtonElement>('[role="radio"]');
                    radios?.[nextIdx]?.focus();
                  }}
                >
                  <span class="smodal-eye-dot" aria-hidden="true" />
                  <span>{opt.label}</span>
                </button>
              )}
            </For>
          </div>
        </div>
      </Match>

      <Match when={id === 'companion-vessel-finish'}>
        <div class="smodal-row-stacked">
          <div class="smodal-row-head">
            <div class="smodal-row-copy">
              <span id="settings-vessel-finish-label" class="smodal-row-title">
                Vessel finish
              </span>
              <span class="smodal-row-desc">
                Optical sphere material finish across Dark Obsidian and Light Opal
              </span>
            </div>
            <span class="smodal-row-meta">{activeVesselLabel()}</span>
          </div>
          <div
            class="smodal-vessel-grid"
            role="radiogroup"
            aria-labelledby="settings-vessel-finish-label"
          >
            <For each={COMPANION_VESSEL_FINISHES}>
              {(opt, idx) => (
                <button
                  type="button"
                  role="radio"
                  aria-checked={activeVesselFinish() === opt.id ? 'true' : 'false'}
                  tabindex={activeVesselFinish() === opt.id ? 0 : -1}
                  class={['smodal-vessel-card', { 'is-active': activeVesselFinish() === opt.id }]}
                  style={{ '--vessel-swatch': opt.swatch }}
                  onClick={() => setCompanionVesselFinish(opt.id)}
                  onKeyDown={(e) => {
                    const len = COMPANION_VESSEL_FINISHES.length;
                    let nextIdx = -1;
                    if (e.key === 'ArrowRight' || e.key === 'ArrowDown') nextIdx = (idx() + 1) % len;
                    else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') nextIdx = (idx() - 1 + len) % len;
                    else if (e.key === 'Home') nextIdx = 0;
                    else if (e.key === 'End') nextIdx = len - 1;
                    if (nextIdx < 0) return;
                    e.preventDefault();
                    const nextOpt = COMPANION_VESSEL_FINISHES[nextIdx];
                    if (!nextOpt) return;
                    setCompanionVesselFinish(nextOpt.id);
                    const radios = e.currentTarget.parentElement?.querySelectorAll<HTMLButtonElement>('[role="radio"]');
                    radios?.[nextIdx]?.focus();
                  }}
                >
                  <div class="smodal-vessel-head">
                    <span class="smodal-vessel-sphere" aria-hidden="true" />
                    <span class="smodal-vessel-name">{opt.label}</span>
                  </div>
                  <span class="smodal-vessel-desc">{opt.description}</span>
                </button>
              )}
            </For>
          </div>
        </div>
      </Match>

      <Match when={id === 'companion-expressivity'}>
        <div class="smodal-row">
          <div class="smodal-row-copy">
            <span id="settings-expressivity-label" class="smodal-row-title">
              Expressivity
            </span>
            <span class="smodal-row-desc">
              {COMPANION_EXPRESSIVITY_LEVELS.find((l) => l.id === activeExpressivity())?.description ??
                'Natural studio rhythm and micro-reactions'}
            </span>
          </div>
          <div
            class="smodal-row-control smodal-segmented"
            role="radiogroup"
            aria-labelledby="settings-expressivity-label"
          >
            <For each={COMPANION_EXPRESSIVITY_LEVELS}>
              {(lvl) => (
                <button
                  type="button"
                  role="radio"
                  tabindex={activeExpressivity() === lvl.id ? 0 : -1}
                  aria-checked={activeExpressivity() === lvl.id ? 'true' : 'false'}
                  class={['smodal-seg-btn', { 'is-active': activeExpressivity() === lvl.id }]}
                  onClick={() => setCompanionExpressivity(lvl.id)}
                  onKeyDown={(e) =>
                    handleRadioGroupKeyDown(
                      e,
                      COMPANION_EXPRESSIVITY_LEVELS.map((x) => x.id),
                      activeExpressivity(),
                      (next) => setCompanionExpressivity(next),
                    )
                  }
                >
                  {lvl.label}
                </button>
              )}
            </For>
          </div>
        </div>
      </Match>

      <Match when={id === 'voice-transcription'}>
        <div class="smodal-row">
          <div class="smodal-row-copy">
            <span class="smodal-row-title">Local voice transcription</span>
            <span class="smodal-row-desc">
              On-device Metal Whisper dictation with zero cloud audio
            </span>
          </div>
          <div class="smodal-row-control">
            <span class="smodal-status-pill">
              <span class={['wb-conn-dot', { off: !voiceStatus()?.available }]} />
              <span>
                {voiceStatus()?.available
                  ? `Local Metal Whisper (${voiceStatus()!.model})`
                  : 'Not configured (local-only)'}
              </span>
            </span>
          </div>
        </div>
      </Match>

      <Match when={id === 'push-notifications'}>
        <div>
          <div class="smodal-row">
            <div class="smodal-row-copy">
              <span id="settings-push-label" class="smodal-row-title">
                Push notifications
              </span>
              <span class="smodal-row-desc">
                Zero-content alerts when an agent needs your input
              </span>
            </div>
            <div class="smodal-row-control">
              <Show when={pushStatus()?.subscribed}>
                <button
                  type="button"
                  class="smodal-btn"
                  disabled={pushBusy()}
                  onClick={() => void handleTestPush()}
                >
                  Send test
                </button>
              </Show>
              <Show
                when={!pushStatus()?.iosNeedsHomeScreen}
                fallback={
                  <button
                    type="button"
                    class="smodal-btn"
                    disabled={pushBusy() || pushStatus() === undefined || !pushStatus()!.supported}
                    onClick={() => void handleTogglePush()}
                  >
                    Add to Home Screen
                  </button>
                }
              >
                <button
                  type="button"
                  role="switch"
                  aria-labelledby="settings-push-label"
                  aria-checked={pushStatus()?.subscribed ? 'true' : 'false'}
                  disabled={pushBusy() || pushStatus() === undefined || !pushStatus()!.supported}
                  class={['smodal-switch-hit', { 'is-on': Boolean(pushStatus()?.subscribed) }]}
                  onClick={() => void handleTogglePush()}
                >
                  <span class="smodal-switch-track">
                    <span class="smodal-switch-thumb" />
                  </span>
                </button>
              </Show>
            </div>
          </div>
          <div style={{ padding: '0 16px 13px', display: 'flex', 'flex-direction': 'column', gap: '6px' }}>
            <p class="smodal-footnote">
              Push alerts carry zero session text — only that an agent needs your input. On iPhone, add Superspace to Home Screen in Safari first.
            </p>
            <Show when={pushNote()}>
              {(n) => <div class="smodal-inline-note">{n()}</div>}
            </Show>
            <Show when={pushError()}>
              {(e) => <div class="card-error">{e()}</div>}
            </Show>
          </div>
        </div>
      </Match>

      <Match when={id === 'claude-accounts'}>
        <div class="smodal-embedded-card">
          <AccountsSection />
        </div>
      </Match>

      <Match when={id === 'worktrees'}>
        <div class="smodal-embedded-card">
          <WorktreesSection />
        </div>
      </Match>

      <Match when={id === 'host-connection'}>
        <div class="smodal-row">
          <div class="smodal-row-copy">
            <span class="smodal-row-title">Host connection</span>
            <span class="smodal-row-desc">
              Direct local or Tailscale connection to your Mac host
            </span>
          </div>
          <div class="smodal-row-control">
            <span class="smodal-status-pill">
              <span class={['wb-conn-dot', { off: !props.connected }]} />
              <span>{props.connected ? (props.device ?? 'Local') : 'Reconnecting…'}</span>
            </span>
          </div>
        </div>
      </Match>

      <Match when={id === 'pair-device'}>
        <div>
          <div class="smodal-row">
            <div class="smodal-row-copy">
              <span class="smodal-row-title">Pair a device</span>
              <span class="smodal-row-desc">
                Single-use QR code and 6-digit ticket for iPhone or desktop
              </span>
            </div>
            <div class="smodal-row-control">
              <Show
                when={!pairTicket()}
                fallback={
                  <button type="button" class="smodal-btn" onClick={() => cancelPairing(true)}>
                    Close
                  </button>
                }
              >
                <button
                  type="button"
                  class="smodal-btn is-primary"
                  disabled={pairBusy()}
                  onClick={() => void startPairing()}
                >
                  {pairBusy() ? 'Generating…' : 'Show QR & code'}
                </button>
              </Show>
            </div>
          </div>

          <Show when={pairTicket()}>
            {(tk) => (
              <div class="smodal-pair-panel">
                <Show when={pairSecLeft() > 0 ? qrSvg() : undefined}>
                  {(qr) => (
                    <div class="smodal-qr-frame" aria-label="Device pairing QR code">
                      <svg
                        viewBox={`0 0 ${qr().viewBoxSize} ${qr().viewBoxSize}`}
                        width="164"
                        height="164"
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
                <div class="smodal-pair-meta">
                  <Show
                    when={pairSecLeft() > 0}
                    fallback={
                      <div class="smodal-pair-expired">
                        <span>Code expired</span>
                        <button
                          type="button"
                          class="smodal-btn is-primary"
                          onClick={() => void startPairing()}
                        >
                          New code
                        </button>
                      </div>
                    }
                  >
                    <div class="smodal-pair-code" aria-label="6-digit pairing code">
                      {tk().displayCode}
                    </div>
                    <div class="smodal-pair-hint">
                      {tk().remoteReachable
                        ? `Scan with iPhone Camera or type the 6 digits · single-use · expires in ${pairSecLeft()}s`
                        : `Tailscale Serve isn’t active on this host (phone QR unavailable). Use the 6-digit code or Copy link on this Mac · single-use · expires in ${pairSecLeft()}s`}
                    </div>
                    <div class="smodal-pair-actions">
                      <button type="button" class="smodal-btn" onClick={copyPairLink}>
                        {pairCopied() ? 'Copied' : 'Copy link'}
                      </button>
                      <button type="button" class="smodal-btn" onClick={() => void startPairing()}>
                        New code
                      </button>
                    </div>
                  </Show>
                </div>
              </div>
            )}
          </Show>

          <Show when={pairError()}>
            {(e) => (
              <div style={{ padding: '0 16px 13px' }}>
                <div class="card-error">{e()}</div>
              </div>
            )}
          </Show>
        </div>
      </Match>
    </Switch>
  );

  const renderCategoryContent = (catId: SettingsCategoryId, itemIds: readonly SettingsItemId[]) => (
    <>
      <Show when={catId === 'companion'}>{renderOrbPreviewStage()}</Show>
      <Show when={catId === 'workspaces'} fallback={
        <div class="smodal-card">
          <For each={itemIds}>
            {(itemId, idx) => (
              <>
                <Show when={idx() > 0}>
                  <div class="smodal-divider" />
                </Show>
                {renderSettingItem(itemId)}
              </>
            )}
          </For>
        </div>
      }>
        <For each={itemIds}>
          {(itemId) => <div class="smodal-card">{renderSettingItem(itemId)}</div>}
        </For>
      </Show>
    </>
  );

  const activeCategoryItemIds = createMemo<SettingsItemId[]>(() =>
    searchResult()
      .matchingItems.filter((item) => item.category === activeCategory())
      .map((item) => item.id),
  );

  return (
    <div
      class="smodal-backdrop"
      onPointerDown={(e) => {
        if (e.target === e.currentTarget) props.onClose();
      }}
    >
      <div
        ref={(el) => {
          dialogRef = el;
        }}
        tabindex={-1}
        class="smodal"
        role="dialog"
        aria-modal="true"
        aria-labelledby="settings-modal-title"
      >
        <header class="smodal-head">
          <h2 id="settings-modal-title" class="smodal-title">
            Settings
          </h2>

          <div class="smodal-search-wrap">
            <SearchIcon size={14} class="smodal-search-icon" />
            <input
              ref={(el) => {
                searchInputRef = el;
              }}
              type="search"
              class="smodal-search-input"
              placeholder="Search settings…"
              aria-label="Search settings"
              value={searchQuery()}
              onInput={(e) => setSearchQuery(e.currentTarget.value)}
            />
            <Show when={searchQuery().length > 0}>
              <button
                type="button"
                class="smodal-search-clear"
                aria-label="Clear search"
                onClick={() => {
                  setSearchQuery('');
                  searchInputRef?.focus();
                }}
              >
                <XIcon size={12} />
              </button>
            </Show>
          </div>

          <button
            type="button"
            class="smodal-close-btn"
            title="Close settings"
            aria-label="Close settings"
            onClick={() => props.onClose()}
          >
            <XIcon size={14} />
          </button>
        </header>

        <div class="smodal-layout">
          <nav class="smodal-rail" aria-label="Settings categories">
            <For each={SETTINGS_CATEGORIES}>
              {(cat) => {
                const count = () => searchResult().countsByCategory[cat.id];
                const isSelected = () => !searchResult().isSearching && activeCategory() === cat.id;
                const isDimmed = () => searchResult().isSearching && count() === 0;
                return (
                  <button
                    type="button"
                    aria-current={isSelected() ? 'page' : undefined}
                    class={[
                      'smodal-rail-btn',
                      { 'is-active': isSelected(), 'is-dimmed': isDimmed() },
                    ]}
                    onClick={() => selectCategory(cat.id)}
                  >
                    <span class="smodal-rail-main">
                      <CategoryIcon id={cat.id} />
                      <span class="smodal-rail-label">{cat.label}</span>
                    </span>
                    <Show when={searchResult().isSearching && count() > 0}>
                      <span class="smodal-rail-count">{count()}</span>
                    </Show>
                  </button>
                );
              }}
            </For>
          </nav>

          <div class="smodal-content">
            <div class="smodal-column">
              <Show
                when={searchResult().isSearching}
                fallback={
                  <>
                    <div class="smodal-category-head">
                      <h3 class="smodal-category-title">{activeCategoryMeta().label}</h3>
                      <p class="smodal-category-desc">{activeCategoryMeta().description}</p>
                    </div>
                    {renderCategoryContent(activeCategory(), activeCategoryItemIds())}
                  </>
                }
              >
                <div class="smodal-search-summary">
                  <span>
                    {searchResult().totalMatches === 1
                      ? `1 result for “${searchResult().query}”`
                      : `${searchResult().totalMatches} results for “${searchResult().query}”`}
                  </span>
                  <button
                    type="button"
                    class="smodal-btn"
                    onClick={() => {
                      setSearchQuery('');
                      searchInputRef?.focus();
                    }}
                  >
                    Clear search
                  </button>
                </div>

                <Show
                  when={groupedSearchResults().length > 0}
                  fallback={
                    <div class="smodal-empty">
                      <div class="smodal-empty-title">No matching settings</div>
                      <div class="smodal-empty-sub">
                        Try searching for theme, preset, horizon, eclipse, vessel, eyes, permission, push, or pairing.
                      </div>
                      <button
                        type="button"
                        class="smodal-btn"
                        onClick={() => {
                          setSearchQuery('');
                          searchInputRef?.focus();
                        }}
                      >
                        Clear search
                      </button>
                    </div>
                  }
                >
                  <For each={groupedSearchResults()}>
                    {(group) => (
                      <>
                        <div class="smodal-search-group-title">{group.category.label}</div>
                        {renderCategoryContent(
                          group.category.id,
                          group.items.map((item) => item.id),
                        )}
                      </>
                    )}
                  </For>
                </Show>
              </Show>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}
