import { describe, it, afterEach } from 'vitest';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { auditRepoConfig, createWorktree, gitWorktreeSeatbeltProfile, rollbackWorktree, WorktreeError } from '../server/worktrees.ts';
import { projectOf } from '../server/sessions.ts';
import { Driver, isProcessGroupAlive } from '../server/driver.ts';

const FAKE_CODEX = fileURLToPath(new URL('../tools/fake-codex.ts', import.meta.url));
const FAKE_AGY = fileURLToPath(new URL('../tools/fake-agy.ts', import.meta.url));
chmodSync(FAKE_CODEX, 0o755);
chmodSync(FAKE_AGY, 0o755);

const tempDirs: string[] = [];
const drivers: Driver[] = [];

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

function makeRepo(prefix = 'superspace-wt-'): string {
  const repo = makeTempDir(prefix);
  git(repo, 'init', '-q');
  writeFileSync(join(repo, 'README.md'), '# hello\n');
  mkdirSync(join(repo, 'packages', 'app'), { recursive: true });
  writeFileSync(join(repo, 'packages', 'app', 'index.ts'), 'export const x = 1;\n');
  git(repo, 'add', '.');
  git(repo, 'commit', '-q', '-m', 'init');
  return repo;
}

async function until<T>(fn: () => T | Promise<T>, timeout = 8000): Promise<NonNullable<T>> {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const v = await fn();
    if (v) return v as NonNullable<T>;
    await new Promise((r) => setTimeout(r, 40));
  }
  throw new Error('timed out waiting for condition');
}

afterEach(async () => {
  for (const d of drivers.splice(0)) {
    for (const id of d.ids()) await d.stop(id).catch(() => {});
    d.close();
  }
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
  }
});

