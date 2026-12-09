// Apple-quiet draggable & keyboard-accessible split-pane divider for the Workbench.
// Solid 2 compliant: never destructures props; cleans up active pointer listeners in onSettled.

import { createSignal, onSettled } from 'solid-js';
import { clampSplitRatio, MAX_SPLIT_RATIO, MIN_SPLIT_RATIO } from './splitLayout.ts';

export interface SplitDividerProps {
  orientation: 'horizontal' | 'vertical';
  ratio: number;
  onChange: (nextRatio: number, committed: boolean) => void;
  onReset?: () => void;
}

const KEYBOARD_STEP = 0.05;
const RESET_RATIO = 0.5;

function roundRatio(value: number): number {
  return Math.round(clampSplitRatio(value) * 10000) / 10000;
}

export function SplitDivider(props: SplitDividerProps) {
  const [dragging, setDragging] = createSignal(false);
  const [hovered, setHovered] = createSignal(false);
  const [focused, setFocused] = createSignal(false);
  let dividerEl: HTMLDivElement | undefined;
  let cancelDrag: (() => void) | undefined;

  onSettled(() => () => cancelDrag?.());

  const computeRatioFromPointer = (ev: PointerEvent, orientation: 'horizontal' | 'vertical'): number | undefined => {
    const parent = dividerEl?.parentElement;
    if (!parent) return undefined;
    const rect = parent.getBoundingClientRect();
    if (orientation === 'horizontal') {
      if (rect.width <= 0) return undefined;
      return roundRatio((ev.clientX - rect.left) / rect.width);
    }
    if (rect.height <= 0) return undefined;
    return roundRatio((ev.clientY - rect.top) / rect.height);
  };

  const resetSplit = () => {
    if (props.onReset) props.onReset();
    else props.onChange(RESET_RATIO, true);
  };

  const onPointerDown = (e: PointerEvent) => {
    if (e.button !== 0) return;
    const el = dividerEl;
    if (!el) return;
    e.preventDefault();
    cancelDrag?.();

    const orientation = props.orientation;
    const pointerId = e.pointerId;
    let lastRatio = roundRatio(props.ratio);

    try {
      el.setPointerCapture(pointerId);
    } catch {
      // Ignore synthetic events where pointer capture is unavailable.
    }

    setDragging(true);

    const onMove = (ev: PointerEvent) => {
      if (ev.pointerId !== pointerId) return;
      const next = computeRatioFromPointer(ev, orientation);
      if (next === undefined) return;
      lastRatio = next;
      props.onChange(next, false);
    };

    const cleanup = () => {
      window.removeEventListener('pointermove', onMove);
      window.removeEventListener('pointerup', onFinish);
      window.removeEventListener('pointercancel', onFinish);
      try {
        if (typeof el.hasPointerCapture === 'function' && el.hasPointerCapture(pointerId)) {
          el.releasePointerCapture(pointerId);
        }
      } catch {
        // Ignore capture release failures after unmount or cancel.
      }
      cancelDrag = undefined;
      setDragging(false);
    };

    const onFinish = (ev: PointerEvent) => {
      if (ev.pointerId !== pointerId) return;
      const finalRatio = computeRatioFromPointer(ev, orientation) ?? lastRatio;
      cleanup();
      props.onChange(finalRatio, true);
    };

    cancelDrag = cleanup;
    window.addEventListener('pointermove', onMove);
    window.addEventListener('pointerup', onFinish);
    window.addEventListener('pointercancel', onFinish);
  };

  const onKeyDown = (e: KeyboardEvent) => {
    const isHorizontal = props.orientation === 'horizontal';
    if ((isHorizontal && e.key === 'ArrowLeft') || (!isHorizontal && e.key === 'ArrowUp')) {
      e.preventDefault();
      props.onChange(roundRatio(props.ratio - KEYBOARD_STEP), true);
      return;
    }
    if ((isHorizontal && e.key === 'ArrowRight') || (!isHorizontal && e.key === 'ArrowDown')) {
      e.preventDefault();
      props.onChange(roundRatio(props.ratio + KEYBOARD_STEP), true);
      return;
    }
    if (e.key === 'Home') {
      e.preventDefault();
      props.onChange(MIN_SPLIT_RATIO, true);
      return;
    }
    if (e.key === 'End') {
      e.preventDefault();
      props.onChange(MAX_SPLIT_RATIO, true);
      return;
    }
    if (e.key === 'Enter' || e.key === '0') {
      e.preventDefault();
      resetSplit();
    }
  };

  return (
    <div
      ref={(el) => (dividerEl = el)}
      role="separator"
      tabindex={0}
      aria-orientation={props.orientation === 'horizontal' ? 'vertical' : 'horizontal'}
      aria-label={props.orientation === 'horizontal' ? 'Resize horizontal split panes' : 'Resize vertical split panes'}
      aria-valuemin={Math.round(MIN_SPLIT_RATIO * 100)}
      aria-valuemax={Math.round(MAX_SPLIT_RATIO * 100)}
      aria-valuenow={Math.round(clampSplitRatio(props.ratio) * 100)}
      title="Drag to resize split · Double-click to reset 50/50"
      class={['wb-split-divider', props.orientation, { dragging: dragging(), hovered: hovered(), focused: focused() }]}
      style={{
        position: 'relative',
        'flex-shrink': '0',
        display: 'flex',
        'align-items': 'center',
        'justify-content': 'center',
        width: props.orientation === 'horizontal' ? '12px' : '100%',
        height: props.orientation === 'horizontal' ? '100%' : '12px',
        cursor: props.orientation === 'horizontal' ? 'col-resize' : 'row-resize',
        'touch-action': 'none',
        'user-select': 'none',
      }}
      onPointerDown={onPointerDown}
      onPointerEnter={() => setHovered(true)}
      onPointerLeave={() => setHovered(false)}
      onFocus={() => setFocused(true)}
      onBlur={() => setFocused(false)}
      onDblClick={resetSplit}
      onKeyDown={onKeyDown}
    >
      <span
        class="wb-split-divider-track"
        aria-hidden="true"
        style={{
          position: 'absolute',
          'pointer-events': 'none',
          width: props.orientation === 'horizontal' ? '1px' : '100%',
          height: props.orientation === 'horizontal' ? '100%' : '1px',
          background: dragging()
            ? 'color-mix(in srgb, var(--accent) 45%, transparent)'
            : hovered() || focused()
              ? 'color-mix(in srgb, var(--accent) 22%, var(--line))'
              : 'var(--line)',
          transition: 'background 140ms ease',
        }}
      />
      <span
        class="wb-split-divider-pill"
        aria-hidden="true"
        style={{
          position: 'relative',
          'pointer-events': 'none',
          width: props.orientation === 'horizontal' ? '2px' : '28px',
          height: props.orientation === 'horizontal' ? '28px' : '2px',
          'border-radius': '999px',
          background: dragging()
            ? 'var(--accent)'
            : hovered() || focused()
              ? 'color-mix(in srgb, var(--accent) 78%, var(--muted))'
              : 'var(--faint)',
          opacity: dragging() ? '1' : hovered() || focused() ? '0.95' : '0.65',
          transform: dragging()
            ? props.orientation === 'horizontal'
              ? 'scaleX(1.5) scaleY(1.12)'
              : 'scaleX(1.12) scaleY(1.5)'
            : 'scale(1)',
          transition: 'background 140ms ease, opacity 140ms ease, transform 140ms ease',
        }}
      />
    </div>
  );
}
