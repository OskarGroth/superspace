// Tests for Milestone 6 Track A: per-turn hidden-ref checkpoints, safe revert with
// pre-revert safety checkpoint, explicit local commits, bb-style diff tiering, and workspace leases.

import { afterEach, describe, expect, it } from 'vitest';
import { execFileSync } from 'node:child_process';
import {
  existsSync,
  linkSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import {
  AUTO_DIFF_LINES,
  TOO_LARGE_DIFF_LINES,
  applyDiffTiering,
  changesIn,
} from '../server/changes.ts';
import {
  CheckpointError,
  captureBaselineIfEmpty,
  captureCheckpoint,
  checkpointDiff,
  commitChanges,
  listCheckpoints,
  pruneScratchIndexes,
  restoreCheckpoint,
  withWorkspaceLease,
} from '../server/checkpoints.ts';
import {
  beginCheckoutActivity,
  CheckoutBusyError,
  isCheckoutReserved,
  withCheckoutReservation,
  writeFreshFileConfined,
} from '../server/checkoutLock.ts';
import { createWorktree } from '../server/worktrees.ts';

const tempDirs: string[] = [];

function makeTempDir(prefix = 'superspace-cp-'): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

function git(cwd: string, ...args: string[]): string {
  return execFileSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test User',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test User',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    },
  }).trim();
}

function makeRepo(prefix = 'superspace-cp-repo-'): string {
  const repo = makeTempDir(prefix);
  git(repo, 'init', '-q', '-b', 'main');
  writeFileSync(join(repo, 'README.md'), '# Superspace\n');
  mkdirSync(join(repo, 'src'), { recursive: true });
  writeFileSync(join(repo, 'src', 'app.ts'), 'export const v = 1;\n');
  writeFileSync(join(repo, 'src', 'remove-me.ts'), 'export const bye = true;\n');
  git(repo, 'add', '.');
  git(repo, 'commit', '-q', '-m', 'initial commit');
  return repo;
}

function linesOf(count: number, prefix = 'line'): string {
  const out: string[] = [];
  for (let i = 1; i <= count; i++) out.push(`${prefix}-${i}`);
  return out.join('\n') + '\n';
}

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
  }
});

