// A session's repository changes across three explicit scopes:
//   1. Working tree (uncommitted changes + local commit with stateToken drift protection)
//   2. Branch vs base (linked worktree cumulative diff + explicit fast-forward FinishStrip)
//   3. Checkpoints (newest-first hidden-ref snapshots with age/file counts & revert drift warning)
// Plus per-file human review comments appended safely to the composer draft (never auto-sent),
// controlled Expand/Collapse all, filename filter, persisted line wrapping, and status-transition refresh.

import { createEffect, createMemo, createSignal, For, Match, onSettled, Show, Switch } from 'solid-js';
import type {
  BackendId,
  BackendOption,
  BranchDiff,
  ChangedFile,
  Changes as ChangesData,
  CheckpointList,
  CommitResult,
  FinishPreview,
  RevertResult,
  SessionSummary,
  TurnCheckpoint,
} from '../../shared/types.ts';
import { fromStore } from './adapter.ts';
import { post, requestIds, sessionPath } from './api.ts';
import { DiffView, type DiffLineSelection } from './Diff.tsx';
import { Collapsible } from './Entries.tsx';
import { FinishStrip } from './FinishStrip.tsx';
import { ago } from './format.ts';
import { Popover } from './Popover.tsx';
import { startOptions } from './settings.tsx';
import { diffPrefsStore, toggleDiffWrapLines } from './state/diffPrefs.ts';
import {
  appendReviewDraft,
  clearFileCommentDraft,
  formatReviewComment,
  getFileCommentDraft,
  setFileCommentDraft,
} from './state/drafts.ts';
import { select } from './state/route.ts';
import './changesM6.css';

let cachedChangeBackends: BackendOption[] = [];

const STATUS: Record<string, string> = { added: 'new', deleted: 'deleted', renamed: 'renamed', modified: '' };

type DiffScope =
  | { kind: 'working' }
  | { kind: 'branch' }
  | { kind: 'checkpoint'; turn: number };

interface ActiveCommentDraft {
  sessionId: string;
  scopeKey: string;
  scopeLabel: string;
  snapshotRef?: string;
  path: string;
  oldPath?: string;
  lineNumber?: number;
  lineSide?: 'old' | 'new';
  lineSnippet?: string;
  text: string;
}

function keyOfScope(scope: DiffScope, base?: string): string {
  if (scope.kind === 'working') return 'wt';
  if (scope.kind === 'branch') return `branch:${base ?? ''}`;
  return `cp:${scope.turn}`;
}

function lineCountOf(file: ChangedFile): number {
  return file.totalLines ?? file.added + file.removed;
}

function formatLineCount(n: number): string {
  return n.toLocaleString();
}

