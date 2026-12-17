// Worktree Branch-vs-Base read-only diff (`mergeBase..HEAD`) and strict local fast-forward landing.
//
// Security & git invariants (locked by 3-model council + AGENTS.md):
// - Zero network git operations (never fetch/pull/push); strictly local validated branch refs & OIDs.
// - Never switches branches in Oskar's main checkout; refuses if main checkout is on a different
//   branch, detached HEAD, dirty (excluding `.superspace/`), or has an active live runner.
// - Only fast-forward landing (`git merge --ff-only --no-overwrite-ignore --no-verify --no-autostash`)
//   in v1, bound to exact `(expectedBaseBranch, expectedBaseOid, expectedSourceOid, confirmTarget)`
//   under `withWorkspaceLease(commonReal)` + caller checkout reservation on `mainRoot`.
// - Reuses `resolveVerifiedRepo`, `runSeatbeltGit`, and `verifySafeRepoConfig` (rejecting hooks,
//   custom filters, and custom merge/diff drivers).

import { lstat, readdir, realpath } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import type { BranchCommit, BranchDiff, FinishPreview, FinishResult } from '../shared/types.ts';
import { applyDiffTiering, diffTracked, MAX_FILES } from './changes.ts';
import { CheckpointError, resolveVerifiedRepo, runSeatbeltGit, withWorkspaceLease } from './checkpoints.ts';
import { detectGitBusyOperation, findRepo, insideTree, isolated, readHead, readSafe, usesReftable, type Repo } from './isolatedGit.ts';
import { inspectWorktreeIgnoredFiles, SUPERSPACE_WORKTREES_REL } from './worktrees.ts';

const FULL_OID = /^[0-9a-f]{40}([0-9a-f]{24})?$/;
const MAX_BRANCH_COMMITS = 50;

/** Validates a local branch name strictly (no `..`, leading `-`, `@{`, control chars, or `superspace/*`). */
export function isValidBaseBranchName(name: string): boolean {
  if (!name || name.length > 200) return false;
  if (name.startsWith('-') || name.startsWith('/') || name.endsWith('/') || name.endsWith('.')) return false;
  if (name.includes('..') || name.includes('@{') || name.includes('\\') || name.includes('//')) return false;
  if (/[\u0000-\u0020\u007f~^:?*[\]]/.test(name)) return false;
  if (name.startsWith('superspace/')) return false;
  return true;
}

/** Reads a local branch's commit OID directly from loose refs or packed-refs (zero subprocess, zero network). */
export async function readLocalBranchOid(commonDir: string, branch: string): Promise<string | undefined> {
  if (!isValidBaseBranchName(branch)) return undefined;
  const fullRef = `refs/heads/${branch}`;
  const loosePath = join(commonDir, fullRef);
  const loose = await readSafe(loosePath, 256);
  if (loose) {
    const text = loose.toString('utf8').trim();
    if (FULL_OID.test(text)) return text;
  }
  const packed = await readSafe(join(commonDir, 'packed-refs'), 4 * 1024 * 1024);
  if (packed) {
    for (const line of packed.toString('utf8').split('\n')) {
      if (!line || line.startsWith('#') || line.startsWith('^')) continue;
      const space = line.indexOf(' ');
      if (space <= 0) continue;
      const oid = line.slice(0, space).trim();
      const ref = line.slice(space + 1).trim();
      if (ref === fullRef && FULL_OID.test(oid)) return oid;
    }
  }
  return undefined;
}

