// Reviewing a session's work: its folder's uncommitted changes, and images in its transcript.

import { afterAll, describe, expect, it } from 'vitest';
import { execFileSync } from 'node:child_process';
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, truncateSync, writeFileSync, unlinkSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { changesIn, parseDiff } from '../server/changes.ts';
import { sharedIndexOf } from '../server/isolatedGit.ts';
import { imageFrom } from '../server/images.ts';
import { toEntries } from '../server/entries.ts';

const dirs: string[] = [];
const temp = () => {
  const d = realpathSync(mkdtempSync(join(tmpdir(), 'ss-review-')));
  dirs.push(d);
  return d;
};
afterAll(() => dirs.forEach((d) => rmSync(d, { recursive: true, force: true })));
const git = (cwd: string, ...args: string[]) => execFileSync('git', ['-c', 'user.email=t@t', '-c', 'user.name=t', ...args], { cwd });

describe('changes', () => {
  it('parses a unified diff', () => {
    const files = parseDiff(
      [
        'diff --git a/a.ts b/a.ts',
        'index 1..2 100644',
        '--- a/a.ts',
        '+++ b/a.ts',
        '@@ -1,2 +1,2 @@',
        ' keep',
        '-old',
        '+new',
        '\\ No newline at end of file',
        'diff --git a/x.png b/x.png',
        'Binary files a/x.png and b/x.png differ',
      ].join('\n'),
    );
    expect(files[0]).toMatchObject({ path: 'a.ts', status: 'modified', added: 1, removed: 1, hunks: [{ oldStart: 1, newStart: 1, lines: [' keep', '-old', '+new'] }] });
    expect(files[1]).toMatchObject({ path: 'x.png', binary: true });
  });

  it('lists modified, new, deleted, renamed and untracked files against HEAD, without ignored ones', async () => {
    const dir = temp();
    git(dir, 'init', '-q', '-b', 'main');
    writeFileSync(join(dir, 'keep.ts'), 'one\ntwo\n');
    writeFileSync(join(dir, 'gone.ts'), 'bye\n');
    writeFileSync(join(dir, 'move.ts'), 'a\nb\nc\nd\n');
    writeFileSync(join(dir, '.gitignore'), 'ignored.log\n');
    git(dir, 'add', '.');
    git(dir, 'commit', '-qm', 'init');
    writeFileSync(join(dir, 'keep.ts'), 'one\nTWO\n');
    unlinkSync(join(dir, 'gone.ts'));
    git(dir, 'mv', 'move.ts', 'moved.ts');
    writeFileSync(join(dir, 'räka.md'), '# new\n');
    writeFileSync(join(dir, 'ignored.log'), 'x');
    const c = await changesIn(dir);
    expect(c).toMatchObject({ git: true, root: dir, branch: 'main' });
    const by = Object.fromEntries(c.files.map((f) => [f.path, f]));
    expect(Object.keys(by).sort()).toEqual(['gone.ts', 'keep.ts', 'moved.ts', 'räka.md']);
    expect(by['keep.ts']).toMatchObject({ status: 'modified', added: 1, removed: 1 });
    expect(by['gone.ts']).toMatchObject({ status: 'deleted', removed: 1 });
    expect(by['moved.ts']).toMatchObject({ status: 'renamed', oldPath: 'move.ts' });
    expect(by['räka.md']).toMatchObject({ status: 'added', added: 1, hunks: [{ lines: ['+# new'] }] });
    expect(await changesIn(temp())).toEqual({ git: false, files: [] });
  });

  it('never runs anything the repository configures, and never follows links out', async () => {
    const dir = temp();
    const marker = join(temp(), 'ran');
    git(dir, 'init', '-q');
    writeFileSync(join(dir, 'a.txt'), 'one\n');
    writeFileSync(join(dir, '.gitattributes'), '*.txt diff=evil filter=evil\n*.md filter=x=y\n');
    writeFileSync(join(dir, 'b.md'), 'one\n');
    git(dir, 'add', '.');
    git(dir, 'commit', '-qm', 'init');
    const hook = `touch ${marker}`;
    for (const [k, v] of [
      ['core.fsmonitor', hook],
      ['diff.evil.textconv', hook],
      ['diff.evil.command', hook],
      ['filter.evil.clean', `sh -c '${hook}; cat'`],
      // A driver name with "=" in it, which can't be blanked with -c.
      ['filter.x=y.clean', `sh -c '${hook}; cat'`],
      // A diff that recurses into submodules under their own config.
      ['diff.submodule', 'diff'],
      ['diff.mnemonicPrefix', 'true'],
    ])
      git(dir, 'config', k, v);
    // A hook that runs whenever the index changes.
    writeFileSync(join(dir, '.git', 'hooks', 'post-index-change'), `#!/bin/sh\n${hook}\n`, { mode: 0o755 });
    writeFileSync(join(dir, 'a.txt'), 'two\n');
    writeFileSync(join(dir, 'b.md'), 'two\n');
    const outside = join(temp(), 'secret.txt');
    writeFileSync(outside, 'secret\n');
    symlinkSync(outside, join(dir, 'link.txt'));
    // A submodule with its own filter, and uncommitted work in it.
    const sub = temp();
    git(sub, 'init', '-q');
    writeFileSync(join(sub, 'f.txt'), 'one\n');
    writeFileSync(join(sub, '.gitattributes'), '*.txt filter=subevil\n');
    git(sub, 'add', '.');
    git(sub, 'commit', '-qm', 'init');
    git(dir, '-c', 'protocol.file.allow=always', 'submodule', 'add', '-q', sub, 'sub');
    git(join(dir, 'sub'), 'config', 'filter.subevil.clean', `sh -c '${hook}; cat'`);
    git(join(dir, 'sub'), 'config', 'diff.subdrv.command', hook);
    writeFileSync(join(dir, 'sub', '.gitattributes'), '*.txt filter=subevil diff=subdrv\n');
    writeFileSync(join(dir, 'sub', 'f.txt'), 'two\n');
    rmSync(marker, { force: true }); // Setting up with plain git above may have run the hooks.
    // Settings inherited from the host's environment are cut off too.
    process.env.GIT_CONFIG_PARAMETERS = `'core.fsmonitor'='${hook}'`;
    let c;
    try {
      c = await changesIn(dir);
    } finally {
      delete process.env.GIT_CONFIG_PARAMETERS;
    }
    expect(existsSync(marker)).toBe(false);
    const by = Object.fromEntries(c.files.map((f) => [f.path, f]));
    // The real path despite diff.mnemonicPrefix, and the link as git shows it: its target.
    expect(by['a.txt']).toMatchObject({ status: 'modified', added: 1, removed: 1 });
    expect(by['link.txt'].hunks[0].lines).toEqual([`+${outside}`]);
    expect(by['b.md']).toMatchObject({ status: 'modified' });
  });

  it('refuses an index that points outside the repository', async () => {
    const parent = temp();
    const dir = join(parent, 'repo');
    mkdirSync(join(dir, 'zz', 'secretdir'), { recursive: true });
    mkdirSync(join(parent, 'secretdir'));
    writeFileSync(join(parent, 'secretdir', 'secret.txt'), 'TOPSECRET-OUTSIDE\n');
    git(dir, 'init', '-q');
    writeFileSync(join(dir, 'zz', 'secretdir', 'secret.txt'), 'inside\n');
    git(dir, 'add', '.');
    rmSync(join(dir, 'zz'), { recursive: true });
    // Rename the entry to ../secretdir/secret.txt (same length) and fix the checksum.
    const file = join(dir, '.git', 'index');
    const index = readFileSync(file);
    const at = index.indexOf('zz/secretdir');
    index.write('../secretdir', at);
    createHash('sha1').update(index.subarray(0, index.length - 20)).digest().copy(index, index.length - 20);
    writeFileSync(file, index);
    const c = await changesIn(dir);
    expect(JSON.stringify(c)).not.toContain('TOPSECRET');
    expect(c.note).toMatch(/outside it/);
  });

  it('never hangs or fills memory on special files in the git folder, and never runs a planted git', async () => {
    const dir = temp();
    git(dir, 'init', '-q');
    writeFileSync(join(dir, 'a.txt'), 'a\n');
    git(dir, 'add', '.');
    git(dir, 'commit', '-qm', 'init');
    // A git in the repository, found if PATH looked in the current folder.
    const marker = join(temp(), 'planted');
    writeFileSync(join(dir, 'git'), `#!/bin/sh\ntouch ${marker}\n`, { mode: 0o755 });
    rmSync(join(dir, '.git', 'config'));
    symlinkSync('/dev/zero', join(dir, '.git', 'config'));
    rmSync(join(dir, '.git', 'index'));
    execFileSync('mkfifo', [join(dir, '.git', 'index')]);
    const path = process.env.PATH;
    process.env.PATH = `.:${path}`;
    try {
      const started = Date.now();
      await changesIn(dir);
      expect(Date.now() - started).toBeLessThan(5000);
    } finally {
      process.env.PATH = path;
    }
    expect(existsSync(marker)).toBe(false);
  });

  it('copies only the shared index the index names', async () => {
    const dir = temp();
    git(dir, 'init', '-q');
    writeFileSync(join(dir, 'a.txt'), 'a\n');
    git(dir, 'add', '.');
    git(dir, 'commit', '-qm', 'init');
    // Large sparse decoys: copying them would write gigabytes.
    for (let i = 1; i <= 6; i++) {
      const decoy = join(dir, '.git', `sharedindex.${String(i).padStart(40, '0')}`);
      writeFileSync(decoy, '');
      truncateSync(decoy, 500 * 1024 * 1024);
    }
    writeFileSync(join(dir, 'a.txt'), 'b\n');
    const started = Date.now();
    expect((await changesIn(dir)).files.map((f) => f.path)).toEqual(['a.txt']);
    expect(Date.now() - started).toBeLessThan(3000);
    // Of a split index's sharedindex files, only the one it names is taken.
    const named = 'ab'.repeat(20);
    const index = Buffer.concat([Buffer.from('DIRC....link'), Buffer.from(named, 'hex')]);
    expect(sharedIndexOf(index, ['sharedindex.' + '0'.repeat(40), `sharedindex.${named}`, 'index'])).toBe(`sharedindex.${named}`);
    expect(sharedIndexOf(Buffer.from('DIRC'), ['sharedindex.' + '0'.repeat(40)])).toBeUndefined();
  });

  it('shows a same-size edit made in the same second as the last commit', async () => {
    const dir = temp();
    git(dir, 'init', '-q');
    writeFileSync(join(dir, 'a.txt'), 'a\n');
    git(dir, 'add', '.');
    git(dir, 'commit', '-qm', 'init');
    writeFileSync(join(dir, 'a.txt'), 'b\n');
    expect((await changesIn(dir)).files.map((f) => f.path)).toEqual(['a.txt']);
  });

  it('never fetches missing objects of a partial clone', async () => {
    const src = temp();
    git(src, 'init', '-q');
    writeFileSync(join(src, 'a.txt'), 'a\n');
    writeFileSync(join(src, 'b.txt'), 'b\n');
    git(src, 'add', '.');
    git(src, 'commit', '-qm', 'init');
    git(src, 'config', 'uploadpack.allowFilter', 'true');
    const dir = join(temp(), 'clone');
    git(tmpdir(), 'clone', '-q', '--filter=blob:none', '--no-checkout', `file://${src}`, dir);
    git(dir, 'checkout', '-q', 'HEAD', '--', 'a.txt'); // Fetches a.txt only; b.txt stays missing.
    const marker = join(temp(), 'fetched');
    git(dir, 'config', 'remote.origin.uploadpack', `touch ${marker}; git-upload-pack`);
    const c = await changesIn(dir);
    expect(existsSync(marker)).toBe(false);
    // b.txt is gone from the working tree; its content can't be shown without fetching it.
    expect(c.files.map((f) => f.path)).toContain('b.txt');
  });

  it('shows staged new files in a repository without commits, and counts what isn’t listed', async () => {
    const dir = temp();
    git(dir, 'init', '-q');
    writeFileSync(join(dir, 'staged.ts'), 'x\n');
    git(dir, 'add', 'staged.ts');
    writeFileSync(join(dir, 'loose.ts'), 'y\n');
    const c = await changesIn(dir);
    expect(c.files.map((f) => [f.path, f.status]).sort()).toEqual([
      ['loose.ts', 'added'],
      ['staged.ts', 'added'],
    ]);
    expect(c.more).toBe(false);
    // 310 new files: 300 listed, and "more" says so.
    for (let i = 0; i < 310; i++) writeFileSync(join(dir, `n${i}.txt`), '');
    const many = await changesIn(dir);
    expect([many.files.length, many.more]).toEqual([300, true]);
  });
});

