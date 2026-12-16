// Host-synced default permission mode for fresh UI-created sessions, plus ⌘⇧M mode cycling.
// Stored canonically on the Superspace host (SQLite `agent_meta`) so Mac and phone share one
// default, with a local mirror for instant first paint before `/api/options` resolves.

import { PRIMARY_PERMISSION_MODES, type PermissionMode, type PrimaryPermissionMode, type StartOptions } from '../../../shared/types.ts';
import { post } from '../api.ts';
import { pairingGeneration, unpaired } from './key.ts';
import { Store } from './store.ts';

const STORAGE_KEY = 'superspace.defaultPermissionMode';

function readCachedDefault(): PrimaryPermissionMode {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (raw && PRIMARY_PERMISSION_MODES.includes(raw as PrimaryPermissionMode)) {
      return raw as PrimaryPermissionMode;
    }
  } catch {
    // Private browsing / SSR test environment: fall back to default.
  }
  return 'super';
}

function writeCachedDefault(mode: PrimaryPermissionMode): void {
  try {
    localStorage.setItem(STORAGE_KEY, mode);
  } catch {
    // Best-effort local cache.
  }
}

export const defaultPermissionModeStore = new Store<PrimaryPermissionMode>(readCachedDefault());

let modeVersion = 0;
let hostHydrated = false;
let hostContextGen = 0;
let inFlightHydration: Promise<PrimaryPermissionMode | undefined> | null = null;

/** Resets host-hydration tracking when switching hosts/pairing context (or in tests). */
export function resetDefaultPermissionModeHydration(): void {
  hostContextGen += 1;
  hostHydrated = false;
  inFlightHydration = null;
}

pairingGeneration.subscribe(() => {
  resetDefaultPermissionModeHydration();
});

unpaired.subscribe(() => {
  if (unpaired.get()) {
    resetDefaultPermissionModeHydration();
  }
});

/** True only once the host's authoritative `defaultPermissionMode` has been hydrated or explicitly saved. */
export function isDefaultPermissionModeHydrated(): boolean {
  return hostHydrated;
}

/**
 * Returns the host-authoritative default permission mode ONLY when hydrated or explicitly saved.
 * Returns `undefined` before `/api/options` hydration so callers never silently override a host
 * default (e.g. `'plan'`) with an unhydrated `'super'` fallback.
 */
export function getHydratedDefaultPermissionMode(): PrimaryPermissionMode | undefined {
  return hostHydrated ? defaultPermissionModeStore.get() : undefined;
}

/** Returns the monotonic version of local/saved default-mode writes so stale `/api/options` responses cannot clobber newer saves. */
export function getDefaultPermissionModeVersion(): number {
  return modeVersion;
}

/** Syncs the client store from `/api/options` without overwriting newer local saves or invalid values. */
export function hydrateDefaultPermissionMode(mode: unknown, expectedVersion?: number): void {
  if (expectedVersion !== undefined && expectedVersion !== modeVersion) return;
  if (typeof mode === 'string' && PRIMARY_PERMISSION_MODES.includes(mode as PrimaryPermissionMode)) {
    const valid = mode as PrimaryPermissionMode;
    hostHydrated = true;
    writeCachedDefault(valid);
    defaultPermissionModeStore.set(valid);
  }
}

/**
 * Fetches the host's fresh authoritative `defaultPermissionMode` from `/api/options` (`cache: 'no-store'`)
 * before launching a fresh session/worktree Goal so cross-device changes (e.g. `super` -> `plan`)
 * are never masked by a stale cached value. Returns `undefined` if `/api/options` fails so the caller
 * omits `permissionMode` rather than silently sending a stale default.
 */
export async function resolveConfiguredPermissionMode(): Promise<PrimaryPermissionMode | undefined> {
  if (inFlightHydration) return inFlightHydration;
  const startGen = hostContextGen;
  const startVer = modeVersion;
  let task!: Promise<PrimaryPermissionMode | undefined>;
  task = (async (): Promise<PrimaryPermissionMode | undefined> => {
    try {
      const res = await fetch('/api/options', { cache: 'no-store' });
      if (!res.ok) return undefined;
      const data = (await res.json()) as Partial<StartOptions> | null;
      if (startGen !== hostContextGen) return undefined;
      if (data?.defaultPermissionMode) {
        hydrateDefaultPermissionMode(data.defaultPermissionMode, startVer);
        return modeVersion === startVer
          ? (PRIMARY_PERMISSION_MODES.includes(data.defaultPermissionMode as PrimaryPermissionMode)
              ? (data.defaultPermissionMode as PrimaryPermissionMode)
              : undefined)
          : defaultPermissionModeStore.get();
      }
      return undefined;
    } catch {
      return undefined;
    } finally {
      if (inFlightHydration === task) inFlightHydration = null;
    }
  })();
  inFlightHydration = task;
  return task;
}

/** Persists a new global default permission mode on the host (human-only endpoint). */
export async function saveDefaultPermissionMode(mode: PrimaryPermissionMode): Promise<PrimaryPermissionMode> {
  const writeVersion = ++modeVersion;
  const res = await post<{ ok: true; defaultPermissionMode: PrimaryPermissionMode }>('/api/settings/default-mode', {
    permissionMode: mode,
  });
  const saved = PRIMARY_PERMISSION_MODES.includes(res.defaultPermissionMode) ? res.defaultPermissionMode : mode;
  if (writeVersion === modeVersion) {
    hostHydrated = true;
    writeCachedDefault(saved);
    defaultPermissionModeStore.set(saved);
  }
  return saved;
}

/** Returns the next mode in the primary 4-mode ladder (`Super` → `Auto` → `Ask` → `Plan` → `Super`). */
export function nextPrimaryPermissionMode(current: string | undefined): PrimaryPermissionMode {
  const idx = PRIMARY_PERMISSION_MODES.indexOf(current as PrimaryPermissionMode);
  if (idx < 0) return PRIMARY_PERMISSION_MODES[0];
  return PRIMARY_PERMISSION_MODES[(idx + 1) % PRIMARY_PERMISSION_MODES.length];
}

/** True when `mode` is one of the 4 primary modes surfaced in pickers. */
export function isPrimaryPermissionMode(mode: string): mode is PrimaryPermissionMode {
  return PRIMARY_PERMISSION_MODES.includes(mode as PrimaryPermissionMode);
}

export type { PermissionMode, PrimaryPermissionMode };