/** Lists local candidate base branches (excluding `superspace/*`) from loose & packed refs. */
export async function listLocalBaseBranches(commonDir: string): Promise<string[]> {
  const names = new Set<string>();
  const walk = async (dir: string, prefix: string, depth: number): Promise<void> => {
    if (depth > 4 || names.size >= 40) return;
    const entries = await readdir(dir, { withFileTypes: true }).catch(() => []);
    for (const ent of entries) {
      if (ent.isSymbolicLink()) continue;
      const rel = prefix ? `${prefix}/${ent.name}` : ent.name;
      if (ent.isDirectory()) {
        if (rel === 'superspace') continue;
        await walk(join(dir, ent.name), rel, depth + 1);
      } else if (ent.isFile() && isValidBaseBranchName(rel)) {
        names.add(rel);
      }
    }
  };
  await walk(join(commonDir, 'refs', 'heads'), '', 0);

  const packed = await readSafe(join(commonDir, 'packed-refs'), 4 * 1024 * 1024);
  if (packed) {
    for (const line of packed.toString('utf8').split('\n')) {
      if (!line || line.startsWith('#') || line.startsWith('^')) continue;
      const space = line.indexOf(' ');
      if (space <= 0) continue;
      const ref = line.slice(space + 1).trim();
      if (!ref.startsWith('refs/heads/')) continue;
      const branch = ref.slice('refs/heads/'.length);
      if (isValidBaseBranchName(branch)) names.add(branch);
      if (names.size >= 40) break;
    }
  }

  return [...names].sort((a, b) => {
    const rank = (x: string) => (x === 'main' ? 0 : x === 'master' ? 1 : 2);
    const r = rank(a) - rank(b);
    return r !== 0 ? r : a.localeCompare(b);
  });
}

/** Resolves the verified canonical main checkout root for a linked worktree, or undefined if not a linked worktree. */
export async function resolveMainCheckout(repo: Repo): Promise<{ mainRoot: string; commonReal: string; mainHead: { commit?: string; branch?: string } } | undefined> {
  const commonReal = await realpath(repo.commonDir).catch(() => undefined);
  const gitReal = await realpath(repo.gitDir).catch(() => undefined);
  if (!commonReal || !gitReal || commonReal === gitReal) return undefined;
  if (basename(commonReal) !== '.git') return undefined;
  const st = await lstat(commonReal).catch(() => undefined);
  if (!st?.isDirectory() || (process.getuid && st.uid !== process.getuid())) return undefined;
  const mainRoot = await realpath(dirname(commonReal)).catch(() => undefined);
  if (!mainRoot) return undefined;
  // Reciprocal check: mainRoot must resolve back to the exact same commonDir.
  const mainRepo = await findRepo(mainRoot);
  if (!mainRepo) return undefined;
  const mainCommonReal = await realpath(mainRepo.commonDir).catch(() => undefined);
  if (mainCommonReal !== commonReal) return undefined;
  const mainHead = await readHead(mainRepo);
  return { mainRoot, commonReal, mainHead };
}

function isSuperspaceManagedWorktree(mainRoot: string, worktreeRoot: string): boolean {
  const base = join(mainRoot, SUPERSPACE_WORKTREES_REL);
  return worktreeRoot.startsWith(base + '/') && worktreeRoot !== base;
}

/** Counts porcelain-v2 dirty/untracked entries in a checkout, excluding `.superspace/` and never traversing submodules. */
async function countDirtyEntries(repo: Repo): Promise<{ count: number; failed: boolean }> {
  try {
    return await isolated(repo, async (git) => {
      const out = await git([
        'status',
        '--porcelain=v2',
        '-z',
        '--untracked-files=normal',
        '--ignore-submodules=all',
        '--',
        '.',
        ':(exclude,literal).superspace',
      ]);
      const entries = out.split('\0').filter((entry) => entry && !entry.startsWith(' '));
      return { count: entries.length, failed: false };
    });
  } catch {
    return { count: 1, failed: true };
  }
}

/** Checks index gitlinks (`160000`) without ever entering submodule working trees or configs. */
async function hasGitlinks(repo: Repo): Promise<boolean> {
  try {
    return await isolated(repo, async (git) => {
      const stage = await git(['ls-files', '--stage', '-z']);
      return stage.split('\0').some((line) => line.startsWith('160000 '));
    });
  } catch {
    return true;
  }
}