describe('captureCheckpoint', () => {
  it('writes hidden refs without mutating real .git/index, HEAD, branches, or stash', async () => {
    const repo = makeRepo();
    const headBefore = git(repo, 'rev-parse', 'HEAD');
    const branchesBefore = git(repo, 'branch', '--list');
    const stashesBefore = git(repo, 'stash', 'list');

    // Stage one edit in the real index, and leave another edit unstaged + an untracked file.
    writeFileSync(join(repo, 'README.md'), '# Staged Edit\n');
    git(repo, 'add', 'README.md');
    writeFileSync(join(repo, 'src', 'app.ts'), 'export const v = 2;\n');
    writeFileSync(join(repo, 'untracked.txt'), 'brand new\n');

    const statusBefore = git(repo, 'status', '--porcelain');
    const indexBytesBefore = readFileSync(join(repo, '.git', 'index'));

    const cp = await captureCheckpoint(repo, 'sess-alpha_01', 'turn');
    expect(cp).toBeDefined();
    expect(cp).toMatchObject({
      turn: 1,
      ref: 'refs/superspace/checkpoints/sess-alpha_01/1',
      headOid: headBefore,
      branch: 'main',
      reason: 'turn',
      filesChanged: 3,
      added: 3,
      removed: 2,
    });

    // Real git state must be completely untouched.
    expect(readFileSync(join(repo, '.git', 'index'))).toEqual(indexBytesBefore);
    expect(git(repo, 'status', '--porcelain')).toBe(statusBefore);
    expect(git(repo, 'rev-parse', 'HEAD')).toBe(headBefore);
    expect(git(repo, 'branch', '--list')).toBe(branchesBefore);
    expect(git(repo, 'stash', 'list')).toBe(stashesBefore);
    expect(git(repo, 'rev-parse', 'refs/superspace/checkpoints/sess-alpha_01/1')).toBe(cp!.oid);
  });

  it('uses the clean-HEAD fast path without creating a scratch index, and deduplicates unchanged turns', async () => {
    const repo = makeRepo();
    const headOid = git(repo, 'rev-parse', 'HEAD');
    const headTree = git(repo, 'rev-parse', 'HEAD^{tree}');

    const cp1 = await captureCheckpoint(repo, 'sess-clean', 'turn');
    expect(cp1).toBeDefined();
    expect(cp1!.turn).toBe(1);
    expect(cp1!.filesChanged).toBe(0);
    expect(git(repo, 'rev-parse', `${cp1!.oid}^{tree}`)).toBe(headTree);
    // Clean-HEAD fast path never writes a scratch index.
    expect(existsSync(join(repo, '.git', 'superspace-checkpoint-indexes'))).toBe(false);

    // Second turn with identical tree & HEAD is deduplicated (returns undefined).
    const dup = await captureCheckpoint(repo, 'sess-clean', 'turn');
    expect(dup).toBeUndefined();

    // Manual & pre-revert still capture unconditionally even when tree is unchanged.
    const manual = await captureCheckpoint(repo, 'sess-clean', 'manual');
    expect(manual).toBeDefined();
    expect(manual!.turn).toBe(2);
    expect(manual!.reason).toBe('manual');
    expect(manual!.headOid).toBe(headOid);

    const preRevert = await captureCheckpoint(repo, 'sess-clean', 'pre-revert');
    expect(preRevert).toBeDefined();
    expect(preRevert!.turn).toBe(3);
    expect(preRevert!.reason).toBe('pre-revert');

    const listed = await listCheckpoints(repo, 'sess-clean');
    expect(listed.checkpoints.map((c) => [c.turn, c.reason])).toEqual([
      [1, 'turn'],
      [2, 'manual'],
      [3, 'pre-revert'],
    ]);
  });

  it('returns undefined cleanly on non-git, commitless, reftable, and unsafe-config repos; rejects invalid sessionId', async () => {
    const nonGit = makeTempDir('ss-nongit-');
    expect(await captureCheckpoint(nonGit, 'sess-1', 'turn')).toBeUndefined();

    const commitless = makeTempDir('ss-empty-');
    git(commitless, 'init', '-q');
    expect(await captureCheckpoint(commitless, 'sess-1', 'turn')).toBeUndefined();

    const reftable = makeRepo('ss-reftable-');
    mkdirSync(join(reftable, '.git', 'reftable'));
    expect(await captureCheckpoint(reftable, 'sess-1', 'turn')).toBeUndefined();

    const unsafeCfg = makeRepo('ss-unsafe-');
    writeFileSync(
      join(unsafeCfg, '.git', 'config'),
      readFileSync(join(unsafeCfg, '.git', 'config'), 'utf8') + '\n[include]\n\tpath = /tmp/evil\n',
    );
    expect(await captureCheckpoint(unsafeCfg, 'sess-1', 'turn')).toBeUndefined();

    const validRepo = makeRepo('ss-badid-');
    await expect(captureCheckpoint(validRepo, '../evil', 'turn')).rejects.toMatchObject({
      name: 'Error',
      status: 400,
    });
  });

  it('prunes scratch indexes when >32 files exist or mtime >14 days old, and refuses symlinked index dir', async () => {
    const dir = makeTempDir('ss-prune-');
    const now = Date.now();
    const oldMs = now - 15 * 24 * 60 * 60 * 1000;

    // Create 35 fresh files + 3 expired files.
    for (let i = 0; i < 35; i++) {
      const f = join(dir, `fresh-${String(i).padStart(2, '0')}`);
      writeFileSync(f, `idx-${i}`);
      const t = new Date(now - (40 - i) * 1000);
      utimesSync(f, t, t);
    }
    for (let i = 0; i < 3; i++) {
      const f = join(dir, `expired-${i}`);
      writeFileSync(f, 'old');
      const t = new Date(oldMs);
      utimesSync(f, t, t);
    }

    const removed = await pruneScratchIndexes(dir, { now, keepFile: 'fresh-00' });
    expect(removed).toBe(6); // 3 expired + 3 oldest fresh (skipping keepFile fresh-00)
    const remaining = readdirSync(dir);
    expect(remaining.length).toBe(32);
    expect(remaining).toContain('fresh-00');
    expect(remaining.some((n) => n.startsWith('expired-'))).toBe(false);

    // Symlinked superspace-checkpoint-indexes dir is refused.
    const repo = makeRepo('ss-symidx-');
    const outside = makeTempDir('ss-symidx-out-');
    symlinkSync(outside, join(repo, '.git', 'superspace-checkpoint-indexes'));
    writeFileSync(join(repo, 'README.md'), '# dirty\n');
    await expect(captureCheckpoint(repo, 'sess-sym', 'turn')).rejects.toBeInstanceOf(CheckpointError);
    expect(readdirSync(outside)).toEqual([]);
  });

  it('excludes .superspace/worktrees from captured snapshots', async () => {
    const repo = makeRepo();
    mkdirSync(join(repo, '.superspace', 'worktrees', 'wt1'), { recursive: true });
    writeFileSync(join(repo, '.superspace', 'worktrees', 'wt1', 'secret.txt'), 'do not include\n');
    writeFileSync(join(repo, 'README.md'), '# Updated\n');

    const cp = await captureCheckpoint(repo, 'sess-excl', 'turn');
    expect(cp).toBeDefined();
    const diff = await checkpointDiff(repo, 'sess-excl', 1);
    expect(diff.files.map((f) => f.path)).toEqual(['README.md']);
  });

  it('never executes hooks, fsmonitor, or LFS clean filters during captureCheckpoint', async () => {
    const repo = makeRepo('ss-hook-cp-');
    const marker = join(makeTempDir('ss-hook-cp-mark-'), 'ran');
    writeFileSync(join(repo, '.gitattributes'), '*.bin filter=lfs\n');
    writeFileSync(join(repo, 'blob.bin'), 'v1\n');
    git(repo, 'add', '.gitattributes', 'blob.bin');
    git(repo, 'commit', '-q', '-m', 'add lfs attr');

    git(repo, 'config', 'core.fsmonitor', `touch "${marker}"`);
    git(repo, 'config', 'filter.lfs.clean', `sh -c 'touch "${marker}"; cat'`);
    git(repo, 'config', 'filter.lfs.required', 'true');
    writeFileSync(join(repo, '.git', 'hooks', 'post-index-change'), `#!/bin/sh\ntouch "${marker}"\n`, { mode: 0o755 });

    writeFileSync(join(repo, 'blob.bin'), 'v2\n');
    const cp = await captureCheckpoint(repo, 'sess-safe-cp', 'turn');
    expect(cp).toBeDefined();
    expect(existsSync(marker)).toBe(false);
  });
});

