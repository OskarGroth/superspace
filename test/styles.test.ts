// Merges have twice dropped a closing brace here, which nests every later rule (browsers
// accept CSS nesting) instead of failing loudly. Checks every stylesheet under web/src/styles/.

import { describe, expect, it } from 'vitest';
import { readdirSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';

const stylesDir = fileURLToPath(new URL('../web/src/styles', import.meta.url));
const files = [
  fileURLToPath(new URL('../web/src/styles.css', import.meta.url)),
  ...readdirSync(stylesDir)
    .filter((f) => f.endsWith('.css'))
    .sort()
    .map((f) => join(stylesDir, f)),
];

describe('styles', () => {
  for (const file of files) {
    it(`${file.split('/web/src/')[1]} closes every block it opens and never nests a top-level rule`, () => {
      const css = readFileSync(file, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '');
      let depth = 0;
      let atRule = 0;
      for (const line of css.split('\n')) {
        // A rule starting at column 0 while inside a non-@ block is a lost brace.
        if (/^[^\s@}]/.test(line) && line.includes('{')) expect(depth - atRule, line).toBe(0);
        for (const ch of line) {
          if (ch === '{') {
            if (depth === 0 && line.trimStart().startsWith('@')) atRule = 1;
            depth++;
          } else if (ch === '}') {
            depth--;
            if (depth === 0) atRule = 0;
          }
        }
        expect(depth).toBeGreaterThanOrEqual(0);
      }
      expect(depth).toBe(0);
    });
  }
});