async function resolveBaseCandidate(
  commonDir: string,
  preferredBase: string | undefined,
  storedBase: string | undefined,
  mainBranch: string | undefined,
  sourceBranch: string | undefined,
): Promise<{ baseBranch?: string; baseOid?: string; availableBases: string[] }> {
  const availableBases = await listLocalBaseBranches(commonDir);
  const tryNames = [preferredBase, storedBase, mainBranch, 'main', 'master', availableBases[0]].filter(
    (b): b is string => Boolean(b && isValidBaseBranchName(b) && b !== sourceBranch),
  );
  for (const name of tryNames) {
    const oid = await readLocalBranchOid(commonDir, name);
    if (oid) return { baseBranch: name, baseOid: oid, availableBases };
  }
  return { availableBases };
}

function parseBranchCommits(raw: string): BranchCommit[] {
  if (!raw.trim()) return [];
  const out: BranchCommit[] = [];
  for (const rec of raw.split('\x1e')) {
    const trimmed = rec.trim();
    if (!trimmed) continue;
    const [oid, shortOid, tsRaw, subject] = trimmed.split('\x1f');
    if (!oid || !FULL_OID.test(oid)) continue;
    const sec = Number(tsRaw);
    out.push({
      oid,
      shortOid: shortOid || oid.slice(0, 7),
      subject: (subject ?? '').trim() || '(no subject)',
      authorDate: Number.isFinite(sec) ? sec * 1000 : 0,
    });
  }
  return out;
}

/**
 * Computes the read-only cumulative diff (`mergeBase..HEAD`) and ahead/behind status of a
 * linked worktree branch against its local base branch.
 */
