import { describe, it, afterEach } from 'vitest';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readlinkSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, join } from 'node:path';
import type { SessionSummary } from '../shared/types.ts';
import { Db } from '../server/db.ts';
import {
  cloneNodeModules,
  collectOpenWorktreePaths,
  copyWorktreeInclude,
  createWorktree,
  inspectWorktreeIgnoredFiles,
  listWorktrees,
  removeWorktree,
  resolveRollbackWorktreeTarget,
  WorktreeError,
} from '../server/worktrees.ts';

const tempDirs: string[] = [];

function makeTempDir(prefix: string): string {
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
      GIT_AUTHOR_NAME: 'Test',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    },
  }).trim();
}

function makeRepo(prefix = 'superspace-cow-'): string {
  const repo = makeTempDir(prefix);
  git(repo, 'init', '-q');
  writeFileSync(join(repo, '.gitignore'), '.env.local\nsecrets/\nnode_modules/\n*.local.bin\n');
  writeFileSync(join(repo, 'README.md'), '# hello\n');
  mkdirSync(join(repo, 'packages', 'app'), { recursive: true });
  writeFileSync(join(repo, 'packages', 'app', 'index.ts'), 'export const x = 1;\n');
  git(repo, 'add', '.');
  git(repo, 'commit', '-q', '-m', 'init');
  return repo;
}

function makeSession(overrides: Partial<SessionSummary> & { id: string; cwd: string }): SessionSummary {
  const repoRoot = overrides.cwd.split('/.superspace/worktrees/')[0];
  return {
    project: { key: repoRoot, name: basename(repoRoot), path: repoRoot },
    title: `Session ${overrides.id}`,
    lastActivity: Date.now(),
    size: 1024,
    status: 'not-running',
    ...overrides,
  };
}

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
  }
});

describe('.worktreeinclude APFS CoW copying', () => {
  it('copies matching ignored files into fresh worktrees while skipping symlinks and escape paths', async () => {
    const repo = makeRepo();
    const outsideDir = makeTempDir('superspace-outside-');
    const outsideSecret = join(outsideDir, 'outside.env');
    writeFileSync(outsideSecret, 'TOP_SECRET=1\n');

    writeFileSync(join(repo, '.env.local'), 'API_URL=http://localhost:3000\n');
    mkdirSync(join(repo, 'secrets'), { recursive: true });
    writeFileSync(join(repo, 'secrets', 'dev.json'), '{"ok":true}\n');
    // File symlink pointing outside the repo.
    symlinkSync(outsideSecret, join(repo, 'secrets', 'escaped.env'));
    // Directory symlink pointing outside the repo.
    symlinkSync(outsideDir, join(repo, 'secrets', 'linked-dir'));

    writeFileSync(
      join(repo, '.worktreeinclude'),
      [
        '.env.local',
        'secrets/**',
        '../outside.env',
        '.git/config',
        '.superspace/**',
      ].join('\n') + '\n',
    );

    const created = await createWorktree(repo, 'inc000000001');
    assert.equal(created.includedFiles, 2);
    assert.equal(readFileSync(join(created.worktreeRoot, '.env.local'), 'utf8'), 'API_URL=http://localhost:3000\n');
    assert.equal(readFileSync(join(created.worktreeRoot, 'secrets', 'dev.json'), 'utf8'), '{"ok":true}\n');
    // Symlinks and escape targets must never be copied.
    assert.equal(existsSync(join(created.worktreeRoot, 'secrets', 'escaped.env')), false);
    assert.equal(existsSync(join(created.worktreeRoot, 'secrets', 'linked-dir')), false);
    assert.equal(existsSync(join(created.worktreeRoot, 'outside.env')), false);
    // Worktree remains clean because copied files are gitignored.
    assert.equal(git(created.worktreeRoot, 'status', '--porcelain'), '');

    // Re-running copyWorktreeInclude never overwrites existing files (COPYFILE_EXCL).
    writeFileSync(join(created.worktreeRoot, '.env.local'), 'CUSTOM_OVERRIDE=1\n');
    const repeat = await copyWorktreeInclude(repo, created.worktreeRoot);
    assert.equal(repeat, 0);
    assert.equal(readFileSync(join(created.worktreeRoot, '.env.local'), 'utf8'), 'CUSTOM_OVERRIDE=1\n');
  });

  it('ignores a symlinked .worktreeinclude file', async () => {
    const repo = makeRepo();
    const outsideDir = makeTempDir('superspace-wti-sym-');
    const outsideRule = join(outsideDir, 'rules');
    writeFileSync(outsideRule, '.env.local\n');
    writeFileSync(join(repo, '.env.local'), 'SHOULD_NOT_COPY=1\n');
    symlinkSync(outsideRule, join(repo, '.worktreeinclude'));

    const created = await createWorktree(repo, 'symwti000001');
    assert.equal(created.includedFiles, 0);
    assert.equal(existsSync(join(created.worktreeRoot, '.env.local')), false);
  });

  it('enforces the 200-file cap and 50 MiB cumulative byte cap', async () => {
    // 1. 200-file cap
    const repoCount = makeRepo('superspace-cap-count-');
    mkdirSync(join(repoCount, 'secrets'), { recursive: true });
    for (let i = 0; i < 215; i++) {
      writeFileSync(join(repoCount, 'secrets', `f-${String(i).padStart(3, '0')}.txt`), `file ${i}\n`);
    }
    writeFileSync(join(repoCount, '.worktreeinclude'), 'secrets/*.txt\n');

    const wtCount = await createWorktree(repoCount, 'capcount0001');
    assert.equal(wtCount.includedFiles, 200);

    // 2. 50 MiB byte cap (two 30 MiB files + one tiny file => first 30 MiB + tiny fit, second 30 MiB skipped)
    const repoBytes = makeRepo('superspace-cap-bytes-');
    const bigBuf = Buffer.alloc(30 * 1024 * 1024, 0x61);
    writeFileSync(join(repoBytes, 'a.local.bin'), bigBuf);
    writeFileSync(join(repoBytes, 'b.local.bin'), bigBuf);
    writeFileSync(join(repoBytes, '.env.local'), 'SMALL=1\n');
    writeFileSync(join(repoBytes, '.worktreeinclude'), '*.local.bin\n.env.local\n');

    const wtBytes = await createWorktree(repoBytes, 'capbytes0001');
    // At most one 30 MiB file plus .env.local can fit under the 50 MiB cumulative cap.
    assert.equal(wtBytes.includedFiles, 2);
    assert.equal(existsSync(join(wtBytes.worktreeRoot, '.env.local')), true);
    const hasA = existsSync(join(wtBytes.worktreeRoot, 'a.local.bin'));
    const hasB = existsSync(join(wtBytes.worktreeRoot, 'b.local.bin'));
    assert.notEqual(hasA, hasB, 'exactly one 30 MiB file should fit within the 50 MiB cap');
  });
});