describe('transcript images', () => {
  it('finds an image Oskar sent and one in a tool result by key', async () => {
    const uuid = '11111111-2222-3333-4444-555555555555';
    const other = '99999999-2222-3333-4444-555555555555';
    const png = Buffer.from('png-bytes').toString('base64');
    const rec = {
      type: 'user',
      uuid,
      message: {
        role: 'user',
        content: [
          { type: 'text', text: 'look' },
          { type: 'image', source: { type: 'base64', media_type: 'image/png', data: png } },
          { type: 'tool_result', tool_use_id: 't1', content: [{ type: 'text', text: 'shot' }, { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: png } }] },
        ],
      },
    };
    const file = join(temp(), 't.jsonl');
    writeFileSync(file, JSON.stringify({ type: 'user', uuid: other, message: { role: 'user', content: 'hi' } }) + '\n' + JSON.stringify(rec) + '\n');
    const [user, result] = toEntries(rec as any);
    expect(user).toMatchObject({ kind: 'user', imageKeys: [`${uuid}.1`] });
    expect(result).toMatchObject({ kind: 'tool-result', imageKeys: [`${uuid}.2.1`] });
    expect(await imageFrom(file, `${uuid}.1`)).toEqual({ type: 'image/png', data: Buffer.from('png-bytes') });
    expect((await imageFrom(file, `${uuid}.2.1`))?.type).toBe('image/jpeg');
    expect(await imageFrom(file, `${uuid}.0`)).toBeUndefined(); // a text block
    expect(await imageFrom(file, '../etc/passwd')).toBeUndefined();
    // An image appended later is found too (only the new part is scanned).
    const later = '22222222-2222-3333-4444-555555555555';
    appendFileSync(file, JSON.stringify({ ...rec, uuid: later }) + '\n');
    expect((await imageFrom(file, `${later}.1`))?.type).toBe('image/png');
  });
});