describe('listCheckpoints & checkpointDiff', () => {
  it('lists checkpoints ascending by turn (including packed refs) and diffs incrementally with on-demand loading', async () => {
    const repo = makeRepo();
    const mediumBody = linesOf(650, 'med');

    // Turn 1: modify app.ts and add medium.txt (650 lines -> on_demand).
    writeFileSync(join(repo, 'src', 'app.ts'), 'export const v = 2;\n');
    writeFileSync(join(repo, 'medium.txt'), mediumBody);
    const cp1 = await captureCheckpoint(repo, 'sess-diff', 'turn');
    expect(cp1).toBeDefined();

    // Turn 2: edit README.md only.
    writeFileSync(join(repo, 'README.md'), '# Superspace v2\nMore details\n');
    const cp2 = await captureCheckpoint(repo, 'sess-diff', 'turn');
    expect(cp2).toBeDefined();

    // Pack all refs to verify packed-refs discovery works identically to loose refs.
    git(repo, 'pack-refs', '--all');

    const listed = await listCheckpoints(repo, 'sess-diff');
    expect(listed.git).toBe(true);
    expect(listed.branch).toBe('main');
    expect(listed.checkpoints.map((c) => c.turn)).toEqual([1, 2]);
    expect(listed.checkpoints[0].filesChanged).toBe(2);
    expect(listed.checkpoints[1].filesChanged).toBe(1);

    // Turn 1 diff vs HEAD: src/app.ts is auto, medium.txt is on_demand with empty hunks.
    const d1 = await checkpointDiff(repo, 'sess-diff', 1);
    const by1 = Object.fromEntries(d1.files.map((f) => [f.path, f]));
    expect(Object.keys(by1).sort()).toEqual(['medium.txt', 'src/app.ts']);
    expect(by1['src/app.ts']).toMatchObject({ tier: 'auto', added: 1, removed: 1 });
    expect(by1['src/app.ts'].hunks.length).toBeGreaterThan(0);
    expect(by1['medium.txt']).toMatchObject({ tier: 'on_demand', added: 650, totalLines: 650, hunks: [] });

    // Single-file on-demand load for medium.txt in Turn 1 populates full hunks!
    const d1Single = await checkpointDiff(repo, 'sess-diff', 1, { file: 'medium.txt' });
    expect(d1Single.files).toHaveLength(1);
    expect(d1Single.files[0]).toMatchObject({ path: 'medium.txt', tier: 'auto', added: 650, totalLines: 650 });
    expect(d1Single.files[0].hunks.length).toBeGreaterThan(0);

    // Turn 2 diff vs Turn 1 shows ONLY README.md!
    const d2 = await checkpointDiff(repo, 'sess-diff', 2);
    expect(d2.files.map((f) => f.path)).toEqual(['README.md']);
    expect(d2.files[0]).toMatchObject({ tier: 'auto', added: 2, removed: 1 });

    // Rejects path traversal in file param.
    await expect(checkpointDiff(repo, 'sess-diff', 1, { file: '../escape.txt' })).rejects.toMatchObject({ status: 400 });
  });
});

describe('restoreCheckpoint', () => {
  it('restores modified/deleted files, deletes later untracked files, preserves nested git repos, and supports undo via pre-revert safety checkpoint', async () => {
    const repo = makeRepo();

    // Plant a nested git repository inside the workspace (must NEVER be deleted on revert!).
    const nested = join(repo, 'vendor-subrepo');
    mkdirSync(nested, { recursive: true });
    git(nested, 'init', '-q');
    writeFileSync(join(nested, 'nested.txt'), 'keep me\n');
    git(nested, 'add', '.');
    git(nested, 'commit', '-q', '-m', 'nested init');

    // Turn 1: modify app.ts, delete remove-me.ts, add turn1-note.txt.
    writeFileSync(join(repo, 'src', 'app.ts'), 'export const v = 10;\n');
    rmSync(join(repo, 'src', 'remove-me.ts'));
    writeFileSync(join(repo, 'turn1-note.txt'), 'from turn 1\n');
    const cp1 = await captureCheckpoint(repo, 'sess-revert', 'turn');
    expect(cp1!.turn).toBe(1);

    // Turn 2: overwrite app.ts again, delete turn1-note.txt, add extra untracked files.
    writeFileSync(join(repo, 'src', 'app.ts'), 'export const v = 99;\n');
    rmSync(join(repo, 'turn1-note.txt'));
    mkdirSync(join(repo, 'extra', 'deep'), { recursive: true });
    writeFileSync(join(repo, 'extra', 'deep', 'junk.txt'), 'remove on revert\n');
    writeFileSync(join(repo, 'extra-root.txt'), 'also remove\n');
    const cp2 = await captureCheckpoint(repo, 'sess-revert', 'turn');
    expect(cp2!.turn).toBe(2);

    // Revert to Turn 1.
    const reverted = await restoreCheckpoint(repo, 'sess-revert', 1);
    expect(reverted.ok).toBe(true);
    expect(reverted.revertedToTurn).toBe(1);
    expect(reverted.revertedToOid).toBe(cp1!.oid);
    expect(reverted.removedUntracked).toBe(2);
    expect(reverted.safetyCheckpoint).toBeDefined();
    expect(reverted.safetyCheckpoint!.reason).toBe('pre-revert');
    expect(reverted.safetyCheckpoint!.turn).toBe(3);

    // Working tree matches Turn 1.
    expect(readFileSync(join(repo, 'src', 'app.ts'), 'utf8')).toBe('export const v = 10;\n');
    expect(existsSync(join(repo, 'src', 'remove-me.ts'))).toBe(false);
    expect(readFileSync(join(repo, 'turn1-note.txt'), 'utf8')).toBe('from turn 1\n');
    expect(existsSync(join(repo, 'extra', 'deep', 'junk.txt'))).toBe(false);
    expect(existsSync(join(repo, 'extra-root.txt'))).toBe(false);

    // Nested git repository is preserved untouched!
    expect(readFileSync(join(nested, 'nested.txt'), 'utf8')).toBe('keep me\n');
    expect(existsSync(join(nested, '.git'))).toBe(true);

    // Undo the revert by reverting to the automatic pre-revert safety checkpoint (Turn 3)!
    const undone = await restoreCheckpoint(repo, 'sess-revert', reverted.safetyCheckpoint!.turn);
    expect(undone.ok).toBe(true);
    expect(readFileSync(join(repo, 'src', 'app.ts'), 'utf8')).toBe('export const v = 99;\n');
    expect(existsSync(join(repo, 'turn1-note.txt'))).toBe(false);
    expect(readFileSync(join(repo, 'extra', 'deep', 'junk.txt'), 'utf8')).toBe('remove on revert\n');
    expect(readFileSync(join(repo, 'extra-root.txt'), 'utf8')).toBe('also remove\n');
    expect(readFileSync(join(nested, 'nested.txt'), 'utf8')).toBe('keep me\n');
  });

  it('refuses symlink escape during restore without touching outside files', async () => {
    const repo = makeRepo('ss-sym-revert-');
    const outside = makeTempDir('ss-sym-outside-');
    const victim = join(outside, 'app.ts');
    writeFileSync(victim, 'DO NOT OVERWRITE\n');

    // Capture Turn 1 with real src/app.ts.
    writeFileSync(join(repo, 'src', 'app.ts'), 'export const v = 2;\n');
    const cp1 = await captureCheckpoint(repo, 'sess-sym-rev', 'turn');
    expect(cp1).toBeDefined();

    // Replace `src` directory with a symlink pointing outside the repo.
    rmSync(join(repo, 'src'), { recursive: true, force: true });
    symlinkSync(outside, join(repo, 'src'));

    await expect(restoreCheckpoint(repo, 'sess-sym-rev', 1)).rejects.toMatchObject({ status: 400 });
    expect(readFileSync(victim, 'utf8')).toBe('DO NOT OVERWRITE\n');
  });
});

