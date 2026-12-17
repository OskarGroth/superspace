// Inline worktree branch overview & explicit local fast-forward landing strip.
// Strict safety invariants:
// - Never switches branches in the main checkout, never auto-pushes, never force-deletes.
// - Landing requires an explicit confirmation naming source branch/OID and destination checkout/branch/OID.
// - Worktree removal is a separate, never-preselected follow-up action keeping the branch by default.

import { createSignal, For, onSettled, Show } from 'solid-js';
import type { BranchDiff, FinishPreview, FinishResult, RemoveWorktreeResult } from '../../shared/types.ts';
import { post, sessionPath } from './api.ts';
import { ago } from './format.ts';
import { appendReviewDraft, sanitizeReviewPath } from './state/drafts.ts';

export interface FinishStripProps {
  sessionId: string;
  branchDiff: BranchDiff;
  preview?: FinishPreview;
  loadingPreview: boolean;
  onSelectBase: (base: string) => void;
  onRefresh: () => void;
  onNotice: (text: string) => void;
  onError: (text: string | undefined) => void;
  onBusyChange: (busy: boolean) => void;
  onReturnToThread?: () => void;
}

export function FinishStrip(props: FinishStripProps) {
  const [commitsOpen, setCommitsOpen] = createSignal(false);
  const [confirmLand, setConfirmLand] = createSignal(false);
  const [landing, setLanding] = createSignal(false);
  const [landedResult, setLandedResult] = createSignal<FinishResult>();
  const [confirmRemove, setConfirmRemove] = createSignal(false);
  const [removing, setRemoving] = createSignal(false);
  const [removed, setRemoved] = createSignal(false);

  let disposed = false;
  onSettled(() => () => {
    disposed = true;
    props.onBusyChange(false);
  });

  const openConfirmLand = () => {
    setConfirmRemove(false);
    setConfirmLand(true);
    props.onBusyChange(true);
  };

  const closeConfirmLand = () => {
    setConfirmLand(false);
    props.onBusyChange(confirmRemove());
  };

  const openConfirmRemove = () => {
    setConfirmLand(false);
    setConfirmRemove(true);
    props.onBusyChange(true);
  };

  const closeConfirmRemove = () => {
    setConfirmRemove(false);
    props.onBusyChange(confirmLand());
  };

  const executeFastForward = async () => {
    const pv = props.preview;
    if (!pv || !pv.canFastForward || !pv.baseBranch || !pv.baseOid || !pv.sourceOid || !pv.mainRoot || landing()) {
      return;
    }
    const sid = props.sessionId;
    setLanding(true);
    props.onBusyChange(true);
    props.onError(undefined);
    try {
      const res = await post<FinishResult>(sessionPath(sid, 'finish'), {
        expectedBaseBranch: pv.baseBranch,
        expectedBaseOid: pv.baseOid,
        expectedSourceOid: pv.sourceOid,
        confirmTarget: pv.mainRoot,
      });
      if (disposed || props.sessionId !== sid) return;
      setLandedResult(res);
      setConfirmLand(false);
      props.onBusyChange(false);
      const cLabel = `${res.commitsLanded} ${res.commitsLanded === 1 ? 'commit' : 'commits'}`;
      props.onNotice(`Landed ${cLabel} (${res.landedOid.slice(0, 7)}) onto ${res.baseBranch} in ${res.mainRoot}.`);
      props.onRefresh();
    } catch (err) {
      if (disposed || props.sessionId !== sid) return;
      props.onError((err as Error).message);
      setConfirmLand(false);
      props.onBusyChange(false);
      props.onRefresh();
    } finally {
      if (!disposed) setLanding(false);
    }
  };

  const draftMergeWithBase = () => {
    const pv = props.preview;
    const base = sanitizeReviewPath(pv?.baseBranch ?? props.branchDiff.baseBranch ?? 'main');
    const source = sanitizeReviewPath(pv?.sourceBranch ?? props.branchDiff.branch ?? 'HEAD');
    const text = `Please merge local branch \`${base}\` into \`${source}\` (do not push) and resolve any conflicts so this worktree can fast-forward cleanly onto \`${base}\`.`;
    const status = appendReviewDraft(props.sessionId, text);
    if (status === 'rejected') {
      props.onError('Could not add merge request to the composer draft.');
      return;
    }
    props.onError(undefined);
    props.onNotice(
      status === 'delivered'
        ? `Added merge request for ${base} → ${source} to the composer (not sent).`
        : `Queued merge request for ${base} → ${source} in the thread composer (not sent).`,
    );
    props.onReturnToThread?.();
  };

  const executeRemoveWorktree = async () => {
    const wtPath = props.preview?.worktreePath ?? props.branchDiff.root;
    const sid = props.sessionId;
    if (!wtPath || removing()) return;
    setRemoving(true);
    props.onBusyChange(true);
    props.onError(undefined);
    try {
      const res = await post<RemoveWorktreeResult>('/api/worktrees/remove', { path: wtPath, deleteBranch: false });
      if (disposed || props.sessionId !== sid) return;
      setRemoved(true);
      setConfirmRemove(false);
      props.onBusyChange(false);
      const branchSummary = res.branchName
        ? res.branchKept
          ? ` Local branch ${res.branchName} was kept.`
          : res.branchDeleted
            ? ` Branch ${res.branchName} was deleted.`
            : ''
        : '';
      props.onNotice(`Removed worktree ${res.removedPath}.${branchSummary}`);
      props.onRefresh();
    } catch (err) {
      if (disposed || props.sessionId !== sid) return;
      props.onError((err as Error).message);
      setConfirmRemove(false);
      props.onBusyChange(false);
    } finally {
      if (!disposed) setRemoving(false);
    }
  };

  const canOfferRemove = () => {
    if (removed()) return false;
    const pv = props.preview;
    if (!pv || !pv.canRemoveWorktree || !pv.sourceClean || !pv.worktreePath) return false;
    return Boolean(landedResult()) || pv.ahead === 0;
  };

  return (
    <div class="finish-strip">
      <div class="finish-strip-row">
        <div class="finish-summary">
          <span class="finish-branch-pair">
            <span class="mono">{props.branchDiff.branch ?? 'HEAD'}</span>
            <Show when={props.branchDiff.baseBranch}>
              <span class="muted"> → </span>
              <Show
                when={(props.branchDiff.availableBases?.length ?? 0) > 1}
                fallback={<span class="mono">{props.branchDiff.baseBranch}</span>}
              >
                <select
                  class="finish-base-select"
                  aria-label="Compare against base branch"
                  value={props.branchDiff.baseBranch}
                  onChange={(e) => props.onSelectBase(e.currentTarget.value)}
                >
                  <For each={props.branchDiff.availableBases ?? []}>
                    {(b) => <option value={b}>{b}</option>}
                  </For>
                </select>
              </Show>
            </Show>
          </span>
          <span class="finish-counts muted small">
            {props.branchDiff.ahead} ahead
            {props.branchDiff.behind > 0 ? ` · ${props.branchDiff.behind} behind` : ''}
            {props.branchDiff.uncommittedCount > 0
              ? ` · ${props.branchDiff.uncommittedCount} uncommitted`
              : ''}
          </span>
        </div>

        <div class="finish-actions">
          <Show when={props.branchDiff.commits.length > 0}>
            <button
              type="button"
              class="btn small"
              aria-expanded={commitsOpen() ? 'true' : 'false'}
              onClick={() => setCommitsOpen((v) => !v)}
            >
              {props.branchDiff.commits.length}{' '}
              {props.branchDiff.commits.length === 1 ? 'commit' : 'commits'} {commitsOpen() ? '▴' : '▾'}
            </button>
          </Show>

          <Show when={props.preview?.canFastForward && !confirmLand()}>
            <button
              type="button"
              class="btn primary small"
              disabled={landing() || props.loadingPreview}
              onClick={openConfirmLand}
            >
              Land into {props.preview!.baseBranch}…
            </button>
          </Show>

          <Show
            when={
              !props.preview?.canFastForward &&
              (props.preview?.behind ?? 0) > 0 &&
              props.preview?.sourceClean &&
              props.branchDiff.ahead > 0
            }
          >
            <button type="button" class="btn small" onClick={draftMergeWithBase}>
              Draft merge with {props.preview?.baseBranch ?? props.branchDiff.baseBranch}
            </button>
          </Show>

          <Show when={canOfferRemove() && !confirmRemove()}>
            <button
              type="button"
              class="btn small"
              disabled={removing()}
              onClick={openConfirmRemove}
            >
              Remove worktree…
            </button>
          </Show>
        </div>
      </div>

      <Show when={props.preview && !props.preview.canFastForward && props.preview.reason && !landedResult()}>
        <div class="finish-reason muted small">{props.preview!.reason}</div>
      </Show>

      <Show when={commitsOpen() && props.branchDiff.commits.length > 0}>
        <div class="finish-commits" role="list" aria-label="Branch commits">
          <For each={props.branchDiff.commits}>
            {(c) => (
              <div class="finish-commit-row" role="listitem">
                <span class="finish-commit-oid mono">{c.shortOid}</span>
                <span class="finish-commit-subject">{c.subject}</span>
                <Show when={c.authorDate > 0}>
                  <span class="finish-commit-age muted small">{ago(c.authorDate, Date.now())}</span>
                </Show>
              </div>
            )}
          </For>
        </div>
      </Show>

      <Show when={confirmLand() && props.preview?.canFastForward}>
        <div class="finish-confirm" role="region" aria-label="Confirm fast-forward landing">
          <div class="finish-confirm-text">
            <div>
              Fast-forward local <span class="mono">{props.preview!.baseBranch}</span> (
              <span class="mono">{props.preview!.baseOid?.slice(0, 7)}</span>) to{' '}
              <span class="mono">{props.preview!.sourceBranch}</span> (
              <span class="mono">{props.preview!.sourceOid?.slice(0, 7)}</span>,{' '}
              {props.preview!.ahead} {props.preview!.ahead === 1 ? 'commit' : 'commits'})?
            </div>
            <div class="muted small">
              Updates main checkout <span class="mono">{props.preview!.mainRoot}</span> locally only (no push, no branch switch).
            </div>
          </div>
          <div class="finish-confirm-actions">
            <button
              type="button"
              class="btn primary small"
              disabled={landing()}
              onClick={() => void executeFastForward()}
            >
              {landing() ? 'Landing…' : `Land into ${props.preview!.baseBranch}`}
            </button>
            <button type="button" class="link" disabled={landing()} onClick={closeConfirmLand}>
              Cancel
            </button>
          </div>
        </div>
      </Show>

      <Show when={confirmRemove() && props.preview?.worktreePath}>
        <div class="finish-confirm" role="region" aria-label="Confirm worktree removal">
          <div class="finish-confirm-text">
            <div>
              Remove worktree folder <span class="mono">{props.preview!.worktreePath}</span>?
            </div>
            <div class="muted small">
              Local branch <span class="mono">{props.preview!.sourceBranch}</span> will be kept.{' '}
              <Show
                when={props.preview!.ignoredInspectionFailed}
                fallback={
                  <Show
                    when={props.preview!.hasIgnoredFiles}
                    fallback="Any gitignored files (such as .env or local caches) inside this folder will be permanently deleted."
                  >
                    Warning: {props.preview!.ignoredCount ?? 1}{' '}
                    {(props.preview!.ignoredCount ?? 1) === 1 ? 'gitignored item' : 'gitignored items'} (such as .env or local caches) inside this worktree folder will be permanently deleted.
                  </Show>
                }
              >
                Warning: could not verify whether gitignored files (such as .env or local caches) exist inside this worktree folder — any ignored files present will be permanently deleted.
              </Show>
            </div>
          </div>
          <div class="finish-confirm-actions">
            <button
              type="button"
              class="btn small revert-confirm"
              disabled={removing()}
              onClick={() => void executeRemoveWorktree()}
            >
              {removing() ? 'Removing…' : 'Remove worktree (keep branch)'}
            </button>
            <button type="button" class="link" disabled={removing()} onClick={closeConfirmRemove}>
              Cancel
            </button>
          </div>
        </div>
      </Show>
    </div>
  );
}
