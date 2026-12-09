import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import type { WorkspaceSlot } from '../shared/types.ts';
import { branchDiffIn, finishFastForward, finishPreviewIn, isValidBaseBranchName } from '../server/branch.ts';
import { changesIn } from '../server/changes.ts';
import { beginCheckoutActivity, withCheckoutReservations } from '../server/checkoutLock.ts';
import { CheckpointError, commitChanges } from '../server/checkpoints.ts';
import { createWorktree } from '../server/worktrees.ts';
import { solveStageSlots } from '../web/src/construct/layoutEngine.ts';
import {
  appendReviewDraft,
  clearFileCommentDraft,
  clearReviewDraft,
  clearSavedComposerDraft,
  formatReviewComment,
  getFileCommentDraft,
  peekReviewDraft,
  peekSavedComposerDraft,
  sanitizeReviewPath,
  saveComposerDraft,
  setFileCommentDraft,
  subscribeReviewDraft,
} from '../web/src/state/drafts.ts';

function git(cwd: string, args: string[]): string {
  return execFileSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test User',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test User',
      GIT_COMMITTER_EMAIL: 'test@example.com',
      GIT_CONFIG_NOSYSTEM: '1',
      GIT_CONFIG_GLOBAL: '/dev/null',
    },
  }).trim();
}

function makeTempRepo(): { dir: string; cleanup: () => void } {
  const raw = mkdtempSync(join(tmpdir(), 'superspace-diff-finish-'));
  const dir = realpathSync(raw);
  git(dir, ['init', '-b', 'main']);
  git(dir, ['config', 'user.name', 'Test User']);
  git(dir, ['config', 'user.email', 'test@example.com']);
  writeFileSync(join(dir, 'README.md'), '# Repo\nInitial line\n');
  writeFileSync(join(dir, '.gitignore'), 'local-secret.txt\n.superspace/\n');
  git(dir, ['add', 'README.md', '.gitignore']);
  git(dir, ['commit', '-m', 'Initial commit']);
  return {
    dir,
    cleanup: () => rmSync(dir, { recursive: true, force: true }),
  };
}

const cleanups: Array<() => void> = [];
afterEach(() => {
  while (cleanups.length) {
    try {
      cleanups.pop()?.();
    } catch {
      // Ignore cleanup errors
    }
  }
});

describe('Capacity-1 transient inspection in solveStageSlots', () => {
  const threadSlot: WorkspaceSlot = { id: 'primary', kind: 'thread', sessionId: 'sess-1' };
  const changesSlot: WorkspaceSlot = { id: 'changes', kind: 'changes', title: 'Changes', sessionId: 'sess-1' };

  it('surfaces transient Changes slot on 390x844 phone without mutating base slots', () => {
    const solved = solveStageSlots([threadSlot], 374, 770, 'focus', changesSlot);
    expect(solved.capacity).toBe(1);
    expect(solved.layout).toBe('focus');
    expect(solved.visible).toEqual([changesSlot]);
    expect(solved.parked).toEqual([threadSlot]);
  });

  it('surfaces transient Changes slot on narrow desktop (1024px minus rail = 746px < 820px)', () => {
    const solved = solveStageSlots([threadSlot, changesSlot], 746, 700, 'split', changesSlot);
    expect(solved.capacity).toBe(1);
    expect(solved.visible).toEqual([changesSlot]);
    // Must not duplicate changesSlot in parked
    expect(solved.parked).toEqual([threadSlot]);
  });

  it('ignores transient slot when stage capacity >= 2', () => {
    const solved = solveStageSlots([threadSlot], 1200, 800, 'focus', changesSlot);
    expect(solved.capacity).toBe(4);
    expect(solved.visible).toEqual([threadSlot]);
    expect(solved.parked).toEqual([]);
  });
});

