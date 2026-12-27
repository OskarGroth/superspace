import type {
  BackendId,
  CreateGoalRequest,
  CreateRoutineRequest,
  FlowSnapshot,
  FlowSnoozeEntry,
  FlowUnlinkedSession,
  FlowWorkItem,
  GoalRecord,
  InlineMentionRecord,
  ParseRoutineScheduleResult,
  PermissionMode,
  RoutineRecord,
  RoutineRunRecord,
  UpdateRoutineRequest,
  WorkItem,
  WorkKind,
  WorkStatus,
} from '../../shared/types.ts';
import { key, unpaired } from './state/key.ts';

/** Headers every change carries: JSON, and this browser's key. */
export const postHeaders = () => ({ 'content-type': 'application/json', 'x-superspace-key': key() });

export class ApiError extends Error {
  readonly status: number;
  constructor(message: string, status: number) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
  }
}

/** POSTs JSON to the host; throws ApiError with HTTP status on failure. */
export async function post<T = { ok: true }>(path: string, body: unknown = {}): Promise<T> {
  const res = await fetch(path, { method: 'POST', headers: postHeaders(), body: JSON.stringify(body) });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Request failed (${res.status})`, res.status);
  return data as T;
}

/** PATCHes JSON to the host with pairing-key auth; throws ApiError with HTTP status on failure. */
export async function patch<T = { ok: true }>(path: string, body: unknown = {}): Promise<T> {
  const res = await fetch(path, { method: 'PATCH', headers: postHeaders(), body: JSON.stringify(body) });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Request failed (${res.status})`, res.status);
  return data as T;
}

/** DELETEs a resource on the host with pairing-key auth; throws ApiError on failure. */
export async function del<T = { ok: true }>(path: string): Promise<T> {
  const res = await fetch(path, { method: 'DELETE', headers: postHeaders() });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Request failed (${res.status})`, res.status);
  return data as T;
}

/** Fetches the disposable host-derived Adaptive Flow snapshot (`GET /api/flow`). */
export async function fetchFlow(signal?: AbortSignal): Promise<FlowSnapshot> {
  const res = await fetch('/api/flow', { cache: 'no-store', ...(signal ? { signal } : {}) });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Could not load flow (${res.status})`, res.status);
  return data as FlowSnapshot;
}

/** Snoozes an actionable Flow item non-destructively (`POST /api/flow/snooze` with pairing key). */
export async function snoozeFlowItem(
  itemId: string,
  revision: string,
  durationMs?: number,
): Promise<{ ok: true; snooze: FlowSnoozeEntry }> {
  return post<{ ok: true; snooze: FlowSnoozeEntry }>('/api/flow/snooze', {
    itemId,
    revision,
    ...(durationMs !== undefined ? { durationMs } : {}),
  });
}

/** Restores a snoozed Flow item immediately (`DELETE /api/flow/snooze/:itemId` with pairing key). */
export async function unsnoozeFlowItem(itemId: string): Promise<{ ok: true }> {
  return del<{ ok: true }>(`/api/flow/snooze/${encodeURIComponent(itemId)}`);
}

// ---- Canonical Work Ledger API (`/api/work*`) ------------------------------------------

export interface FetchWorkItemsOptions {
  includeDone?: boolean;
  includeArchived?: boolean;
  space?: string;
  projectKey?: string;
  signal?: AbortSignal;
}

export interface WorkListResponse {
  generatedAt: number;
  workItems: FlowWorkItem[];
  items: FlowWorkItem[];
  unlinkedActiveSessions: FlowUnlinkedSession[];
  runningWorkCount: number;
}

export interface LaunchWorkGoalRequest extends Partial<CreateGoalRequest> {
  backend?: BackendId;
  cwd?: string;
  createWorktree?: boolean;
  sessionId?: string;
  profile?: string;
  permissionMode?: PermissionMode;
}

export interface CreateWorkItemRequest {
  title: string;
  description?: string;
  kind?: WorkKind;
  spaceId?: string;
  projectKey?: string;
  cwd?: string;
  parentId?: string;
  createWorktree?: boolean;
  startGoal?: boolean | LaunchWorkGoalRequest;
  operationId?: string;
}

export interface CreateWorkItemResponse {
  workItem: WorkItem;
  goal?: GoalRecord;
  sessionId?: string;
  replayed?: boolean;
}

export interface UpdateWorkItemPatch {
  title?: string;
  description?: string | null;
  kind?: WorkKind;
  status?: WorkStatus;
  projectKey?: string | null;
  cwd?: string;
  parentId?: string | null;
  outcomeNote?: string | null;
  blockedNote?: string | null;
  delegateThread?: string | null;
  dependsOn?: string[];
  snooze?: { durationMs?: number } | boolean | null;
  expectedSnoozeVersion?: number;
  archive?: boolean;
  force?: boolean;
  expectedRevision?: number;
  operationId?: string;
}

export interface WorkItemMutationResponse {
  workItem: WorkItem;
  replayed?: boolean;
  snoozeVersion?: number;
}

