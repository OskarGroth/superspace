import type { BackendId } from './types.ts';

export const MAIN_PROFILE = 'main';

/**
 * Canonical profile normalizer shared across host, persistence, and web UI.
 * Main profile, empty/whitespace, and non-Claude backends always normalize to `undefined`.
 */
export function normalizeProfile(backend: BackendId, profile: string | undefined | null): string | undefined {
  if (backend !== 'claude') return undefined;
  const trimmed = typeof profile === 'string' ? profile.trim() : '';
  if (!trimmed || trimmed === MAIN_PROFILE) return undefined;
  return trimmed;
}

/** Stable composite key for `(backend, profile)` maps and persistence lookups. */
export function quotaKey(backend: BackendId, profile?: string | null): string {
  return `${backend}:${normalizeProfile(backend, profile) ?? ''}`;
}