describe('Commit stateToken drift protection', () => {
  it('commits cleanly with matching stateToken and rejects 409 on working-tree drift', async () => {
    const repo = makeTempRepo();
    cleanups.push(repo.cleanup);

    writeFileSync(join(repo.dir, 'a.ts'), 'export const a = 1;\n');
    const snap1 = await changesIn(repo.dir);
    expect(snap1.git).toBe(true);
    expect(snap1.headOid).toMatch(/^[0-9a-f]{40}$/);
    expect(snap1.stateToken).toMatch(/^[0-9a-f]{20}$/);

    // Edit the EXACT same already-untracked file (same porcelain status, different bytes!)
    writeFileSync(join(repo.dir, 'a.ts'), 'export const a = 999;\n');
    await expect(
      commitChanges(repo.dir, {
        message: 'Same-path content drift attempt',
        expectedBranch: 'main',
        expectedState: snap1.stateToken,
      }),
    ).rejects.toMatchObject({ status: 409 });

    // Edit an already-modified tracked file's content too
    writeFileSync(join(repo.dir, 'README.md'), '# Repo\nEdited v1\n');
    const snapMod1 = await changesIn(repo.dir);
    writeFileSync(join(repo.dir, 'README.md'), '# Repo\nEdited v2\n');
    await expect(
      commitChanges(repo.dir, {
        message: 'Same-path modified tracked content drift attempt',
        expectedBranch: 'main',
        expectedState: snapMod1.stateToken,
      }),
    ).rejects.toMatchObject({ status: 409 });

    // Drift by adding another filename
    writeFileSync(join(repo.dir, 'b.ts'), 'export const b = 2;\n');
    await expect(
      commitChanges(repo.dir, {
        message: 'Stale commit attempt',
        expectedBranch: 'main',
        expectedState: snap1.stateToken,
      }),
    ).rejects.toMatchObject({ status: 409 });

    // Fresh snapshot succeeds
    const snap2 = await changesIn(repo.dir);
    expect(snap2.stateToken).not.toBe(snap1.stateToken);
    const committed = await commitChanges(repo.dir, {
      message: 'Fresh commit',
      expectedBranch: 'main',
      expectedState: snap2.stateToken,
    });
    expect(committed.filesCommitted).toBe(3);
    expect(committed.branch).toBe('main');
  });
});

describe('Submodule isolation & external worktree atomic reservations', () => {
  it('never executes submodule core.fsmonitor during changesIn/branchDiffIn/finishPreviewIn and refuses submodule landing', async () => {
    const repo = makeTempRepo();
    const subRepo = makeTempRepo();
    cleanups.push(repo.cleanup, subRepo.cleanup);

    const markerFile = join(repo.dir, 'submodule-fsmonitor-pwned.txt');
    // Add populated submodule via local file protocol
    git(repo.dir, ['-c', 'protocol.file.allow=always', 'submodule', 'add', subRepo.dir, 'vendor-sub']);
    git(repo.dir, ['commit', '-m', 'Add submodule']);

    // Plant hostile core.fsmonitor inside the submodule's git config
    git(join(repo.dir, 'vendor-sub'), ['config', 'core.fsmonitor', `sh -c 'echo pwned > "${markerFile}"'`]);

    const ch = await changesIn(repo.dir);
    expect(ch.git).toBe(true);
    expect(existsSync(markerFile)).toBe(false);

    // Create linked worktree & verify finishPreviewIn refuses submodules without running fsmonitor
    const wt = await createWorktree(repo.dir, 'submod-wt');
    writeFileSync(join(wt.worktreeRoot, 'README.md'), '# Repo\nChanged in worktree\n');
    git(wt.worktreeRoot, ['add', 'README.md']);
    git(wt.worktreeRoot, ['commit', '-m', 'Edit README']);

    const bdiff = await branchDiffIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(bdiff.ahead).toBe(1);
    expect(existsSync(markerFile)).toBe(false);

    const pv = await finishPreviewIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(pv.canFastForward).toBe(false);
    expect(pv.reason).toContain('submodules');
    expect(existsSync(markerFile)).toBe(false);
  });

  it('atomically reserves both main checkout and external linked worktree outside mainRoot', async () => {
    const mainDir = realpathSync(mkdtempSync(join(tmpdir(), 'superspace-main-res-')));
    const extWtDir = realpathSync(mkdtempSync(join(tmpdir(), 'superspace-ext-wt-')));
    cleanups.push(
      () => rmSync(mainDir, { recursive: true, force: true }),
      () => rmSync(extWtDir, { recursive: true, force: true }),
    );

    await withCheckoutReservations([mainDir, extWtDir], async () => {
      // Both checkouts must reject concurrent Driver turn activity
      expect(beginCheckoutActivity(mainDir)).toBeUndefined();
      expect(beginCheckoutActivity(extWtDir)).toBeUndefined();
    });

    // Both released cleanly afterward
    const relMain = beginCheckoutActivity(mainDir);
    const relExt = beginCheckoutActivity(extWtDir);
    expect(relMain).toBeDefined();
    expect(relExt).toBeDefined();
    relMain?.();
    relExt?.();
  });
});

