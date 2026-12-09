// Calm, Apple-quiet isolated worktree inventory & safe Oskar-confirmed cleanup inside SettingsModal.

import { createSignal, For, onSettled, Show } from 'solid-js';
import type { WorktreeInfo, WorktreeList } from '../../../shared/types.ts';
import { post } from '../api.ts';
import { ago, plainTitle } from '../format.ts';
import './worktrees.css';

type WorktreeBadgeTone = 'active' | 'clean' | 'dirty' | 'stale';

function statusBadge(wt: WorktreeInfo): { label: string; tone: WorktreeBadgeTone } {
  if (wt.active) return { label: 'Active', tone: 'active' };
  if (!wt.exists) return { label: 'Stale', tone: 'stale' };
  if (wt.dirty) {
    const n = wt.dirtyCount;
    const suffix = n && n > 0 ? ` · ${n} ${n === 1 ? 'file' : 'files'}` : '';
    return { label: `Dirty${suffix}`, tone: 'dirty' };
  }
  return { label: 'Clean', tone: 'clean' };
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
  const [confirmPath, setConfirmPath] = createSignal<string | undefined>(undefined);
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
      if (open && !list.some((w) => w.path === open && !w.active)) {
        setConfirmPath(undefined);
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
    setError(undefined);
    setRemovingPath(wt.path);
    try {
      await post('/api/worktrees/remove', { path: wt.path, force: wt.dirty });
      setWorktrees((prev) => (prev ? prev.filter((item) => item.path !== wt.path) : []));
      setConfirmPath(undefined);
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
                            },
                          ]}
                        >
                          {statusBadge(wt()).label}
                        </span>
                      </div>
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

                    <Show when={confirmPath() !== wt().path}>
                      <button
                        type="button"
                        class="worktree-remove-btn"
                        disabled={wt().active || removingPath() !== undefined}
                        title={wt().active ? 'End session first' : 'Remove worktree'}
                        onClick={() => {
                          setError(undefined);
                          setConfirmPath(wt().path);
                        }}
                      >
                        Remove
                      </button>
                    </Show>
                  </div>

                  <Show when={confirmPath() === wt().path}>
                    <div class={['worktree-confirm', { danger: wt().dirty }]}>
                      <span class="worktree-confirm-copy">
                        {wt().dirty
                          ? 'Uncommitted changes will be discarded.'
                          : !wt().exists
                            ? 'Prune stale git worktree metadata?'
                            : 'Remove this worktree from disk?'}
                      </span>
                      <div class="worktree-confirm-actions">
                        <button
                          type="button"
                          class="worktree-cancel-btn"
                          disabled={removingPath() === wt().path}
                          onClick={() => setConfirmPath(undefined)}
                        >
                          Cancel
                        </button>
                        <button
                          type="button"
                          class={['worktree-confirm-btn', { danger: wt().dirty }]}
                          disabled={removingPath() === wt().path}
                          onClick={() => void confirmRemove(wt())}
                        >
                          {removingPath() === wt().path
                            ? 'Removing…'
                            : wt().dirty
                              ? 'Discard changes & remove'
                              : 'Remove'}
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
