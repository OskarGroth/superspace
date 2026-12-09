// Shown until this browser is paired with the install's key (see docs/SECURITY.md).
// Supports 6-digit single-use codes from Settings → Pair a device, #pair-code QR links, or legacy full keys.

import { createSignal, Show } from 'solid-js';
import { fromStore } from './adapter.ts';
import { pair, pairNotice, redeemPairing, unpaired as unpairedStore } from './state/key.ts';

export function PairBanner() {
  const unpaired = fromStore(unpairedStore);
  const notice = fromStore(pairNotice);
  const [pairError, setPairError] = createSignal<string | undefined>(undefined);
  const [value, setValue] = createSignal('');
  let lastSubmittedCode = '';

  const handleInput = (raw: string) => {
    setValue(raw);
    setPairError(undefined);
    const trimmed = raw.trim();
    if (!trimmed) {
      lastSubmittedCode = '';
      return;
    }
    // 1. Direct full 64-hex key or legacy #pair=<64hex> link
    if (/[0-9a-f]{64}/.test(trimmed)) {
      if (pair(trimmed)) {
        setValue('');
        return;
      }
    }
    // 2. Short-lived QR link pasted directly (#pair-code=<32hex>)
    const qrMatch = /pair-code=([0-9a-f]{32})/i.exec(trimmed);
    if (qrMatch) {
      void redeemPairing({ token: qrMatch[1]!.toLowerCase() }).then((res) => {
        if (res.ok) setValue('');
        else setPairError(res.error);
      });
      return;
    }
    // 3. 6-digit single-use code (auto-redeems as soon as 6 digits are entered)
    const digits = trimmed.replace(/[\s-]+/g, '');
    if (/^\d{6}$/.test(digits)) {
      if (digits === lastSubmittedCode || notice().busy) return;
      lastSubmittedCode = digits;
      void redeemPairing({ code: digits }).then((res) => {
        if (res.ok) {
          setValue('');
          lastSubmittedCode = '';
        } else {
          setPairError(res.error);
        }
      });
      return;
    }
    if (digits.length > 6 && !/^[0-9a-f]+$/i.test(trimmed)) {
      setPairError('Enter the 6-digit code from Settings on your Mac, or a pairing link.');
    }
  };

  const errorText = () => pairError() ?? notice().error;

  return (
    <>
      <Show when={unpaired()}>
        <div class="banner quiet pair">
          <span>
            This browser isn’t paired yet. On your Mac, open <strong>Settings → Pair a device</strong> to scan the QR code, or enter the 6-digit code:
          </span>
          <input
            class="filter"
            inputmode="text"
            autocomplete="one-time-code"
            disabled={notice().busy}
            value={value()}
            placeholder="6-digit code or pairing link"
            aria-label="6-digit pairing code or link"
            onInput={(e) => handleInput(e.currentTarget.value)}
          />
          <Show when={notice().busy}>
            <span class="muted small">Pairing…</span>
          </Show>
          <Show when={!notice().busy ? errorText() : undefined}>
            {(msg) => <span class="card-error">{msg()}</span>}
          </Show>
        </div>
      </Show>
      <Show when={!unpaired() && !notice().busy ? notice().error : undefined}>
        {(msg) => (
          <div class="banner quiet pair">
            <span>{msg()} (This browser is still paired.)</span>
            <button type="button" class="settings-inline-btn" onClick={() => pairNotice.set({ busy: false })}>
              Dismiss
            </button>
          </div>
        )}
      </Show>
    </>
  );
}