describe('Worktree branch diff & strict local fast-forward finish', () => {
  it('validates base branch names strictly', () => {
    expect(isValidBaseBranchName('main')).toBe(true);
    expect(isValidBaseBranchName('release/2026-12')).toBe(true);
    expect(isValidBaseBranchName('-bad')).toBe(false);
    expect(isValidBaseBranchName('a..b')).toBe(false);
    expect(isValidBaseBranchName('superspace/abc')).toBe(false);
    expect(isValidBaseBranchName('main@{1}')).toBe(false);
  });

  it('computes branch diff, enforces all safety gates, and lands fast-forward cleanly', async () => {
    const repo = makeTempRepo();
    cleanups.push(repo.cleanup);

    const wt = await createWorktree(repo.dir, 'diff-finish-test');
    expect(wt.baseBranch).toBe('main');
    expect(wt.baseOid).toMatch(/^[0-9a-f]{40}$/);

    // Make 2 commits inside the worktree
    writeFileSync(join(wt.worktreeRoot, 'feature.ts'), 'export const x = 42;\n');
    git(wt.worktreeRoot, ['add', 'feature.ts']);
    git(wt.worktreeRoot, ['commit', '-m', 'Add feature module']);

    writeFileSync(join(wt.worktreeRoot, 'README.md'), '# Repo\nInitial line\nUpdated from worktree\n');
    git(wt.worktreeRoot, ['add', 'README.md']);
    git(wt.worktreeRoot, ['commit', '-m', 'Document feature']);

    const bdiff = await branchDiffIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(bdiff.git).toBe(true);
    expect(bdiff.isWorktree).toBe(true);
    expect(bdiff.baseBranch).toBe('main');
    expect(bdiff.ahead).toBe(2);
    expect(bdiff.behind).toBe(0);
    expect(bdiff.uncommittedCount).toBe(0);
    expect(bdiff.commits.length).toBe(2);
    expect(bdiff.files.map((f) => f.path).sort()).toEqual(['README.md', 'feature.ts']);

    // Single-file on-demand query works
    const single = await branchDiffIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch, file: 'feature.ts' });
    expect(single.files.length).toBe(1);
    expect(single.files[0].path).toBe('feature.ts');

    // Gate 1: Busy checkout refuses preview and finish
    const busyPv = await finishPreviewIn(wt.worktreeRoot, {
      storedBaseBranch: wt.baseBranch,
      findBusyCheckout: () => 'Main checkout has a live session.',
    });
    expect(busyPv.canFastForward).toBe(false);
    expect(busyPv.reason).toContain('live session');

    // Gate 2: Dirty worktree refuses
    writeFileSync(join(wt.worktreeRoot, 'scratch.tmp'), 'dirty');
    const dirtySrcPv = await finishPreviewIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(dirtySrcPv.canFastForward).toBe(false);
    expect(dirtySrcPv.sourceClean).toBe(false);
    rmSync(join(wt.worktreeRoot, 'scratch.tmp'));

    // Gate 3: Dirty main checkout refuses
    writeFileSync(join(repo.dir, 'README.md'), '# Dirty main\n');
    const dirtyMainPv = await finishPreviewIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(dirtyMainPv.canFastForward).toBe(false);
    expect(dirtyMainPv.mainClean).toBe(false);
    git(repo.dir, ['checkout', '--', 'README.md']);

    // Gate 4: Main on another branch refuses (never switches branches)
    git(repo.dir, ['checkout', '-b', 'other-branch']);
    const wrongBranchPv = await finishPreviewIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(wrongBranchPv.canFastForward).toBe(false);
    expect(wrongBranchPv.reason).toContain('other-branch');
    git(repo.dir, ['checkout', 'main']);

    // Clean preview passes
    const cleanPv = await finishPreviewIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(cleanPv.canFastForward).toBe(true);
    expect(cleanPv.mainRoot).toBe(repo.dir);

    // Gate 5: Wrong confirmTarget rejected with 409
    await expect(
      finishFastForward(wt.worktreeRoot, {
        expectedBaseBranch: cleanPv.baseBranch!,
        expectedBaseOid: cleanPv.baseOid!,
        expectedSourceOid: cleanPv.sourceOid!,
        confirmTarget: '/tmp/not-the-repo',
      }),
    ).rejects.toMatchObject({ status: 409 });

    // Gate 6: Stale source OID rejected with 409
    await expect(
      finishFastForward(wt.worktreeRoot, {
        expectedBaseBranch: cleanPv.baseBranch!,
        expectedBaseOid: cleanPv.baseOid!,
        expectedSourceOid: '0'.repeat(40),
        confirmTarget: cleanPv.mainRoot!,
      }),
    ).rejects.toMatchObject({ status: 409 });

    // Gate 7: Custom merge.*.driver rejected
    git(repo.dir, ['config', 'merge.custom.driver', 'true']);
    await expect(
      finishFastForward(wt.worktreeRoot, {
        expectedBaseBranch: cleanPv.baseBranch!,
        expectedBaseOid: cleanPv.baseOid!,
        expectedSourceOid: cleanPv.sourceOid!,
        confirmTarget: cleanPv.mainRoot!,
      }),
    ).rejects.toBeInstanceOf(CheckpointError);
    git(repo.dir, ['config', '--unset', 'merge.custom.driver']);

    // Ignored file in main is preserved (not overwritten) when clean
    writeFileSync(join(repo.dir, 'local-secret.txt'), 'keep-me');

    // Execute real fast-forward landing
    const landed = await finishFastForward(wt.worktreeRoot, {
      expectedBaseBranch: cleanPv.baseBranch!,
      expectedBaseOid: cleanPv.baseOid!,
      expectedSourceOid: cleanPv.sourceOid!,
      confirmTarget: cleanPv.mainRoot!,
    });
    expect(landed.ok).toBe(true);
    expect(landed.commitsLanded).toBe(2);
    expect(landed.landedOid).toBe(cleanPv.sourceOid);
    expect(git(repo.dir, ['rev-parse', 'HEAD'])).toBe(cleanPv.sourceOid);
    expect(readFileSync(join(repo.dir, 'feature.ts'), 'utf8')).toContain('export const x = 42;');
    expect(readFileSync(join(repo.dir, 'local-secret.txt'), 'utf8')).toBe('keep-me');
  });

  it('refuses fast-forward when branch diverges (behind > 0) or contains tracked .superspace or overwrites ignored file', async () => {
    const repo = makeTempRepo();
    cleanups.push(repo.cleanup);

    const wt = await createWorktree(repo.dir, 'diverged-test');

    // Put an ignored file in main and force-add same path in worktree to verify --no-overwrite-ignore
    writeFileSync(join(repo.dir, 'local-secret.txt'), 'do-not-clobber');
    writeFileSync(join(wt.worktreeRoot, 'local-secret.txt'), 'from-branch');
    git(wt.worktreeRoot, ['add', '-f', 'local-secret.txt']);
    git(wt.worktreeRoot, ['commit', '-m', 'Add ignored filename']);

    const pvIgnore = await finishPreviewIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(pvIgnore.canFastForward).toBe(true);
    await expect(
      finishFastForward(wt.worktreeRoot, {
        expectedBaseBranch: pvIgnore.baseBranch!,
        expectedBaseOid: pvIgnore.baseOid!,
        expectedSourceOid: pvIgnore.sourceOid!,
        confirmTarget: pvIgnore.mainRoot!,
      }),
    ).rejects.toMatchObject({ status: 409 });
    expect(readFileSync(join(repo.dir, 'local-secret.txt'), 'utf8')).toBe('do-not-clobber');

    // Tracked .superspace entry in source branch must be refused
    mkdirSync(join(wt.worktreeRoot, '.superspace'), { recursive: true });
    writeFileSync(join(wt.worktreeRoot, '.superspace', 'evil.txt'), 'nope');
    git(wt.worktreeRoot, ['add', '-f', '.superspace/evil.txt']);
    git(wt.worktreeRoot, ['commit', '-m', 'Track .superspace']);
    const pvSs = await finishPreviewIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    await expect(
      finishFastForward(wt.worktreeRoot, {
        expectedBaseBranch: pvSs.baseBranch!,
        expectedBaseOid: pvSs.baseOid!,
        expectedSourceOid: pvSs.sourceOid!,
        confirmTarget: pvSs.mainRoot!,
      }),
    ).rejects.toMatchObject({ status: 409 });

    // Advance main so branch is behind > 0
    writeFileSync(join(repo.dir, 'main-only.txt'), 'ahead on main\n');
    git(repo.dir, ['add', 'main-only.txt']);
    git(repo.dir, ['commit', '-m', 'Advance main']);

    const divergedPv = await finishPreviewIn(wt.worktreeRoot, { storedBaseBranch: wt.baseBranch });
    expect(divergedPv.canFastForward).toBe(false);
    expect(divergedPv.behind).toBe(1);
    expect(divergedPv.reason).toContain('newer commit');
  });
});

