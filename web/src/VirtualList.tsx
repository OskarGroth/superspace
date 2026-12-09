// A chat-style virtual list: only rows near the viewport are in the DOM, each measured
// as it renders. Built on @tanstack/virtual-core's end anchoring, which keeps the view
// at the end while rows are appended or the last one grows (a streaming reply), and
// keeps it still when earlier rows are prepended.

import { createEffect, createMemo, createSignal, For, onSettled, Show, untrack } from 'solid-js';
import type { JSX } from '@solidjs/web';
import { elementScroll, measureElement, observeElementOffset, observeElementRect, Virtualizer } from '@tanstack/virtual-core';

const END_THRESHOLD = 80;
const LOAD_EARLIER_WITHIN = 600;

export interface VirtualListHandle {
  toEnd: () => void;
}

export function VirtualList<T>(props: {
  items: T[];
  key: (item: T) => string;
  /** Called once per row, with that row's current item. */
  children: (item: () => T) => JSX.Element;
  /** Shown above the first row (e.g. "Start of conversation"). */
  edge: string;
  onReachTop?: () => void;
  onEndChange?: (atEnd: boolean) => void;
  handle?: (h: VirtualListHandle) => void;
}) {
  let scroller: HTMLDivElement | undefined;
  const [version, setVersion] = createSignal(0);
  // Virtualizer callbacks can fire while Solid renders; signal on the next microtask.
  let queued = false;
  const changed = () => {
    if (queued) return;
    queued = true;
    queueMicrotask(() => {
      queued = false;
      setVersion((v) => v + 1);
      setTimeout(() => checkEdges(true), 0);
    });
  };

  // Where the view is, from the real scroll position (sizes may still be estimates). Checks run
  // on timers, not animation frames, which browsers pause in hidden tabs.
  let atEnd: boolean | undefined;
  let nearTop = false;
  // A check scheduled just before this list was replaced must not act on the detached one.
  let disposed = false;
  /**
   * Reports reaching or leaving the end, and asks for earlier rows when the top is in
   * reach: on entering that zone, or after the rows changed while there (a page that
   * fits on screen never scrolls). A failed load is retried on the next entry.
   */
  const checkEdges = (rowsChanged = false) => {
    if (!scroller || disposed) return;
    const end = scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop <= END_THRESHOLD;
    if (end !== atEnd) {
      atEnd = end;
      props.onEndChange?.(end);
    }
    const top = scroller.scrollTop < LOAD_EARLIER_WITHIN;
    if (top && (!nearTop || rowsChanged)) props.onReachTop?.();
    nearTop = top;
  };

  // Each options object holds the rows it was made for, so keys always match the count.
  const options = (list: T[]) => ({
    count: list.length,
    getScrollElement: () => scroller ?? null,
    estimateSize: () => 72,
    getItemKey: (i: number) => props.key(list[i]),
    scrollToFn: elementScroll,
    observeElementRect,
    observeElementOffset,
    measureElement,
    overscan: 6,
    paddingStart: 44,
    paddingEnd: 24,
    anchorTo: 'end' as const,
    followOnAppend: true,
    scrollEndThreshold: END_THRESHOLD,
    onChange: changed,
  });
  const virtualizer = new Virtualizer<HTMLDivElement, HTMLDivElement>(options(untrack(() => props.items)));

  onSettled(() => {
    const unmount = virtualizer._didMount();
    virtualizer._willUpdate();
    virtualizer.scrollToEnd();
    setTimeout(() => checkEdges(true), 0);
    props.handle?.({ toEnd: () => virtualizer.scrollToEnd({ behavior: 'smooth' }) });
    // The list itself can shrink (a prompt card or the composer grows below it): stay at the end.
    const resized = new ResizeObserver(() => {
      if (atEnd !== false) virtualizer.scrollToEnd();
      setTimeout(() => checkEdges(true), 0);
    });
    if (scroller) resized.observe(scroller);
    return () => {
      disposed = true;
      resized.disconnect();
      unmount();
    };
  });

  // Rows added, prepended, removed or regrouped: the virtualizer keeps the anchor (end or current row).
  createEffect(
    () => props.items.map(props.key).join('\n'),
    () => {
      virtualizer.setOptions(options(untrack(() => props.items)));
      virtualizer._willUpdate();
      changed();
      // The virtualizer may not report a change (same rows in view), so check the edges here too.
      setTimeout(() => checkEdges(true), 0);
    },
  );

  const byKey = createMemo(() => new Map(props.items.map((item) => [props.key(item), item])));
  const rows = createMemo(() => {
    version();
    byKey();
    return virtualizer.getVirtualItems();
  });
  const total = createMemo(() => {
    version();
    return virtualizer.getTotalSize();
  });

  const onScroll = () => checkEdges();

  return (
    <div class="rows" ref={(el) => (scroller = el)} onScroll={onScroll}>
      <div class="vlist" style={{ height: `${total()}px` }}>
        <div class="list-edge">{props.edge}</div>
        <For each={rows()} keyed={(row) => row.key}>
          {(row) => {
            const item = createMemo(() => byKey().get(String(row().key)));
            return (
              <div
                class="vrow"
                data-index={row().index}
                ref={(el) => {
                  // Refs run before attributes are applied; the virtualizer reads the index to measure.
                  el.dataset.index = String(untrack(() => row().index));
                  virtualizer.measureElement(el);
                }}
                style={{ transform: `translateY(${row().start}px)` }}
              >
                {/* A row whose item just went away (regrouped) renders nothing until the list catches up. */}
                <Show when={item()}>{(it) => props.children(it)}</Show>
              </div>
            );
          }}
        </For>
      </div>
    </div>
  );
}
