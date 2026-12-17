// Calm, ToS-safe plan usage components:
// - QuotaPopoverSection: rows inside UserMenu showing Claude (all configured profiles), Codex, Antigravity.
// - QuotaAlertChip: subtle top-bar amber chip visible ONLY when a provider is warning or limited.
// - ProactiveQuotaBanner: reusable composer banner for low-quota / limited / host-limited sessions.

import { createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import type { JSX } from '@solidjs/web';
import { BACKENDS, type BackendId, type ProfileOption, type ProviderQuota } from '../../../shared/types.ts';
import { MAIN_PROFILE, normalizeProfile, quotaKey } from '../../../shared/profiles.ts';
import { fromStore } from '../adapter.ts';
import { startOptions } from '../settings.tsx';
import {
  formatQuotaAge,
  formatResetIn,
  mostUrgentQuota,
  primaryQuotaPace,
  quota,
  quotaClock,
  quotaFor,
  quotaProviderName,
  refreshQuota,
} from '../state/quota.ts';
import type { CarryReason } from '../state/carryTargets.ts';
import './quota.css';

interface QuotaRowItem {
  key: string;
  backend: BackendId;
  profile?: string;
  label: string;
  data?: ProviderQuota;
  unready?: boolean;
}

function windowDetail(p: ProviderQuota | undefined, now: number): string {
  if (!p) return '';
  const reset = formatResetIn(p.resetsAt, now);
  if (p.windows.length === 1) {
    const w = p.windows[0]!;
    return reset ? `${w.label} · ${reset}` : w.label;
  }
  const parts: string[] = [];
  for (const w of p.windows.slice(0, 2)) {
    if (w.remainingPercent !== undefined) parts.push(`${w.label} ${w.remainingPercent}%`);
    else if (w.status === 'limited') parts.push(`${w.label} limited`);
    else parts.push(`${w.label} —`);
  }
  if (reset) parts.push(reset);
  return parts.join(' · ');
}

function percentText(p: ProviderQuota | undefined, unready?: boolean): string {
  if (unready) return 'Not signed in';
  if (!p) return '—';
  if (p.status === 'limited' && p.remainingPercent === undefined) return 'Limited';
  if (p.remainingPercent === undefined) return p.status === 'warning' ? 'Low' : '—';
  return `${p.remainingPercent}% left`;
}

export function QuotaPopoverSection() {
  const state = fromStore(quota);
  const now = fromStore(quotaClock);
  const [profiles, setProfiles] = createSignal<ProfileOption[]>([]);
  const [codexProfiles, setCodexProfiles] = createSignal<ProfileOption[]>([]);

  onSettled(() => {
    let disposed = false;
    void startOptions().then(
      (o) => {
        if (!disposed) {
          setProfiles(o.profiles ?? []);
          setCodexProfiles(o.codexProfiles ?? []);
        }
      },
      () => {},
    );
    return () => {
      disposed = true;
    };
  });

  const rows = createMemo<QuotaRowItem[]>(() => {
    const snap = state().snapshot;
    const t = now();
    const observed = snap?.providers ?? [];
    const items: QuotaRowItem[] = [];
    const seenKeys = new Set<string>();

    const appendProfiledBackend = (backend: 'claude' | 'codex', configured: readonly ProfileOption[]) => {
      const baseLabel = backend === 'claude' ? 'Claude' : 'Codex';
      if (configured.length > 1) {
        for (const prof of configured) {
          const norm = normalizeProfile(backend, prof.name);
          const key = quotaKey(backend, norm);
          seenKeys.add(key);
          const data = quotaFor(snap, backend, norm, t);
          items.push({
            key,
            backend,
            ...(norm ? { profile: norm } : {}),
            label: prof.name === MAIN_PROFILE ? `${baseLabel} · Default` : `${baseLabel} · ${prof.name}`,
            data,
            unready: !prof.ready,
          });
        }
      } else {
        const mainKey = quotaKey(backend, undefined);
        seenKeys.add(mainKey);
        const mainProfile = configured[0];
        items.push({
          key: mainKey,
          backend,
          label: quotaProviderName(backend),
          data: quotaFor(snap, backend, undefined, t),
          unready: mainProfile ? !mainProfile.ready : false,
        });
      }

      for (const p of observed) {
        if (p.backend !== backend) continue;
        const norm = normalizeProfile(backend, p.profile);
        const key = quotaKey(backend, norm);
        if (seenKeys.has(key)) continue;
        seenKeys.add(key);
        items.push({
          key,
          backend,
          ...(norm ? { profile: norm } : {}),
          label: quotaProviderName(backend, norm),
          data: quotaFor(snap, backend, norm, t),
        });
      }
    };

    // Multi-profile backends (Claude & Codex)
    appendProfiledBackend('claude', profiles());
    appendProfiledBackend('codex', codexProfiles());

    // Single-profile backends (Antigravity)
    for (const backend of BACKENDS) {
      if (backend === 'claude' || backend === 'codex') continue;
      items.push({
        key: quotaKey(backend, undefined),
        backend,
        label: quotaProviderName(backend),
        data: quotaFor(snap, backend, undefined, t),
      });
    }

    return items;
  });

  return (
    <div class="quota-section" aria-label="Plan usage">
      <div class="quota-head">
        <span class="quota-title">Plan usage</span>
        <button
          type="button"
          class="quota-refresh"
          disabled={state().loading}
          onClick={() => void refreshQuota()}
          title={state().offline ? 'Last refresh failed — click to retry' : 'Refresh plan usage'}
        >
          {state().loading ? 'Updating…' : state().offline ? 'Retry' : 'Refresh'}
        </button>
      </div>
      <div class="quota-rows">
        <For each={rows()} keyed={(r) => r.key}>
          {(row) => {
            const detail = () => windowDetail(row().data, now());
            const pace = () => primaryQuotaPace(row().data);
            const paceWarn = () => {
              const p = pace();
              return Boolean(p && (p.tone === 'orange' || p.tone === 'red' || p.runsOutAt !== undefined));
            };
            const staleAge = () => (row().data?.stale ? formatQuotaAge(row().data?.updatedAt, now()) : '');
            const rowTitle = () => {
              const parts = [row().label];
              if (row().unready) parts.push('not signed in');
              else if (row().data?.status === 'limited') parts.push('usage limit reached');
              else if (row().data?.remainingPercent !== undefined) parts.push(`${row().data!.remainingPercent}% left`);
              if (detail()) parts.push(detail());
              const p = pace();
              if (p?.paceLabel) parts.push(p.paceLabel);
              if (staleAge()) parts.push(`observed ${staleAge()}`);
              return parts.join(' · ');
            };
            return (
              <div
                class={[
                  'quota-row',
                  {
                    warning: row().data?.status === 'warning' && !row().data?.stale,
                    limited: row().data?.status === 'limited',
                    'pace-warn': paceWarn(),
                    stale: Boolean(row().data?.stale),
                    unready: Boolean(row().unready),
                  },
                ]}
                title={rowTitle()}
              >
                <div class="quota-row-top">
                  <span class="quota-name">{row().label}</span>
                  <span class="quota-pct">{percentText(row().data, row().unready)}</span>
                </div>
                <div class="quota-track" aria-hidden="true">
                  <Show when={!row().unready && row().data?.remainingPercent !== undefined}>
                    <div class="quota-fill" style={{ width: `${row().data!.remainingPercent!}%` }} />
                  </Show>
                  <Show when={!row().unready && pace()}>
                    {(p) => (
                      <div
                        class="quota-pace-tick"
                        style={{ left: `${p().elapsedPercent}%` }}
                        title={p().paceLabel ?? `${Math.round(p().elapsedPercent)}% of window elapsed`}
                      />
                    )}
                  </Show>
                </div>
                <Show when={!row().unready && (detail() || staleAge())}>
                  <div class="quota-meta">
                    {detail()}
                    <Show when={staleAge()}>
                      {(age) => <>{detail() ? ' · ' : ''}observed {age()}</>}
                    </Show>
                  </div>
                </Show>
                <Show when={!row().unready && pace()?.paceLabel}>
                  {(label) => <div class="quota-pace-caption">{label()}</div>}
                </Show>
              </div>
            );
          }}
        </For>
      </div>
    </div>
  );
}

export interface QuotaAlertChipProps {
  onClick?: () => void;
}

/** Subtle top-bar amber chip next to the User button — completely hidden unless warning or limited. */
export function QuotaAlertChip(props: QuotaAlertChipProps) {
  const state = fromStore(quota);
  const now = fromStore(quotaClock);
  const urgent = createMemo(() => mostUrgentQuota(state().snapshot, now()));

  return (
    <Show when={urgent()}>
      {(u) => (
        <button
          type="button"
          class={['quota-chip', { limited: u().status === 'limited' }]}
          title={
            formatResetIn(u().resetsAt, now())
              ? `${quotaProviderName(u().backend, u().profile)} · ${formatResetIn(u().resetsAt, now())}`
              : quotaProviderName(u().backend, u().profile)
          }
          onClick={() => props.onClick?.()}
        >
          <span class="quota-chip-dot" aria-hidden="true" />
          <span>
            {quotaProviderName(u().backend, u().profile)}{' '}
            {u().remainingPercent !== undefined ? `${u().remainingPercent}% left` : u().status === 'limited' ? 'limited' : 'low'}
          </span>
        </button>
      )}
    </Show>
  );
}

export interface ProactiveQuotaBannerProps {
  quota?: ProviderQuota;
  reason?: CarryReason;
  resetsAtMs?: number;
  label?: string;
  children?: JSX.Element;
}

/** Reusable calm warm-amber banner for low-quota / limited / host-limited sessions in Live.tsx. */
export function ProactiveQuotaBanner(props: ProactiveQuotaBannerProps) {
  const now = fromStore(quotaClock);
  const visible = createMemo(() => {
    if (props.reason) return true;
    const q = props.quota;
    return Boolean(q && (q.status === 'warning' || q.status === 'limited'));
  });

  const effectiveReason = createMemo<CarryReason>(() => {
    if (props.reason) return props.reason;
    return props.quota?.status === 'limited' ? 'limit' : 'warning';
  });

  const providerLabel = createMemo(() =>
    props.label || (props.quota ? quotaProviderName(props.quota.backend, props.quota.profile) : 'Usage'),
  );

  const resetText = createMemo(() => formatResetIn(props.resetsAtMs ?? props.quota?.resetsAt, now()));

  const leadText = createMemo(() => {
    const r = effectiveReason();
    const name = providerLabel();
    if (r === 'host-limited') return `${name} limit reached in another session`;
    if (r === 'limit') return `${name} usage limit reached`;
    const pct = props.quota?.remainingPercent;
    return pct !== undefined ? `${name} running low (${pct}% left)` : `${name} running low on usage`;
  });

  return (
    <Show when={visible()}>
      <div class={['quota-banner', { limited: effectiveReason() !== 'warning' }]} role="status">
        <div class="quota-banner-row">
          <span class="quota-banner-lead">{leadText()}</span>
          <Show when={resetText()}>
            {(reset) => <span class="quota-banner-reset">{reset()}</span>}
          </Show>
        </div>
        <Show when={props.children}>
          <div class="quota-banner-actions">{props.children}</div>
        </Show>
      </div>
    </Show>
  );
}