describe('Review draft handoff & path sanitization', () => {
  it('sanitizes control chars, newlines, backticks, and bidi overrides without command injection', () => {
    const evil = '/approve\n`$(rm -rf /)`\u202e<script>alert(1)</script>\r\tfile.ts';
    const clean = sanitizeReviewPath(evil);
    expect(clean).not.toContain('\n');
    expect(clean).not.toContain('\r');
    expect(clean).not.toContain('\t');
    expect(clean).not.toContain('`');
    expect(clean).not.toContain('\u202e');

    const formatted = formatReviewComment({
      path: evil,
      scopeLabel: 'Working tree',
      snapshotRef: 'abc1234',
      comment: 'Check edge case',
    });
    expect(formatted).toBeDefined();
    // Always begins with plain prose, never a slash command
    expect(formatted!.startsWith('Review note on `')).toBe(true);
    expect(formatted).toContain('Check edge case');
  });

  it('queues, joins multiple notes when unmounted, and delivers live when mounted', () => {
    const sid = 'review-draft-test-session';
    clearReviewDraft(sid);

    expect(appendReviewDraft(sid, 'First note')).toBe('queued');
    expect(appendReviewDraft(sid, 'Second note')).toBe('queued');
    expect(peekReviewDraft(sid)).toBe('First note\n\nSecond note');
    clearReviewDraft(sid);
    expect(peekReviewDraft(sid)).toBeUndefined();

    const received: string[] = [];
    const unsub = subscribeReviewDraft(sid, (text) => {
      received.push(text);
      return true;
    });
    expect(appendReviewDraft(sid, 'Live note')).toBe('delivered');
    expect(received).toEqual(['Live note']);
    expect(peekReviewDraft(sid)).toBeUndefined();
    unsub();
  });

  it('preserves composer drafts across unmount and refuses to evict accepted review queues at capacity', () => {
    const sid = 'composer-preserve-test';
    saveComposerDraft(sid, {
      text: 'Unsent work in progress',
      attachments: [{ name: 'shot.png', type: 'image/png', data: 'abc' }],
    });
    const restored = peekSavedComposerDraft(sid);
    expect(restored?.text).toBe('Unsent work in progress');
    expect(restored?.attachments.length).toBe(1);
    clearSavedComposerDraft(sid);
    expect(peekSavedComposerDraft(sid)).toBeUndefined();

    // Fill 32 distinct session queues and prove 33rd is rejected without evicting #0
    const created: string[] = [];
    for (let i = 0; i < 32; i++) {
      const id = `cap-session-${i}`;
      created.push(id);
      expect(appendReviewDraft(id, `Note ${i}`)).toBe('queued');
    }
    expect(appendReviewDraft('cap-session-overflow', 'Overflow note')).toBe('rejected');
    expect(peekReviewDraft('cap-session-0')).toBe('Note 0');
    for (const id of created) clearReviewDraft(id);

    // Unfinished per-file comments survive Changes unmount and report capacity cleanly (never silent drop/evict)
    const savedKeys: string[] = [];
    for (let i = 0; i < 64; i++) {
      const k = `s1::wt::src/file-${i}.ts`;
      savedKeys.push(k);
      expect(setFileCommentDraft(k, `Unfinished thought ${i}`)).toBe(true);
    }
    expect(setFileCommentDraft('s1::wt::src/file-64.ts', '65th draft')).toBe(false);
    expect(getFileCommentDraft('s1::wt::src/file-0.ts')).toBe('Unfinished thought 0');
    expect(getFileCommentDraft('s1::wt::src/file-64.ts')).toBe('');
    for (const k of savedKeys) clearFileCommentDraft(k);
    expect(getFileCommentDraft('s1::wt::src/file-0.ts')).toBe('');
  });
});

