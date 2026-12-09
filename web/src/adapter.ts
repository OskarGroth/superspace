// The one bridge from plain-TypeScript state (web/src/state) into Solid: a signal that
// follows a store for as long as the component reading it is mounted.

import { createSignal, onSettled } from 'solid-js';
import type { Readable } from './state/store.ts';

export function fromStore<T>(store: Readable<T>): () => T {
  // Boxed, so a value that is itself a function is stored rather than called.
  const [box, setBox] = createSignal({ value: store.get() });
  onSettled(() => {
    // Catch anything that changed before the subscription existed.
    setBox({ value: store.get() });
    return store.subscribe(() => setBox({ value: store.get() }));
  });
  return () => box().value;
}