export function Changes(props: {
  sessionId: string;
  session?: SessionSummary;
  onOpenCompanionSession?: (sessionId: string) => void;
  onReturnToThread?: () => void;
}) {
  const [scope, setScope] = createSignal<DiffScope>({ kind: 'working' });
  const [selectedBase, setSelectedBase] = createSignal<string | undefined>(undefined);
  const [data, setData] = createSignal<ChangesData>();
  const [branchData, setBranchData] = createSignal<BranchDiff>();
  const [branchMeta, setBranchMeta] = createSignal<{ isWorktree: boolean; ahead: number; baseBranch?: string }>();
  const [finishPreview, setFinishPreview] = createSignal<FinishPreview>();
  const [loadingPreview, setLoadingPreview] = createSignal(false);
  const [workingHeadOid, setWorkingHeadOid] = createSignal<string | undefined>(undefined);
  const [loadedSessionId, setLoadedSessionId] = createSignal<string>();
  const [loadedScopeKey, setLoadedScopeKey] = createSignal<string>();
  const [checkpoints, setCheckpoints] = createSignal<TurnCheckpoint[]>([]);
  const [error, setError] = createSignal<string>();
  const [notice, setNotice] = createSignal<string>();
  const [loading, setLoading] = createSignal(false);
  const [loadingFiles, setLoadingFiles] = createSignal<Record<string, boolean>>({});
  const [confirmRevertTurn, setConfirmRevertTurn] = createSignal<number | null>(null);
  const [reverting, setReverting] = createSignal(false);
  const [commitMessage, setCommitMessage] = createSignal('');
  const [committing, setCommitting] = createSignal(false);
  const [finishBusy, setFinishBusy] = createSignal(false);
  const [backends, setBackends] = createSignal<BackendOption[]>(cachedChangeBackends);
  const [reviewBusy, setReviewBusy] = createSignal(false);
  const [reviewSeq, setReviewSeq] = createSignal(0);
  const [staleUpdate, setStaleUpdate] = createSignal(false);
  const [filterQuery, setFilterQuery] = createSignal('');
  const [expandController, setExpandController] = createSignal<{ epoch: number; open: boolean }>({ epoch: 0, open: true });
  const [activeComment, setActiveComment] = createSignal<ActiveCommentDraft | undefined>(undefined);
  const diffPrefs = fromStore(diffPrefsStore);
  const wrapLines = createMemo(() => diffPrefs().wrapLines);
  const reviewIdFor = requestIds();

  let sessionGen = 0;
  let overviewSeq = 0;
  let cpSeq = 0;
  let branchMetaSeq = 0;
  let previewSeq = 0;
  let snapshotToken = 0;
  let overviewAc: AbortController | undefined;
  let metaAc: AbortController | undefined;
  let previewAc: AbortController | undefined;
  const fileAcs = new Map<string, AbortController>();
  const fileReqSeqs = new Map<string, number>();
  let autoRefreshTimer: ReturnType<typeof setTimeout> | undefined;
  let deferredOnVisible = false;
  let disposed = false;

  const currentScopeKey = createMemo(() => keyOfScope(scope(), selectedBase()));
  const stateMatchesSelection = createMemo(
    () => loadedSessionId() === props.sessionId && loadedScopeKey() === currentScopeKey(),
  );

  const isWorkingTree = createMemo(() => scope().kind === 'working');
  const isBranchScope = createMemo(() => scope().kind === 'branch');
  const selectedTurn = createMemo(() => {
    const s = scope();
    return s.kind === 'checkpoint' ? s.turn : null;
  });

  const sortedCheckpoints = createMemo(() => [...checkpoints()].sort((a, b) => b.turn - a.turn));
  const activeCheckpoint = createMemo(() => {
    const turn = selectedTurn();
    return turn === null ? undefined : checkpoints().find((c) => c.turn === turn);
  });

  const abortAllFileRequests = () => {
    for (const ac of fileAcs.values()) ac.abort();
    fileAcs.clear();
    fileReqSeqs.clear();
  };

  const hasPendingHumanInteraction = () =>
    committing() ||
    reverting() ||
    finishBusy() ||
    confirmRevertTurn() !== null ||
    activeComment() !== undefined ||
    commitMessage().trim().length > 0;

  onSettled(() => {
    void startOptions().then(
      (o) => {
        if (disposed) return;
        cachedChangeBackends = o.backends ?? [];
        setBackends(cachedChangeBackends);
      },
      () => {},
    );
    const onVisibility = () => {
      if (disposed || document.visibilityState !== 'visible' || !deferredOnVisible) return;
      deferredOnVisible = false;
      if (props.session?.status === 'working') return;
      if (hasPendingHumanInteraction()) {
        setStaleUpdate(true);
      } else {
        refreshAll(props.sessionId, scope(), selectedBase(), sessionGen);
      }
    };
    document.addEventListener('visibilitychange', onVisibility);
    return () => {
      disposed = true;
      document.removeEventListener('visibilitychange', onVisibility);
      if (autoRefreshTimer !== undefined) clearTimeout(autoRefreshTimer);
      overviewAc?.abort();
      metaAc?.abort();
      previewAc?.abort();
      abortAllFileRequests();
    };
  });

  const reviewBackends = createMemo(() => {
    const ownBackend = props.session?.backend ?? 'claude';
    return backends().filter((b) => b.ready && b.id !== ownBackend);
  });

  const activeFiles = createMemo<ChangedFile[]>(() => {
    if (!stateMatchesSelection()) return [];
    if (isBranchScope()) return branchData()?.files ?? [];
    return data()?.files ?? [];
  });

  const filteredFiles = createMemo<ChangedFile[]>(() => {
    const files = activeFiles();
    const q = filterQuery().trim().toLowerCase();
    if (!q) return files;
    return files.filter(
      (f) => f.path.toLowerCase().includes(q) || (f.oldPath ? f.oldPath.toLowerCase().includes(q) : false),
    );
  });

  const canStartReview = createMemo(
    () =>
      !isBranchScope() &&
      !props.session?.reviewOf &&
      stateMatchesSelection() &&
      Boolean(data()?.git) &&
      (data()?.files.length ?? 0) > 0 &&
      reviewBackends().length > 0,
  );

  const reviewBlockedReason = createMemo(() => {
    if (reviewBusy()) return 'Starting second opinion…';
    if (props.session?.status === 'working') return 'Wait for the current turn to finish before starting a second opinion';
    if (props.session?.status === 'waiting') return 'Answer open prompts before starting a second opinion';
    return undefined;
  });

  const startDiffReview = async (target: BackendId) => {
    if (reviewBusy() || isBranchScope()) return;
    const sourceId = props.sessionId;
    const gen = sessionGen;
    setReviewBusy(true);
    setError(undefined);
    setNotice(undefined);
    try {
      const turn = selectedTurn();
      const { id } = await post<{ id: string }>(sessionPath(sourceId, 'review'), {
        backend: target,
        ...(turn !== null ? { turn } : {}),
        clientId: reviewIdFor(`${sourceId}:${target}:${turn ?? 'wt'}:${reviewSeq()}`),
      });
      if (disposed || gen !== sessionGen || props.sessionId !== sourceId) return;
      setReviewSeq((n) => n + 1);
      if (props.onOpenCompanionSession) props.onOpenCompanionSession(id);
      else select(id);
    } catch (err) {
      if (disposed || gen !== sessionGen || props.sessionId !== sourceId) return;
      setError((err as Error).message);
    } finally {
      if (!disposed && gen === sessionGen && props.sessionId === sourceId) setReviewBusy(false);
    }
  };

  const loadFinishPreview = async (sessionId: string, base: string | undefined, gen: number) => {
    const seq = ++previewSeq;
    previewAc?.abort();
    const ac = new AbortController();
    previewAc = ac;
    setLoadingPreview(true);
    try {
      const qs = base ? `?base=${encodeURIComponent(base)}` : '';
      const res = await fetch(`/api/sessions/${encodeURIComponent(sessionId)}/finish/preview${qs}`, {
        signal: ac.signal,
      });
      if (!res.ok) {
        if (gen === sessionGen && seq === previewSeq) setFinishPreview(undefined);
        return;
      }
      const next = (await res.json()) as FinishPreview;
      if (gen === sessionGen && seq === previewSeq) setFinishPreview(next);
    } catch (err) {
      if ((err as Error)?.name === 'AbortError') return;
      if (gen === sessionGen && seq === previewSeq) setFinishPreview(undefined);
    } finally {
      if (gen === sessionGen && seq === previewSeq) setLoadingPreview(false);
    }
  };

  const loadBranchMeta = async (sessionId: string, base: string | undefined, gen: number, signal?: AbortSignal) => {
    const seq = ++branchMetaSeq;
    try {
      const qs = base ? `?base=${encodeURIComponent(base)}` : '';
      const res = await fetch(`/api/sessions/${encodeURIComponent(sessionId)}/branch${qs}`, { signal });
      if (!res.ok) {
        if (gen === sessionGen && seq === branchMetaSeq) setBranchMeta(undefined);
        return;
      }
      const next = (await res.json()) as BranchDiff;
      if (gen === sessionGen && seq === branchMetaSeq) {
        setBranchMeta({ isWorktree: next.isWorktree, ahead: next.ahead, baseBranch: next.baseBranch });
      }
    } catch (err) {
      if ((err as Error)?.name === 'AbortError') return;
      if (gen === sessionGen && seq === branchMetaSeq) setBranchMeta(undefined);
    }
  };

  const loadOverview = async (
    sessionId: string,
    targetScope: DiffScope,
    base: string | undefined,
    gen: number,
    signal?: AbortSignal,
  ) => {
    const seq = ++overviewSeq;
    const sk = keyOfScope(targetScope, base);
    snapshotToken++;
    abortAllFileRequests();
    setLoadingFiles({});
    setLoading(true);
    setError(undefined);
    setStaleUpdate(false);
    try {
      if (targetScope.kind === 'branch') {
        const qs = base ? `?base=${encodeURIComponent(base)}` : '';
        const res = await fetch(`/api/sessions/${encodeURIComponent(sessionId)}/branch${qs}`, { signal });
        if (!res.ok) {
          const body = await res.json().catch(() => ({}));
          throw new Error(body?.error ?? `Couldn’t read branch diff (${res.status})`);
        }
        const next = (await res.json()) as BranchDiff;
        if (gen === sessionGen && seq === overviewSeq) {
          setBranchData(next);
          setBranchMeta({ isWorktree: next.isWorktree, ahead: next.ahead, baseBranch: next.baseBranch });
          setLoadedSessionId(sessionId);
          setLoadedScopeKey(sk);
          void loadFinishPreview(sessionId, base ?? next.baseBranch, gen);
        }
        return;
      }

      const url =
        targetScope.kind === 'working'
          ? `/api/sessions/${encodeURIComponent(sessionId)}/changes`
          : `/api/sessions/${encodeURIComponent(sessionId)}/checkpoints/${targetScope.turn}/diff`;
      const res = await fetch(url, { signal });
      if (!res.ok) {
        const body = await res.json().catch(() => ({}));
        const fallback =
          res.status === 404
            ? targetScope.kind === 'working'
              ? 'The session’s folder is gone'
              : `Checkpoint #${targetScope.turn} not found`
            : `Couldn’t read the changes (${res.status})`;
        throw new Error(body?.error ?? fallback);
      }
      const next = (await res.json()) as ChangesData;
      if (gen === sessionGen && seq === overviewSeq) {
        setData(next);
        if (targetScope.kind === 'working') setWorkingHeadOid(next.headOid);
        setLoadedSessionId(sessionId);
        setLoadedScopeKey(sk);
      }
    } catch (err) {
      if ((err as Error)?.name === 'AbortError') return;
      if (gen === sessionGen && seq === overviewSeq) {
        if (targetScope.kind === 'branch') setBranchData(undefined);
        else setData(undefined);
        setLoadedScopeKey(undefined);
        setError((err as Error).message);
      }
    } finally {
      if (gen === sessionGen && seq === overviewSeq) setLoading(false);
    }
  };

  const loadCheckpoints = async (sessionId: string, gen: number, signal?: AbortSignal) => {
    const seq = ++cpSeq;
    try {
      const res = await fetch(`/api/sessions/${encodeURIComponent(sessionId)}/checkpoints`, { signal });
      if (!res.ok) {
        if (gen === sessionGen && seq === cpSeq) setCheckpoints([]);
        return;
      }
      const list = (await res.json()) as CheckpointList;
      if (gen === sessionGen && seq === cpSeq) setCheckpoints(list.checkpoints ?? []);
    } catch (err) {
      if ((err as Error)?.name === 'AbortError') return;
      if (gen === sessionGen && seq === cpSeq) setCheckpoints([]);
    }
  };

  const refreshAll = (
    sessionId: string,
    targetScope: DiffScope,
    base: string | undefined,
    gen = sessionGen,
  ) => {
    if (gen !== sessionGen) return;
    overviewAc?.abort();
    metaAc?.abort();
    const oAc = new AbortController();
    const mAc = new AbortController();
    overviewAc = oAc;
    metaAc = mAc;
    void loadOverview(sessionId, targetScope, base, gen, oAc.signal);
    void loadCheckpoints(sessionId, gen, mAc.signal);
    if (targetScope.kind !== 'branch') {
      void loadBranchMeta(sessionId, base, gen, mAc.signal);
    }
  };

  createEffect(
    () => props.sessionId,
    (sessionId) => {
      const gen = ++sessionGen;
      snapshotToken++;
      abortAllFileRequests();
      previewAc?.abort();
      if (autoRefreshTimer !== undefined) {
        clearTimeout(autoRefreshTimer);
        autoRefreshTimer = undefined;
      }
      deferredOnVisible = false;
      setScope({ kind: 'working' });
      setSelectedBase(undefined);
      setData(undefined);
      setBranchData(undefined);
      setBranchMeta(undefined);
      setFinishPreview(undefined);
      setWorkingHeadOid(undefined);
      setLoadedSessionId(undefined);
      setLoadedScopeKey(undefined);
      setCheckpoints([]);
      setConfirmRevertTurn(null);
      setReverting(false);
      setCommitting(false);
      setFinishBusy(false);
      setReviewBusy(false);
      setStaleUpdate(false);
      setFilterQuery('');
      setActiveComment(undefined);
      setNotice(undefined);
      setError(undefined);
      setLoadingFiles({});
      setCommitMessage('');
      refreshAll(sessionId, { kind: 'working' }, undefined, gen);
      return () => {
        overviewAc?.abort();
        metaAc?.abort();
        previewAc?.abort();
        abortAllFileRequests();
      };
    },
  );

  // Safe status-transition auto-refresh: refresh once 400ms after a turn leaves 'working',
  // never polling mid-stream and never clobbering open confirmations or comment drafts.
  let prevStatus: SessionSummary['status'] | undefined;
  let prevStatusSessionId: string | undefined;
  createEffect(
    () => ({ sid: props.sessionId, status: props.session?.status }),
    ({ sid, status }) => {
      if (prevStatusSessionId !== sid) {
        prevStatusSessionId = sid;
        prevStatus = status;
        return;
      }
      const wasWorking = prevStatus === 'working';
      prevStatus = status;
      if (status === 'working') {
        if (autoRefreshTimer !== undefined) {
          clearTimeout(autoRefreshTimer);
          autoRefreshTimer = undefined;
        }
        deferredOnVisible = false;
        return;
      }
      if (!wasWorking) return;
      if (autoRefreshTimer !== undefined) clearTimeout(autoRefreshTimer);
      const gen = sessionGen;
      autoRefreshTimer = setTimeout(() => {
        autoRefreshTimer = undefined;
        if (disposed || gen !== sessionGen || props.sessionId !== sid || props.session?.status === 'working') return;
        if (document.visibilityState === 'hidden') {
          deferredOnVisible = true;
          return;
        }
        if (hasPendingHumanInteraction()) {
          setStaleUpdate(true);
          return;
        }
        refreshAll(sid, scope(), selectedBase(), gen);
      }, 400);
    },
  );

  const selectScope = (nextScope: DiffScope, nextBase = selectedBase()) => {
    setScope(nextScope);
    setSelectedBase(nextBase);
    setLoadedScopeKey(undefined);
    setFinishPreview(undefined);
    setFinishBusy(false);
    setConfirmRevertTurn(null);
    setFilterQuery('');
    setNotice(undefined);
    setError(undefined);
    setStaleUpdate(false);
    overviewAc?.abort();
    metaAc?.abort();
    previewAc?.abort();
    const ac = new AbortController();
    overviewAc = ac;
    void loadOverview(props.sessionId, nextScope, nextBase, sessionGen, ac.signal);
  };

  const loadFileDiff = async (filePath: string) => {
    const sessionId = props.sessionId;
    const gen = sessionGen;
    const curScope = scope();
    const curBase = selectedBase();
    const sk = keyOfScope(curScope, curBase);
    const snapTok = snapshotToken;
    const reqSeq = (fileReqSeqs.get(filePath) ?? 0) + 1;
    fileReqSeqs.set(filePath, reqSeq);
    fileAcs.get(filePath)?.abort();
    const ac = new AbortController();
    fileAcs.set(filePath, ac);

    const isStillCurrent = () =>
      !disposed &&
      gen === sessionGen &&
      props.sessionId === sessionId &&
      keyOfScope(scope(), selectedBase()) === sk &&
      snapshotToken === snapTok &&
      fileReqSeqs.get(filePath) === reqSeq;

    setLoadingFiles((prev) => ({ ...prev, [filePath]: true }));
    setError(undefined);
    try {
      let url: string;
      if (curScope.kind === 'branch') {
        const params = new URLSearchParams({ file: filePath });
        if (curBase) params.set('base', curBase);
        url = `/api/sessions/${encodeURIComponent(sessionId)}/branch?${params.toString()}`;
      } else if (curScope.kind === 'working') {
        url = `/api/sessions/${encodeURIComponent(sessionId)}/changes?file=${encodeURIComponent(filePath)}`;
      } else {
        url = `/api/sessions/${encodeURIComponent(sessionId)}/checkpoints/${curScope.turn}/diff?file=${encodeURIComponent(filePath)}`;
      }
      const res = await fetch(url, { signal: ac.signal });
      if (!res.ok) {
        const body = await res.json().catch(() => ({}));
        throw new Error(body?.error ?? `Couldn’t load diff for ${filePath} (${res.status})`);
      }
      const payload = (await res.json()) as { files: ChangedFile[] };
      const loaded = payload.files.find((f) => f.path === filePath) ?? payload.files[0];
      if (!loaded || !isStillCurrent()) return;
      if (curScope.kind === 'branch') {
        setBranchData((cur) =>
          cur ? { ...cur, files: cur.files.map((f) => (f.path === filePath ? loaded : f)) } : cur,
        );
      } else {
        setData((cur) =>
          cur ? { ...cur, files: cur.files.map((f) => (f.path === filePath ? loaded : f)) } : cur,
        );
      }
    } catch (err) {
      if ((err as Error)?.name === 'AbortError') return;
      if (isStillCurrent()) setError((err as Error).message);
    } finally {
      if (fileAcs.get(filePath) === ac) fileAcs.delete(filePath);
      if (isStillCurrent()) {
        setLoadingFiles((prev) => {
          const next = { ...prev };
          delete next[filePath];
          return next;
        });
      }
    }
  };

  const confirmRevert = async (turn: number) => {
    const sessionId = props.sessionId;
    const gen = sessionGen;
    if (!stateMatchesSelection() || selectedTurn() !== turn) return;
    setReverting(true);
    setError(undefined);
    setNotice(undefined);
    try {
      const result = await post<RevertResult>(sessionPath(sessionId, `checkpoints/${turn}/revert`));
      if (gen !== sessionGen || props.sessionId !== sessionId) return;
      setConfirmRevertTurn(null);
      setScope({ kind: 'working' });
      setData(undefined);
      setLoadedScopeKey(undefined);
      const safetyText = result.safetyCheckpoint
        ? ` Safety checkpoint saved as #${result.safetyCheckpoint.turn}.`
        : '';
      setNotice(`Reverted to checkpoint #${result.revertedToTurn}.${safetyText}`);
      refreshAll(sessionId, { kind: 'working' }, selectedBase(), gen);
    } catch (err) {
      if (gen === sessionGen) setError((err as Error).message);
    } finally {
      if (gen === sessionGen) setReverting(false);
    }
  };

  const submitCommit = async (e: SubmitEvent) => {
    e.preventDefault();
    const message = commitMessage().trim();
    const sessionId = props.sessionId;
    const gen = sessionGen;
    const expectedState = data()?.stateToken;
    if (!message || committing() || !stateMatchesSelection() || !isWorkingTree() || !expectedState) return;
    const expectedBranch = data()?.branch;
    setCommitting(true);
    setError(undefined);
    setNotice(undefined);
    try {
      const result = await post<CommitResult>(sessionPath(sessionId, 'commit'), {
        message,
        ...(expectedBranch ? { expectedBranch } : {}),
        expectedState,
      });
      if (gen !== sessionGen || props.sessionId !== sessionId) return;
      setCommitMessage('');
      setConfirmRevertTurn(null);
      setScope({ kind: 'working' });
      setData(undefined);
      setLoadedScopeKey(undefined);
      const shortOid = result.oid.slice(0, 7);
      const countLabel = `${result.filesCommitted} ${result.filesCommitted === 1 ? 'file' : 'files'}`;
      setNotice(`Committed ${shortOid}${result.branch ? ` on ${result.branch}` : ''} (${countLabel}).`);
      refreshAll(sessionId, { kind: 'working' }, selectedBase(), gen);
    } catch (err) {
      if (gen === sessionGen) setError((err as Error).message);
    } finally {
      if (gen === sessionGen) setCommitting(false);
    }
  };

  const currentScopeLabel = (): string => {
    const s = scope();
    if (s.kind === 'working') return 'Working tree';
    if (s.kind === 'branch') {
      const b = branchData();
      return b?.baseBranch ? `Branch vs ${b.baseBranch}` : 'Branch diff';
    }
    return `Checkpoint #${s.turn}`;
  };

  const currentSnapshotRef = (): string | undefined => {
    const s = scope();
    if (s.kind === 'working') return data()?.headOid?.slice(0, 7);
    if (s.kind === 'branch') return branchData()?.headOid?.slice(0, 7);
    return activeCheckpoint()?.headOid?.slice(0, 7);
  };

  const commentKeyOf = (sid: string, sk: string, path: string) => `${sid}::${sk}::${path}`;

  const openLineComment = (file: ChangedFile, sel: DiffLineSelection) => {
    const sk = currentScopeKey();
    const key = commentKeyOf(props.sessionId, sk, file.path);
    const cur = activeComment();
    const existingText =
      cur && cur.sessionId === props.sessionId && cur.scopeKey === sk && cur.path === file.path
        ? cur.text
        : getFileCommentDraft(key);
    setActiveComment({
      sessionId: props.sessionId,
      scopeKey: sk,
      scopeLabel: currentScopeLabel(),
      snapshotRef: currentSnapshotRef(),
      path: file.path,
      oldPath: file.oldPath,
      lineNumber: sel.lineNumber,
      lineSide: sel.side,
      lineSnippet: sel.text.trim(),
      text: existingText,
    });
  };

  const clearCommentLine = () => {
    const cur = activeComment();
    if (!cur) return;
    setActiveComment({
      ...cur,
      lineNumber: undefined,
      lineSide: undefined,
      lineSnippet: undefined,
    });
  };

  const toggleFileComment = (file: ChangedFile) => {
    const cur = activeComment();
    const sk = currentScopeKey();
    const key = commentKeyOf(props.sessionId, sk, file.path);
    if (cur && cur.sessionId === props.sessionId && cur.scopeKey === sk && cur.path === file.path) {
      setActiveComment(undefined);
      return;
    }
    const existingText = getFileCommentDraft(key);
    setActiveComment({
      sessionId: props.sessionId,
      scopeKey: sk,
      scopeLabel: currentScopeLabel(),
      snapshotRef: currentSnapshotRef(),
      path: file.path,
      oldPath: file.oldPath,
      text: existingText,
    });
  };

  const updateActiveCommentText = (val: string) => {
    const cur = activeComment();
    if (!cur) return;
    const key = commentKeyOf(cur.sessionId, cur.scopeKey, cur.path);
    setActiveComment({ ...cur, text: val });
    if (!setFileCommentDraft(key, val)) {
      setError('Saved file-comment limit reached (64). Submit or cancel an existing comment so this draft is preserved if you leave Changes.');
    }
  };

  const discardActiveComment = () => {
    const cur = activeComment();
    if (cur) {
      clearFileCommentDraft(commentKeyOf(cur.sessionId, cur.scopeKey, cur.path));
    }
    setActiveComment(undefined);
  };

  const submitFileComment = (e: SubmitEvent) => {
    e.preventDefault();
    const draft = activeComment();
    if (!draft) return;
    const formatted = formatReviewComment({
      path: draft.path,
      prevPath: draft.oldPath,
      scopeLabel: draft.scopeLabel,
      snapshotRef: draft.snapshotRef,
      lineNumber: draft.lineNumber,
      lineSide: draft.lineSide,
      lineSnippet: draft.lineSnippet,
      comment: draft.text,
    });
    if (!formatted) return;
    const status = appendReviewDraft(draft.sessionId, formatted);
    if (status === 'rejected') {
      setError('Could not add review note to the composer draft.');
      return;
    }
    const targetDesc = draft.lineNumber ? `${draft.path}:${draft.lineNumber}` : draft.path;
    clearFileCommentDraft(commentKeyOf(draft.sessionId, draft.scopeKey, draft.path));
    setActiveComment(undefined);
    setError(undefined);
    setNotice(
      status === 'delivered'
        ? `Added review note on ${targetDesc} to composer (not sent).`
        : `Queued review note on ${targetDesc} in thread composer (not sent).`,
    );
    props.onReturnToThread?.();
  };

  const triggerExpandAll = (open: boolean) => {
    setExpandController((cur) => ({ epoch: cur.epoch + 1, open }));
  };

  const totals = createMemo(() =>
    activeFiles().reduce((a, f) => ({ add: a.add + f.added, del: a.del + f.removed }), { add: 0, del: 0 }),
  );

  const isGitRepo = createMemo(() => (isBranchScope() ? Boolean(branchData()?.git) : Boolean(data()?.git)));
  const activeRoot = createMemo(() => (isBranchScope() ? branchData()?.root : data()?.root));
  const activeBranch = createMemo(() => (isBranchScope() ? branchData()?.branch : data()?.branch));
  const activeNote = createMemo(() => (isBranchScope() ? branchData()?.note : data()?.note));
  const activeMore = createMemo(() => (isBranchScope() ? Boolean(branchData()?.more) : Boolean(data()?.more)));

  const headMovedSinceCheckpoint = createMemo(() => {
    const cp = activeCheckpoint();
    const head = workingHeadOid();
    return Boolean(cp && head && cp.headOid && cp.headOid !== head);
  });

  const showScopeBar = createMemo(
    () => checkpoints().length > 0 || Boolean(branchMeta()?.isWorktree || branchData()?.isWorktree),
  );

  return (
    <div class="changes">
      <div class="changes-head">
        <Show
          when={stateMatchesSelection() && isGitRepo()}
          fallback={
            <span class="muted">
              {stateMatchesSelection() && (data() || branchData())
                ? 'This folder is not a git repository.'
                : loading()
                  ? 'Reading changes…'
                  : ''}
            </span>
          }
        >
          <span>
            {activeFiles().length === 0
              ? isWorkingTree()
                ? 'No uncommitted changes'
                : isBranchScope()
                  ? `No commits ahead of ${branchData()?.baseBranch ?? 'base'}`
                  : `No changes in checkpoint #${selectedTurn()}`
              : `${activeFiles().length} ${activeFiles().length === 1 ? 'file' : 'files'} changed`}
            <Show when={activeFiles().length > 0}>
              {' '}
              <span class="diffstat">
                <span class="add">+{totals().add}</span> <span class="del">−{totals().del}</span>
              </span>
            </Show>
          </span>
          <span class="muted small" title={activeRoot()}>
            <Show
              when={isWorkingTree()}
              fallback={
                <Show
                  when={isBranchScope()}
                  fallback={
                    <>
                      {`Checkpoint #${selectedTurn()}`}
                      {activeCheckpoint()?.reason === 'pre-revert' ? ' (Pre-revert)' : ''}
                      {activeCheckpoint()?.createdAt ? ` · ${ago(activeCheckpoint()!.createdAt, Date.now())}` : ''}
                      {activeBranch() ? ` · on ${activeBranch()}` : ''}
                    </>
                  }
                >
                  {activeBranch() ? `${activeBranch()} vs ${branchData()?.baseBranch ?? 'base'}` : 'Branch diff'}
                  {' · committed changes on this worktree'}
                </Show>
              }
            >
              {activeBranch() ? `on ${activeBranch()} · ` : ''}uncommitted changes in this checkout
            </Show>
          </span>
        </Show>

        <div class="changes-head-actions">
          <Show when={staleUpdate()}>
            <button
              type="button"
              class="changes-updated-chip"
              onClick={() => refreshAll(props.sessionId, scope(), selectedBase())}
            >
              Updated · Refresh
            </button>
          </Show>
          <Show when={canStartReview()}>
            <Popover
              class="changes-review-menu"
              title={reviewBlockedReason() ?? 'Start a read-only blind audit of this diff with another model'}
              label={<span>{reviewBusy() ? 'Starting…' : 'Second opinion ▾'}</span>}
            >
              <div class="menu-info">
                <span>
                  Blind read-only audit of {isWorkingTree() ? 'uncommitted changes' : `checkpoint #${selectedTurn()} diff`}
                </span>
              </div>
              <For each={reviewBackends()}>
                {(b) => (
                  <button
                    type="button"
                    class="menu-item"
                    disabled={Boolean(reviewBlockedReason())}
                    title={reviewBlockedReason() ?? `Audit this diff read-only with ${b.label}`}
                    onClick={() => void startDiffReview(b.id)}
                  >
                    Audit with {b.label}
                  </button>
                )}
              </For>
            </Popover>
          </Show>
          <button
            type="button"
            class="link changes-refresh-btn"
            disabled={loading()}
            onClick={() => refreshAll(props.sessionId, scope(), selectedBase())}
          >
            Refresh
          </button>
        </div>
      </div>

      <Show when={showScopeBar()}>
        <div class="checkpoint-bar">
          <div class="checkpoint-bar-row">
            <div class="checkpoint-pills" role="tablist" aria-label="Diff scopes and checkpoints">
              <button
                type="button"
                role="tab"
                aria-selected={isWorkingTree() ? 'true' : 'false'}
                class={['checkpoint-pill', isWorkingTree() && 'on']}
                onClick={() => selectScope({ kind: 'working' })}
              >
                Working tree
              </button>
              <Show when={branchMeta()?.isWorktree || branchData()?.isWorktree}>
                <button
                  type="button"
                  role="tab"
                  aria-selected={isBranchScope() ? 'true' : 'false'}
                  class={['checkpoint-pill', isBranchScope() && 'on']}
                  onClick={() => selectScope({ kind: 'branch' })}
                >
                  <span>Branch</span>
                  <Show when={(branchMeta()?.ahead ?? branchData()?.ahead ?? 0) > 0}>
                    <span class="checkpoint-tag">+{branchMeta()?.ahead ?? branchData()!.ahead}</span>
                  </Show>
                </button>
              </Show>
              <For each={sortedCheckpoints()} keyed={(cp) => cp.turn}>
                {(cp) => (
                  <button
                    type="button"
                    role="tab"
                    aria-selected={selectedTurn() === cp().turn ? 'true' : 'false'}
                    class={['checkpoint-pill', selectedTurn() === cp().turn && 'on']}
                    title={`Checkpoint #${cp().turn} · ${cp().filesChanged} ${cp().filesChanged === 1 ? 'file' : 'files'} · ${new Date(cp().createdAt).toLocaleString()}`}
                    onClick={() => selectScope({ kind: 'checkpoint', turn: cp().turn })}
                  >
                    <span>#{cp().turn}</span>
                    <Show when={cp().reason === 'pre-revert'}>
                      <span class="checkpoint-tag">Pre-revert</span>
                    </Show>
                    <Show when={cp().filesChanged > 0}>
                      <span class="checkpoint-meta muted">{cp().filesChanged}f</span>
                    </Show>
                    <Show when={cp().createdAt > 0}>
                      <span class="checkpoint-meta muted">{ago(cp().createdAt, Date.now())}</span>
                    </Show>
                    <Show when={cp().added + cp().removed > 0}>
                      <span class="diffstat">
                        <span class="add">+{cp().added}</span> <span class="del">−{cp().removed}</span>
                      </span>
                    </Show>
                  </button>
                )}
              </For>
            </div>
            <Show when={selectedTurn() !== null && confirmRevertTurn() !== selectedTurn()}>
              <button
                type="button"
                class="btn small checkpoint-revert-btn"
                disabled={reverting() || !stateMatchesSelection()}
                onClick={() => setConfirmRevertTurn(selectedTurn())}
              >
                Revert to #{selectedTurn()}
              </button>
            </Show>
          </div>

          <Show when={confirmRevertTurn()}>
            {(turn) => (
              <div class="checkpoint-confirm">
                <div>
                  <div>
                    Revert working tree files to checkpoint #{turn()}? A pre-revert safety checkpoint is saved first so you can undo this.
                  </div>
                  <Show when={headMovedSinceCheckpoint()}>
                    <div class="checkpoint-drift-warning">
                      HEAD moved since #{turn()} (now {workingHeadOid()?.slice(0, 7)}, checkpoint was{' '}
                      {activeCheckpoint()?.headOid?.slice(0, 7)}). Reverting restores file contents without rewriting commits.
                    </div>
                  </Show>
                </div>
                <div class="checkpoint-confirm-actions">
                  <button
                    type="button"
                    class="btn small revert-confirm"
                    disabled={reverting()}
                    onClick={() => void confirmRevert(turn())}
                  >
                    {reverting() ? 'Reverting…' : `Revert to #${turn()}`}
                  </button>
                  <button
                    type="button"
                    class="link"
                    disabled={reverting()}
                    onClick={() => setConfirmRevertTurn(null)}
                  >
                    Cancel
                  </button>
                </div>
              </div>
            )}
          </Show>
        </div>
      </Show>

      <Show when={isBranchScope() && stateMatchesSelection() && branchData()?.isWorktree}>
        <FinishStrip
          sessionId={props.sessionId}
          branchDiff={branchData()!}
          preview={finishPreview()}
          loadingPreview={loadingPreview()}
          onSelectBase={(base) => selectScope({ kind: 'branch' }, base)}
          onRefresh={() => {
            if (isBranchScope()) refreshAll(props.sessionId, { kind: 'branch' }, selectedBase());
          }}
          onNotice={(msg) => setNotice(msg)}
          onError={(msg) => setError(msg)}
          onBusyChange={(busy) => setFinishBusy(busy)}
          onReturnToThread={props.onReturnToThread}
        />
      </Show>

      <Show when={isWorkingTree() && stateMatchesSelection() && data()?.git && (data()?.files.length ?? 0) > 0}>
        <form class="commit-bar" onSubmit={(e) => void submitCommit(e)}>
          <input
            type="text"
            class="commit-input"
            placeholder="Commit message (local commit only)…"
            aria-label="Commit message"
            maxlength={4000}
            value={commitMessage()}
            disabled={committing() || !stateMatchesSelection()}
            onInput={(e) => setCommitMessage(e.currentTarget.value)}
          />
          <button
            type="submit"
            class="btn primary small"
            disabled={committing() || !stateMatchesSelection() || !commitMessage().trim() || !data()?.stateToken}
            title={!data()?.stateToken ? 'Refresh changes to obtain a verified snapshot before committing' : undefined}
          >
            {committing() ? 'Committing…' : 'Commit'}
          </button>
        </form>
      </Show>

      <Show when={stateMatchesSelection() && activeFiles().length > 0}>
        <div class="changes-toolbar">
          <button
            type="button"
            class={['changes-tool-btn', { on: wrapLines() }]}
            aria-pressed={wrapLines() ? 'true' : 'false'}
            onClick={() => toggleDiffWrapLines()}
          >
            Wrap lines
          </button>
          <Show when={activeFiles().length >= 3}>
            <button type="button" class="changes-tool-btn" onClick={() => triggerExpandAll(true)}>
              Expand all
            </button>
            <button type="button" class="changes-tool-btn" onClick={() => triggerExpandAll(false)}>
              Collapse all
            </button>
          </Show>
          <Show when={activeFiles().length >= 6}>
            <input
              type="search"
              class="changes-filter-input"
              placeholder={`Filter ${activeFiles().length} files…`}
              aria-label="Filter changed files"
              value={filterQuery()}
              onInput={(e) => setFilterQuery(e.currentTarget.value)}
            />
          </Show>
        </div>
      </Show>

      <Show when={notice()}>
        <div class="changes-notice" role="status">
          {notice()}
        </div>
      </Show>
      <Show when={error()}>
        <div class="card-error" role="alert">
          {error()}
        </div>
      </Show>
      <Show when={stateMatchesSelection() && activeNote()}>
        <div class="changes-empty-state muted">{activeNote()}</div>
      </Show>

      <Show
        when={stateMatchesSelection() && isGitRepo() && activeFiles().length === 0 && !activeNote()}
      >
        <div class="changes-empty-state muted">
          {isWorkingTree()
            ? 'Working tree is clean.'
            : isBranchScope()
              ? `No committed file changes ahead of ${branchData()?.baseBranch ?? 'base'}.`
              : `No changed files recorded in checkpoint #${selectedTurn()}.`}
        </div>
      </Show>

      <Show when={stateMatchesSelection() && activeFiles().length > 0 && filteredFiles().length === 0}>
        <div class="changes-empty-state muted">
          No files match “{filterQuery().trim()}”.
        </div>
      </Show>

      <For each={filteredFiles()} keyed={(f) => `${currentScopeKey()}:${f.path}`}>
        {(f) => {
          const isCommenting = createMemo(() => {
            const cur = activeComment();
            return Boolean(
              cur &&
                cur.sessionId === props.sessionId &&
                cur.scopeKey === currentScopeKey() &&
                cur.path === f().path,
            );
          });
          return (
            <Collapsible
              id={`changes:${props.sessionId}:${currentScopeKey()}:${f().path}`}
              class="changed-file"
              controller={expandController()}
              open={f().tier === 'on_demand' || f().tier === 'too_large' || f().added + f().removed <= 80}
              label={
                <>
                  <span class="tool-name">{f().path}</span>
                  <Show when={STATUS[f().status]}>
                    <span class="muted"> {STATUS[f().status]}</span>
                  </Show>
                  <Show when={f().oldPath}>
                    <span class="muted"> from {f().oldPath}</span>
                  </Show>
                </>
              }
              detail={
                <span class="diffstat">
                  <span class="add">+{f().added}</span> <span class="del">−{f().removed}</span>
                </span>
              }
              trailing={
                <button
                  type="button"
                  class={['file-comment-btn', { on: isCommenting() }]}
                  aria-expanded={isCommenting() ? 'true' : 'false'}
                  title={`Add a review note about ${f().path} to the thread composer`}
                  onClick={() => toggleFileComment(f())}
                >
                  {isCommenting() ? 'Cancel' : 'Comment'}
                </button>
              }
              afterHead={
                <Show when={isCommenting()}>
                  <form class="file-comment-form" onSubmit={(e) => submitFileComment(e)}>
                    <Show when={activeComment()?.lineNumber}>
                      {(ln) => (
                        <div class="file-comment-line-bar">
                          <span class="file-comment-line-pill">
                            Line {ln()}
                            <Show when={activeComment()?.lineSide === 'old'}> (old)</Show>
                          </span>
                          <Show when={activeComment()?.lineSnippet}>
                            {(snip) => <code class="file-comment-line-snippet">{snip()}</code>}
                          </Show>
                          <button
                            type="button"
                            class="link file-comment-line-clear"
                            title="Attach note to whole file instead"
                            onClick={clearCommentLine}
                          >
                            Whole file
                          </button>
                        </div>
                      )}
                    </Show>
                    <textarea
                      ref={(el) => queueMicrotask(() => el.focus())}
                      class="file-comment-input"
                      rows={2}
                      placeholder={
                        activeComment()?.lineNumber
                          ? `Note on ${f().path}:${activeComment()!.lineNumber} (appended to composer draft, not sent)…`
                          : `Note on ${f().path} (appended to composer draft, not sent)…`
                      }
                      aria-label={`Review note for ${f().path}`}
                      value={activeComment()?.text ?? ''}
                      onInput={(e) => updateActiveCommentText(e.currentTarget.value)}
                      onKeyDown={(e) => {
                        if (e.key === 'Escape') {
                          e.stopPropagation();
                          setActiveComment(undefined);
                        }
                      }}
                    />
                    <div class="file-comment-actions">
                      <button
                        type="submit"
                        class="btn primary small"
                        disabled={!(activeComment()?.text.trim())}
                      >
                        Add to draft
                      </button>
                      <button
                        type="button"
                        class="link"
                        onClick={() => discardActiveComment()}
                      >
                        Cancel
                      </button>
                    </div>
                  </form>
                </Show>
              }
            >
              <Switch
                fallback={
                  <>
                    <DiffView
                      diff={{ hunks: f().hunks, added: f().added, removed: f().removed }}
                      maxLines={20_000}
                      wrap={wrapLines()}
                      onSelectLine={(sel) => openLineComment(f(), sel)}
                    />
                    <Show when={f().truncated}>
                      <div class="muted small diff-tier-note">Too long to show in full.</div>
                    </Show>
                  </>
                }
              >
                <Match when={f().binary}>
                  <div class="muted small diff-tier-note">Binary file</div>
                </Match>
                <Match when={f().tier === 'too_large'}>
                  <div class="muted small diff-tier-note">
                    Too large to render inline ({formatLineCount(lineCountOf(f()))} lines)
                  </div>
                </Match>
                <Match when={f().tier === 'on_demand'}>
                  <div class="diff-on-demand">
                    <span class="muted small">Large diff ({formatLineCount(lineCountOf(f()))} lines)</span>
                    <button
                      type="button"
                      class="btn small"
                      disabled={!!loadingFiles()[f().path]}
                      onClick={() => void loadFileDiff(f().path)}
                    >
                      {loadingFiles()[f().path]
                        ? 'Loading…'
                        : `Load diff (${formatLineCount(lineCountOf(f()))} lines)`}
                    </button>
                  </div>
                </Match>
              </Switch>
            </Collapsible>
          );
        }}
      </For>
      <Show when={stateMatchesSelection() && activeMore()}>
        <div class="muted small diff-tier-note">More files changed than are listed here.</div>
      </Show>
    </div>
  );
}