export async function branchDiffIn(
  cwd: string,
  opts: { baseBranch?: string; storedBaseBranch?: string; file?: string } = {},
): Promise<BranchDiff> {
  const repo = await findRepo(cwd);
  if (!repo) {
    return { git: false, isWorktree: false, ahead: 0, behind: 0, uncommittedCount: 0, commits: [], files: [] };
  }
  if (await usesReftable(repo)) {
    return {
      git: true,
      isWorktree: false,
      root: repo.root,
      ahead: 0,
      behind: 0,
      uncommittedCount: 0,
      commits: [],
      files: [],
      note: 'This repository uses git reftables, which Superspace can’t read yet.',
    };
  }
  if (opts.file !== undefined && !insideTree(opts.file)) {
    return {
      git: true,
      isWorktree: false,
      root: repo.root,
      ahead: 0,
      behind: 0,
      uncommittedCount: 0,
      commits: [],
      files: [],
      note: 'Invalid file path.',
    };
  }

  const main = await resolveMainCheckout(repo);
  if (!main) {
    return {
      git: true,
      isWorktree: false,
      root: repo.root,
      ahead: 0,
      behind: 0,
      uncommittedCount: 0,
      commits: [],
      files: [],
      note: 'This session is running directly on the main checkout (not an isolated worktree).',
    };
  }

  const head = await readHead(repo);
  const canRemoveWorktree = isSuperspaceManagedWorktree(main.mainRoot, repo.root);
  const dirty = await countDirtyEntries(repo);

  if (!head.commit || !FULL_OID.test(head.commit)) {
    return {
      git: true,
      isWorktree: true,
      root: repo.root,
      mainRoot: main.mainRoot,
      branch: head.branch,
      ahead: 0,
      behind: 0,
      uncommittedCount: dirty.count,
      commits: [],
      files: [],
      canRemoveWorktree,
      note: 'This worktree has no commits yet.',
    };
  }

  if (opts.baseBranch !== undefined && !isValidBaseBranchName(opts.baseBranch)) {
    return {
      git: true,
      isWorktree: true,
      root: repo.root,
      mainRoot: main.mainRoot,
      branch: head.branch,
      headOid: head.commit,
      ahead: 0,
      behind: 0,
      uncommittedCount: dirty.count,
      commits: [],
      files: [],
      canRemoveWorktree,
      note: 'Invalid base branch name.',
    };
  }

  const { baseBranch, baseOid, availableBases } = await resolveBaseCandidate(
    main.commonReal,
    opts.baseBranch,
    opts.storedBaseBranch,
    main.mainHead.branch,
    head.branch,
  );
  if (!baseBranch || !baseOid) {
    return {
      git: true,
      isWorktree: true,
      root: repo.root,
      mainRoot: main.mainRoot,
      branch: head.branch,
      headOid: head.commit,
      availableBases,
      ahead: 0,
      behind: 0,
      uncommittedCount: dirty.count,
      commits: [],
      files: [],
      canRemoveWorktree,
      note: 'No local base branch found to compare against.',
    };
  }

  return isolated(repo, async (git) => {
    let mergeBaseOid: string;
    try {
      mergeBaseOid = (await git(['merge-base', baseOid, head.commit!])).trim();
    } catch {
      return {
        git: true,
        isWorktree: true,
        root: repo.root,
        mainRoot: main.mainRoot,
        branch: head.branch,
        headOid: head.commit,
        baseBranch,
        baseOid,
        availableBases,
        ahead: 0,
        behind: 0,
        uncommittedCount: dirty.count,
        commits: [],
        files: [],
        canRemoveWorktree,
        note: `Branch "${head.branch ?? 'HEAD'}" does not share a common history with "${baseBranch}".`,
      };
    }

    if (!FULL_OID.test(mergeBaseOid)) {
      return {
        git: true,
        isWorktree: true,
        root: repo.root,
        mainRoot: main.mainRoot,
        branch: head.branch,
        headOid: head.commit,
        baseBranch,
        baseOid,
        availableBases,
        ahead: 0,
        behind: 0,
        uncommittedCount: dirty.count,
        commits: [],
        files: [],
        canRemoveWorktree,
        note: 'Could not determine merge base for this branch.',
      };
    }

    const lrRaw = (await git(['rev-list', '--left-right', '--count', `${baseOid}...${head.commit!}`])).trim();
    const [behindStr, aheadStr] = lrRaw.split(/\s+/);
    const behind = Number.parseInt(behindStr ?? '0', 10) || 0;
    const ahead = Number.parseInt(aheadStr ?? '0', 10) || 0;

    if (opts.file) {
      const tracked = await diffTracked(git, mergeBaseOid, head.commit!, { file: opts.file });
      return {
        git: true,
        isWorktree: true,
        root: repo.root,
        mainRoot: main.mainRoot,
        branch: head.branch,
        headOid: head.commit,
        baseBranch,
        baseOid,
        mergeBaseOid,
        availableBases,
        ahead,
        behind,
        uncommittedCount: dirty.count,
        commits: [],
        files: tracked.files,
        more: false,
        canRemoveWorktree,
      };
    }

    const logRaw =
      ahead > 0
        ? await git([
            'log',
            `--max-count=${MAX_BRANCH_COMMITS}`,
            '--format=%H%x1f%h%x1f%at%x1f%s%x1e',
            `${mergeBaseOid}..${head.commit!}`,
          ]).catch(() => '')
        : '';
    const commits = parseBranchCommits(logRaw);
    const { files, totalTracked } = ahead > 0 ? await diffTracked(git, mergeBaseOid, head.commit!) : { files: [], totalTracked: 0 };

    return {
      git: true,
      isWorktree: true,
      root: repo.root,
      mainRoot: main.mainRoot,
      branch: head.branch,
      headOid: head.commit,
      baseBranch,
      baseOid,
      mergeBaseOid,
      availableBases,
      ahead,
      behind,
      uncommittedCount: dirty.count,
      commits,
      files: applyDiffTiering(files.slice(0, MAX_FILES)),
      more: totalTracked > MAX_FILES,
      canRemoveWorktree,
    };
  });
}

/**
 * Read-only dry-run preview assessing whether a worktree branch can be cleanly fast-forward
 * landed onto its local base branch in the main checkout.
 */
