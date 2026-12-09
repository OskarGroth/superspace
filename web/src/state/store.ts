// A tiny observable value for state that lives outside components: components read it
// through one adapter (web/src/adapter.ts); everything else is plain TypeScript.

export interface Readable<T> {
  get(): T;
  subscribe(listener: () => void): () => void;
}

export class Store<T> implements Readable<T> {
  private value: T;
  private listeners = new Set<() => void>();

  constructor(initial: T) {
    this.value = initial;
  }

  get(): T {
    return this.value;
  }

  set(next: T): void {
    this.value = next;
    // A snapshot: listeners may subscribe while being notified, and shouldn't run in this round.
    for (const l of Array.from(this.listeners)) l();
  }

  update(fn: (value: T) => T): void {
    this.set(fn(this.value));
  }

  subscribe(listener: () => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }
}
