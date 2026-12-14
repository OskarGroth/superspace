// Host-synced default permission mode for fresh UI-created sessions, plus ⌘⇧M mode cycling.
// Stored canonically on the Superspace host (SQLite `agent_meta`) so Mac and phone share one
// default, with a local mirror for instant first paint before `/api/options` resolves.

import { PRIMARY_PERMISSION_MODES, type PermissionMode, type PrimaryPermissionMode } from '../../../shared/types.ts';
import { post } from '../api.ts';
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

/** Returns the monotonic version of local/saved default-mode writes so stale `/api/options` responses cannot clobber newer saves. */
export function getDefaultPermissionModeVersion(): number {
  return modeVersion;
}

/** Syncs the client store from `/api/options` without overwriting newer local saves or invalid values. */
export function hydrateDefaultPermissionMode(mode: unknown, expectedVersion?: number): void {
  if (expectedVersion !== undefined && expectedVersion !== modeVersion) return;
  if (typeof mode === 'string' && PRIMARY_PERMISSION_MODES.includes(mode as PrimaryPermissionMode)) {
    const valid = mode as PrimaryPermissionMode;
    writeCachedDefault(valid);
    defaultPermissionModeStore.set(valid);
  }
}

/** Persists a new global default permission mode on the host (human-only endpoint). */
export async function saveDefaultPermissionMode(mode: PrimaryPermissionMode): Promise<PrimaryPermissionMode> {
  const writeVersion = ++modeVersion;
  const res = await post<{ ok: true; defaultPermissionMode: PrimaryPermissionMode }>('/api/settings/default-mode', {
    permissionMode: mode,
  });
  const saved = PRIMARY_PERMISSION_MODES.includes(res.defaultPermissionMode) ? res.defaultPermissionMode : mode;
  if (writeVersion === modeVersion) {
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
