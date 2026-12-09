// URL hash routing for the Living Surface:
// - Default (`#`, `#/`, empty) -> Construct Living Surface
// - `#/s/<sessionId>` -> focuses that session inside the Living Surface
// - `#/import` -> opens the Import conversation modal inside the Living Surface
// - `#/triage` -> opens the transient Needs You triage queue
// Legacy routes (`#/tasks`, `#/desk`, `#/threads`, `#/new`) normalize cleanly back to the Living Surface.

import { Store } from './store.ts';

export const CONSTRUCT = 'construct';
export const IMPORT = 'import';
export const TRIAGE = 'triage';

const LEGACY_HASHES = new Set(['#/tasks', '#/desk', '#/threads', '#/new', '#/construct']);

function read(): string {
  const hash = location.hash;
  if (!hash || hash === '#' || hash === '#/') return CONSTRUCT;
  if (LEGACY_HASHES.has(hash)) {
    try {
      history.replaceState(null, '', `${location.pathname}${location.search}`);
    } catch {
      // Ignore history errors in restricted contexts.
    }
    return CONSTRUCT;
  }
  if (hash === '#/import') return IMPORT;
  if (hash === '#/triage' || hash === '#triage') return TRIAGE;
  return decodeURIComponent(hash.match(/^#\/s\/(.+)$/)?.[1] ?? '') || CONSTRUCT;
}

export const route = new Store<string>(read());
addEventListener('hashchange', () => route.set(read()));

export function select(id: string): void {
  if (!id || id === CONSTRUCT) {
    if (location.hash) location.hash = '';
    route.set(CONSTRUCT);
  } else if (id === IMPORT) {
    location.hash = '#/import';
  } else if (id === TRIAGE) {
    location.hash = '#/triage';
  } else {
    location.hash = `#/s/${encodeURIComponent(id)}`;
  }
}