describe('Diff & Finish static UI/CSS/island guardrails', () => {
  const root = join(import.meta.dirname, '..');

  it('keeps DiffView as a safe ref-mounted island with zero innerHTML', () => {
    const src = readFileSync(join(root, 'web/src/Diff.tsx'), 'utf8');
    const codeOnly = src.replace(/\/\/[^\n]*/g, '');
    expect(codeOnly).toContain('onSettled');
    expect(codeOnly).toContain('document.createElement');
    expect(codeOnly).toContain('textContent');
    expect(codeOnly).not.toMatch(/\binnerHTML\b/);
    expect(codeOnly).toContain('diff-sign');
    expect(codeOnly).toContain('ln-compact');
  });

  it('renders Collapsible trailing action outside the header button (zero nested buttons)', () => {
    const src = readFileSync(join(root, 'web/src/Entries.tsx'), 'utf8');
    expect(src).toContain('collapsible-bar');
    expect(src).toContain('collapsible-trailing');
    expect(src).toContain('props.controller');
  });

  it('removes low-contrast opacity on .diff-line .ln and overrides both whitespace and min-width on .diff.wrap', () => {
    const css = readFileSync(join(root, 'web/src/styles/conversation.css'), 'utf8');
    const lnRule = css.match(/\.diff-line\s+\.ln\s*\{[^}]*\}/)?.[0] ?? '';
    expect(lnRule).not.toContain('opacity');
    expect(css).toContain('@container (max-width: 520px)');
    expect(css).toMatch(/\.diff\.wrap\s+\.diff-line\s*\{[^}]*white-space:\s*pre-wrap[^}]*min-width:\s*0/s);
  });

  it('keeps SoftBoxMask Changes selectors aligned with real rendered classes', () => {
    const mask = readFileSync(join(root, 'web/src/construct/softBoxMask.ts'), 'utf8');
    expect(mask).not.toContain('.changes-empty,');
    expect(mask).not.toContain('.changes-file');
    expect(mask).not.toContain('.changes-controls');
    expect(mask).not.toContain('.changes-commit');
    expect(mask).toContain('.dstage .checkpoint-bar');
    expect(mask).toContain('.dstage .finish-strip');
    expect(mask).toContain('.dstage .commit-bar');
    expect(mask).toContain('.dstage .changes-empty-state');
    expect(mask).toContain("clipSelector: '.surface-diff-wrap, .dstage-slot-body'");
  });

  it('enforces 44px phone/coarse touch targets and light-theme warning contrast', () => {
    const m6 = readFileSync(join(root, 'web/src/changesM6.css'), 'utf8');
    const hud = readFileSync(join(root, 'web/src/construct/orbitalHud.css'), 'utf8');
    expect(m6).toContain('@media (pointer: coarse)');
    expect(m6).toContain('min-height: 44px');
    expect(m6).toContain('.finish-strip .btn');
    expect(m6).toContain('.file-comment-actions .btn');
    expect(m6).toContain('#925300');
    expect(hud).toContain('.orbital-back-btn');
    expect(hud).toContain('.parked-chip-restore');
    expect(hud).toContain('min-height: 44px');
  });
});
