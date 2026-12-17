// Milestone 7B: In-thread multi-model switcher popover.
// Shows the active backend badge (and multi-model segment trail when >1 segment),
// lets Oskar inspect/jump between segments in the same logical thread, and explicitly
// switch to another backend with clear "Delta since last seen" vs "Full handoff brief" cues.

import { createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import {
  BACKENDS,
  type BackendId,
  type BackendOption,
  type ProfileOption,
  type ProviderSegment,
  type ThreadHandoffMode,
  type ThreadSwitchRequest,
  type ThreadSwitchState,
} from '../../shared/types.ts';
import { MAIN_PROFILE, profileLabel } from './format.ts';
import { fromStore } from './adapter.ts';
import { formatResetIn, quota as quotaStore, quotaClock, quotaFor, quotaProviderName } from './state/quota.ts';
import { rankCarryTargets } from './state/carryTargets.ts';
import './threadSwitch.css';

export interface ThreadSwitchPopoverProps {
  state: ThreadSwitchState;
  backends: BackendOption[];
  profiles: ProfileOption[];
  codexProfiles?: ProfileOption[];
  disabled?: boolean;
  disabledReason?: string;
  onSwitch: (req: Omit<ThreadSwitchRequest, 'clientId'>) => Promise<void>;
  onSelectSegment?: (sessionId: string) => void;
}

const DEFAULT_FULL_LABEL: Record<BackendId, string> = {
  claude: 'Claude Code',
  codex: 'Codex',
  antigravity: 'Antigravity',
};

const SHORT_LABEL: Record<BackendId, string> = {
  claude: 'Claude',
  codex: 'Codex',
  antigravity: 'Antigravity',
};

function shortLabel(id: BackendId): string {
  return SHORT_LABEL[id] ?? id;
}

function handoffTag(mode: ThreadHandoffMode): string {
  if (mode === 'delta_since_target_last_seen') return 'delta';
  if (mode === 'full_brief') return 'full brief';
  return 'start';
}

function normalizedProfile(backend: BackendId, profile: string | undefined): string {
  if (backend !== 'claude' && backend !== 'codex') return MAIN_PROFILE;
  return !profile || profile === MAIN_PROFILE ? MAIN_PROFILE : profile;
}

export function ThreadSwitchPopover(props: ThreadSwitchPopoverProps) {
  const [open, setOpen] = createSignal(false);
  const [pickedBackend, setPickedBackend] = createSignal<BackendId | undefined>(undefined);
  const [pickedProfile, setPickedProfile] = createSignal<string | undefined>(undefined);
  const [pickedModel, setPickedModel] = createSignal('');
  const [note, setNote] = createSignal('');
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string | undefined>(undefined);

  let root: HTMLDivElement | undefined;
  onSettled(() => {
    const onPointerDown = (e: PointerEvent) => {
      if (open() && !root?.contains(e.target as Node)) setOpen(false);
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (open() && e.key === 'Escape') setOpen(false);
    };
    document.addEventListener('pointerdown', onPointerDown);
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('pointerdown', onPointerDown);
      document.removeEventListener('keydown', onKeyDown);
    };
  });

  const backendList = createMemo<BackendOption[]>(() => {
    if (props.backends.length > 0) return props.backends;
    return BACKENDS.map((id) => ({
      id,
      label: DEFAULT_FULL_LABEL[id],
      ready: false,
      reason: 'Unavailable',
      models: [],
    }));
  });

  const hostQuota = fromStore(quotaStore);
  const now = fromStore(quotaClock);

  const activeProfileNorm = createMemo(() =>
    normalizedProfile(props.state.activeBackend, props.state.activeProfile),
  );

  const profilesForBackend = (id: BackendId): readonly ProfileOption[] => {
    if (id === 'claude') return props.profiles;
    if (id === 'codex') return props.codexProfiles ?? [];
    return [];
  };

  const hasMultipleProfilesFor = (id: BackendId): boolean => profilesForBackend(id).length > 1;

  const rankedTargets = createMemo(() =>
    rankCarryTargets({
      backends: backendList(),
      profiles: props.profiles,
      codexProfiles: props.codexProfiles,
      snapshot: hostQuota().snapshot,
      segments: props.state.segments,
      excludeBackend: props.state.activeBackend,
      excludeProfile: props.state.activeProfile,
      now: now(),
    }),
  );

  const defaultTarget = createMemo(() => rankedTargets().find((t) => t.ready) ?? rankedTargets()[0]);

  const defaultTargetBackend = createMemo<BackendId>(() => {
    const top = defaultTarget();
    if (top) return top.backend;
    const list = backendList();
    const anyOther = list.find((b) => b.id !== props.state.activeBackend);
    return anyOther?.id ?? props.state.activeBackend;
  });

  const targetBackend = createMemo<BackendId>(() => pickedBackend() ?? defaultTargetBackend());

  const targetOption = createMemo<BackendOption | undefined>(() =>
    backendList().find((b) => b.id === targetBackend()),
  );

  const defaultProfileFor = (id: BackendId): string => {
    if (id !== 'claude' && id !== 'codex') return MAIN_PROFILE;
    const list = profilesForBackend(id);
    const top = rankedTargets().find((t) => t.backend === id && t.ready);
    return (
      top?.profileName ??
      (props.state.activeBackend === id && list.length > 1
        ? list.find((p) => p.ready && p.name !== activeProfileNorm())?.name
        : undefined) ??
      list.find((p) => p.ready)?.name ??
      MAIN_PROFILE
    );
  };

  const effectiveProfile = createMemo<string>(() => {
    const b = targetBackend();
    if (b !== 'claude' && b !== 'codex') return MAIN_PROFILE;
    const chosen = pickedProfile();
    if (chosen) return chosen;
    return defaultProfileFor(b);
  });

  const targetProfileOption = createMemo<ProfileOption | undefined>(() =>
    profilesForBackend(targetBackend()).find((p) => p.name === effectiveProfile()),
  );

  const targetQuota = createMemo(() => {
    const b = targetBackend();
    return quotaFor(
      hostQuota().snapshot,
      b,
      b === 'claude' || b === 'codex' ? effectiveProfile() : undefined,
      now(),
    );
  });

  const targetLimitedNotice = createMemo(() => {
    const q = targetQuota();
    if (!q || q.status !== 'limited') return undefined;
    const b = targetBackend();
    const name = quotaProviderName(b, b === 'claude' || b === 'codex' ? effectiveProfile() : undefined);
    const reset = formatResetIn(q.resetsAt, now());
    return reset ? `${name} hit its limit · ${reset}` : `${name} hit its limit`;
  });

  const backendHeadroom = (id: BackendId): { text: string; limited: boolean; stale: boolean; title?: string } | undefined => {
    const prof = id === 'claude' || id === 'codex' ? (targetBackend() === id ? effectiveProfile() : defaultProfileFor(id)) : undefined;
    const q = quotaFor(hostQuota().snapshot, id, prof, now());
    if (!q || q.status === 'unknown') return undefined;
    const reset = formatResetIn(q.resetsAt, now());
    if (q.status === 'limited') {
      return {
        text: reset ? `Limited · ${reset}` : 'Limited',
        limited: true,
        stale: false,
        title: `${quotaProviderName(id, prof)} usage limit reached${reset ? ` · ${reset}` : ''}`,
      };
    }
    if (q.remainingPercent !== undefined) {
      return {
        text: `${q.remainingPercent}% left`,
        limited: false,
        stale: Boolean(q.stale),
        title: `${quotaProviderName(id, prof)} · ${q.remainingPercent}% left${reset ? ` · ${reset}` : ''}`,
      };
    }
    return undefined;
  };

  const timelineMetaText = createMemo(() => {
    const segs = props.state.segments;
    const distinctBackends = new Set(segs.map((s) => s.backend)).size;
    return distinctBackends > 1 ? `${segs.length} segments` : `${segs.length} accounts`;
  });

  const isSameAsActive = (backend: BackendId, profileName?: string): boolean => {
    if (backend !== props.state.activeBackend) return false;
    if (backend !== 'claude' && backend !== 'codex') return true;
    return normalizedProfile(backend, profileName) === activeProfileNorm();
  };

  const findPriorSegment = (backend: BackendId, profileName?: string): ProviderSegment | undefined => {
    const norm = normalizedProfile(backend, profileName);
    return props.state.segments.find(
      (s) => s.backend === backend && normalizedProfile(s.backend, s.profile) === norm,
    );
  };

  const isTargetSameAsActive = createMemo(() => isSameAsActive(targetBackend(), effectiveProfile()));

  const targetModels = createMemo(() => targetOption()?.models ?? []);

  const targetReusesSegment = createMemo(
    () => !isTargetSameAsActive() && !!findPriorSegment(targetBackend(), effectiveProfile()),
  );

  const switchDisabledReason = createMemo<string | undefined>(() => {
    if (props.disabled) return props.disabledReason || 'Wait for the current turn to finish before switching.';
    if (busy()) return 'Switching models…';
    const opt = targetOption();
    if (!opt) return 'Choose a target backend.';
    if (!opt.ready) return opt.reason || `${opt.label} is not signed in.`;
    if (hasMultipleProfilesFor(targetBackend())) {
      const pOpt = targetProfileOption();
      if (pOpt && !pOpt.ready) return pOpt.reason || `Profile ${profileLabel(pOpt.name)} is not signed in.`;
    }
    if (isTargetSameAsActive()) return 'This thread is already active on that backend.';
    return undefined;
  });

  const canSwitch = createMemo(() => !switchDisabledReason());

  const triggerTrail = createMemo<string>(() => {
    const segs = props.state.segments;
    if (segs.length <= 1) return '';
    if (segs.length <= 3) {
      return segs.map((s) => shortLabel(s.backend)).join(' → ');
    }
    const first = shortLabel(segs[0].backend);
    const last = shortLabel(segs[segs.length - 1].backend);
    return `${first} → … → ${last}`;
  });

  const toggleOpen = () => {
    const next = !open();
    if (next) {
      // Capture a concrete destination on open so background quota polls/expirations update warnings
      // without yanking the user's selected backend/profile while typing a note or picking a model.
      const initialBackend = defaultTargetBackend();
      setPickedBackend(initialBackend);
      setPickedProfile(initialBackend === 'claude' || initialBackend === 'codex' ? defaultProfileFor(initialBackend) : undefined);
      setPickedModel('');
      setError(undefined);
    }
    setOpen(next);
  };

  const selectBackend = (id: BackendId) => {
    setPickedBackend(id);
    if (id === 'claude' || id === 'codex') {
      setPickedProfile(defaultProfileFor(id));
    } else {
      setPickedProfile(undefined);
    }
    setPickedModel('');
    setError(undefined);
  };

  const handleSegmentClick = (sessionId: string) => {
    props.onSelectSegment?.(sessionId);
    setOpen(false);
  };

  const submitSwitch = async () => {
    if (!canSwitch()) return;
    const backend = targetBackend();
    const prof = (backend === 'claude' || backend === 'codex') && effectiveProfile() !== MAIN_PROFILE ? effectiveProfile() : undefined;
    const modelVal = pickedModel().trim() || undefined;
    const noteVal = note().trim() || undefined;

    setBusy(true);
    setError(undefined);
    try {
      await props.onSwitch({
        targetBackend: backend,
        ...(prof ? { profile: prof } : {}),
        ...(modelVal ? { model: modelVal } : {}),
        ...(noteVal ? { note: noteVal } : {}),
      });
      setNote('');
      setPickedModel('');
      setOpen(false);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  };

  const triggerLabelText = createMemo(() => {
    const active = shortLabel(props.state.activeBackend);
    if (
      (props.state.activeBackend === 'claude' || props.state.activeBackend === 'codex') &&
      props.state.activeProfile &&
      props.state.activeProfile !== MAIN_PROFILE
    ) {
      return `${active} · ${profileLabel(props.state.activeProfile)}`;
    }
    return active;
  });

  return (
    <div class={['popover', 'thread-switch']} ref={(el) => (root = el)}>
      <button
        type="button"
        class={['popover-button', 'ts-trigger', { 'ts-trigger-multi': props.state.segments.length > 1 }]}
        title={props.disabled && props.disabledReason ? props.disabledReason : 'Switch model in this thread'}
        aria-haspopup="true"
        aria-expanded={open() ? 'true' : 'false'}
        onClick={toggleOpen}
      >
        <span class={['ts-dot', `ts-dot-${props.state.activeBackend}`]} aria-hidden="true" />
        <span class="ts-trigger-active">{triggerLabelText()}</span>
        <Show when={props.state.segments.length > 1}>
          <span class="ts-trigger-sep" aria-hidden="true">·</span>
          <span class="ts-trigger-trail">{triggerTrail()}</span>
          <span class="ts-trigger-count">{props.state.segments.length}</span>
        </Show>
        <span class="ts-chevron" aria-hidden="true">▾</span>
      </button>

      <div class="popover-panel ts-panel" hidden={!open()}>
        <Show when={props.state.segments.length > 1}>
          <div class="ts-section">
            <div class="ts-section-head">
              <span class="ts-section-title">Thread timeline</span>
              <span class="ts-section-meta">{timelineMetaText()}</span>
            </div>
            <div class="ts-trail" role="list">
              <For each={props.state.segments}>
                {(seg) => {
                  const isActive = () => seg.sessionId === props.state.activeSessionId;
                  return (
                    <button
                      type="button"
                      role="listitem"
                      class={['ts-seg-chip', { active: isActive() }]}
                      title={`${shortLabel(seg.backend)}${seg.profile ? ` (${profileLabel(seg.profile)})` : ''} · ${handoffTag(seg.handoffMode)}`}
                      onClick={() => handleSegmentClick(seg.sessionId)}
                    >
                      <span class={['ts-dot', `ts-dot-${seg.backend}`]} aria-hidden="true" />
                      <span class="ts-seg-name">
                        {shortLabel(seg.backend)}
                        <Show when={seg.profile && seg.profile !== MAIN_PROFILE}>
                          <span class="ts-seg-profile"> · {profileLabel(seg.profile)}</span>
                        </Show>
                      </span>
                      <span class={['ts-seg-tag', { delta: seg.handoffMode === 'delta_since_target_last_seen' }]}>
                        {handoffTag(seg.handoffMode)}
                      </span>
                    </button>
                  );
                }}
              </For>
            </div>
          </div>
          <div class="menu-sep" />
        </Show>

        <div class="ts-section">
          <div class="ts-section-head">
            <span class="ts-section-title">Switch backend</span>
          </div>
          <div class="ts-backends" role="radiogroup" aria-label="Target backend">
            <For each={backendList()}>
              {(b) => {
                const selected = () => targetBackend() === b.id;
                const profForCheck = () =>
                  b.id === 'claude' || b.id === 'codex'
                    ? (targetBackend() === b.id ? effectiveProfile() : defaultProfileFor(b.id))
                    : MAIN_PROFILE;
                const activeNow = () => isSameAsActive(b.id, profForCheck());
                const willReuse = () => !activeNow() && !!findPriorSegment(b.id, profForCheck());
                const canSelect = () => b.ready && (!activeNow() || hasMultipleProfilesFor(b.id));
                const hr = () => backendHeadroom(b.id);
                return (
                  <button
                    type="button"
                    role="radio"
                    aria-checked={selected() ? 'true' : 'false'}
                    class={['ts-backend-opt', { selected: selected(), active: activeNow(), unready: !b.ready, limited: Boolean(hr()?.limited) }]}
                    disabled={!canSelect()}
                    title={hr()?.title}
                    onClick={() => selectBackend(b.id)}
                  >
                    <div class="ts-backend-row">
                      <span class="ts-backend-label">
                        <span class={['ts-dot', `ts-dot-${b.id}`]} aria-hidden="true" />
                        {b.label}
                      </span>
                      <span class="ts-backend-right">
                        <Show when={b.ready && hr()}>
                          {(h) => (
                            <span class={['ts-headroom', { limited: h().limited, stale: h().stale }]}>
                              {h().text}
                            </span>
                          )}
                        </Show>
                        <Show
                          when={b.ready}
                          fallback={<span class="ts-status-pill unready">Not ready</span>}
                        >
                          <Show when={activeNow()}>
                            <span class="ts-status-pill active">Active</span>
                          </Show>
                        </Show>
                      </span>
                    </div>
                    <div class="ts-backend-sub">
                      <Show
                        when={b.ready}
                        fallback={<span class="ts-muted-line">{b.reason || 'Sign in to enable'}</span>}
                      >
                        <Show
                          when={!activeNow()}
                          fallback={
                            <span class="ts-muted-line">
                              {hasMultipleProfilesFor(b.id)
                                ? 'Currently active — pick another profile below'
                                : 'Currently active in this thread'}
                            </span>
                          }
                        >
                          <span class={['ts-mode-badge', { delta: willReuse() }]}>
                            {willReuse()
                              ? 'Delta since last seen (resumes session)'
                              : 'Full handoff brief'}
                          </span>
                        </Show>
                      </Show>
                    </div>
                  </button>
                );
              }}
            </For>
          </div>
        </div>

        <Show when={(targetBackend() === 'claude' || targetBackend() === 'codex') && hasMultipleProfilesFor(targetBackend())}>
          <label class="ts-field">
            <span class="ts-field-label">{targetBackend() === 'codex' ? 'Codex profile' : 'Claude profile'}</span>
            <select
              class="setting ts-select"
              value={effectiveProfile()}
              disabled={busy()}
              onChange={(e) => {
                setPickedProfile(e.currentTarget.value);
                setError(undefined);
              }}
            >
              <For each={profilesForBackend(targetBackend())}>
                {(p) => {
                  const q = () => quotaFor(hostQuota().snapshot, targetBackend(), p.name, now());
                  const suffix = () => {
                    if (!p.ready) return ' (sign in required)';
                    const cur = q();
                    if (!cur || cur.status === 'unknown') return '';
                    if (cur.status === 'limited') {
                      const reset = formatResetIn(cur.resetsAt, now());
                      return reset ? ` · limited (${reset})` : ' · limited';
                    }
                    if (cur.remainingPercent !== undefined) return ` · ${cur.remainingPercent}% left`;
                    return '';
                  };
                  return (
                    <option value={p.name} disabled={!p.ready}>
                      {profileLabel(p.name)}
                      {suffix()}
                    </option>
                  );
                }}
              </For>
            </select>
          </label>
        </Show>

        <Show when={targetModels().length > 0}>
          <label class="ts-field">
            <span class="ts-field-label">Model</span>
            <select
              class="setting ts-select"
              value={pickedModel()}
              disabled={busy()}
              onChange={(e) => setPickedModel(e.currentTarget.value)}
            >
              <option value="">Default model</option>
              <For each={targetModels()}>
                {(m) => <option value={m.value}>{m.label}</option>}
              </For>
            </select>
          </label>
        </Show>

        <label class="ts-field">
          <span class="ts-field-label">Note (optional)</span>
          <input
            type="text"
            class="ts-note-input"
            placeholder="Focus on auditing auth…"
            value={note()}
            disabled={busy() || !!props.disabled}
            onInput={(e) => setNote(e.currentTarget.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !e.isComposing && canSwitch()) {
                e.preventDefault();
                void submitSwitch();
              }
            }}
          />
        </label>

        <Show when={targetLimitedNotice() && !isTargetSameAsActive()}>
          {(notice) => <div class="ts-disabled-note">{notice()}</div>}
        </Show>

        <Show when={props.disabled && props.disabledReason}>
          <div class="ts-disabled-note">{props.disabledReason}</div>
        </Show>

        <Show when={error()}>
          <div class="card-error ts-error">{error()}</div>
        </Show>

        <div class="ts-footer">
          <button
            type="button"
            class={['btn', 'primary', 'ts-submit']}
            disabled={!canSwitch()}
            title={switchDisabledReason() ?? (targetReusesSegment() ? 'Resume prior segment with delta brief' : 'Start new segment with full handoff brief')}
            onClick={() => void submitSwitch()}
          >
            {busy()
              ? 'Switching…'
              : targetLimitedNotice()
                ? 'Switch anyway'
                : `Switch to ${targetOption()?.label ?? DEFAULT_FULL_LABEL[targetBackend()]}`}
          </button>
        </div>
      </div>
    </div>
  );
}
