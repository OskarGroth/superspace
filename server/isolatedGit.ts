// Git that reads a repository without its settings: nothing the repository, Oskar's global
// git config or the environment configures can run.
//
// Instead of switching off risky settings one by one (hooks, fsmonitor, filters, diff and
// textconv drivers, submodule diffs, lazy fetches, pagers, includes…), git never sees them.
// It runs against a throwaway git folder that borrows the repository's objects (through
// `alternates`) and a copy of its index, with a config Superspace writes from an allowlist;
// global and system config and every inherited GIT_* variable are cut off. The working tree
// is read as is: its .gitattributes can only name drivers, and with no config defining them
// those do nothing.

import { execFile } from 'node:child_process';
import { constants, existsSync } from 'node:fs';
import { lstat, mkdir, mkdtemp, open, readdir, realpath, rm, utimes, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';

// Git by absolute path from the usual install places, never found through PATH (which a
// repository could plant a `git` on).
const GIT = ['/opt/homebrew/bin/git', '/usr/local/bin/git', '/usr/bin/git'].find((p) => existsSync(p)) ?? '/usr/bin/git';

/**
 * Reads a small regular file without following a link or blocking on a pipe, up to `max`
 * bytes: a git folder's files are the repository's to choose, and could be a FIFO or a link
 * to /dev/zero. Undefined for anything else.
 */
export async function readSafe(path: string, max: number): Promise<Buffer | undefined> {
  let fh;
  try {
    fh = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const st = await fh.stat();
    if (!st.isFile() || st.size > max) return undefined;
    const buf = Buffer.alloc(st.size);
    const { bytesRead } = await fh.read(buf, 0, st.size, 0);
    return buf.subarray(0, bytesRead);
  } catch {
    return undefined;
  } finally {
    await fh?.close();
  }
}

/** A path as git lists it that stays inside the working tree: no "..", no ".git", not absolute. */
export function insideTree(path: string): boolean {
  if (!path || path.startsWith('/')) return false;
  return path.split('/').every((part) => part !== '..' && part !== '.' && part !== '' && part.toLowerCase() !== '.git');
}

export interface Repo {
  /** The working tree's top folder. */
  root: string;
  /** This checkout's git folder (a linked worktree's own, under the main one). */
  gitDir: string;
  /** Where objects and refs live (the main git folder). */
  commonDir: string;
}

const exists = (p: string) => lstat(p).then(() => true, () => false);
const read = (p: string, max = 64 * 1024) => readSafe(p, max).then((b) => b?.toString('utf8').trim());

/** Finds the repository containing `cwd` by reading files only (running git would read its config). */
export async function findRepo(cwd: string): Promise<Repo | undefined> {
  let dir = await realpath(cwd).catch(() => cwd);
  for (;;) {
    const dotGit = join(dir, '.git');
    const st = await lstat(dotGit).catch(() => undefined);
    let gitDir: string | undefined;
    if (st?.isDirectory()) gitDir = dotGit;
    else if (st?.isFile()) {
      const m = /^gitdir:\s*(.+)$/m.exec((await read(dotGit)) ?? '');
      if (m) gitDir = resolve(dir, m[1]);
    }
    // Only a repository of this user's own, as git's safe.directory would insist.
    const own = gitDir && (await lstat(gitDir).then((s) => s.uid === process.getuid?.(), () => false));
    if (gitDir && own && (await exists(join(gitDir, 'HEAD')))) {
      const commonPath = join(gitDir, 'commondir');
      const common = (await exists(commonPath)) ? await read(commonPath) : undefined;
      return { root: dir, gitDir, commonDir: common ? resolve(gitDir, common) : gitDir };
    }
    if (gitDir) return undefined; // Found one, but not Oskar's: don't look further up.
    if (dirname(dir) === dir) return undefined;
    dir = dirname(dir);
  }
}

/** HEAD's commit and branch, from the ref files (loose, then packed). */
export async function readHead(repo: Repo): Promise<{ commit?: string; branch?: string }> {
  const head = (await read(join(repo.gitDir, 'HEAD'))) ?? '';
  if (/^[0-9a-f]{40}([0-9a-f]{24})?$/.test(head)) return { commit: head };
  const ref = /^ref:\s*(refs\/[A-Za-z0-9._\/-]+)$/.exec(head)?.[1];
  if (!ref || !insideTree(ref)) return {};
  const branch = ref.startsWith('refs/heads/') ? ref.slice(11) : undefined;
  const loose = await read(join(repo.commonDir, ref));
  if (loose && /^[0-9a-f]{40,64}$/.test(loose)) return { commit: loose, branch };
  const packed = (await read(join(repo.commonDir, 'packed-refs'), 64 * 1024 * 1024)) ?? '';
  for (const line of packed.split('\n')) {
    const [sha, name] = line.split(' ');
    if (name === ref && /^[0-9a-f]{40,64}$/.test(sha)) return { commit: sha, branch };
  }
  return { branch }; // No commits yet.
}

/** The few settings carried over: how objects are named and how paths are spelled. */
async function allowedConfig(repo: Repo): Promise<string> {
  const text = (await read(join(repo.commonDir, 'config'), 1024 * 1024)) ?? '';
  let section = '';
  const kept: Record<string, string> = {};
  for (const raw of text.split('\n')) {
    const line = raw.trim();
    const s = /^\[([A-Za-z]+)\]$/.exec(line);
    if (s) {
      section = s[1].toLowerCase();
      continue;
    }
    const kv = /^([A-Za-z]+)\s*=\s*([A-Za-z0-9]+)$/.exec(line);
    if (!kv) continue;
    const key = `${section}.${kv[1].toLowerCase()}`;
    if (key === 'extensions.objectformat' && /^(sha1|sha256)$/.test(kv[2])) kept[key] = kv[2];
    if ((key === 'core.ignorecase' || key === 'core.precomposeunicode') && /^(true|false)$/i.test(kv[2])) kept[key] = kv[2].toLowerCase();
  }
  const objectFormat = kept['extensions.objectformat'];
  return [
    '[core]',
    `\trepositoryformatversion = ${objectFormat ? 1 : 0}`,
    '\tbare = false',
    '\tquotepath = false',
    ...(['core.ignorecase', 'core.precomposeunicode'] as const).filter((k) => kept[k]).map((k) => `\t${k.slice(5)} = ${kept[k]}`),
    ...(objectFormat ? ['[extensions]', `\tobjectformat = ${objectFormat}`] : []),
    '',
  ].join('\n');
}

export type Git = (args: string[]) => Promise<string>;

/** The one sharedindex file (of a split index) that `index` names by its hash, if any. */
export function sharedIndexOf(index: Buffer, files: string[]): string | undefined {
  return files.find((f) => {
    const hex = /^sharedindex\.([0-9a-f]{40}|[0-9a-f]{64})$/.exec(f)?.[1];
    return !!hex && index.includes(Buffer.from(hex, 'hex'));
  });
}

/** Refs kept in a reftable (newer git) can't be read from files; such a repository isn't shown. */
export async function usesReftable(repo: Repo): Promise<boolean> {
  return exists(join(repo.commonDir, 'reftable'));
}

const GIT_BUSY_MARKERS: ReadonlyArray<readonly [string, string]> = [
  ['rebase-merge', 'rebase'],
  ['rebase-apply', 'rebase'],
  ['MERGE_HEAD', 'merge'],
  ['REBASE_HEAD', 'rebase'],
  ['CHERRY_PICK_HEAD', 'cherry-pick'],
  ['REVERT_HEAD', 'revert'],
];

const SQUASH_CONFLICT_RE = /(?:^#\s*Conflicts?:|<<<<<<<|=======|>>>>>>>)/m;

/**
 * Detects an in-progress mutating git operation in `gitDir` without spawning git:
 * checks `rebase-merge`, `rebase-apply`, `MERGE_HEAD`, `REBASE_HEAD`, `CHERRY_PICK_HEAD`,
 * `REVERT_HEAD`, and conflicted `SQUASH_MSG`. Returns a short operation label if busy.
 */
export async function detectGitBusyOperation(gitDir: string): Promise<string | undefined> {
  for (const [marker, label] of GIT_BUSY_MARKERS) {
    if (await exists(join(gitDir, marker))) {
      return label;
    }
  }
  const squashPath = join(gitDir, 'SQUASH_MSG');
  const squashSt = await lstat(squashPath).catch(() => undefined);
  if (squashSt) {
    // Fail closed if SQUASH_MSG is a symlink or unreadable special node.
    if (squashSt.isSymbolicLink() || !squashSt.isFile()) return 'squash merge';
    const squashBuf = await readSafe(squashPath, 64 * 1024);
    if (!squashBuf || SQUASH_CONFLICT_RE.test(squashBuf.toString('utf8'))) {
      return 'squash merge';
    }
    const mergeMsgBuf = await readSafe(join(gitDir, 'MERGE_MSG'), 64 * 1024);
    if (mergeMsgBuf && SQUASH_CONFLICT_RE.test(mergeMsgBuf.toString('utf8'))) {
      return 'squash merge';
    }
  }
  return undefined;
}

/** Copies a git-folder file safely (see readSafe), keeping its times: git trusts an index's timestamp. */
async function copySafe(from: string, to: string, max: number): Promise<Buffer | undefined> {
  const data = await readSafe(from, max);
  if (!data) return undefined;
  await writeFile(to, data);
  const st = await lstat(from).catch(() => undefined);
  if (st) await utimes(to, st.atime, st.mtime);
  return data;
}

/** Runs `use` with a git bound to `repo` in isolation; the throwaway folder is removed after. */
export async function isolated<T>(repo: Repo, use: (git: Git, head: { commit?: string; branch?: string }) => Promise<T>): Promise<T> {
  const tmp = await mkdtemp(join(tmpdir(), 'superspace-git-'));
  try {
    const head = await readHead(repo);
    await mkdir(join(tmp, 'objects', 'info'), { recursive: true });
    await mkdir(join(tmp, 'refs'));
    await mkdir(join(tmp, 'info'));
    await mkdir(join(tmp, 'home'));
    // Detached at HEAD's commit (or an unborn branch), so no refs are needed.
    await writeFile(join(tmp, 'HEAD'), head.commit ? `${head.commit}\n` : 'ref: refs/heads/unborn\n');
    await writeFile(join(tmp, 'objects', 'info', 'alternates'), join(repo.commonDir, 'objects') + '\n');
    await writeFile(join(tmp, 'config'), await allowedConfig(repo));
    const INDEX_MAX = 512 * 1024 * 1024;
    const index = await copySafe(join(repo.gitDir, 'index'), join(tmp, 'index'), INDEX_MAX);
    // A split index keeps part of itself in a sharedindex file, which the index names by its
    // hash: copy only that one, within what's left of the cap.
    const shared = index && sharedIndexOf(index, await readdir(repo.gitDir).catch(() => []));
    if (index && shared) await copySafe(join(repo.gitDir, shared), join(tmp, shared), INDEX_MAX - index.length);
    await copySafe(join(repo.commonDir, 'info', 'exclude'), join(tmp, 'info', 'exclude'), 1024 * 1024);
    // Nothing inherited: no GIT_* variable (or Xcode's tool choice) from the host's environment
    // reaches git, and helpers it starts come only from system folders.
    const env: NodeJS.ProcessEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('GIT_') && k !== 'DEVELOPER_DIR'));
    Object.assign(env, {
      PATH: [dirname(GIT), '/usr/bin', '/bin', '/usr/sbin', '/sbin'].join(':'),
      GIT_DIR: tmp,
      GIT_WORK_TREE: repo.root,
      GIT_CONFIG_NOSYSTEM: '1',
      GIT_CONFIG_SYSTEM: '/dev/null',
      GIT_CONFIG_GLOBAL: '/dev/null',
      GIT_ATTR_NOSYSTEM: '1',
      HOME: join(tmp, 'home'),
      XDG_CONFIG_HOME: join(tmp, 'home'),
      GIT_NO_LAZY_FETCH: '1',
      GIT_NO_REPLACE_OBJECTS: '1',
      GIT_OPTIONAL_LOCKS: '0',
      GIT_TERMINAL_PROMPT: '0',
      GIT_PAGER: 'cat',
    });
    const git: Git = (args) =>
      new Promise((ok, fail) =>
        execFile(GIT, args, { cwd: repo.root, env, maxBuffer: 64 * 1024 * 1024, timeout: 15_000 }, (err, stdout) => (err ? fail(err) : ok(stdout))),
      );
    return await use(git, head);
  } finally {
    await rm(tmp, { recursive: true, force: true });
  }
}