describe('macOS APFS CoW node_modules cloning', () => {
  it('clones real node_modules on darwin while preserving internal symlinks unfollowed', async () => {
    const repo = makeRepo('superspace-nm-');
    mkdirSync(join(repo, 'node_modules', 'demo-pkg'), { recursive: true });
    mkdirSync(join(repo, 'node_modules', '.bin'), { recursive: true });
    writeFileSync(join(repo, 'node_modules', 'demo-pkg', 'index.js'), 'module.exports = 42;\n');
    symlinkSync('../demo-pkg/index.js', join(repo, 'node_modules', '.bin', 'demo'));

    const created = await createWorktree(repo, 'nmclone00001');
    if (process.platform === 'darwin') {
      assert.equal(created.clonedNodeModules, true);
      assert.equal(
        readFileSync(join(created.worktreeRoot, 'node_modules', 'demo-pkg', 'index.js'), 'utf8'),
        'module.exports = 42;\n',
      );
      const binLink = join(created.worktreeRoot, 'node_modules', '.bin', 'demo');
      assert.equal(lstatSync(binLink).isSymbolicLink(), true);
      assert.equal(readlinkSync(binLink), '../demo-pkg/index.js');
    } else {
      assert.equal(created.clonedNodeModules, false);
    }
  });

  it('skips symlinked node_modules without following it', async () => {
    const repo = makeRepo('superspace-nm-sym-');
    const externalNm = makeTempDir('superspace-ext-nm-');
    writeFileSync(join(externalNm, 'secret.js'), 'nope\n');
    symlinkSync(externalNm, join(repo, 'node_modules'));

    const created = await createWorktree(repo, 'nmsymlink001');
    assert.equal(created.clonedNodeModules, false);
    assert.equal(existsSync(join(created.worktreeRoot, 'node_modules')), false);

    // Direct call also refuses symlinked node_modules.
    const cloned = await cloneNodeModules(repo, created.worktreeRoot);
    assert.equal(cloned, false);
  });
});