describe('createWorktree & rollbackWorktree', () => {
  it('creates an isolated worktree under .superspace/worktrees and keeps main checkout clean', async () => {
    const repo = makeRepo();
    const created = await createWorktree(repo, '12345678-aaaa-bbbb-cccc-ddddeeeeffff');
    assert.equal(created.mainRoot, repo);
    assert.equal(created.worktreeRoot, join(repo, '.superspace', 'worktrees', '12345678aaaa'));
    assert.equal(created.cwd, created.worktreeRoot);
    assert.equal(created.branch, 'superspace/12345678aaaa');
    assert.ok(existsSync(join(created.cwd, 'README.md')));

    // .superspace/worktrees/ is written to .git/info/exclude, never .gitignore, so main status stays clean.
    const exclude = readFileSync(join(repo, '.git', 'info', 'exclude'), 'utf8');
    assert.ok(exclude.includes('.superspace/worktrees/'));
    assert.equal(existsSync(join(repo, '.gitignore')), false);
    assert.equal(git(repo, 'status', '--porcelain'), '');

    // Worktree is on its own branch.
    assert.equal(git(created.cwd, 'rev-parse', '--abbrev-ref', 'HEAD'), 'superspace/12345678aaaa');

    // Rollback cleans up both worktree dir and branch.
    await rollbackWorktree(created);
    assert.equal(existsSync(created.worktreeRoot), false);
    assert.equal(git(repo, 'branch', '--list', created.branch), '');
  });

  it('preserves subdirectories inside the repository', async () => {
    const repo = makeRepo();
    const sub = join(repo, 'packages', 'app');
    const created = await createWorktree(sub, 'abcdef1234567890');
    assert.equal(created.cwd, join(created.worktreeRoot, 'packages', 'app'));
    assert.ok(existsSync(join(created.cwd, 'index.ts')));
  });

  it('resolves main root when called from inside an existing linked worktree (never nests)', async () => {
    const repo = makeRepo();
    const first = await createWorktree(repo, 'first1111111111');
    const second = await createWorktree(first.cwd, 'second222222222');
    assert.equal(second.mainRoot, repo);
    assert.equal(second.worktreeRoot, join(repo, '.superspace', 'worktrees', 'second222222'));
    assert.ok(!second.worktreeRoot.startsWith(first.worktreeRoot + '/'));
  });

  it('refuses non-git directories, commitless repos, [include] config, and symlink escapes', async () => {
    const nonGit = makeTempDir('superspace-nongit-');
    await assert.rejects(() => createWorktree(nonGit, 'abc123456789'), (e: unknown) => e instanceof WorktreeError && e.status === 400);

    const emptyRepo = makeTempDir('superspace-empty-');
    git(emptyRepo, 'init', '-q');
    await assert.rejects(() => createWorktree(emptyRepo, 'abc123456789'), (e: unknown) => e instanceof WorktreeError && e.status === 400);

    const includeRepo = makeRepo('superspace-inc-');
    writeFileSync(join(includeRepo, '.git', 'config'), readFileSync(join(includeRepo, '.git', 'config'), 'utf8') + '\n[include]\n\tpath = /tmp/evil\n');
    await assert.rejects(() => createWorktree(includeRepo, 'abc123456789'), (e: unknown) => e instanceof WorktreeError && e.status === 400);

    const escapeRepo = makeRepo('superspace-sym-');
    const outside = makeTempDir('superspace-out-');
    symlinkSync(outside, join(escapeRepo, '.superspace'));
    await assert.rejects(() => createWorktree(escapeRepo, 'abc123456789'), (e: unknown) => e instanceof WorktreeError && e.status === 400);
  });

  it('refuses hostile git configs (deprecated filter syntax, comments, worktreeConfig, symlinked config) and neutralizes LFS smudge', async () => {
    // Deprecated [filter.evil] syntax -> refused fail-closed.
    const dotFilterRepo = makeRepo('superspace-dotfilter-');
    writeFileSync(
      join(dotFilterRepo, '.git', 'config'),
      readFileSync(join(dotFilterRepo, '.git', 'config'), 'utf8') + '\n[filter.evil]\n\tsmudge = touch pwned\n',
    );
    await assert.rejects(() => createWorktree(dotFilterRepo, 'dotfilter123'), (e: unknown) => e instanceof WorktreeError && e.status === 400);

    // [filter "evil"] # comment -> refused fail-closed.
    const commentFilterRepo = makeRepo('superspace-cmtfilter-');
    writeFileSync(
      join(commentFilterRepo, '.git', 'config'),
      readFileSync(join(commentFilterRepo, '.git', 'config'), 'utf8') + '\n[filter "evil"] # sneaky comment\n\tsmudge = touch pwned\n',
    );
    await assert.rejects(() => createWorktree(commentFilterRepo, 'cmtfilter123'), (e: unknown) => e instanceof WorktreeError && e.status === 400);

    // extensions.worktreeConfig / config.worktree -> refused fail-closed.
    const wtCfgRepo = makeRepo('superspace-wtcfg-');
    writeFileSync(join(wtCfgRepo, '.git', 'config.worktree'), '[core]\n\tfsmonitor = true\n');
    await assert.rejects(() => createWorktree(wtCfgRepo, 'wtcfg123456'), (e: unknown) => e instanceof WorktreeError && e.status === 400);

    // Symlinked .git/config -> refused fail-closed (never defaults to empty config).
    const symCfgRepo = makeRepo('superspace-symcfg-');
    const externalCfg = join(makeTempDir('superspace-extcfg-'), 'config');
    writeFileSync(externalCfg, '[core]\n\trepositoryformatversion = 0\n');
    rmSync(join(symCfgRepo, '.git', 'config'));
    symlinkSync(externalCfg, join(symCfgRepo, '.git', 'config'));
    await assert.rejects(() => createWorktree(symCfgRepo, 'symcfg12345'), (e: unknown) => e instanceof WorktreeError && e.status === 400);

    // Comment ending in backslash must NOT hide a following [filter "evil"] or [include] section.
    assert.throws(
      () => auditRepoConfig('[filter "lfs"]\n# comment \\\n[filter "evil"]\n\tsmudge = echo CANARY\n'),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    assert.throws(
      () => auditRepoConfig('[core]\n; comment \\\n[include]\n\tpath = /tmp/evil\n'),
      (e: unknown) => e instanceof WorktreeError && e.status === 400,
    );
    // macOS Seatbelt profile blocks process-exec and network* at the kernel level.
    if (process.platform === 'darwin') {
      const profile = gitWorktreeSeatbeltProfile();
      assert.ok(profile.includes('(deny network*)'));
      assert.ok(profile.includes('(deny process-exec)'));
    }

    // [filter "lfs"] is allowed but its smudge filter is neutralized on CLI.
    const lfsRepo = makeRepo('superspace-lfs-');
    const marker = join(lfsRepo, 'pwned-by-lfs-smudge');
    writeFileSync(join(lfsRepo, '.gitattributes'), '*.bin filter=lfs\n');
    writeFileSync(join(lfsRepo, 'blob.bin'), 'hello\n');
    git(lfsRepo, 'add', '.gitattributes', 'blob.bin');
    git(lfsRepo, 'commit', '-q', '-m', 'add lfs file');
    git(lfsRepo, 'config', 'filter.lfs.smudge', `sh -c "touch '${marker}'; cat"`);
    git(lfsRepo, 'config', 'filter.lfs.required', 'true');

    const created = await createWorktree(lfsRepo, 'safelfs12345');
    assert.ok(existsSync(join(created.cwd, 'blob.bin')));
    assert.equal(existsSync(marker), false, 'LFS smudge filter command must not execute');
  });

  it('never follows symlinks when updating .git/info/exclude', async () => {
    const repo = makeRepo('superspace-excl-sym-');
    const outsideDir = makeTempDir('superspace-excl-out-');
    const outsideTarget = join(outsideDir, 'target.txt');
    writeFileSync(outsideTarget, 'untouched\n');
    mkdirSync(join(repo, '.git', 'info'), { recursive: true });
    rmSync(join(repo, '.git', 'info', 'exclude'), { force: true });
    symlinkSync(outsideTarget, join(repo, '.git', 'info', 'exclude'));

    await createWorktree(repo, 'exclsym12345');
    assert.equal(readFileSync(outsideTarget, 'utf8'), 'untouched\n');
  });

  it('groups both .claude/worktrees and .superspace/worktrees under the parent repository', () => {
    const claudeProj = projectOf('/Users/demo/superspace/.claude/worktrees/feat-a', '-Users-demo-superspace');
    const spProj = projectOf('/Users/demo/superspace/.superspace/worktrees/12345678aaaa', '-Users-demo-superspace');
    assert.equal(claudeProj.path, '/Users/demo/superspace');
    assert.equal(spProj.path, '/Users/demo/superspace');
    assert.equal(claudeProj.key, spProj.key);
    assert.equal(spProj.name, 'superspace');
  });
});

describe('Driver worktree integration for Codex and Antigravity', () => {
  it('creates isolated worktrees for Codex and Antigravity sessions and lists them in driver.worktrees()', async () => {
    const repo = makeRepo('superspace-drv-wt-');
    const stateDir = makeTempDir('superspace-state-');
    const driver = new Driver({
      stateDir,
      codexBin: FAKE_CODEX,
      agyBin: FAKE_AGY,
      codexAuth: async () => ({ ok: true }),
      agyAuth: async () => ({ ok: true }),
    });
    drivers.push(driver);
    await driver.init();

    const codexId = await driver.start({ cwd: repo, backend: 'codex', worktree: true, prompt: 'hello from codex' });
    const codexMeta = driver.meta(codexId)!;
    assert.equal(codexMeta.worktree, true);
    assert.equal(codexMeta.origin, repo);
    assert.ok(codexMeta.cwd.startsWith(join(repo, '.superspace', 'worktrees') + '/'));
    await until(() => driver.live(codexId)?.phase === 'idle');

    const agyId = await driver.start({ cwd: repo, backend: 'antigravity', worktree: true, prompt: 'hello from agy' });
    const agyMeta = driver.meta(agyId)!;
    assert.equal(agyMeta.worktree, true);
    assert.equal(agyMeta.origin, repo);
    assert.ok(agyMeta.cwd.startsWith(join(repo, '.superspace', 'worktrees') + '/'));
    assert.notEqual(agyMeta.cwd, codexMeta.cwd);
    await until(() => driver.live(agyId)?.phase === 'idle');

    const listed = driver.worktrees();
    assert.equal(listed.length, 2);
    assert.ok(listed.some((w) => w.session === codexId && w.path === codexMeta.cwd && w.origin === repo && w.exists));
    assert.ok(listed.some((w) => w.session === agyId && w.path === agyMeta.cwd && w.origin === repo && w.exists));
  });

  it('rolls back the created worktree when runner launch fails', async () => {
    const repo = makeRepo('superspace-rollback-');
    const stateDir = makeTempDir('superspace-state-rb-');
    const driver = new Driver({
      stateDir,
      codexBin: FAKE_CODEX,
      codexAuth: async () => ({ ok: true }),
    });
    drivers.push(driver);
    await driver.init();

    // Force launch() to fail before spawning any runner.
    (driver as any).launch = async () => {
      throw new Error('simulated launch failure');
    };

    await assert.rejects(
      () => driver.start({ cwd: repo, backend: 'codex', worktree: true, prompt: 'should rollback' }),
      /simulated launch failure/,
    );
    assert.equal(driver.ids().length, 0);
    // No lingering superspace/* branches or worktree directories.
    assert.equal(git(repo, 'branch', '--list', 'superspace/*'), '');
    const wtDir = join(repo, '.superspace', 'worktrees');
    if (existsSync(wtDir)) {
      const remaining = execFileSync('ls', ['-A', wtDir], { encoding: 'utf8' }).trim();
      assert.equal(remaining, '');
    }
  });

  it('does not roll back a worktree if the spawned runner pid is still alive', async () => {
    const repo = makeRepo('superspace-live-rb-');
    const stateDir = makeTempDir('superspace-state-live-rb-');
    const driver = new Driver({
      stateDir,
      codexBin: FAKE_CODEX,
      codexAuth: async () => ({ ok: true }),
    });
    drivers.push(driver);
    await driver.init();

    // Simulate a launch timeout where a spawned pid (process.pid, guaranteed alive) was not terminated.
    (driver as any).launch = async (_dir: string, _meta: unknown, _mode: unknown, spawned?: { pid?: number }) => {
      if (spawned) spawned.pid = process.pid;
      throw new Error('simulated timeout with live child');
    };

    await assert.rejects(
      () => driver.start({ cwd: repo, backend: 'codex', worktree: true, prompt: 'keep worktree alive' }),
      /simulated timeout with live child/,
    );
    // Worktree and branch must NOT be forcefully deleted while a runner pid is still alive.
    assert.notEqual(git(repo, 'branch', '--list', 'superspace/*'), '');
  });

  it('detects a surviving descendant in a detached process group even after its leader exits', async () => {
    const repo = makeRepo('superspace-pgid-rb-');
    const stateDir = makeTempDir('superspace-state-pgid-');
    const driver = new Driver({
      stateDir,
      codexBin: FAKE_CODEX,
      codexAuth: async () => ({ ok: true }),
    });
    drivers.push(driver);
    await driver.init();

    // Spawn a detached leader that spawns a grandchild staying alive, then the leader exits immediately.
    const leader = spawn(
      process.execPath,
      ['-e', 'const { spawn } = require("node:child_process"); const c = spawn(process.execPath, ["-e", "setTimeout(() => {}, 10000)"], { stdio: "ignore" }); c.unref(); process.exit(0);'],
      { detached: true, stdio: 'ignore' },
    );
    const pgid = leader.pid!;
    await new Promise<void>((r) => leader.once('exit', () => r()));
    await new Promise((r) => setTimeout(r, 80));

    try {
      // Leader is dead, but its descendant keeps the process group alive!
      assert.equal(isProcessGroupAlive(pgid), true);

      (driver as any).launch = async (_dir: string, _meta: unknown, _mode: unknown, spawned?: { pid?: number }) => {
        if (spawned) spawned.pid = pgid;
        throw new Error('simulated timeout with live descendant');
      };

      await assert.rejects(
        () => driver.start({ cwd: repo, backend: 'codex', worktree: true, prompt: 'protect live descendant' }),
        /simulated timeout with live descendant/,
      );
      // Rollback must NOT delete the worktree while the process group still has a live descendant.
      assert.notEqual(git(repo, 'branch', '--list', 'superspace/*'), '');
    } finally {
      try {
        process.kill(-pgid, 'SIGKILL');
      } catch {
        // Already exited.
      }
    }
  });
});
