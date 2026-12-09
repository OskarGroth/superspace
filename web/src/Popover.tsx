// One quiet control that opens a small panel: the conversation's actions, and the
// mode, model and effort of a message. Escape or a click outside closes it.
// Portals the panel to document.body with viewport-clamped fixed positioning so modals
// with `transform` or `overflow: hidden` never offset or clip it.

import { createEffect, createSignal, onSettled } from 'solid-js';
import { Portal, type JSX } from '@solidjs/web';

export function Popover(props: { label: JSX.Element; title: string; class?: string; up?: boolean; children: JSX.Element; onClose?: () => void }) {
  const [open, setOpenRaw] = createSignal(false);
  const [coords, setCoords] = createSignal<{ left: number; top: number } | undefined>(undefined);
  const setOpen = (v: boolean | ((was: boolean) => boolean)) => {
    const next = typeof v === 'function' ? v(open()) : v;
    setOpenRaw(next);
    if (!next) props.onClose?.();
  };
  let root: HTMLDivElement | undefined;
  let btn: HTMLButtonElement | undefined;
  let panel: HTMLDivElement | undefined;

  const position = () => {
    if (!btn || !panel) return;
    const rect = btn.getBoundingClientRect();
    const pw = panel.offsetWidth || 260;
    const ph = panel.offsetHeight || 160;
    const margin = 12;
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    // Prefer centered when opening upward, right-aligned when opening downward; always clamp inside viewport.
    const desiredLeft = props.up ? rect.left + rect.width / 2 - pw / 2 : rect.right - pw;
    const left = Math.max(margin, Math.min(vw - pw - margin, Math.round(desiredLeft)));
    const preferUp = Boolean(props.up) || rect.bottom + ph + 10 > vh;
    const rawTop = preferUp ? rect.top - ph - 6 : rect.bottom + 6;
    const top = Math.max(margin, Math.min(vh - ph - margin, Math.round(rawTop)));
    setCoords({ left, top });
  };

  createEffect(
    () => open(),
    (isOpen) => {
      if (!isOpen) return;
      queueMicrotask(position);
      const onReflow = () => position();
      window.addEventListener('resize', onReflow);
      window.addEventListener('scroll', onReflow, true);
      return () => {
        window.removeEventListener('resize', onReflow);
        window.removeEventListener('scroll', onReflow, true);
      };
    },
  );

  onSettled(() => {
    const outside = (e: PointerEvent) => {
      const t = e.target as Node | null;
      if (t && (root?.contains(t) || panel?.contains(t))) return;
      setOpen(false);
    };
    const escape = (e: KeyboardEvent) => e.key === 'Escape' && setOpen(false);
    document.addEventListener('pointerdown', outside);
    document.addEventListener('keydown', escape);
    return () => {
      document.removeEventListener('pointerdown', outside);
      document.removeEventListener('keydown', escape);
    };
  });
  return (
    <div class={['popover', props.class, { up: props.up }]} ref={(el) => (root = el)}>
      <button
        ref={(el) => (btn = el)}
        type="button"
        class="popover-button"
        title={props.title}
        aria-haspopup="true"
        aria-expanded={open() ? 'true' : 'false'}
        onClick={() => setOpen((v) => !v)}
      >
        {props.label}
      </button>
      {/* Portaled to document.body and kept mounted while closed so pickers retain state and transformed/clipping modals never clip it. */}
      <Portal>
        <div
          ref={(el) => (panel = el)}
          class="popover-panel is-portaled"
          hidden={!open()}
          style={coords() ? { left: `${coords()!.left}px`, top: `${coords()!.top}px` } : undefined}
          onClick={(e) => (e.target as Element).closest('button:not([data-keep-open])') && setOpen(false)}
        >
          {props.children}
        </div>
      </Portal>
    </div>
  );
}