describe('listWorktrees', () => {
  it('lists managed and read-only external worktrees with keptBecause reasons, ignored-file counts, size estimates, and stale detection', async () => {
    const repo = makeRepo('superspace-list-');
    writeFileSync(join(repo, '.gitignore'), '.env\n*.log\n');
    git(repo, 'add', '.gitignore');
    git(repo, 'commit', '-q', '-m', 'add gitignore');

    // Create an external worktree (simulating `.claude/worktrees/*`) — visible as read-only!
    const claudeWtBase = join(repo, '.claude', 'worktrees');
    mkdirSync(claudeWtBase, { recursive: true });
    const externalWt = join(claudeWtBase, 'claude-ext-1');
    git(repo, 'worktree', 'add', '-b', 'claude/ext-branch', externalWt, 'HEAD');

    // Create three Superspace worktrees: active-clean, inactive-dirty+ignored+unmerged, stale-missing.
    const wtActive = await createWorktree(repo, 'active111111');
    const wtDirty = await createWorktree(repo, 'dirty2222222');
    const wtStale = await createWorktree(repo, 'stale3333333');

    // Add an unmerged commit, 1 modified tracked file, 1 untracked file, and 1 gitignored .env file in wtDirty.
    writeFileSync(join(wtDirty.worktreeRoot, 'feature.ts'), 'export const v = 1;\n');
    git(wtDirty.worktreeRoot, 'add', 'feature.ts');
    git(wtDirty.worktreeRoot, 'commit', '-q', '-m', 'unmerged commit');
    writeFileSync(join(wtDirty.worktreeRoot, 'README.md'), '# modified\n');
    writeFileSync(join(wtDirty.worktreeRoot, 'untracked.txt'), 'hello\n');
    writeFileSync(join(wtDirty.worktreeRoot, '.env'), 'SECRET=1\n');

    // Remove wtStale directory on disk so only git metadata remains.
    rmSync(wtStale.worktreeRoot, { recursive: true, force: true });

    const sessions: SessionSummary[] = [
      // Idle session still has a live detached runner!
      makeSession({
        id: 'sess-active',
        cwd: join(wtActive.worktreeRoot, 'packages', 'app'),
        title: 'Active idle runner',
        status: 'idle',
        lastActivity: 1_000_000,
      }),
      makeSession({
        id: 'sess-stopped',
        cwd: wtDirty.worktreeRoot,
        title: 'Stopped dirty session',
        status: 'not-running',
        lastActivity: 2_000_000,
      }),
    ];

    // Pass both main repo and a linked worktree path to test deduplication, plus an open work item path.
    const list = await listWorktrees([repo, wtActive.worktreeRoot], sessions, {
      openWorktreePaths: new Set([wtDirty.worktreeRoot]),
    });
    assert.equal(list.length, 4);

    // Must never include the main checkout itself.
    assert.ok(!list.some((w) => w.path === repo));

    // External `.claude/worktrees/*` is visible as read-only inventory with `external_managed`.
    const extItem = list.find((w) => w.path === externalWt);
    assert.ok(extItem);
    assert.equal(extItem.managedBy, 'external');
    assert.ok(extItem.keptBecause.includes('external_managed'));
    assert.match(extItem.keptBecauseSummary, /Externally managed/i);

    // Active worktree sorts first even when its timestamp is older than inactive worktrees.
    assert.equal(list[0].path, wtActive.worktreeRoot);
    assert.equal(list[0].managedBy, 'superspace');
    assert.equal(list[0].active, true);
    assert.equal(list[0].sessionId, 'sess-active');
    assert.equal(list[0].sessionTitle, 'Active idle runner');
    assert.equal(list[0].dirty, false);
    assert.equal(list[0].exists, true);
    assert.equal(list[0].branch, 'superspace/active111111');
    assert.ok(list[0].keptBecause.includes('active_session'));
    assert.equal(typeof list[0].sizeBytes, 'number');
    assert.ok((list[0].sizeBytes ?? 0) >= 0);

    const dirtyItem = list.find((w) => w.path === wtDirty.worktreeRoot)!;
    assert.ok(dirtyItem);
    assert.equal(dirtyItem.managedBy, 'superspace');
    assert.equal(dirtyItem.active, false);
    assert.equal(dirtyItem.dirty, true);
    assert.equal(dirtyItem.dirtyCount, 2);
    assert.equal(dirtyItem.hasIgnoredFiles, true);
    assert.equal(dirtyItem.ignoredCount, 1);
    assert.equal(dirtyItem.unmergedCommits, 1);
    assert.ok(dirtyItem.keptBecause.includes('open_work_item'));
    assert.ok(dirtyItem.keptBecause.includes('dirty_tracked'));
    assert.ok(dirtyItem.keptBecause.includes('untracked_files'));
    assert.ok(dirtyItem.keptBecause.includes('unmerged_commits'));
    assert.ok(dirtyItem.keptBecause.includes('ignored_files'));
    assert.match(dirtyItem.keptBecauseSummary, /2 uncommitted changes/);
    assert.match(dirtyItem.keptBecauseSummary, /1 ignored file/);
    assert.equal(typeof dirtyItem.sizeBytes, 'number');
    assert.ok((dirtyItem.sizeBytes ?? 0) > 0);
    assert.equal(dirtyItem.sessionId, 'sess-stopped');
    assert.equal(dirtyItem.exists, true);

    const staleItem = list.find((w) => w.path === wtStale.worktreeRoot)!;
    assert.ok(staleItem);
    assert.equal(staleItem.managedBy, 'superspace');
    assert.equal(staleItem.exists, false);
    assert.equal(staleItem.active, false);
    assert.equal(staleItem.dirty, false);
    assert.equal(staleItem.hasIgnoredFiles, false);
    assert.equal(staleItem.ignoredCount, 0);
    assert.equal(staleItem.branch, 'superspace/stale3333333');
    assert.match(staleItem.keptBecauseSummary, /safe to clean up/i);

    // Refuses to delete externally owned `.claude/worktrees/*` worktree (HTTP 400)!
    await assert.rejects(
      () => removeWorktree(externalWt, { activeWorktreePaths: new Set(), force: true, deleteBranch: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    assert.equal(existsSync(externalWt), true);
  });
});

describe('removeWorktree', () => {
  it('retains superspace/* branch by default and when deleteBranch: false, and deletes it only when deleteBranch: true', async () => {
    const repo = makeRepo('superspace-rm-branch-policy-');
    const wtKeepDefault = await createWorktree(repo, 'keepdef00001');
    const wtKeepExplicit = await createWorktree(repo, 'keepexp00002');
    const wtDeleteExplicit = await createWorktree(repo, 'delexp000003');

    // 1. Omitted deleteBranch defaults to safe retention (branch kept!).
    const resDefault = await removeWorktree(wtKeepDefault.worktreeRoot, { activeWorktreePaths: new Set() });
    assert.equal(resDefault.removedPath, wtKeepDefault.worktreeRoot);
    assert.equal(resDefault.branchName, 'superspace/keepdef00001');
    assert.equal(resDefault.branchDeleted, false);
    assert.equal(resDefault.branchKept, true);
    assert.equal(existsSync(wtKeepDefault.worktreeRoot), false);
    assert.equal(git(repo, 'branch', '--list', 'superspace/keepdef00001'), 'superspace/keepdef00001');

    // 2. Explicit deleteBranch: false MUST retain the superspace/* branch (P0 data-loss regression fix).
    const resKeep = await removeWorktree(wtKeepExplicit.worktreeRoot, {
      activeWorktreePaths: new Set(),
      deleteBranch: false,
    });
    assert.equal(resKeep.removedPath, wtKeepExplicit.worktreeRoot);
    assert.equal(resKeep.branchName, 'superspace/keepexp00002');
    assert.equal(resKeep.branchDeleted, false);
    assert.equal(resKeep.branchKept, true);
    assert.equal(existsSync(wtKeepExplicit.worktreeRoot), false);
    assert.equal(git(repo, 'branch', '--list', 'superspace/keepexp00002'), 'superspace/keepexp00002');

    // 3. Explicit deleteBranch: true without expectedBranch MUST fail closed with 400!
    await assert.rejects(
      () =>
        removeWorktree(wtDeleteExplicit.worktreeRoot, {
          activeWorktreePaths: new Set(),
          deleteBranch: true,
        }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    assert.equal(existsSync(wtDeleteExplicit.worktreeRoot), true);

    // 4. Explicit deleteBranch: true WITH matching expectedBranch deletes the superspace/* branch cleanly.
    const resDel = await removeWorktree(wtDeleteExplicit.worktreeRoot, {
      activeWorktreePaths: new Set(),
      deleteBranch: true,
      expectedBranch: 'superspace/delexp000003',
    });
    assert.equal(resDel.removedPath, wtDeleteExplicit.worktreeRoot);
    assert.equal(resDel.branchName, 'superspace/delexp000003');
    assert.equal(resDel.branchDeleted, true);
    assert.equal(resDel.branchKept, false);
    assert.equal(existsSync(wtDeleteExplicit.worktreeRoot), false);
    assert.equal(git(repo, 'branch', '--list', 'superspace/delexp000003'), '');
  });

  it('refuses active worktrees (409), refuses dirty worktrees without force (409), and removes dirty with force: true', async () => {
    const repo = makeRepo('superspace-rm-');
    const wt = await createWorktree(repo, 'rmdirty00001');
    writeFileSync(join(wt.worktreeRoot, 'README.md'), '# dirty edit\n');

    // Active worktree (even via subdirectory cwd) -> 409.
    await assert.rejects(
      () =>
        removeWorktree(wt.worktreeRoot, {
          activeWorktreePaths: new Set([join(wt.worktreeRoot, 'packages', 'app')]),
          force: true,
          deleteBranch: true,
        }),
      (e: unknown) => e instanceof WorktreeError && e.status === 409,
    );
    assert.equal(existsSync(wt.worktreeRoot), true);

    // Dirty worktree without force -> 409.
    await assert.rejects(
      () => removeWorktree(wt.worktreeRoot, { activeWorktreePaths: new Set() }),
      (e: unknown) => e instanceof WorktreeError && e.status === 409,
    );
    assert.equal(existsSync(wt.worktreeRoot), true);

    // Dirty worktree with force: true and deleteBranch: true + expectedBranch -> removes directory, prunes git metadata, deletes branch.
    const res = await removeWorktree(wt.worktreeRoot, {
      activeWorktreePaths: new Set(),
      force: true,
      deleteBranch: true,
      expectedBranch: 'superspace/rmdirty00001',
    });
    assert.equal(res.removed, wt.worktreeRoot);
    assert.equal(res.removedPath, wt.worktreeRoot);
    assert.equal(res.branchName, 'superspace/rmdirty00001');
    assert.equal(res.branchDeleted, true);
    assert.equal(res.branchKept, false);
    assert.equal(existsSync(wt.worktreeRoot), false);
    assert.equal(git(repo, 'branch', '--list', 'superspace/rmdirty00001'), '');
    assert.equal((await listWorktrees([repo], [])).length, 0);
  });

  it('removes clean worktrees without force and never deletes non-superspace branches', async () => {
    const repo = makeRepo('superspace-rm-clean-');
    const wt = await createWorktree(repo, 'rmclean00001');

    // Clean worktree with deleteBranch: true + expectedBranch removes cleanly and deletes superspace/* branch.
    const res = await removeWorktree(wt.worktreeRoot, {
      activeWorktreePaths: new Set(),
      deleteBranch: true,
      expectedBranch: 'superspace/rmclean00001',
    });
    assert.equal(res.removed, wt.worktreeRoot);
    assert.equal(res.branchName, 'superspace/rmclean00001');
    assert.equal(res.branchDeleted, true);
    assert.equal(res.branchKept, false);
    assert.equal(existsSync(wt.worktreeRoot), false);
    assert.equal(git(repo, 'branch', '--list', 'superspace/rmclean00001'), '');

    // Worktree manually switched to a user branch must NEVER delete that branch even with force: true + deleteBranch: true.
    const wtUserBranch = await createWorktree(repo, 'userbr000001');
    git(wtUserBranch.worktreeRoot, 'checkout', '-q', '-b', 'feat/keep-my-branch');
    const res2 = await removeWorktree(wtUserBranch.worktreeRoot, {
      activeWorktreePaths: new Set(),
      force: true,
      deleteBranch: true,
      expectedBranch: 'feat/keep-my-branch',
    });
    assert.equal(res2.branchName, 'feat/keep-my-branch');
    assert.equal(res2.branchDeleted, false);
    assert.equal(res2.branchKept, true);
    assert.equal(existsSync(wtUserBranch.worktreeRoot), false);
    assert.equal(git(repo, 'branch', '--list', 'feat/keep-my-branch'), 'feat/keep-my-branch');
  });

  it('refuses main checkout, arbitrary paths, traversal paths, and symlinks (400)', async () => {
    const repo = makeRepo('superspace-rm-sec-');
    const outside = makeTempDir('superspace-rm-outside-');
    writeFileSync(join(outside, 'keep.txt'), 'safe\n');

    // Main checkout -> 400
    await assert.rejects(
      () => removeWorktree(repo, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );

    // Arbitrary path -> 400
    await assert.rejects(
      () => removeWorktree(outside, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );

    // Traversal path -> 400
    await assert.rejects(
      () => removeWorktree(`${repo}/.superspace/worktrees/../evil`, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );

    // Symlink inside .superspace/worktrees pointing outside -> 400 and target stays untouched!
    mkdirSync(join(repo, '.superspace', 'worktrees'), { recursive: true });
    const symWt = join(repo, '.superspace', 'worktrees', 'symlinked123');
    symlinkSync(outside, symWt);
    await assert.rejects(
      () => removeWorktree(symWt, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    assert.equal(readFileSync(join(outside, 'keep.txt'), 'utf8'), 'safe\n');
  });

  it('prunes stale worktree metadata cleanly when directory was already deleted on disk', async () => {
    const repo = makeRepo('superspace-rm-stale-');
    const wt = await createWorktree(repo, 'rmstale00001');
    rmSync(wt.worktreeRoot, { recursive: true, force: true });

    const before = await listWorktrees([repo], []);
    assert.equal(before.length, 1);
    assert.equal(before[0].exists, false);

    const res = await removeWorktree(wt.worktreeRoot, {
      activeWorktreePaths: new Set(),
      deleteBranch: true,
      expectedBranch: 'superspace/rmstale00001',
    });
    assert.equal(res.removed, wt.worktreeRoot);
    assert.equal(res.branchName, 'superspace/rmstale00001');
    assert.equal(res.branchDeleted, true);
    assert.equal(res.branchKept, false);
    assert.equal(git(repo, 'branch', '--list', 'superspace/rmstale00001'), '');
    assert.equal((await listWorktrees([repo], [])).length, 0);
  });

  it('refuses standalone repos or unlinked directories placed under .superspace/worktrees (400)', async () => {
    const repo = makeRepo('superspace-rm-unlinked-');
    const fakeStandalone = join(repo, '.superspace', 'worktrees', 'standalone01');
    mkdirSync(fakeStandalone, { recursive: true });
    git(fakeStandalone, 'init', '-q');
    writeFileSync(join(fakeStandalone, 'important.txt'), 'do not delete\n');
    git(fakeStandalone, 'add', '.');
    git(fakeStandalone, 'commit', '-q', '-m', 'standalone init');

    const plainDir = join(repo, '.superspace', 'worktrees', 'plaindir0001');
    mkdirSync(plainDir, { recursive: true });
    writeFileSync(join(plainDir, 'notes.txt'), 'keep\n');

    // Neither should be listed as a managed worktree
    assert.equal((await listWorktrees([repo], [])).length, 0);

    // Both must be refused with 400 and remain untouched on disk!
    await assert.rejects(
      () => removeWorktree(fakeStandalone, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    await assert.rejects(
      () => removeWorktree(plainDir, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    assert.equal(readFileSync(join(fakeStandalone, 'important.txt'), 'utf8'), 'do not delete\n');
    assert.equal(readFileSync(join(plainDir, 'notes.txt'), 'utf8'), 'keep\n');
  });

  it('removes only the targeted worktree admin entry without pruning unrelated missing user worktrees', async () => {
    const repo = makeRepo('superspace-rm-targeted-');
    const userWtDir = join(makeTempDir('superspace-user-wt-'), 'user-wt');
    git(repo, 'worktree', 'add', '-b', 'user/feature', userWtDir, 'HEAD');
    // Simulate a temporarily offline/missing user-managed worktree (e.g. unmounted volume)
    rmSync(userWtDir, { recursive: true, force: true });
    assert.equal(existsSync(join(repo, '.git', 'worktrees', 'user-wt')), true);

    const managed = await createWorktree(repo, 'targeted0001');
    await removeWorktree(managed.worktreeRoot, { activeWorktreePaths: new Set() });

    // Managed worktree admin dir is gone, while unrelated user worktree admin dir stays intact!
    assert.equal(existsSync(join(repo, '.git', 'worktrees', 'targeted0001')), false);
    assert.equal(existsSync(join(repo, '.git', 'worktrees', 'user-wt')), true);
  });

  it('refuses non-force removal when a worktree contains a populated submodule directory (409)', async () => {
    const repo = makeRepo('superspace-rm-submod-');
    const subOrigin = makeRepo('superspace-submod-src-');
    const subCommit = git(subOrigin, 'rev-parse', 'HEAD');
    // Register a gitlink (160000) directly in the index without needing network/file protocol.
    git(repo, 'update-index', '--add', '--cacheinfo', `160000,${subCommit},vendor/sub`);
    git(repo, 'commit', '-q', '-m', 'add gitlink submodule');

    const wt = await createWorktree(repo, 'submodwt0001');
    // Populate submodule directory with an uncommitted dirty file inside the worktree.
    mkdirSync(join(wt.worktreeRoot, 'vendor', 'sub'), { recursive: true });
    writeFileSync(join(wt.worktreeRoot, 'vendor', 'sub', 'dirty.txt'), 'unsaved submodule work\n');

    const listed = await listWorktrees([repo], []);
    assert.equal(listed.length, 1);
    assert.equal(listed[0].dirty, true);

    await assert.rejects(
      () => removeWorktree(wt.worktreeRoot, { activeWorktreePaths: new Set(), force: false }),
      (e: unknown) => e instanceof WorktreeError && e.status === 409,
    );
    assert.equal(readFileSync(join(wt.worktreeRoot, 'vendor', 'sub', 'dirty.txt'), 'utf8'), 'unsaved submodule work\n');

    // Explicit force removal succeeds cleanly.
    await removeWorktree(wt.worktreeRoot, { activeWorktreePaths: new Set(), force: true });
    assert.equal(existsSync(wt.worktreeRoot), false);
  });

  it('refuses forged cross-worktree .git pointer so removing worktree A can never delete worktree B metadata (400)', async () => {
    const repo = makeRepo('superspace-rm-cross-');
    const wtA = await createWorktree(repo, 'worktreeA001');
    const wtB = await createWorktree(repo, 'worktreeB002');
    const adminB = join(repo, '.git', 'worktrees', 'worktreeB002');
    assert.equal(existsSync(adminB), true);

    // Forge worktree A's `.git` file to point at worktree B's admin directory!
    writeFileSync(join(wtA.worktreeRoot, '.git'), `gitdir: ${adminB}\n`);

    await assert.rejects(
      () => removeWorktree(wtA.worktreeRoot, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    // Worktree B's admin directory and checkout remain 100% intact!
    assert.equal(existsSync(adminB), true);
    assert.equal(existsSync(wtB.worktreeRoot), true);
  });

  it('marks staged gitlink-only updates with empty submodule dir dirty and refuses non-force removal (409)', async () => {
    const repo = makeRepo('superspace-rm-gitlink-');
    const subA = makeRepo('superspace-subA-');
    const oidA = git(subA, 'rev-parse', 'HEAD');
    const wt = await createWorktree(repo, 'gitlinkwt001');
    // Stage a new gitlink in the worktree's index with an empty directory on disk.
    mkdirSync(join(wt.worktreeRoot, 'vendor', 'empty-sub'), { recursive: true });
    git(wt.worktreeRoot, 'update-index', '--add', '--cacheinfo', `160000,${oidA},vendor/empty-sub`);

    const listed = await listWorktrees([repo], []);
    assert.equal(listed.length, 1);
    assert.equal(listed[0].dirty, true);

    await assert.rejects(
      () => removeWorktree(wt.worktreeRoot, { activeWorktreePaths: new Set(), force: false }),
      (e: unknown) => e instanceof WorktreeError && e.status === 409,
    );
    await removeWorktree(wt.worktreeRoot, { activeWorktreePaths: new Set(), force: true });
    assert.equal(existsSync(wt.worktreeRoot), false);
  });

  it('preserves owner execute permission on executable files copied via .worktreeinclude', async () => {
    const repo = makeRepo('superspace-inc-exec-');
    writeFileSync(join(repo, '.gitignore'), 'run.sh\n');
    writeFileSync(join(repo, '.worktreeinclude'), 'run.sh\n');
    git(repo, 'add', '.gitignore', '.worktreeinclude');
    git(repo, 'commit', '-q', '-m', 'add worktreeinclude for executable script');
    writeFileSync(join(repo, 'run.sh'), '#!/bin/sh\necho ok\n', { mode: 0o755 });

    const wt = await createWorktree(repo, 'execinc00001');
    const copiedPath = join(wt.worktreeRoot, 'run.sh');
    assert.equal(existsSync(copiedPath), true);
    assert.equal((lstatSync(copiedPath).mode & 0o100) !== 0, true);
    await removeWorktree(wt.worktreeRoot, { activeWorktreePaths: new Set(), force: true });
  });

  it('refuses manually created external checkouts under .superspace/worktrees, refuses nested linked worktrees, and binds expectedBranch on deleteBranch: true', async () => {
    const repo = makeRepo('superspace-rm-prov-');

    // 1. Manually created git worktree placed inside `.superspace/worktrees/` — EVEN on a `superspace/*`
    //    branch! — lacks the `superspace-managed` provenance marker and lacks any DB/session record, so
    //    it MUST be classified external (read-only) and refused with 400 on remove!
    mkdirSync(join(repo, '.superspace', 'worktrees'), { recursive: true });
    const manualWt = join(repo, '.superspace', 'worktrees', 'manual000001');
    git(repo, 'worktree', 'add', '-b', 'superspace/spoofed0001', manualWt, 'HEAD');

    const listed = await listWorktrees([repo], []);
    const manualEntry = listed.find((w) => w.path === manualWt);
    assert.ok(manualEntry);
    assert.equal(manualEntry.managedBy, 'external');
    assert.ok(manualEntry.keptBecause.includes('external_managed'));

    await assert.rejects(
      () =>
        removeWorktree(manualWt, {
          activeWorktreePaths: new Set(),
          force: true,
          deleteBranch: true,
          expectedBranch: 'superspace/spoofed0001',
        }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    assert.equal(existsSync(manualWt), true);

    // 2. Nested external linked worktree AND nested standalone external git repo inside a managed worktree
    //    MUST BOTH cause removeWorktree to refuse with HTTP 400!
    const parentWt = await createWorktree(repo, 'parent000001');
    const nestedWt = join(parentWt.worktreeRoot, 'nested-ext');
    git(repo, 'worktree', 'add', '-b', 'feat/nested-ext', nestedWt, 'HEAD');
    await assert.rejects(
      () => removeWorktree(parentWt.worktreeRoot, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400 && /nested/i.test(e.message),
    );
    assert.equal(existsSync(parentWt.worktreeRoot), true);
    assert.equal(existsSync(nestedWt), true);

    const parentWithStandalone = await createWorktree(repo, 'parent000002');
    const nestedStandalone = join(parentWithStandalone.worktreeRoot, 'vendor', 'foreign-repo');
    mkdirSync(nestedStandalone, { recursive: true });
    git(nestedStandalone, 'init', '-q');
    writeFileSync(join(nestedStandalone, 'keep.txt'), 'precious\n');
    await assert.rejects(
      () => removeWorktree(parentWithStandalone.worktreeRoot, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400 && /nested git/i.test(e.message),
    );
    assert.equal(existsSync(parentWithStandalone.worktreeRoot), true);
    assert.equal(readFileSync(join(nestedStandalone, 'keep.txt'), 'utf8'), 'precious\n');

    // 2b. Nested git repo inside `node_modules/foreign-repo/` MUST also be caught and refused with 400!
    const parentWithNmRepo = await createWorktree(repo, 'parent000003');
    const nmForeignRepo = join(parentWithNmRepo.worktreeRoot, 'node_modules', 'foreign-repo');
    mkdirSync(nmForeignRepo, { recursive: true });
    git(nmForeignRepo, 'init', '-q');
    writeFileSync(join(nmForeignRepo, 'keep.txt'), 'nm-precious\n');
    await assert.rejects(
      () => removeWorktree(parentWithNmRepo.worktreeRoot, { activeWorktreePaths: new Set(), force: true }),
      (e: unknown) => e instanceof WorktreeError && e.status === 400 && /nested git/i.test(e.message),
    );
    assert.equal(existsSync(parentWithNmRepo.worktreeRoot), true);
    assert.equal(readFileSync(join(nmForeignRepo, 'keep.txt'), 'utf8'), 'nm-precious\n');

    // 2c. Unreadable directory (`chmod 000`) inside worktree MUST fail closed with 400 (never silently skipped)!
    const parentWithLockedDir = await createWorktree(repo, 'parent000004');
    const lockedDir = join(parentWithLockedDir.worktreeRoot, 'locked-secret');
    mkdirSync(lockedDir, { recursive: true });
    writeFileSync(join(lockedDir, 'secret.txt'), 'cannot-read\n');
    chmodSync(lockedDir, 0o000);
    try {
      await assert.rejects(
        () => removeWorktree(parentWithLockedDir.worktreeRoot, { activeWorktreePaths: new Set(), force: true }),
        (e: unknown) => e instanceof WorktreeError && e.status === 400 && /Could not inspect directory/i.test(e.message),
      );
      assert.equal(existsSync(parentWithLockedDir.worktreeRoot), true);
    } finally {
      chmodSync(lockedDir, 0o755);
    }

    // 3. expectedBranch mismatch when deleteBranch: true -> fails closed with 409 BEFORE removing anything!
    const wtBound = await createWorktree(repo, 'boundbr00001');
    await assert.rejects(
      () =>
        removeWorktree(wtBound.worktreeRoot, {
          activeWorktreePaths: new Set(),
          deleteBranch: true,
          expectedBranch: 'superspace/otherbranch',
        }),
      (e: unknown) => e instanceof WorktreeError && e.status === 409,
    );
    assert.equal(existsSync(wtBound.worktreeRoot), true);
    assert.match(git(repo, 'branch', '--list', 'superspace/boundbr00001'), /\+?\s*superspace\/boundbr00001$/);

    // Matching expectedBranch succeeds and deletes branch cleanly.
    const removedBound = await removeWorktree(wtBound.worktreeRoot, {
      activeWorktreePaths: new Set(),
      deleteBranch: true,
      expectedBranch: 'superspace/boundbr00001',
    });
    assert.equal(removedBound.branchDeleted, true);
    assert.equal(existsSync(wtBound.worktreeRoot), false);
    assert.equal(git(repo, 'branch', '--list', 'superspace/boundbr00001'), '');
  });

  it('detects real gitignored files (.env and .superspace/local.log) in inspectWorktreeIgnoredFiles and fails closed with inspection_failed on git error', async () => {
    const repo = makeRepo('superspace-ign-');
    writeFileSync(join(repo, '.gitignore'), '.env\n.superspace/local.log\n');
    git(repo, 'add', '.gitignore');
    git(repo, 'commit', '-q', '-m', 'add gitignore');

    const wt = await createWorktree(repo, 'igncheck0001');
    writeFileSync(join(wt.worktreeRoot, '.env'), 'API_KEY=secret\n');
    mkdirSync(join(wt.worktreeRoot, '.superspace'), { recursive: true });
    writeFileSync(join(wt.worktreeRoot, '.superspace', 'local.log'), 'user log\n');

    // inspectWorktreeIgnoredFiles (used by FinishPreview) MUST report BOTH `.env` and `.superspace/local.log`!
    const ign = await inspectWorktreeIgnoredFiles(wt.worktreeRoot);
    assert.equal(ign.hasIgnoredFiles, true);
    assert.equal(ign.ignoredCount, 2);
    assert.equal(ign.ignoredInspectionFailed, false);

    // Corrupt this worktree's git index so `git status` fails -> BOTH inspectWorktreeIgnoredFiles AND listWorktrees MUST fail closed!
    const adminIndex = join(repo, '.git', 'worktrees', 'igncheck0001', 'index');
    writeFileSync(adminIndex, 'NOT_A_VALID_GIT_INDEX_HEADER');
    const ignFailed = await inspectWorktreeIgnoredFiles(wt.worktreeRoot);
    assert.equal(ignFailed.ignoredInspectionFailed, true);
    const listed = await listWorktrees([repo], []);
    const item = listed.find((w) => w.path === wt.worktreeRoot);
    assert.ok(item);
    assert.ok(item.keptBecause.includes('inspection_failed'));
    assert.ok(!/safe to clean up/i.test(item.keptBecauseSummary));
    assert.match(item.keptBecauseSummary, /Git inspection failed/i);
  });

  it('resolveRollbackWorktreeTarget never targets originCwd for Claude worktree launches and collectOpenWorktreePaths resolves delegateThread links', async () => {
    const repo = makeRepo('superspace-rollback-');
    const existingWt = await createWorktree(repo, 'existing0001');
    const freshWt = await createWorktree(repo, 'freshnew0002');

    // Claude worktree launch from an existing managed checkout retains originCwd without createdWorktreeRoot -> MUST return undefined!
    const claudeRollback = resolveRollbackWorktreeTarget({
      isFreshSession: true,
      createWt: true,
      originCwd: existingWt.worktreeRoot,
      originWorktreeRoot: existingWt.worktreeRoot,
      startedMeta: {},
    });
    assert.equal(claudeRollback, undefined);

    // Even if createdWorktreeRoot somehow matched originCwd -> MUST return undefined!
    const sameOriginRollback = resolveRollbackWorktreeTarget({
      isFreshSession: true,
      createWt: true,
      originCwd: existingWt.worktreeRoot,
      originWorktreeRoot: existingWt.worktreeRoot,
      startedMeta: {
        createdWorktreeRoot: existingWt.worktreeRoot,
        createdWorktreeBranch: existingWt.branch,
      },
    });
    assert.equal(sameOriginRollback, undefined);

    // Provably newly created worktree distinct from originCwd -> returns exact path + expectedBranch!
    const validRollback = resolveRollbackWorktreeTarget({
      isFreshSession: true,
      createWt: true,
      originCwd: existingWt.worktreeRoot,
      originWorktreeRoot: existingWt.worktreeRoot,
      startedMeta: {
        createdWorktreeRoot: freshWt.worktreeRoot,
        createdWorktreeBranch: freshWt.branch,
      },
    });
    assert.deepEqual(validRollback, {
      path: freshWt.worktreeRoot,
      expectedBranch: freshWt.branch,
    });

    // Open Work item linked ONLY via delegate_thread + thread_segments resolves worktree path!
    const dbDir = makeTempDir('superspace-open-wt-db-');
    const db = new Db(join(dbDir, 'superspace.db'));
    try {
      const now = Date.now();
      db.sql
        .prepare(
          `INSERT INTO work_items (id, space_id, title, status, delegate_thread, revision, created_at, updated_at)
           VALUES ('w-open-1', 'main', 'Open delegate task', 'active', 'thread-1', 1, ?, ?)`,
        )
        .run(now, now);
      db.sql
        .prepare(
          `INSERT INTO thread_segments (thread_id, seq, session_id, backend, started_at, last_seen_at)
           VALUES ('thread-1', 1, 'sess-wt-1', 'codex', ?, ?)`,
        )
        .run(now, now);
      const openPaths = collectOpenWorktreePaths({
        db,
        sessions: [
          makeSession({
            id: 'sess-wt-1',
            cwd: existingWt.worktreeRoot,
            status: 'not-running',
          }),
        ],
      });
      assert.equal(openPaths.has(existingWt.worktreeRoot), true);
      const listed = await listWorktrees([repo], [], { openWorktreePaths: openPaths });
      const item = listed.find((w) => w.path === existingWt.worktreeRoot);
      assert.ok(item);
      assert.ok(item.keptBecause.includes('open_work_item'));
    } finally {
      db.close();
    }
  });
});
