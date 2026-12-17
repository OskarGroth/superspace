// Calm, Apple-quiet isolated worktree inventory & safe Oskar-confirmed cleanup inside SettingsModal.

import { createSignal, For, onSettled, Show } from 'solid-js';
import type { RemoveWorktreeResult, WorktreeInfo, WorktreeList } from '../../../shared/types.ts';
import { post } from '../api.ts';
import { ago, plainTitle } from '../format.ts';
import './worktrees.css';

type WorktreeBadgeTone = 'active' | 'clean' | 'dirty' | 'stale' | 'external';

function statusBadge(wt: WorktreeInfo): { label: string; tone: WorktreeBadgeTone } {
  if (wt.managedBy === 'external') return { label: 'External', tone: 'external' };
  if (wt.active) return { label: 'Active', tone: 'active' };
  if (!wt.exists) return { label: 'Stale', tone: 'stale' };
  if (wt.dirty) {
    const n = wt.dirtyCount;
    const suffix = n && n > 0 ? ` · ${n} ${n === 1 ? 'file' : 'files'}` : '';
    return { label: `Dirty${suffix}`, tone: 'dirty' };
  }
  return { label: 'Clean', tone: 'clean' };
}

function formatApproxBytes(bytes: number): string {
  if (bytes < 1024) return `~${bytes} B`;
  const kb = bytes / 1024;
  if (kb < 1024) return `~${kb < 10 ? kb.toFixed(1) : Math.round(kb)} KB`;
  const mb = kb / 1024;
  if (mb < 1024) return `~${mb < 10 ? mb.toFixed(1) : Math.round(mb)} MB`;
  const gb = mb / 1024;
  return `~${gb.toFixed(1)} GB`;
}

function canDeleteBranch(wt: WorktreeInfo): boolean {
  return Boolean(wt.managedBy !== 'external' && wt.branch && /^superspace\/[a-zA-Z0-9._-]+$/.test(wt.branch));
}

function parseWorktreeList(raw: unknown): WorktreeInfo[] {
  if (raw && typeof raw === 'object' && Array.isArray((raw as WorktreeList).worktrees)) {
    return (raw as WorktreeList).worktrees;
  }
  return [];
}