export interface LaunchWorkGoalResponse {
  workItem: WorkItem;
  goal: GoalRecord;
  sessionId: string;
}

export interface PromoteSessionRequest {
  sessionId?: string;
  title?: string;
  description?: string;
  spaceId?: string;
  expectedRevision?: number;
  operationId?: string;
}

/** Fetches the projected Work Ledger items (`GET /api/work`). */
export async function fetchWorkItemsApi(opts: FetchWorkItemsOptions = {}): Promise<WorkListResponse> {
  const params = new URLSearchParams();
  if (opts.includeDone) params.set('includeDone', '1');
  if (opts.includeArchived) params.set('includeArchived', '1');
  if (opts.space) params.set('space', opts.space);
  if (opts.projectKey) params.set('projectKey', opts.projectKey);
  const qs = params.toString();
  const res = await fetch(`/api/work${qs ? `?${qs}` : ''}`, {
    cache: 'no-store',
    ...(opts.signal ? { signal: opts.signal } : {}),
  });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Could not load work items (${res.status})`, res.status);
  return data as WorkListResponse;
}

/** Creates a Work Ledger item (`POST /api/work`), optionally launching a Goal in a fresh worktree. */
export async function postWorkItem(req: CreateWorkItemRequest): Promise<CreateWorkItemResponse> {
  return post<CreateWorkItemResponse>('/api/work', req);
}

/** Patches a Work Ledger item (`PATCH /api/work/:id`) with optimistic revision & idempotent operationId. */
export async function patchWorkItem(workId: string, body: UpdateWorkItemPatch): Promise<WorkItemMutationResponse> {
  return patch<WorkItemMutationResponse>(`/api/work/${encodeURIComponent(workId)}`, body);
}

/** Promotes an unlinked active session into a Work Ledger item (`POST /api/work/:id/promote-session`). */
export async function postPromoteSessionToWork(
  targetId: string,
  body: PromoteSessionRequest = {},
): Promise<WorkItemMutationResponse> {
  return post<WorkItemMutationResponse>(`/api/work/${encodeURIComponent(targetId)}/promote-session`, body);
}

/** Launches a Goal on a Work Ledger item (`POST /api/work/:id/goal`), optionally in a fresh worktree. */
export async function postWorkItemGoal(
  workId: string,
  req: LaunchWorkGoalRequest = {},
): Promise<LaunchWorkGoalResponse> {
  return post<LaunchWorkGoalResponse>(`/api/work/${encodeURIComponent(workId)}/goal`, req);
}

/** Archives a Work Ledger item cleanly without deleting history (`POST /api/work/:id/archive`). */
export async function postArchiveWorkItem(
  workId: string,
  body: { expectedRevision?: number; operationId?: string } = {},
): Promise<WorkItemMutationResponse> {
  return post<WorkItemMutationResponse>(`/api/work/${encodeURIComponent(workId)}/archive`, body);
}

// ---- Scheduled Routines API (`/api/routines*`) -----------------------------------------

export interface RoutinesListResponse {
  routines: RoutineRecord[];
  recentRuns: Record<string, RoutineRunRecord[]>;
}

/** Fetches routines and up to 5 recent runs per routine (`GET /api/routines`). */
export async function fetchRoutinesApi(opts: {
  includeArchived?: boolean;
  space?: string;
  signal?: AbortSignal;
} = {}): Promise<RoutinesListResponse> {
  const params = new URLSearchParams();
  if (opts.includeArchived) params.set('includeArchived', '1');
  if (opts.space) params.set('space', opts.space);
  const qs = params.toString();
  const res = await fetch(`/api/routines${qs ? `?${qs}` : ''}`, {
    cache: 'no-store',
    ...(opts.signal ? { signal: opts.signal } : {}),
  });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Could not load routines (${res.status})`, res.status);
  return data as RoutinesListResponse;
}

/** Parses natural-language or 5-field cron schedule text (`POST /api/routines/parse-schedule`). */
export async function parseRoutineScheduleApi(text: string): Promise<ParseRoutineScheduleResult> {
  return post<ParseRoutineScheduleResult>('/api/routines/parse-schedule', { text });
}

/** Creates a new Routine (`POST /api/routines`). */
export async function postRoutineApi(req: CreateRoutineRequest): Promise<{ routine: RoutineRecord }> {
  return post<{ routine: RoutineRecord }>('/api/routines', req);
}

/** Updates an existing Routine (`PATCH /api/routines/:id`) with optimistic revision concurrency. */
export async function patchRoutineApi(id: string, body: UpdateRoutineRequest): Promise<{ routine: RoutineRecord }> {
  return patch<{ routine: RoutineRecord }>(`/api/routines/${encodeURIComponent(id)}`, body);
}

/** Manually triggers a Routine run (`POST /api/routines/:id/run`). */
export async function postRunRoutineApi(
  id: string,
  body: { ignoreQuotaPace?: boolean } = {},
): Promise<{ routine: RoutineRecord; run: RoutineRunRecord }> {
  return post<{ routine: RoutineRecord; run: RoutineRunRecord }>(
    `/api/routines/${encodeURIComponent(id)}/run`,
    body,
  );
}

