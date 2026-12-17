// Pure stale-consent state helpers for ReviewForwardBar.
// Keeps revision-bound stale consent logic outside `.tsx` so Vitest and UI share one source of truth.

export interface ReviewStaleConsentState {
  stale?: boolean;
  staleReason?: 'workspace_changed' | 'mid_review_drift' | 'unverified_revision';
  reviewedHeadOid?: string;
  currentHeadOid?: string;
  reviewedDiffDigest?: string;
  currentDiffDigest?: string;
}

/**
 * Fingerprint of the current review staleness & revision state. Any change to this fingerprint
 * invalidates a prior `allowStale` opt-in so stale consent can never survive across a revision flip.
 */
export function staleConsentFingerprint(info: ReviewStaleConsentState | undefined): string {
  if (!info) return 'none';
  return [
    info.stale ? '1' : '0',
    info.staleReason ?? '',
    info.reviewedHeadOid ?? '',
    info.currentHeadOid ?? '',
    info.reviewedDiffDigest ?? '',
    info.currentDiffDigest ?? '',
  ].join('|');
}

/**
 * Reconciles prior `allowStale` opt-in across a `review-info` update.
 * Preserves opt-in ONLY when the new snapshot is STILL stale with the exact same staleness
 * reason and revision digests; resets to `false` on any change (including `stale: true -> false`).
 */
export function reconcileStaleConsent(
  prevInfo: ReviewStaleConsentState | undefined,
  nextInfo: ReviewStaleConsentState | undefined,
  prevAllowStale: boolean,
): boolean {
  if (!prevAllowStale || !nextInfo?.stale) return false;
  return staleConsentFingerprint(prevInfo) === staleConsentFingerprint(nextInfo);
}

/** Only authorizes stale dispatch when the currently loaded snapshot is stale AND explicitly opted in. */
export function resolveEffectiveAllowStale(
  info: Pick<ReviewStaleConsentState, 'stale'> | undefined,
  allowStaleOptIn: boolean,
): boolean {
  return Boolean(info?.stale && allowStaleOptIn);
}
