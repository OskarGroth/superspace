// The node binary to start long-lived processes (session runners) with.
//
// process.execPath is the resolved binary, which under Homebrew is a versioned Cellar
// path (/opt/homebrew/Cellar/node/26.10.0_1/bin/node). A runner started from it keeps
// that version and fails once the old version is cleaned up. Homebrew's per-formula link
// (<prefix>/opt/<formula>/bin/node) always points at the installed version of that same
// formula, including keg-only node@NN, so new runners pick up upgrades. Running runners
// are unaffected: they keep the binary they loaded.
//
// Version managers (nvm, fnm, Volta, asdf) also give versioned paths but only remove a
// version when asked; SUPERSPACE_NODE overrides the choice for those.

import { existsSync } from 'node:fs';

const CELLAR = /^(.*)\/Cellar\/(node(?:@[\w.]+)?)\/[^/]+\/bin\/node$/;

export function stableNode(execPath = process.execPath, exists: (path: string) => boolean = existsSync, env: NodeJS.ProcessEnv = process.env): string {
  if (env.SUPERSPACE_NODE) return env.SUPERSPACE_NODE;
  const m = CELLAR.exec(execPath);
  if (m) {
    const [, prefix, formula] = m;
    for (const candidate of [`${prefix}/opt/${formula}/bin/node`, formula === 'node' ? `${prefix}/bin/node` : '']) {
      if (candidate && exists(candidate)) return candidate;
    }
  }
  // The host's own binary, unless it has been removed (e.g. cleaned up after an upgrade).
  return exists(execPath) ? execPath : 'node';
}