describe('commitChanges', () => {
  it('commits cleanly, enforces expectedBranch drift (409), rejects empty message/clean tree (400), and never runs repo hooks', async () => {
    const repo = makeRepo('ss-commit-');
    const marker = join(makeTempDir('ss-hook-marker-'), 'hook-ran');

    // Plant hostile hooks that write a sentinel file AND fail with exit 1 if ever executed.
    for (const hookName of ['pre-commit', 'commit-msg', 'post-commit']) {
      writeFileSync(
        join(repo, '.git', 'hooks', hookName),
        `#!/bin/sh\ntouch "${marker}"\nexit 1\n`,
        { mode: 0o755 },
      );
    }

    // Empty message rejected with 400.
    await expect(commitChanges(repo, { message: '   ' })).rejects.toMatchObject({ status: 400 });
    // Overlong message rejected with 400.
    await expect(commitChanges(repo, { message: 'x'.repeat(4001) })).rejects.toMatchObject({ status: 400 });
    // Clean tree rejected with 400.
    await expect(commitChanges(repo, { message: 'nothing changed' })).rejects.toMatchObject({ status: 400 });

    // Make changes.
    writeFileSync(join(repo, 'src', 'app.ts'), 'export const v = 42;\n');
    writeFileSync(join(repo, 'added.txt'), 'hello\n');

    // Branch drift check -> 409.
    await expect(commitChanges(repo, { message: 'feat: drift', expectedBranch: 'other-branch' })).rejects.toMatchObject({
      status: 409,
    });

    // Valid commit succeeds inside Seatbelt with hooks disabled.
    const committed = await commitChanges(repo, { message: 'feat: update app\n\nBody line', expectedBranch: 'main' });
    expect(committed).toMatchObject({
      ok: true,
      branch: 'main',
      summary: 'feat: update app',
      filesCommitted: 2,
    });
    expect(committed.oid).toMatch(/^[0-9a-f]{40}$/);
    expect(git(repo, 'rev-parse', 'HEAD')).toBe(committed.oid);
    expect(git(repo, 'status', '--porcelain')).toBe('');
    expect(existsSync(marker)).toBe(false);
  });
});

