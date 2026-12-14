// This browser's copy of the install's key, which every change must carry. A browser gets
// it once by pairing: scanning a 60s QR code (#pair-code=<token>), entering a 6-digit code,
// opening a #pair=<key> link, or pasting the key.

import { Store } from './store.ts';

const STORAGE = 'superspace.key';
const FORMAT = /^[0-9a-f]{64}$/;

/** Set when the host refused a change because this browser isn't paired. */
export const unpaired = new Store(false);

/** Monotonically increments whenever a new pairing key is installed in this browser. */
export const pairingGeneration = new Store(0);

/** Optional status/error note when a QR link `#pair-code=...` is being redeemed or expired. */
export const pairNotice = new Store<{ busy: boolean; error?: string }>({ busy: false });

export function key(): string {
  try {
    return localStorage.getItem(STORAGE) ?? '';
  } catch {
    return '';
  }
}

/** Keeps a pasted key or pairing link; false if it isn't one. */
export function pair(text: string): boolean {
  const found = /([0-9a-f]{64})/.exec(text.trim())?.[1];
  if (!found || !FORMAT.test(found)) return false;
  try {
    localStorage.setItem(STORAGE, found);
  } catch {
    return false;
  }
  unpaired.set(false);
  pairNotice.set({ busy: false });
  pairingGeneration.set(pairingGeneration.get() + 1);
  return true;
}

/** Redeems a single-use 6-digit code or 32-hex QR token with the host over same-origin JSON POST. */
export async function redeemPairing(input: { code?: string; token?: string }): Promise<{ ok: true } | { ok: false; error: string }> {
  pairNotice.set({ busy: true });
  try {
    const res = await fetch('/api/pair/redeem', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(input),
    });
    const data = (await res.json().catch(() => ({}))) as { ok?: boolean; key?: string; error?: string };
    if (!res.ok || !data.key || !pair(data.key)) {
      const error = data.error ?? 'Pairing code is invalid or expired.';
      pairNotice.set({ busy: false, error });
      return { ok: false, error };
    }
    pairNotice.set({ busy: false });
    return { ok: true };
  } catch {
    const error = 'Could not reach Superspace host to complete pairing.';
    pairNotice.set({ busy: false, error });
    return { ok: false, error };
  }
}

/** Takes a key or short-lived QR token from the URL hash and removes it from the address immediately. */
export function adoptPairingLink(): void {
  const take = () => {
    const hash = location.hash;
    const shortMatch = /(^#|&)pair-code=([0-9a-f]{32})(?:&|$)/i.exec(hash);
    if (shortMatch) {
      const token = shortMatch[2]!.toLowerCase();
      history.replaceState(null, '', location.pathname + location.search);
      void redeemPairing({ token }).then((res) => {
        // Preserve existing authentication state if this browser is already paired; only flag unpaired when no key is stored.
        if (!res.ok && !key()) unpaired.set(true);
      });
      return;
    }
    const legacyMatch = /(^#|&)pair=([0-9a-f]{64})(?:&|$)/i.exec(hash);
    if (!legacyMatch) return;
    pair(legacyMatch[2]!);
    history.replaceState(null, '', location.pathname + location.search);
  };
  take();
  addEventListener('hashchange', take);
}