export async function finishPreviewIn(
  cwd: string,
  opts: {
    baseBranch?: string;
    storedBaseBranch?: string;
    findBusyCheckout?: (mainRoot: string, sourceRoot: string) => Promise<string | undefined> | string | undefined;
  } = {},
): Promise<FinishPreview> {
  const diff = await branchDiffIn(cwd, {
    baseBranch: opts.baseBranch,
    storedBaseBranch: opts.storedBaseBranch,
  });

  if (!diff.git || !diff.isWorktree || !diff.mainRoot || !diff.root) {
    return {
      canFastForward: false,
      reason: diff.note ?? 'Finish is only available for isolated git worktrees.',
      ahead: 0,
      behind: 0,
      mainClean: false,
      sourceClean: false,
      commits: [],
      canRemoveWorktree: false,
    };
  }

  const mainRepo = await findRepo(diff.mainRoot);
  if (!mainRepo) {
    return {
      canFastForward: false,
      reason: 'Could not verify the main repository checkout.',
      ahead: diff.ahead,
      behind: diff.behind,
      mainRoot: diff.mainRoot,
      mainClean: false,
      sourceClean: diff.uncommittedCount === 0,
      commits: diff.commits,
      canRemoveWorktree: Boolean(diff.canRemoveWorktree),
      worktreePath: diff.root,
    };
  }

  const mainHead = await readHead(mainRepo);
  const [mainDirty, mainHasSubmodules, sourceHasSubmodules, ignoredInfo] = await Promise.all([
    countDirtyEntries(mainRepo),
    hasGitlinks(mainRepo),
    findRepo(diff.root).then((r) => (r ? hasGitlinks(r) : true)),
    inspectWorktreeIgnoredFiles(diff.root).catch(() => ({
      hasIgnoredFiles: false,
      ignoredCount: 0,
      ignoredInspectionFailed: true,
    })),
  ]);
  const mainClean = !mainDirty.failed && mainDirty.count === 0;
  const sourceClean = diff.uncommittedCount === 0;
  const busyCheckout = await opts.findBusyCheckout?.(diff.mainRoot, diff.root);
  const mainBusyOp = await detectGitBusyOperation(mainRepo.gitDir);

  let reason: string | undefined;
  if (mainHasSubmodules || sourceHasSubmodules) {
    reason = 'This repository contains git submodules; land manually with git to keep submodules consistent.';
  } else if (!diff.branch) {
    reason = 'Worktree is on a detached HEAD. Check out a branch before landing.';
  } else if (!diff.baseBranch || !diff.baseOid || !diff.headOid) {
    reason = diff.note ?? 'No local base branch found to land into.';
  } else if (!sourceClean) {
    reason = `Commit or revert ${diff.uncommittedCount} uncommitted ${diff.uncommittedCount === 1 ? 'file' : 'files'} in this worktree first.`;
  } else if (diff.ahead === 0) {
    reason = `Already up to date with ${diff.baseBranch} (no new commits to land).`;
  } else if (diff.behind > 0) {
    reason = `${diff.baseBranch} has ${diff.behind} newer ${diff.behind === 1 ? 'commit' : 'commits'}. Merge ${diff.baseBranch} into ${diff.branch} first so landing stays a clean fast-forward.`;
  } else if (busyCheckout) {
    reason = busyCheckout;
  } else if (mainBusyOp) {
    reason = `Main checkout has an in-progress git ${mainBusyOp} operation. Finish or abort it first.`;
  } else if (!mainHead.branch) {
    reason = `Main checkout is on a detached HEAD. Check out "${diff.baseBranch}" there before landing.`;
  } else if (mainHead.branch !== diff.baseBranch) {
    reason = `Main checkout is currently on "${mainHead.branch}" (expected "${diff.baseBranch}"). Superspace won’t switch branches for you.`;
  } else if (!mainClean) {
    reason = mainDirty.failed
      ? 'Could not verify whether the main checkout is clean.'
      : `Main checkout has ${mainDirty.count} uncommitted ${mainDirty.count === 1 ? 'change' : 'changes'}. Commit or stash there before landing.`;
  } else if (diff.mergeBaseOid !== diff.baseOid) {
    reason = `${diff.baseBranch} is not a direct ancestor of ${diff.branch}; fast-forward landing is not possible.`;
  }

  return {
    canFastForward: !reason,
    ...(reason ? { reason } : {}),
    baseBranch: diff.baseBranch,
    baseOid: diff.baseOid,
    sourceBranch: diff.branch,
    sourceOid: diff.headOid,
    mergeBaseOid: diff.mergeBaseOid,
    ahead: diff.ahead,
    behind: diff.behind,
    mainRoot: diff.mainRoot,
    mainBranch: mainHead.branch,
    mainClean,
    sourceClean,
    ...(busyCheckout ? { busyCheckout } : {}),
    commits: diff.commits,
    canRemoveWorktree: Boolean(diff.canRemoveWorktree),
    worktreePath: diff.root,
    hasIgnoredFiles: ignoredInfo.hasIgnoredFiles,
    ignoredCount: ignoredInfo.ignoredCount,
    ...(ignoredInfo.ignoredInspectionFailed ? { ignoredInspectionFailed: true } : {}),
  };
}