/** Archives a Routine without deleting run history (`POST /api/routines/:id/archive`). */
export async function postArchiveRoutineApi(
  id: string,
  body: { expectedRevision?: number } = {},
): Promise<{ routine: RoutineRecord }> {
  return post<{ routine: RoutineRecord }>(`/api/routines/${encodeURIComponent(id)}/archive`, body);
}

/** Fetches recent runs for a specific Routine (`GET /api/routines/:id/runs`). */
export async function fetchRoutineRunsApi(id: string, limit = 20): Promise<{ runs: RoutineRunRecord[] }> {
  const res = await fetch(`/api/routines/${encodeURIComponent(id)}/runs?limit=${encodeURIComponent(String(limit))}`, {
    cache: 'no-store',
  });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data?.error ?? `Could not load routine runs (${res.status})`, res.status);
  return data as { runs: RoutineRunRecord[] };
}

export const sessionPath = (id: string, action: string) => `/api/sessions/${encodeURIComponent(id)}/${action}`;

// ---- Inline Cross-Model @Mentions API (`/api/sessions/:id/mentions*`) ------------------

function isValidMentionRecord(v: unknown): v is InlineMentionRecord {
  if (!v || typeof v !== 'object') return false;
  const r = v as Record<string, unknown>;
  return (
    typeof r.id === 'string' &&
    typeof r.parentSessionId === 'string' &&
    typeof r.childSessionId === 'string' &&
    typeof r.handle === 'string' &&
    typeof r.backend === 'string' &&
    typeof r.status === 'string'
  );
}

export async function fetchSessionMentionsApi(
  sessionId: string,
  opts: { includeDismissed?: boolean; signal?: AbortSignal } = {},
): Promise<{ mentions: InlineMentionRecord[] }> {
  const qs = opts.includeDismissed ? '?includeDismissed=1' : '?includeDismissed=0';
  const res = await fetch(`${sessionPath(sessionId, 'mentions')}${qs}`, {
    cache: 'no-store',
    ...(opts.signal ? { signal: opts.signal } : {}),
  });
  if (res.status === 401) unpaired.set(true);
  const data = await res.json().catch(() => null);
  if (!res.ok) throw new ApiError((data as { error?: string } | null)?.error ?? `Could not load mentions (${res.status})`, res.status);
  if (!data || !Array.isArray((data as { mentions?: unknown }).mentions)) {
    throw new ApiError('Malformed mentions response', 502);
  }
  const mentions = ((data as { mentions: unknown[] }).mentions).filter(isValidMentionRecord);
  return { mentions };
}

export async function postSessionMentionsApi(
  sessionId: string,
  body: { text: string; profile?: string; clientId?: string; fresh?: boolean },
): Promise<{ mentions: InlineMentionRecord[] }> {
  const data = await post<unknown>(sessionPath(sessionId, 'mentions'), body);
  if (!data || typeof data !== 'object' || !Array.isArray((data as { mentions?: unknown }).mentions)) {
    throw new ApiError('Malformed mentions response', 502);
  }
  const mentions = ((data as { mentions: unknown[] }).mentions).filter(isValidMentionRecord);
  return { mentions };
}

export async function postForwardMentionApi(
  sessionId: string,
  mentionId: string,
  body: { allowResume?: boolean; clientId?: string } = {},
): Promise<{ mention: InlineMentionRecord; delivered: boolean }> {
  const data = await post<unknown>(
    sessionPath(sessionId, `mentions/${encodeURIComponent(mentionId)}/forward`),
    body,
  );
  if (
    !data ||
    typeof data !== 'object' ||
    !isValidMentionRecord((data as { mention?: unknown }).mention)
  ) {
    throw new ApiError('Malformed forward mention response', 502);
  }
  return {
    mention: (data as { mention: InlineMentionRecord }).mention,
    delivered: Boolean((data as { delivered?: unknown }).delivered),
  };
}

export async function postDismissMentionApi(
  sessionId: string,
  mentionId: string,
): Promise<{ mention: InlineMentionRecord }> {
  const data = await post<unknown>(
    sessionPath(sessionId, `mentions/${encodeURIComponent(mentionId)}/dismiss`),
    {},
  );
  if (
    !data ||
    typeof data !== 'object' ||
    !isValidMentionRecord((data as { mention?: unknown }).mention)
  ) {
    throw new ApiError('Malformed dismiss mention response', 502);
  }
  return { mention: (data as { mention: InlineMentionRecord }).mention };
}

/**
 * A client id per request content: asking again for the same thing (after a dropped reply,
 * a second tap, or after trying something else meanwhile) reuses it, so the host does it
 * once; anything different gets its own.
 */
export function requestIds(): (body: unknown) => string {
  const ids = new Map<string, string>();
  return (body) => {
    const key = JSON.stringify(body);
    let id = ids.get(key);
    if (!id) ids.set(key, (id = crypto.randomUUID()));
    return id;
  };
}