describe('changesIn diff tiering & applyDiffTiering', () => {
  it('tiers auto (<=500), on_demand (501..20k + single-file load), and too_large (>20k) for both tracked and untracked files', async () => {
    const repo = makeRepo('ss-tier-');
    writeFileSync(join(repo, 'small.txt'), 'old\n');
    writeFileSync(join(repo, 'medium.txt'), 'init\n');
    writeFileSync(join(repo, 'huge.txt'), 'init\n');
    git(repo, 'add', '.');
    git(repo, 'commit', '-q', '-m', 'add tier fixtures');

    writeFileSync(join(repo, 'small.txt'), linesOf(10, 'small'));
    writeFileSync(join(repo, 'medium.txt'), linesOf(650, 'med'));
    writeFileSync(join(repo, 'huge.txt'), linesOf(TOO_LARGE_DIFF_LINES + 500, 'huge'));
    writeFileSync(join(repo, 'untracked-med.txt'), linesOf(600, 'umed'));
    writeFileSync(join(repo, 'untracked-huge.txt'), linesOf(TOO_LARGE_DIFF_LINES + 100, 'uhuge'));

    const overview = await changesIn(repo);
    const by = Object.fromEntries(overview.files.map((f) => [f.path, f]));

    // <= 500 -> auto with hunks
    expect(by['small.txt']).toMatchObject({ tier: 'auto', added: 10, removed: 1, totalLines: 11 });
    expect(by['small.txt'].hunks.length).toBeGreaterThan(0);

    // 501..20,000 -> on_demand with empty hunks
    expect(by['medium.txt']).toMatchObject({ tier: 'on_demand', added: 650, removed: 1, totalLines: 651, hunks: [] });
    expect(by['medium.txt'].truncated).toBeUndefined();
    expect(by['untracked-med.txt']).toMatchObject({ tier: 'on_demand', added: 600, totalLines: 600, hunks: [] });

    // > 20,000 -> too_large with empty hunks and truncated: true
    expect(by['huge.txt']).toMatchObject({ tier: 'too_large', hunks: [], truncated: true });
    expect(by['huge.txt'].totalLines!).toBeGreaterThan(TOO_LARGE_DIFF_LINES);
    expect(by['untracked-huge.txt']).toMatchObject({ tier: 'too_large', hunks: [], truncated: true });

    // Single-file on-demand load for tracked medium.txt -> full hunks with tier: 'auto'.
    const medLoaded = await changesIn(repo, { file: 'medium.txt' });
    expect(medLoaded.files).toHaveLength(1);
    expect(medLoaded.files[0]).toMatchObject({ path: 'medium.txt', tier: 'auto', added: 650, removed: 1, totalLines: 651 });
    expect(medLoaded.files[0].hunks.length).toBeGreaterThan(0);

    // Single-file on-demand load for untracked-med.txt -> full hunks with tier: 'auto'.
    const uMedLoaded = await changesIn(repo, { file: 'untracked-med.txt' });
    expect(uMedLoaded.files).toHaveLength(1);
    expect(uMedLoaded.files[0]).toMatchObject({ path: 'untracked-med.txt', tier: 'auto', added: 600, totalLines: 600 });
    expect(uMedLoaded.files[0].hunks[0].lines).toHaveLength(600);

    // Single-file request for >20k file stays too_large.
    const hugeLoaded = await changesIn(repo, { file: 'huge.txt' });
    expect(hugeLoaded.files).toHaveLength(1);
    expect(hugeLoaded.files[0]).toMatchObject({ path: 'huge.txt', tier: 'too_large', hunks: [], truncated: true });

    // Path traversal in opts.file is rejected cleanly.
    const escaped = await changesIn(repo, { file: '../secret.txt' });
    expect(escaped.files).toEqual([]);
    expect(escaped.note).toMatch(/Invalid/);

    // Standalone applyDiffTiering boundary check (500 vs 501 vs 20001).
    const tiered = applyDiffTiering([
      { path: 'exact500.ts', status: 'modified', added: AUTO_DIFF_LINES, removed: 0, hunks: [{ oldStart: 1, oldLines: 0, newStart: 1, newLines: 1, lines: ['+a'] }] },
      { path: 'over500.ts', status: 'modified', added: AUTO_DIFF_LINES + 1, removed: 0, hunks: [{ oldStart: 1, oldLines: 0, newStart: 1, newLines: 1, lines: ['+a'] }] },
      { path: 'over20k.ts', status: 'modified', added: TOO_LARGE_DIFF_LINES + 1, removed: 0, hunks: [{ oldStart: 1, oldLines: 0, newStart: 1, newLines: 1, lines: ['+a'] }] },
    ]);
    expect(tiered[0]).toMatchObject({ tier: 'auto', totalLines: 500 });
    expect(tiered[0].hunks).toHaveLength(1);
    expect(tiered[1]).toMatchObject({ tier: 'on_demand', totalLines: 501, hunks: [] });
    expect(tiered[2]).toMatchObject({ tier: 'too_large', totalLines: 20001, hunks: [], truncated: true });
  });
});

