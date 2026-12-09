import { describe, expect, it } from 'vitest';
import { stableNode } from '../server/node.ts';

describe('stableNode', () => {
  const has = (paths: string[]) => (p: string) => paths.includes(p);
  const cellar = '/opt/homebrew/Cellar/node/26.10.0_1/bin/node';

  it("uses the formula's opt link, which follows upgrades", () => {
    expect(stableNode(cellar, has(['/opt/homebrew/opt/node/bin/node', '/opt/homebrew/bin/node']), {})).toBe('/opt/homebrew/opt/node/bin/node');
    expect(stableNode(cellar, has(['/opt/homebrew/bin/node']), {})).toBe('/opt/homebrew/bin/node');
  });

  it('keeps a keg-only node@NN on its own formula', () => {
    expect(stableNode('/usr/local/Cellar/node@24/24.9.0/bin/node', has(['/usr/local/opt/node@24/bin/node', '/usr/local/bin/node']), {})).toBe('/usr/local/opt/node@24/bin/node');
    // Never the plain node formula's binary for a node@NN host.
    expect(stableNode('/usr/local/Cellar/node@24/24.9.0/bin/node', has(['/usr/local/Cellar/node@24/24.9.0/bin/node', '/usr/local/bin/node']), {})).toBe('/usr/local/Cellar/node@24/24.9.0/bin/node');
  });

  it('keeps other installs, and falls back to PATH when the binary is gone', () => {
    expect(stableNode('/Users/x/.nvm/versions/node/v26/bin/node', has(['/Users/x/.nvm/versions/node/v26/bin/node']), {})).toBe('/Users/x/.nvm/versions/node/v26/bin/node');
    expect(stableNode(cellar, has([]), {})).toBe('node');
  });

  it('honours an explicit override', () => {
    expect(stableNode(cellar, has([]), { SUPERSPACE_NODE: '/custom/node' })).toBe('/custom/node');
  });
});