/**
 * Executes a strict, Seatbelt-confined local fast-forward landing of a worktree branch onto its
 * base branch in the main checkout. Caller MUST hold `withCheckoutReservation(mainRoot)` (not nested
 * with the worktree path) so concurrent turn dispatches and worktree removals are serialized.
 */
export async function finishFastForward(
  cwd: string,
  input: {
    expectedBaseBranch: string;
    expectedBaseOid: string;
    expectedSourceOid: string;
    confirmTarget: string;
  },
  findBusyCheckout?: (mainRoot: string, sourceRoot: string) => Promise<string | undefined> | string | undefined,
): Promise<FinishResult> {
  if (!isValidBaseBranchName(input.expectedBaseBranch)) {
    throw new CheckpointError(400, 'Invalid base branch name');
  }
  if (!FULL_OID.test(input.expectedBaseOid) || !FULL_OID.test(input.expectedSourceOid)) {
    throw new CheckpointError(400, 'Invalid commit OID');
  }

  const verifiedSource = await resolveVerifiedRepo(cwd, { requireRepoRoot: false });
  const main = await resolveMainCheckout(verifiedSource.repo);
  if (!main) {
    throw new CheckpointError(400, 'This session is not running in a linked git worktree');
  }

  const expectedTargetReal = await realpath(input.confirmTarget).catch(() => input.confirmTarget);
  if (expectedTargetReal !== main.mainRoot) {
    throw new CheckpointError(409, 'Destination checkout path does not match the verified main repository root');
  }

  // Also verify the main checkout itself (safe config, ownership, non-reftable).
  const verifiedMain = await resolveVerifiedRepo(main.mainRoot);
  if (verifiedMain.commonReal !== verifiedSource.commonReal) {
    throw new CheckpointError(409, 'Worktree and main checkout do not belong to the same repository');
  }

  return withWorkspaceLease(verifiedMain.commonReal, async () => {
    const busyMsg = await findBusyCheckout?.(main.mainRoot, verifiedSource.repo.root);
    if (busyMsg) throw new CheckpointError(409, busyMsg);

    const freshSourceHead = await readHead(verifiedSource.repo);
    const freshMainHead = await readHead(verifiedMain.repo);

    if (!freshSourceHead.branch || !freshSourceHead.commit) {
      throw new CheckpointError(409, 'Source worktree is on a detached or unborn HEAD');
    }
    if (freshSourceHead.commit !== input.expectedSourceOid) {
      throw new CheckpointError(409, 'Worktree branch changed since preview. Refresh before landing.');
    }
    if (!freshMainHead.branch || freshMainHead.branch !== input.expectedBaseBranch) {
      throw new CheckpointError(
        409,
        `Main checkout is on "${freshMainHead.branch ?? '(detached HEAD)'}", expected "${input.expectedBaseBranch}".`,
      );
    }
    if (freshMainHead.commit !== input.expectedBaseOid) {
      throw new CheckpointError(409, `${input.expectedBaseBranch} moved since preview. Refresh before landing.`);
    }

    // Refuse if main checkout has any in-progress git state (merge, rebase, cherry-pick, revert, conflicted squash).
    const mainBusyOp = await detectGitBusyOperation(verifiedMain.repo.gitDir);
    if (mainBusyOp) {
      throw new CheckpointError(409, `Main checkout has an in-progress git ${mainBusyOp} operation. Finish or abort it first.`);
    }

    const [sourceDirty, mainDirty, sourceHasSubmodules, mainHasSubmodules] = await Promise.all([
      countDirtyEntries(verifiedSource.repo),
      countDirtyEntries(verifiedMain.repo),
      hasGitlinks(verifiedSource.repo),
      hasGitlinks(verifiedMain.repo),
    ]);
    if (sourceHasSubmodules || mainHasSubmodules) {
      throw new CheckpointError(409, 'This repository contains git submodules; land manually with git to keep submodules consistent.');
    }
    if (sourceDirty.failed || sourceDirty.count > 0) {
      throw new CheckpointError(409, 'Worktree has uncommitted changes. Commit or revert them before landing.');
    }
    if (mainDirty.failed || mainDirty.count > 0) {
      throw new CheckpointError(409, 'Main checkout is not clean. Commit or stash changes there before landing.');
    }

    const baseEnv: Record<string, string> = {
      GIT_DIR: verifiedMain.repo.gitDir,
      GIT_WORK_TREE: main.mainRoot,
    };
    const writable = [main.mainRoot, verifiedMain.commonReal];

    // Prove strict ancestry + verify target tree contains no `.superspace` entries before touching mainRoot.
    try {
      await runSeatbeltGit(main.mainRoot, ['merge-base', '--is-ancestor', input.expectedBaseOid, input.expectedSourceOid], baseEnv, writable);
    } catch {
      throw new CheckpointError(409, `${input.expectedBaseBranch} diverged from ${freshSourceHead.branch}; fast-forward landing is not possible.`);
    }

    const superspaceEntries = (
      await runSeatbeltGit(main.mainRoot, ['ls-tree', '--name-only', input.expectedSourceOid, '--', '.superspace'], baseEnv, writable).catch(() => '')
    ).trim();
    if (superspaceEntries) {
      throw new CheckpointError(409, 'Source branch tree contains a tracked ".superspace" entry; refusing to land automatically.');
    }

    const aheadCountRaw = (
      await runSeatbeltGit(main.mainRoot, ['rev-list', '--count', `${input.expectedBaseOid}..${input.expectedSourceOid}`], baseEnv, writable)
    ).trim();
    const commitsLanded = Number.parseInt(aheadCountRaw, 10) || 0;
    if (commitsLanded <= 0) {
      throw new CheckpointError(409, `No new commits to land onto ${input.expectedBaseBranch}.`);
    }

    // Strict fast-forward merge with ignored-file protection, no autostash, no hooks.
    try {
      await runSeatbeltGit(
        main.mainRoot,
        ['merge', '--ff-only', '--no-overwrite-ignore', '--no-verify', '--no-autostash', input.expectedSourceOid],
        baseEnv,
        writable,
      );
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      throw new CheckpointError(409, `Could not fast-forward ${input.expectedBaseBranch}: ${msg}`);
    }

    const postHead = await readHead(verifiedMain.repo);
    if (postHead.commit !== input.expectedSourceOid) {
      throw new CheckpointError(500, 'Fast-forward completed with an unexpected HEAD commit');
    }

    return {
      ok: true,
      landedOid: postHead.commit,
      baseBranch: input.expectedBaseBranch,
      sourceBranch: freshSourceHead.branch,
      mainRoot: main.mainRoot,
      commitsLanded,
    };
  });
}