describe('withWorkspaceLease', () => {
  it('serializes concurrent operations strictly FIFO and recovers after errors', async () => {
    const events: string[] = [];
    const p1 = withWorkspaceLease('repo-key', async () => {
      events.push('1:start');
      await new Promise((r) => setTimeout(r, 40));
      events.push('1:end');
      return 'one';
    });
    const p2 = withWorkspaceLease('repo-key', async () => {
      events.push('2:start');
      throw new Error('boom');
    });
    const p3 = withWorkspaceLease('repo-key', async () => {
      events.push('3:start');
      await new Promise((r) => setTimeout(r, 10));
      events.push('3:end');
      return 'three';
    });

    expect(await p1).toBe('one');
    await expect(p2).rejects.toThrow('boom');
    expect(await p3).toBe('three');
    expect(events).toEqual(['1:start', '1:end', '2:start', '3:start', '3:end']);

    // Concurrent real checkpoint captures serialize cleanly without index.lock races.
    const repo = makeRepo('ss-lease-');
    writeFileSync(join(repo, 'README.md'), '# concurrent\n');
    const results = await Promise.all([
      captureCheckpoint(repo, 'sess-conc', 'manual'),
      captureCheckpoint(repo, 'sess-conc', 'manual'),
      captureCheckpoint(repo, 'sess-conc', 'manual'),
    ]);
    expect(results.map((r) => r?.turn).sort((a, b) => (a ?? 0) - (b ?? 0))).toEqual([1, 2, 3]);
  });

  it('hardens checkpoints, revert, and commit against worktree excludes, symbolic refs, option injection, force-staged ignored files, nested repos, and checkout locks', async () => {
    const repo = makeRepo('ss-hardened-');

    // 1. Works cleanly when `.superspace/worktrees/` is in `.git/info/exclude` AND a real worktree exists!
    const wt = await createWorktree(repo, 'wtcoexist001');
    expect(existsSync(wt.worktreeRoot)).toBe(true);
    const baseline = await captureBaselineIfEmpty(repo, 'sess-hard');
    expect(baseline?.turn).toBe(1);
    expect(await captureBaselineIfEmpty(repo, 'sess-hard')).toBeUndefined();

    writeFileSync(join(repo, 'README.md'), '# after turn 1\n');
    const cp2 = await captureCheckpoint(repo, 'sess-hard', 'turn');
    expect(cp2?.turn).toBe(2);

    // 2. Planted loose symbolic ref under checkpoints/ must NEVER move `main`!
    const mainBefore = git(repo, 'rev-parse', 'refs/heads/main');
    const symRefPath = join(repo, '.git', 'refs', 'superspace', 'checkpoints', 'sess-hard', '3');
    mkdirSync(dirname(symRefPath), { recursive: true });
    writeFileSync(symRefPath, 'ref: refs/heads/main\n');
    writeFileSync(join(repo, 'README.md'), '# after symref attempt\n');
    const cpAfterSym = await captureCheckpoint(repo, 'sess-hard', 'turn');
    expect(cpAfterSym?.turn).toBe(4);
    expect(git(repo, 'rev-parse', 'refs/heads/main')).toBe(mainBefore);

    // 3. Forged trailer `headOid: "--output=/tmp/evil"` is rejected and never injected into `git diff`.
    const evilTarget = join(tmpdir(), `ss-inject-${Date.now()}.txt`);
    const tree = git(repo, 'rev-parse', 'HEAD^{tree}');
    const forgedMsg = `forged\n\nSuperspace-Checkpoint: ${JSON.stringify({
      version: 1,
      turn: 9,
      sessionId: 'sess-forged',
      headOid: `--output=${evilTarget}`,
      reason: 'turn',
      createdAt: Date.now(),
      filesChanged: 1,
      added: 1,
      removed: 0,
    })}\n`;
    const forgedOid = git(repo, 'commit-tree', tree, '-p', mainBefore, '-m', forgedMsg);
    git(repo, 'update-ref', 'refs/superspace/checkpoints/sess-forged/9', forgedOid);
    const forgedList = await listCheckpoints(repo, 'sess-forged');
    expect(forgedList.checkpoints).toHaveLength(1);
    expect(forgedList.checkpoints[0]?.headOid).toBe(mainBefore);
    const forgedDiff = await checkpointDiff(repo, 'sess-forged', 9);
    expect(Array.isArray(forgedDiff.files)).toBe(true);
    expect(existsSync(evilTarget)).toBe(false);

    // 4. Force-staged ignored file is preserved in pre-revert safety checkpoint and undoable!
    writeFileSync(join(repo, '.gitignore'), '*.secret\n');
    writeFileSync(join(repo, 'token.secret'), 'keep-me\n');
    git(repo, 'add', '-f', 'token.secret');
    const reverted = await restoreCheckpoint(repo, 'sess-hard', 1);
    expect(reverted.safetyCheckpoint).toBeDefined();
    expect(existsSync(join(repo, 'token.secret'))).toBe(false);
    await restoreCheckpoint(repo, 'sess-hard', reverted.safetyCheckpoint!.turn);
    expect(readFileSync(join(repo, 'token.secret'), 'utf8')).toBe('keep-me\n');

    // 5. Nested git repository initialized inside a tracked subdir is protected during revert!
    mkdirSync(join(repo, 'sub'), { recursive: true });
    writeFileSync(join(repo, 'sub', 'app.ts'), 'v1\n');
    git(repo, 'add', 'sub/app.ts');
    git(repo, 'commit', '-q', '-m', 'track sub/app.ts');
    const cpSub = await captureCheckpoint(repo, 'sess-nested', 'manual');
    git(join(repo, 'sub'), 'init', '-q');
    writeFileSync(join(repo, 'sub', 'app.ts'), 'nested-v2\n');
    await restoreCheckpoint(repo, 'sess-nested', cpSub!.turn);
    expect(readFileSync(join(repo, 'sub', 'app.ts'), 'utf8')).toBe('nested-v2\n');

    // 6. Local commit succeeds cleanly in a repo with active `.superspace/worktrees/` exclude!
    writeFileSync(join(repo, 'README.md'), '# committed with worktrees present\n');
    const committed = await commitChanges(repo, { message: 'chore: verify commit with worktree exclude', expectedBranch: 'main' });
    expect(committed.ok).toBe(true);
    expect(committed.filesCommitted).toBeGreaterThan(0);

    // 7. Ordinary tracked-file diffs (all-auto overview) return populated hunks (not empty).
    writeFileSync(join(repo, 'README.md'), '# ordinary tracked diff hunk check\nline two\n');
    const overview = await changesIn(repo);
    const readmeDiff = overview.files.find((f) => f.path === 'README.md');
    expect(readmeDiff).toBeDefined();
    expect(readmeDiff!.hunks.length).toBeGreaterThan(0);
    expect(readmeDiff!.hunks.some((h) => h.lines.some((l) => l.includes('ordinary tracked diff hunk check')))).toBe(true);

    // 8. Atomic reader/writer checkout gate blocks in-flight starts/deliveries vs exclusive ops in both directions.
    expect(isCheckoutReserved(repo)).toBe(false);
    await withCheckoutReservation(repo, async () => {
      expect(isCheckoutReserved(repo)).toBe(true);
      expect(isCheckoutReserved(join(repo, 'sub'))).toBe(true);
      expect(beginCheckoutActivity(repo)).toBeUndefined();
      expect(beginCheckoutActivity(join(repo, 'sub'))).toBeUndefined();
    });
    expect(isCheckoutReserved(repo)).toBe(false);
    const releaseAct = beginCheckoutActivity(join(repo, 'sub'));
    expect(releaseAct).toBeDefined();
    await expect(withCheckoutReservation(repo, async () => 'nope')).rejects.toBeInstanceOf(CheckoutBusyError);
    releaseAct!();

    // 9. writeFreshFileConfined replaces a preplanted hard link with a fresh inode without mutating the outside file.
    const outsideDir = makeTempDir('superspace-outside-');
    const outsideSecret = join(outsideDir, 'secret.txt');
    writeFileSync(outsideSecret, 'ORIGINAL_SECRET\n');
    const scratchDir = makeTempDir('superspace-scratch-');
    linkSync(outsideSecret, join(scratchDir, 'idx-hardlink'));
    await writeFreshFileConfined(scratchDir, 'idx-hardlink', Buffer.from('NEW_SCRATCH_INDEX'));
    expect(readFileSync(outsideSecret, 'utf8')).toBe('ORIGINAL_SECRET\n');
    expect(readFileSync(join(scratchDir, 'idx-hardlink'), 'utf8')).toBe('NEW_SCRATCH_INDEX');

    // 10. pruneScratchIndexes rejects directories outside trustedRootReal and leaves outside files intact.
    const oldOutside = join(outsideDir, 'old.idx');
    writeFileSync(oldOutside, 'keep');
    const past = new Date(Date.now() - 30 * 24 * 60 * 60 * 1000);
    utimesSync(oldOutside, past, past);
    const prunedOutside = await pruneScratchIndexes(outsideDir, { trustedRootReal: scratchDir });
    expect(prunedOutside).toBe(0);
    expect(existsSync(oldOutside)).toBe(true);

    // 11. Concurrent overlapping exclusive checkout reservations reject the second writer with CheckoutBusyError.
    await withCheckoutReservation(repo, async () => {
      await expect(withCheckoutReservation(join(repo, 'sub'), async () => 'nope')).rejects.toBeInstanceOf(CheckoutBusyError);
    });

    // 12. Planted reflog symlink under `.git/logs/refs/superspace/checkpoints/` is blocked at the kernel level by Seatbelt!
    const outsideReflog = join(outsideDir, 'reflog-target.txt');
    writeFileSync(outsideReflog, 'UNCHANGED\n');
    const reflogDir = join(repo, '.git', 'logs', 'refs', 'superspace', 'checkpoints', 'sess-reflog');
    mkdirSync(reflogDir, { recursive: true });
    symlinkSync(outsideReflog, join(reflogDir, '1'));
    writeFileSync(join(repo, 'README.md'), '# trigger reflog test\n');
    await expect(captureCheckpoint(repo, 'sess-reflog', 'manual')).rejects.toThrow(/Operation not permitted/i);
    expect(readFileSync(outsideReflog, 'utf8')).toBe('UNCHANGED\n');

    // 13. Nested git repo with glob characters (`nested[1]`) is excluded literally on revert!
    mkdirSync(join(repo, 'nested[1]'), { recursive: true });
    writeFileSync(join(repo, 'nested[1]', 'keep.ts'), 'v1\n');
    git(repo, 'add', 'nested[1]/keep.ts');
    git(repo, 'commit', '-q', '-m', 'track nested[1]');
    const cpGlob = await captureCheckpoint(repo, 'sess-glob', 'manual');
    git(join(repo, 'nested[1]'), 'init', '-q');
    writeFileSync(join(repo, 'nested[1]', 'keep.ts'), 'nested-glob-v2\n');
    await restoreCheckpoint(repo, 'sess-glob', cpGlob!.turn);
    expect(readFileSync(join(repo, 'nested[1]', 'keep.ts'), 'utf8')).toBe('nested-glob-v2\n');

    // 14. Quoted filenames (including supplementary-Unicode surrogate pairs like `😀"file.txt`) decode properly and return populated hunks.
    writeFileSync(join(repo, '😀"file.txt'), 'before emoji\n');
    git(repo, 'add', '😀"file.txt');
    git(repo, 'commit', '-q', '-m', 'add quoted emoji filename');
    writeFileSync(join(repo, '😀"file.txt'), 'after quoted emoji edit\n');
    const quotedChanges = await changesIn(repo);
    const quotedFile = quotedChanges.files.find((f) => f.path === '😀"file.txt');
    expect(quotedFile).toBeDefined();
    expect(quotedFile!.hunks.length).toBeGreaterThan(0);
    expect(quotedFile!.hunks.some((h) => h.lines.some((l) => l.includes('after quoted emoji edit')))).toBe(true);
  }, 20_000);

  it('protects file-vs-dir collisions, ignored-file undo, nested .superspace repos, gitlinks, and pathspec filenames', async () => {
    const repo = makeRepo('ss-hardened-2-');

    // 15. File-vs-nested-repo directory collision: if checkpoint file `collide` later becomes a nested repo `collide/`, revert protects it!
    writeFileSync(join(repo, 'collide'), 'original file\n');
    const cpCollide = await captureCheckpoint(repo, 'sess-collide', 'manual');
    rmSync(join(repo, 'collide'));
    mkdirSync(join(repo, 'collide'), { recursive: true });
    git(join(repo, 'collide'), 'init', '-q');
    writeFileSync(join(repo, 'collide', 'precious.txt'), 'nested repo content\n');
    await restoreCheckpoint(repo, 'sess-collide', cpCollide!.turn);
    expect(readFileSync(join(repo, 'collide', 'precious.txt'), 'utf8')).toBe('nested repo content\n');

    // 16. Ignored-file collision: file captured in Turn 1 then later `.gitignore`d and modified is preserved in `pre-revert` for lossless undo!
    writeFileSync(join(repo, 'later-ignored.dat'), 'turn1-value\n');
    const cpIgn = await captureCheckpoint(repo, 'sess-ign-undo', 'manual');
    writeFileSync(join(repo, '.gitignore'), '*.secret\nlater-ignored.dat\n');
    writeFileSync(join(repo, 'later-ignored.dat'), 'modified-while-ignored\n');
    const revIgn = await restoreCheckpoint(repo, 'sess-ign-undo', cpIgn!.turn);
    expect(readFileSync(join(repo, 'later-ignored.dat'), 'utf8')).toBe('turn1-value\n');
    await restoreCheckpoint(repo, 'sess-ign-undo', revIgn.safetyCheckpoint!.turn);
    expect(readFileSync(join(repo, 'later-ignored.dat'), 'utf8')).toBe('modified-while-ignored\n');

    // 17. Staged gitlink/submodule-only update is reviewable in changesIn, captured by checkpoint, AND committed cleanly.
    const subRepo = makeRepo();
    const subOid = git(subRepo, 'rev-parse', 'HEAD');
    git(repo, 'reset', '-q', '--hard', 'HEAD');
    git(repo, 'clean', '-fdq', '-e', '.superspace');
    mkdirSync(join(repo, 'deps', 'mod'), { recursive: true });
    git(repo, 'update-index', '--add', '--cacheinfo', `160000,${subOid},deps/mod`);
    const subChanges = await changesIn(repo);
    expect(subChanges.files.some((f) => f.path === 'deps/mod' && f.hunks.length > 0)).toBe(true);
    const cpSublink = await captureCheckpoint(repo, 'sess-gitlink', 'manual');
    expect(cpSublink).toBeDefined();
    expect(cpSublink!.filesChanged).toBeGreaterThan(0);
    const committedSub = await commitChanges(repo, { message: 'chore: add gitlink submodule', expectedBranch: 'main' });
    expect(committedSub.ok).toBe(true);
    expect(committedSub.filesCommitted).toBeGreaterThan(0);

    // 18. Restoring file `flip` over directory `flip/` with ignored `flip/secret.dat` preserves it in pre-revert,
    //     and undoing cleanly reverts the directory-to-file transition back to `flip/secret.dat`!
    writeFileSync(join(repo, 'flip'), 'as-file\n');
    const cpFlip = await captureCheckpoint(repo, 'sess-flip', 'manual');
    rmSync(join(repo, 'flip'));
    mkdirSync(join(repo, 'flip'), { recursive: true });
    writeFileSync(join(repo, '.gitignore'), '*.secret\nflip/secret.dat\n');
    writeFileSync(join(repo, 'flip', 'secret.dat'), 'ignored-inside-dir\n');
    const revFlip = await restoreCheckpoint(repo, 'sess-flip', cpFlip!.turn);
    expect(readFileSync(join(repo, 'flip'), 'utf8')).toBe('as-file\n');
    await restoreCheckpoint(repo, 'sess-flip', revFlip.safetyCheckpoint!.turn);
    expect(readFileSync(join(repo, 'flip', 'secret.dat'), 'utf8')).toBe('ignored-inside-dir\n');

    // 19. Nested git repo under `spcol/.superspace/nested/.git` is NOT skipped and stays protected on revert!
    writeFileSync(join(repo, 'spcol'), 'spcol-file\n');
    const cpSpcol = await captureCheckpoint(repo, 'sess-spcol', 'manual');
    rmSync(join(repo, 'spcol'));
    mkdirSync(join(repo, 'spcol', '.superspace', 'nested'), { recursive: true });
    git(join(repo, 'spcol', '.superspace', 'nested'), 'init', '-q');
    writeFileSync(join(repo, 'spcol', '.superspace', 'nested', 'keep.txt'), 'safe-nested\n');
    await restoreCheckpoint(repo, 'sess-spcol', cpSpcol!.turn);
    expect(readFileSync(join(repo, 'spcol', '.superspace', 'nested', 'keep.txt'), 'utf8')).toBe('safe-nested\n');

    // 20. Pathspec-like tracked filename `:(oops)file.txt` loads cleanly in both overview and single-file diff!
    writeFileSync(join(repo, ':(oops)file.txt'), 'before-magic\n');
    git(repo, 'add', '--', ':(literal):(oops)file.txt');
    git(repo, 'commit', '-q', '-m', 'add pathspec-like filename');
    writeFileSync(join(repo, ':(oops)file.txt'), 'after-magic\n');
    const magicSingle = await changesIn(repo, { file: ':(oops)file.txt' });
    expect(magicSingle.files).toHaveLength(1);
    expect(magicSingle.files[0].hunks.some((h) => h.lines.some((l) => l.includes('after-magic')))).toBe(true);

    // 21. Untracked 600-line file with pathspec-like name `:(oops)untracked.txt` loads on demand cleanly!
    writeFileSync(join(repo, ':(oops)untracked.txt'), linesOf(600, 'magic-untracked'));
    const magicUntracked = await changesIn(repo, { file: ':(oops)untracked.txt' });
    expect(magicUntracked.files).toHaveLength(1);
    expect(magicUntracked.files[0].hunks.length).toBeGreaterThan(0);

    // 22. Both untracked AND tracked `.superspace/settings.json` (even on clean HEAD!) are excluded from capture so checkpoints always restore cleanly!
    mkdirSync(join(repo, '.superspace'), { recursive: true });
    writeFileSync(join(repo, '.superspace', 'settings.json'), '{"ok":true}\n');
    git(repo, 'add', '-f', '.superspace/settings.json');
    git(repo, 'commit', '-q', '-m', 'track superspace settings in HEAD');
    git(repo, 'reset', '-q', '--hard', 'HEAD');
    git(repo, 'clean', '-ffdq', '-e', '.superspace');
    const cpCleanSp = await captureCheckpoint(repo, 'sess-sp-exclude', 'manual');
    expect(cpCleanSp).toBeDefined();
    writeFileSync(join(repo, 'README.md'), '# mutated after clean superspace checkpoint\n');
    const revSp = await restoreCheckpoint(repo, 'sess-sp-exclude', cpCleanSp!.turn);
    expect(revSp.ok).toBe(true);
    expect(readFileSync(join(repo, '.superspace', 'settings.json'), 'utf8')).toBe('{"ok":true}\n');
  }, 20_000);
});