export function WorktreesSection() {
  const [worktrees, setWorktrees] = createSignal<WorktreeInfo[] | undefined>(undefined);
  const [loading, setLoading] = createSignal(false);
  const [error, setError] = createSignal<string | undefined>(undefined);
  const [notice, setNotice] = createSignal<string | undefined>(undefined);
  const [confirmPath, setConfirmPath] = createSignal<string | undefined>(undefined);
  const [alsoDeleteBranch, setAlsoDeleteBranch] = createSignal(false);
  const [removingPath, setRemovingPath] = createSignal<string | undefined>(undefined);

  let controller: AbortController | undefined;
  let loadSeq = 0;

  const load = async () => {
    controller?.abort();
    const nextController = new AbortController();
    controller = nextController;
    const seq = ++loadSeq;
    setLoading(true);
    setError(undefined);
    try {
      const res = await fetch('/api/worktrees', { cache: 'no-store', signal: nextController.signal });
      if (!res.ok) {
        const body = (await res.json().catch(() => ({}))) as { error?: string };
        throw new Error(body.error ?? `Couldn’t read worktrees (${res.status})`);
      }
      const data: unknown = await res.json();
      if (seq !== loadSeq) return;
      const list = parseWorktreeList(data);
      setWorktrees(list);
      const open = confirmPath();
      if (open && !list.some((w) => w.path === open && !w.active && w.managedBy !== 'external')) {
        setConfirmPath(undefined);
        setAlsoDeleteBranch(false);
      }
    } catch (err) {
      if ((err as Error)?.name === 'AbortError' || seq !== loadSeq) return;
      setError((err as Error).message || 'Couldn’t read worktrees');
      if (worktrees() === undefined) setWorktrees([]);
    } finally {
      if (seq === loadSeq) setLoading(false);
    }
  };

  onSettled(() => {
    void load();
    return () => {
      loadSeq++;
      controller?.abort();
    };
  });

  const confirmRemove = async (wt: WorktreeInfo) => {
    if (wt.managedBy === 'external') return;
    setError(undefined);
    setNotice(undefined);
    setRemovingPath(wt.path);
    const deleteBranch = canDeleteBranch(wt) && alsoDeleteBranch();
    try {
      const res = await post<RemoveWorktreeResult>('/api/worktrees/remove', {
        path: wt.path,
        force: wt.dirty,
        deleteBranch,
        ...(deleteBranch && wt.branch ? { expectedBranch: wt.branch } : {}),
      });
      setWorktrees((prev) => (prev ? prev.filter((item) => item.path !== wt.path) : []));
      setConfirmPath(undefined);
      setAlsoDeleteBranch(false);
      if (res.branchName) {
        setNotice(
          res.branchDeleted
            ? `Removed worktree and deleted branch ${res.branchName}.`
            : `Removed worktree. Local branch ${res.branchName} was kept.`,
        );
      } else {
        setNotice('Removed worktree.');
      }
    } catch (err) {
      setError((err as Error).message || 'Couldn’t remove worktree');
    } finally {
      setRemovingPath((cur) => (cur === wt.path ? undefined : cur));
    }
  };

  return (
    <section class="settings-section settings-section-subtle worktrees-section" aria-labelledby="settings-worktrees-label">
      <div class="settings-section-head">
        <span id="settings-worktrees-label" class="settings-section-title">
          Worktrees
        </span>
        <button
          type="button"
          class="worktrees-refresh"
          disabled={loading()}
          onClick={() => void load()}
          title="Refresh worktrees"
        >
          {loading() ? 'Refreshing…' : 'Refresh'}
        </button>
      </div>

      <Show when={error()}>
        {(msg) => (
          <div class="worktrees-error" role="alert">
            {msg()}
          </div>
        )}
      </Show>

      <Show when={notice()}>
        {(msg) => (
          <div class="worktrees-notice" role="status">
            {msg()}
          </div>
        )}
      </Show>

      <Show when={worktrees() !== undefined} fallback={<p class="worktrees-empty">Checking worktrees…</p>}>
        <Show
          when={(worktrees()?.length ?? 0) > 0}
          fallback={<p class="worktrees-empty">No isolated worktrees on disk.</p>}
        >
          <div class="worktrees-list">
            <For each={worktrees() ?? []} keyed={(w) => w.path}>
              {(wt) => (
                <div class={['worktree-item', { confirming: confirmPath() === wt().path }]}>
                  <div class="worktree-row">
                    <div class="worktree-info">
                      <div class="worktree-top">
                        <span class="worktree-repo" title={wt().mainRoot}>
                          {wt().repoName}
                        </span>
                        <Show when={wt().branch}>
                          {(branch) => (
                            <span class="worktree-branch" title={branch()}>
                              {branch()}
                            </span>
                          )}
                        </Show>
                        <span
                          class={[
                            'worktree-badge',
                            {
                              'tone-active': statusBadge(wt()).tone === 'active',
                              'tone-clean': statusBadge(wt()).tone === 'clean',
                              'tone-dirty': statusBadge(wt()).tone === 'dirty',
                              'tone-stale': statusBadge(wt()).tone === 'stale',
                              'tone-external': statusBadge(wt()).tone === 'external',
                            },
                          ]}
                        >
                          {statusBadge(wt()).label}
                        </span>
                      </div>
                      <Show when={wt().keptBecauseSummary}>
                        <div class="worktree-reason">
                          <span>{wt().keptBecauseSummary}</span>
                          <Show when={wt().sizeBytes !== undefined}>
                            <span class="worktree-sep" aria-hidden="true">
                              ·
                            </span>
                            <span
                              class="worktree-size"
                              title="Approximate size (APFS copy-on-write clones share disk blocks)"
                            >
                              {formatApproxBytes(wt().sizeBytes!)}
                            </span>
                          </Show>
                        </div>
                      </Show>
                      <Show when={wt().sessionTitle || wt().lastActivity > 0}>
                        <div class="worktree-meta">
                          <Show when={wt().sessionTitle}>
                            {(title) => (
                              <span class="worktree-session" title={plainTitle(title())}>
                                {plainTitle(title())}
                              </span>
                            )}
                          </Show>
                          <Show when={wt().sessionTitle && wt().lastActivity > 0}>
                            <span class="worktree-sep" aria-hidden="true">
                              ·
                            </span>
                          </Show>
                          <Show when={wt().lastActivity > 0}>
                            <span class="worktree-time">{ago(wt().lastActivity)}</span>
                          </Show>
                        </div>
                      </Show>
                    </div>

                    <Show when={wt().managedBy !== 'external' && confirmPath() !== wt().path}>
                      <button
                        type="button"
                        class="worktree-remove-btn"
                        disabled={wt().active || removingPath() !== undefined}
                        title={wt().active ? 'End session first' : 'Remove worktree'}
                        onClick={() => {
                          setError(undefined);
                          setNotice(undefined);
                          setAlsoDeleteBranch(false);
                          setConfirmPath(wt().path);
                        }}
                      >
                        Remove
                      </button>
                    </Show>
                  </div>

                  <Show when={wt().managedBy !== 'external' && confirmPath() === wt().path}>
                    <div class={['worktree-confirm', { danger: wt().dirty || wt().hasIgnoredFiles }]}>
                      <div class="worktree-confirm-details">
                        <span class="worktree-confirm-copy">
                          {wt().dirty
                            ? 'Uncommitted changes will be discarded.'
                            : !wt().exists
                              ? 'Prune stale git worktree metadata?'
                              : 'Remove this worktree folder from disk?'}
                          {wt().branch && !(canDeleteBranch(wt()) && alsoDeleteBranch())
                            ? ` Local branch ${wt().branch} will be kept.`
                            : ''}
                        </span>
                        <Show when={wt().hasIgnoredFiles}>
                          <span class="worktree-ignored-warn">
                            Warning: {wt().ignoredCount}{' '}
                            {wt().ignoredCount === 1 ? 'gitignored item' : 'gitignored items'} (such as .env or local caches) inside this folder will be permanently deleted.
                          </span>
                        </Show>
                        <Show when={canDeleteBranch(wt())}>
                          <label class="worktree-delete-branch-toggle">
                            <input
                              type="checkbox"
                              checked={alsoDeleteBranch()}
                              disabled={removingPath() === wt().path}
                              onChange={(e) => setAlsoDeleteBranch(e.currentTarget.checked)}
                            />
                            <span>Also delete local branch {wt().branch}</span>
                          </label>
                        </Show>
                      </div>
                      <div class="worktree-confirm-actions">
                        <button
                          type="button"
                          class="worktree-cancel-btn"
                          disabled={removingPath() === wt().path}
                          onClick={() => {
                            setConfirmPath(undefined);
                            setAlsoDeleteBranch(false);
                          }}
                        >
                          Cancel
                        </button>
                        <button
                          type="button"
                          class={['worktree-confirm-btn', { danger: wt().dirty || alsoDeleteBranch() }]}
                          disabled={removingPath() === wt().path}
                          onClick={() => void confirmRemove(wt())}
                        >
                          {removingPath() === wt().path
                            ? 'Removing…'
                            : wt().dirty
                              ? alsoDeleteBranch()
                                ? 'Discard & delete branch'
                                : 'Discard changes (keep branch)'
                              : alsoDeleteBranch()
                                ? 'Remove & delete branch'
                                : 'Remove worktree (keep branch)'}
                        </button>
                      </div>
                    </div>
                  </Show>
                </div>
              )}
            </For>
          </div>
        </Show>
      </Show>
    </section>
  );
}
