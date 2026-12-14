import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { searchWorkspaceCode } from '../server/codeSearch.ts';

describe('searchWorkspaceCode (M18 hardened literal workspace search)', () => {
  const dirs: string[] = [];

  function makeTempDir(prefix: string): string {
    const dir = mkdtempSync(join(tmpdir(), prefix));
    dirs.push(dir);
    return dir;
  }

  afterEach(() => {
    while (dirs.length) {
      const d = dirs.pop()!;
      rmSync(d, { recursive: true, force: true });
    }
  });

  it('finds case-insensitive literal matches with accurate 1-based line/column and caps per-file matches', async () => {
    const root = makeTempDir('superspace-search-');
    mkdirSync(join(root, 'src'), { recursive: true });
    writeFileSync(
      join(root, 'src/demo.ts'),
      [
        'export const first = 1;',
        '  const HostSwitchGen = 42;',
        'const hostSwitchGen2 = 43;',
        'const hostSwitchGen3 = 44;',
        'const hostSwitchGen4 = 45;',
      ].join('\n'),
    );

    const res = await searchWorkspaceCode(root, 'hostSwitchGen');
    expect(res.query).toBe('hostSwitchGen');
    expect(res.matches).toHaveLength(3); // strictly capped at 3 matches per file
    expect(res.matches[0]).toEqual({
      path: 'src/demo.ts',
      line: 2,
      column: 9,
      preview: 'const HostSwitchGen = 42;',
    });
  });

  it('blocks credentials (.env, .pem), symlinks, guardedDirs, binary files, and sanitizes C1/Bidi controls', async () => {
    const root = makeTempDir('superspace-search-sec-');
    const outside = makeTempDir('superspace-outside-');
    const guarded = join(root, 'guarded-secret');
    mkdirSync(guarded, { recursive: true });

    writeFileSync(join(outside, 'secret.txt'), 'needleToken outside\n');
    writeFileSync(join(root, '.env'), 'SECRET=needleToken\n');
    writeFileSync(join(root, 'cert.pem'), 'needleToken private key\n');
    writeFileSync(join(root, '.pem'), 'needleToken bare pem\n');
    writeFileSync(join(guarded, 'token.txt'), 'needleToken guarded\n');
    writeFileSync(join(root, 'bin.dat'), Buffer.from([0x00, 0x01, 0x02, ...Buffer.from('needleToken')]));
    writeFileSync(
      join(root, 'late-bin.dat'),
      Buffer.concat([Buffer.from('needleToken\n'), Buffer.alloc(5000, 0x61), Buffer.from([0x00])]),
    );
    symlinkSync(join(outside, 'secret.txt'), join(root, 'link.txt'));
    writeFileSync(join(root, 'safe.txt'), 'ok \u009b31m\u202eneedleToken clean\n');

    const res = await searchWorkspaceCode(root, 'needleToken', [guarded]);
    expect(res.matches).toHaveLength(1);
    expect(res.matches[0]?.path).toBe('safe.txt');
    expect(res.matches[0]?.preview).not.toMatch(/[\u009b\u202e]/);
    expect(res.matches[0]?.preview).toContain('needleToken');

    // Symlink workspace root itself MUST be rejected
    const linkRoot = join(outside, 'linked-root');
    symlinkSync(root, linkRoot);
    const linkRes = await searchWorkspaceCode(linkRoot, 'needleToken');
    expect(linkRes.matches).toEqual([]);
  });

  it('does not discard valid matches in a batch when candidate cap sets truncation', async () => {
    const root = makeTempDir('superspace-search-cand-');
    writeFileSync(join(root, 'a.txt'), 'multiNeedle\n');
    writeFileSync(join(root, 'b.txt'), 'multiNeedle\n');
    writeFileSync(join(root, 'c.txt'), 'multiNeedle\n');
    writeFileSync(join(root, 'd.txt'), 'other\n');

    const res = await searchWorkspaceCode(root, 'multiNeedle', [], { maxFilesScanned: 3, limit: 10 });
    expect(res.truncated).toBe(true);
    expect(res.matches.length).toBeGreaterThanOrEqual(2);
  });

  it('returns empty for short (< 2 char) queries and enforces total match limit', async () => {
    const root = makeTempDir('superspace-search-cap-');
    writeFileSync(join(root, 'a.txt'), 'alphaToken\n');
    writeFileSync(join(root, 'b.txt'), 'alphaToken\n');

    const shortRes = await searchWorkspaceCode(root, 'a');
    expect(shortRes.matches).toEqual([]);
    expect(shortRes.truncated).toBe(false);

    const capped = await searchWorkspaceCode(root, 'alphaToken', [], { limit: 1 });
    expect(capped.matches).toHaveLength(1);
    expect(capped.truncated).toBe(true);
  });

  it('bounds queries at complete Unicode code points so surrogate pairs are never split into false matches', async () => {
    const root = makeTempDir('superspace-search-unicode-');
    const prefix = 'a'.repeat(119);
    writeFileSync(join(root, 'rocket.txt'), `${prefix}🚀\n`);
    writeFileSync(join(root, 'heli.txt'), `${prefix}🚁\n`);

    const res = await searchWorkspaceCode(root, `${prefix}🚀extra`);
    expect(res.query).toBe(`${prefix}🚀`);
    expect(res.matches.map((m) => m.path)).toEqual(['rocket.txt']);
  });
});
