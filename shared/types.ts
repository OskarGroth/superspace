// Wire types shared by the local server and the web UI.

/** Agent backends Superspace can drive. */
export const BACKENDS = ['claude', 'codex', 'antigravity'] as const;
export type BackendId = (typeof BACKENDS)[number];

/** Canonical Superspace host-owned tool names (dependency-free so host reducers, runners, and web share one list). */
export const SUPERSPACE_TOOLS = [
  'list_sessions',
  'read_session',
  'send_message',
  'start_session',
  'present_artifact',
  'work',
  'mission_tasks',
  'propose_widget',
  'get_workspace',
  'mutate_workspace',
  'goal',
  'list_artifacts',
  'read_artifact',
  'patch_artifact',
  'list_client_apps',
  'present_client_app',
  'submit_brief',
  'list_backends',
  'stop_session',
  'set_presence',
  'withdraw_decision',
  'get_system_status',
  'ios_simulator_list',
  'ios_simulator_snapshot',
  'ios_simulator_screenshot',
  'ios_simulator_act',
  'desktop_targets',
  'desktop_observe',
  'desktop_act',
  'desktop_point',
  'desktop_request_grant',
  'draft_routine',
] as const;
export type SuperspaceToolName = (typeof SUPERSPACE_TOOLS)[number];

/**
 * Host-validated Living Glass Companion projections an agent may request via `set_presence`.
 * Intentionally omits `needs_you` so semantic amber attention remains strictly host-owned.
 */
export const PRESENCE_PROJECTIONS = [
  'calm',
  'listening',
  'thinking',
  'exploring',
  'orchestrating',
  'converging',
  'eyes',
  'progress',
  'eclipse',
  'raindrop',
  'helix',
  'eureka',
] as const;
export type PresenceProjection = (typeof PRESENCE_PROJECTIONS)[number];

/** Host-validated Superspace Companion eye expressions. */
export const PRESENCE_EMOTES = [
  'curious',
  'happy',
  'wink',
  'skeptical',
  'thinking',
  'amazed',
  'sleepy',
  'love',
  'dizzy',
  'confused',
  'joyful',
  'proud',
  'surprised',
] as const;
export type PresenceEmote = (typeof PRESENCE_EMOTES)[number];

/** Host-validated multi-beat choreographed reactions on the Living Glass Companion. */
export const PRESENCE_REACTIONS = ['celebrate', 'wink', 'skeptical', 'love', 'dizzy', 'showcase'] as const;
export type PresenceReaction = (typeof PRESENCE_REACTIONS)[number];

/** Ephemeral SSE payload broadcast when an agent updates its Living Glass Companion presence. */
export interface PresenceEvent {
  sessionId: string;
  projection?: PresenceProjection;
  emote?: PresenceEmote;
  reaction?: PresenceReaction;
  progress?: number;
  durationMs: number;
  at: number;
}

/** Where one of Superspace's sessions stands. */
export type SessionStatus = 'working' | 'waiting' | 'idle' | 'not-running';

/** Closed typed attention kind derived strictly from host/runtime events (never agent free text). */
export const ATTENTION_KINDS = ['none', 'approval', 'question', 'plan', 'error', 'hold'] as const;
export type AttentionKind = (typeof ATTENTION_KINDS)[number];

export interface SessionSummary {
  id: string;
  /** Which agent backend runs this session (absent means Claude Code). */
  backend?: BackendId;
  /** Repository or folder the session belongs to; worktrees group under their repository. */
  project: { key: string; name: string; path: string };
  cwd: string;
  title: string;
  /** Last write to the transcript, epoch ms. */
  lastActivity: number;
  size: number;
  status: SessionStatus;
  /** Closed typed attention kind for badges/priority without parsing waitingFor text. */
  attention?: AttentionKind;
  /** What a waiting session waits for. */
  waitingFor?: string;
  /** Number of open permission/question/plan requests waiting for Oskar (including ended cleanup prompts). */
  pendingCount?: number;
  /** Number of live (non-ended) pending requests waiting for Oskar. */
  pendingLiveCount?: number;
  /** Oldest active pending request timestamp (epoch ms), for stable oldest-first triage ordering. */
  pendingSince?: number;
  /** Compact version key of active pending requests (for on-demand GET /api/sessions/:id/live refresh). */
  pendingVersion?: string;
  /** Short error summary when a session is stopped/waiting on an error. */
  error?: string;
  /** Short host note when a session's agent messaging needs Oskar. */
  agentNote?: string;
  /** Hidden from the list (Superspace's own view state). */
  archived?: boolean;
  /** The Superspace session that started it with its tools. */
  parent?: string;
  /** The Superspace session Oskar explicitly handed off from (cross-model carry-over). */
  handoffFrom?: string;
  /** Immutable id of the session this read-only second-opinion session is auditing. */
  reviewOf?: string;
  /** The Claude profile it belongs to, when it isn't the main one. */
  profile?: string;
  /** The agent's own checklist (its latest task list), when it keeps one. */
  checklist?: ChecklistItem[];
  /** Provenance and freshness metadata for `checklist` (distinguishing live vs prior-turn retained plans). */
  checklistMeta?: ChecklistMeta;
  /** The start of the agent's latest reply: where the work stands. */
  outcome?: string;
  /** Throttled 1-line live glance (<=120 chars) while status === 'working'. */
  glance?: string;
}

/** A Claude app or terminal conversation Oskar may import as Superspace's own copy. */
export interface ImportableConversation {
  id: string;
  /** The Claude profile whose folder holds it, when it isn't the main one. */
  profile?: string;
  title: string;
  cwd: string;
  /** The repository or folder's name. */
  project: string;
  /** Last write to its transcript, epoch ms. */
  lastActivity: number;
  /**
   * It may still be running (in the Claude app, a terminal or the background), so it can't be
   * imported now: 'live' when Claude Code says so, 'unknown' when Superspace can't tell (written
   * in the last two minutes, or a session record it can't read).
   */
  running?: 'live' | 'unknown';
  /** Superspace's copy from an earlier import, when there is one. */
  copy?: string;
}

export interface ChecklistItem {
  text: string;
  state: 'todo' | 'doing' | 'done';
}

export interface ChecklistMeta {
  source: BackendId;
  /** True when the checklist was retained from a prior turn and has not yet been refreshed this turn. */
  stale?: boolean;
  updatedAt?: number;
}

export interface QuestionOption {
  label: string;
  /** Optional opaque backend option identifier (e.g. ACP `optionId`) so submissions never confuse labels with IDs. */
  value?: string;
  description?: string;
}

export interface Question {
  question: string;
  header?: string;
  multiSelect: boolean;
  options: QuestionOption[];
}

/** A permission prompt, one of Claude's questions or a plan to approve, waiting for Oskar. */
export interface PendingRequest {
  requestId: string;
  kind: 'permission' | 'question' | 'plan';
  toolName: string;
  toolUseId?: string;
  /** Full permission prompt sentence rendered by the bridge (e.g. Claude SDK's `title`). */
  title?: string;
  description?: string;
  /** File path that triggered the permission ask, when reported. */
  blockedPath?: string;
  /** Why this permission request was triggered, when reported. */
  decisionReason?: string;
  /** MCP server provenance when the tool came from an MCP server (`source: 'sdk'` = host-registered; others = untrusted config). */
  mcpServer?: { name: string; source: string };
  /** Managed network approval context (e.g. Codex host/protocol). */
  networkContext?: { host?: string; protocol?: string };
  /** Must not be approvable by a single stray keystroke: focus Decline and suppress 1-key approve. */
  defaultToNo?: boolean;
  /** Requires biometric / Touch ID confirmation on capable native clients before approving. */
  requiresBiometric?: boolean;
  /** Must not offer a persistent "Always allow" choice. */
  suppressAlwaysAllowRule?: boolean;
  /** Disambiguation id for multi-subcommand approvals (e.g. Codex `zsh-exec-bridge`). */
  approvalId?: string;
  /** Backend supports denying and immediately interrupting the active turn (`Cancel`). */
  canCancelTurn?: boolean;
  input: Record<string, unknown>;
  /** True when any string in `input` exceeded display bounds and was truncated by the host projection. */
  inputTruncated?: boolean;
  /** Deterministic host-computed revision binding runner generation, requestId, input, safety flags, and ended state. */
  revision?: string;
  questions?: Question[];
  /** The plan Claude asks to go ahead with (kind 'plan'). */
  plan?: string;
  /** What "Allow for this session" would allow without asking again, when Claude Code offers it. */
  session?: string;
  /** What "Always allow" would allow from now on (as Claude Code proposes, e.g. in the project's local settings). */
  always?: string;
  since: number;
  /** Its turn ended while it was open: it can only be denied now. */
  ended?: boolean;
}

/** Permission modes Superspace offers (Ask, Accept edits, Plan, Auto, and Super). */
export const PERMISSION_MODES = ['default', 'acceptEdits', 'plan', 'auto', 'super'] as const;
export type PermissionMode = (typeof PERMISSION_MODES)[number];
/** Primary 4-mode ladder surfaced in UI pickers, Settings, and ⌘⇧M cycling. */
export const PRIMARY_PERMISSION_MODES = ['super', 'auto', 'default', 'plan'] as const;
export type PrimaryPermissionMode = (typeof PRIMARY_PERMISSION_MODES)[number];
/** Modes permitted when approving an ExitPlanMode card (never Plan, never Super). */
export const PLAN_APPROVAL_MODES = ['default', 'acceptEdits', 'auto'] as const;
/** Centralized monotone privilege ceiling rank across backends. */
export const PERMISSION_MODE_RANK: Record<PermissionMode, number> = {
  plan: 0,
  default: 1,
  acceptEdits: 2,
  auto: 3,
  super: 4,
};
/** Fail-closed rank lookup: rejects unknown modes instead of returning undefined. */
export function permissionModeRank(mode: unknown): number {
  if (typeof mode === 'string' && Object.prototype.hasOwnProperty.call(PERMISSION_MODE_RANK, mode)) {
    return PERMISSION_MODE_RANK[mode as PermissionMode];
  }
  throw new RangeError(`Unknown permission mode: ${String(mode)}`);
}
export const EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max'] as const;
export type Effort = (typeof EFFORTS)[number];

/** How a driven session runs; unset fields use Claude Code's own defaults. */
export interface SessionSettings {
  permissionMode?: PermissionMode;
  /** A model alias or id, as Claude Code accepts it (e.g. "opus"). */
  model?: string;
  effort?: Effort;
}

/** A file attached to a message, base64-encoded. */
export interface Attachment {
  name: string;
  /** MIME type, e.g. image/png. */
  type: string;
  data: string;
}

/** A slash command or skill Claude Code offers. */
export interface CommandOption {
  name: string;
  description?: string;
  argumentHint?: string;
}

export interface ModelOption {
  value: string;
  label: string;
  description?: string;
}

const SAFE_MODEL_ID_RE = /^[a-zA-Z0-9._:[\]-]{1,64}$/;

/**
 * Validates a model identifier against a safe charset for clean projection in host/agent outputs
 * without hardcoding vendor model names (so current and future Claude/Codex/Gemini models work seamlessly).
 */
export function sanitizeModelId(raw: unknown, _backend?: BackendId): string | undefined {
  if (typeof raw !== 'string') return undefined;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 64) return undefined;
  if (trimmed.includes('..') || trimmed.includes('@') || trimmed.includes('\\') || trimmed.includes('/')) return undefined;
  return SAFE_MODEL_ID_RE.test(trimmed) ? trimmed : undefined;
}

export interface BackendOption {
  id: BackendId;
  label: string;
  ready: boolean;
  reason?: string;
  login?: string;
  models: ModelOption[];
}

/** Choices for starting a session. */
export interface StartOptions {
  folders: { path: string; git: boolean }[];
  models: ModelOption[];
  commands: CommandOption[];
  profiles: ProfileOption[];
  /** Named Codex profiles (main + isolated CODEX_HOME/CODEX_SQLITE_HOME profiles). */
  codexProfiles?: ProfileOption[];
  backends?: BackendOption[];
  /** Host-synced global default permission mode for fresh UI-created sessions. */
  defaultPermissionMode?: PermissionMode;
}

/** A Claude profile (one of Oskar's accounts) and whether it's logged in. */
export interface ProfileOption {
  name: string;
  ready: boolean;
  /** Why it can't start sessions, when it can't. */
  reason?: string;
  /** The command that logs it in, when it isn't. */
  login?: string;
}

export interface LostMessage {
  text: string;
  cid?: string;
  /** When it was sent (ms). */
  at?: number;
}

export type QuotaStatus = 'ok' | 'warning' | 'limited' | 'unknown';
export type QuotaTone = 'green' | 'orange' | 'red';

export interface UsagePace {
  /** Fraction of the quota window elapsed so far [0..1). */
  elapsedFraction: number;
  /** Projected usage percentage at window reset (suppressed when elapsedFraction < 0.05). */
  projectedPercent?: number;
  /** Predicted epoch ms when usage hits 100% before reset (when projectedPercent >= 100 && used < 100). */
  runsOutAt?: number;
  /** Concise human-readable pacing summary (suppressed when elapsedFraction < 0.05). */
  paceLabel?: string;
}

export interface QuotaWindow {
  /** Short window label (e.g. "5h", "7d", "Gemini", "Claude/GPT"). */
  label: string;
  /** Percentage remaining [0..100], or undefined when unknown (UI renders "—", never "0%"). */
  remainingPercent?: number;
  /** Reset time, epoch ms, when known. */
  resetsAt?: number;
  /** Window duration in minutes, when known (used to recompute usage pace dynamically over time). */
  windowDurationMins?: number;
  /** When this specific window was last observed, epoch ms (used for per-window freshness). */
  updatedAt?: number;
  /** Visual severity tone derived from used percent (>= 95 red, >= 85 orange, else green). */
  tone?: QuotaTone;
  /** Usage-pace forecast when resetsAt and window duration are known. */
  pace?: UsagePace;
  status: QuotaStatus;
}

export interface ProviderQuota {
  backend: BackendId;
  /** Optional Claude profile name when not the main profile. */
  profile?: string;
  status: QuotaStatus;
  /** Most constrained remaining percentage across active windows (or undefined → "—"). */
  remainingPercent?: number;
  /** Earliest reset time of the most constrained window, epoch ms. */
  resetsAt?: number;
  windows: QuotaWindow[];
  /** When this snapshot was observed, epoch ms. */
  updatedAt: number;
  /** True when an ok/warning observation is older than the freshness window (computed at snapshot time). */
  stale?: boolean;
  /** Official local protocol source only (never private API polling or token scraping). */
  source: 'claude-stream' | 'codex-rpc' | 'agy-cli';
}

export interface QuotaSnapshot {
  providers: ProviderQuota[];
  updatedAt: number;
  /** Monotonic invalidation/expiry watermarks by canonical `quotaKey`, rejecting older session fallbacks. */
  watermarks?: Record<string, number>;
}

export interface LiveActiveTool {
  id: string;
  name: string;
  summary?: string;
  /** Bounded live stdout/stderr or subagent progress tail (last ~4 lines, stripped of ANSI). */
  outputTail?: string;
  startedAt: number;
}

/** Read-only summary of an external MCP server reported by a session backend (zero credentials/args). */
export interface LiveMcpServer {
  name: string;
  status: 'connected' | 'failed' | 'pending' | 'unknown';
}

/** Live state of a session Superspace drives. */
export interface LiveState {
  phase: 'starting' | 'working' | 'idle' | 'exited';
  pending: PendingRequest[];
  /** Text of the reply block being streamed right now. */
  partial?: { text: string; thinking: boolean };
  /** Epoch ms when the current working turn began (for live elapsed timers). */
  turnStartedAt?: number;
  /** Epoch ms when the current sub-phase (thinking vs working) began. */
  phaseStartedAt?: number;
  /** Bounded rolling preview of the live reasoning/thought stream (latest ~1.5 KiB). */
  thoughtPreview?: string;
  /** Latest live focus summary reported by the agent (e.g. Antigravity update_focus). */
  focus?: string;
  /** Tools currently executing mid-turn across Claude, Codex, and Antigravity. */
  activeTools?: LiveActiveTool[];
  /** Connected external MCP servers reported by this session (read-only status metadata only). */
  mcpServers?: LiveMcpServer[];
  /** Designated client device that most recently prompted this session (for single-device audio cues). */
  activeDeviceId?: string;
  /** The model actually running (a full id), as Claude Code reports it. */
  model?: string;
  /** The current permission mode, as Claude Code reports it (it changes e.g. when a plan is approved). */
  permissionMode?: string;
  /** What Oskar chose for this session. */
  settings: SessionSettings;
  /** Runs on a runner from an older Superspace: it can only be ended, then continued. */
  outdated?: boolean;
  /** A usage limit stopped the last turn; when it resets (epoch seconds), if known. */
  limit?: { resetsAt?: number; kind?: string };
  /** Latest ToS-safe local protocol quota signal for this session's provider (passive stream / official RPC). */
  quota?: ProviderQuota;
  /** Messages accepted by the host while working that the agent hasn't read yet. */
  queued?: LostMessage[];
  /** Messages Claude stopped before reading, kept so they can be sent again. */
  lost?: LostMessage[];
  /**
   * Superspace refused something this session's agent asked of its other sessions (a limit), or is
   * holding messages to it until Oskar writes: it needs him. Cleared once he writes to it.
   */
  agentNote?: string;
  error?: string;
}

export type Answer =
  /**
   * `remember`: also apply Claude Code's suggestion so it isn't asked again, for this session
   * only or as Claude Code proposes it. `mode`: the mode to continue an approved plan in.
   */
  | { behavior: 'allow'; remember?: 'session' | 'always'; mode?: PermissionMode }
  | { behavior: 'deny'; message?: string; cancel?: boolean }
  | { behavior: 'answer'; answers: Record<string, string> };

export interface DiffHunk {
  oldStart: number;
  oldLines: number;
  newStart: number;
  newLines: number;
  lines: string[];
}

/** bb-style diff loading tier so large files stay fast without silently hiding diffs. */
export type DiffTier = 'auto' | 'on_demand' | 'too_large';

/** One file in a folder's uncommitted changes. */
export interface ChangedFile {
  path: string;
  oldPath?: string;
  status: 'modified' | 'added' | 'deleted' | 'renamed';
  hunks: DiffHunk[];
  added: number;
  removed: number;
  binary?: boolean;
  /** Loading tier: 'auto' (<=500 lines), 'on_demand' (501..20,000 lines), 'too_large' (>20,000 lines). */
  tier?: DiffTier;
  /** Total changed lines before tiering/truncation. */
  totalLines?: number;
  /** Too long to show in full. */
  truncated?: boolean;
}

/** Uncommitted changes in a session's folder (its repository). */
export interface Changes {
  git: boolean;
  root?: string;
  branch?: string;
  /** Current HEAD commit OID, when on a committed branch. */
  headOid?: string;
  /** Snapshot fingerprint binding HEAD + porcelain status for TOCTOU-safe commits. */
  stateToken?: string;
  files: ChangedFile[];
  /** More files changed than are listed. */
  more?: boolean;
  /** Why the changes can't be shown, when they can't. */
  note?: string;
}

export interface BranchCommit {
  oid: string;
  shortOid: string;
  subject: string;
  authorDate: number;
}

/** Read-only cumulative diff of a worktree branch against its local base branch (`mergeBase..HEAD`). */
export interface BranchDiff {
  git: boolean;
  isWorktree: boolean;
  root?: string;
  mainRoot?: string;
  branch?: string;
  headOid?: string;
  baseBranch?: string;
  baseOid?: string;
  mergeBaseOid?: string;
  /** Available local base branch candidates (excluding superspace/* branches). */
  availableBases?: string[];
  ahead: number;
  behind: number;
  /** Count of uncommitted files in this worktree (shown as a calm reminder; not part of branch diff). */
  uncommittedCount: number;
  commits: BranchCommit[];
  files: ChangedFile[];
  more?: boolean;
  note?: string;
  /** True when the worktree lives under `<mainRoot>/.superspace/worktrees` and can be removed via Superspace. */
  canRemoveWorktree?: boolean;
}

/** Read-only dry-run assessment of fast-forward landing a worktree branch onto its base branch in the main checkout. */
export interface FinishPreview {
  canFastForward: boolean;
  reason?: string;
  baseBranch?: string;
  baseOid?: string;
  sourceBranch?: string;
  sourceOid?: string;
  mergeBaseOid?: string;
  ahead: number;
  behind: number;
  mainRoot?: string;
  mainBranch?: string;
  mainClean: boolean;
  sourceClean: boolean;
  /** Non-empty when a live runner is active in the main checkout or source worktree. */
  busyCheckout?: string;
  commits: BranchCommit[];
  canRemoveWorktree: boolean;
  worktreePath?: string;
  /** True when gitignored files (e.g. `.env` or local caches) exist inside the worktree folder. */
  hasIgnoredFiles?: boolean;
  /** Count of top-level ignored entries detected in the worktree folder. */
  ignoredCount?: number;
  /** True when ignored-file inspection failed or could not run (UI must warn conservatively). */
  ignoredInspectionFailed?: boolean;
}

export interface FinishResult {
  ok: true;
  landedOid: string;
  baseBranch: string;
  sourceBranch: string;
  mainRoot: string;
  commitsLanded: number;
}

/** A zero-pollution hidden-ref per-turn git checkpoint (`refs/superspace/checkpoints/<session>/<turn>`). */
export interface TurnCheckpoint {
  /** Monotonic 1-based checkpoint index for this session. */
  turn: number;
  /** Full hidden git ref name. */
  ref: string;
  /** Commit OID stored under `ref`. */
  oid: string;
  /** Base HEAD commit OID when captured. */
  headOid: string;
  /** Branch name when captured (undefined when detached). */
  branch?: string;
  /** Why it was captured. */
  reason: 'turn' | 'pre-revert' | 'manual';
  /** Capture time, epoch ms. */
  createdAt: number;
  /** Summary diff stats vs previous checkpoint (or base HEAD for turn 1). */
  filesChanged: number;
  added: number;
  removed: number;
}

export interface CheckpointList {
  git: boolean;
  root?: string;
  branch?: string;
  checkpoints: TurnCheckpoint[];
  note?: string;
}

export interface RevertResult {
  ok: true;
  revertedToTurn: number;
  revertedToOid: string;
  /** Safety checkpoint captured right before reverting so even a revert can be undone. */
  safetyCheckpoint?: TurnCheckpoint;
  removedUntracked: number;
}

export interface CommitResult {
  ok: true;
  oid: string;
  branch?: string;
  summary: string;
  filesCommitted: number;
}

export type WorktreeManagedBy = 'superspace' | 'external';

export type WorktreeKeptReason =
  | 'active_session'
  | 'dirty_tracked'
  | 'untracked_files'
  | 'ignored_files'
  | 'unmerged_commits'
  | 'open_work_item'
  | 'external_managed'
  | 'inspection_failed';

/** One git worktree for inventory and safe Oskar-confirmed cleanup. */
export interface WorktreeInfo {
  /** Absolute path to the worktree directory (e.g. `<mainRoot>/.superspace/worktrees/<shortId>`). */
  path: string;
  /** Main repository root this worktree belongs to. */
  mainRoot: string;
  /** Repository display name. */
  repoName: string;
  /** Whether Superspace created/manages this worktree or it is an external read-only worktree (e.g. `.claude/worktrees`). */
  managedBy: WorktreeManagedBy;
  /** Branch name (e.g. `superspace/<shortId>`). */
  branch?: string;
  /** True when the worktree has uncommitted tracked or untracked changes. */
  dirty: boolean;
  /** Count of modified/untracked files when dirty. */
  dirtyCount?: number;
  /** True when gitignored files (such as `.env` or local artifacts) exist inside this worktree. */
  hasIgnoredFiles: boolean;
  /** Bounded count of gitignored entries inside this worktree. */
  ignoredCount: number;
  /** Count of commits on this worktree ahead of the main checkout's HEAD, when known. */
  unmergedCommits?: number;
  /** Approximate directory size in bytes (fast bounded/cached estimate; APFS CoW clones share blocks). */
  sizeBytes?: number;
  /** Machine-readable reasons why this worktree is retained or needs attention before removal. */
  keptBecause: WorktreeKeptReason[];
  /** Concise human-readable summary of `keptBecause` (e.g. `"Active session · 2 uncommitted changes"` or `"Safe to clean up"`). */
  keptBecauseSummary: string;
  /** Linked Superspace session id, if known. */
  sessionId?: string;
  /** Linked Superspace session title, if known. */
  sessionTitle?: string;
  /** True when an active runner is using this worktree (removal refused while true). */
  active: boolean;
  /** Last known activity/mtime, epoch ms. */
  lastActivity: number;
  /** False when the directory was removed on disk and only stale git metadata remains. */
  exists: boolean;
}

export interface RemoveWorktreeResult {
  ok: true;
  /** Canonical path removed (kept for backward compatibility alongside `removedPath`). */
  removed: string;
  /** Canonical path removed. */
  removedPath: string;
  /** Git branch checked out in the worktree, if any. */
  branchName?: string;
  /** True only when the local branch was actually deleted. */
  branchDeleted: boolean;
  /** True when the worktree had a local branch and it was retained. */
  branchKept: boolean;
}

export interface WorktreeList {
  worktrees: WorktreeInfo[];
}

/** Who wrote a user message that came from another Superspace session (shared/envelope.ts), not from Oskar. */
export interface AgentSource {
  session: string;
  title?: string;
  /** A notice about that session (its turn ended, it needs Oskar, it never read a message), not a message from it. */
  notice?: 'turn' | 'needs-you' | 'not-read';
}

interface EntryBase {
  /** Stable id: record uuid plus block index. */
  id: string;
  ts?: string;
}

/** One visible item in a conversation, derived from transcript records. */
export type Entry =
  /** imageKeys: where each image is in the transcript, for GET /api/sessions/:id/images/:key. */
  | (EntryBase & { kind: 'user'; text: string; images: number; imageKeys?: string[]; command?: string; files?: string[]; from?: AgentSource })
  | (EntryBase & { kind: 'compact-summary'; text: string })
  | (EntryBase & { kind: 'assistant'; text: string })
  | (EntryBase & { kind: 'thinking'; text: string })
  | (EntryBase & { kind: 'tool-use'; toolUseId: string; name: string; mcpServer?: string; hostTool?: string; childSessionId?: string; input: Record<string, unknown> })
  | (EntryBase & {
      kind: 'tool-result';
      toolUseId: string;
      isError: boolean;
      text: string;
      images: number;
      imageKeys?: string[];
      truncated: boolean;
      patch?: DiffHunk[];
      agentId?: string;
      childSessionId?: string;
    })
  | (EntryBase & { kind: 'notice'; tone: 'info' | 'error'; text: string })
  /** Something a session shows beyond messages and tool calls, named by its extension; the UI shows it only with a renderer for it (web/src/extensions.ts). */
  | (EntryBase & { kind: 'extension'; extension: string; data: unknown });

export interface Page {
  entries: Entry[];
  /** Pass back to load earlier entries; absent at the start of the conversation. */
  cursor?: string;
}

export type ConversationEvent =
  | ({ type: 'reset' } & Page)
  | { type: 'append'; entries: Entry[] }
  | { type: 'missing' }
  | { type: 'live'; live: LiveState | null; baseline?: boolean };

// ---- Spatial Construct (host-owned Artifact Graph + Space projections) ----------------

export const ARTIFACT_KINDS = ['thread', 'decision', 'diff', 'document', 'visual', 'swiftui', 'surface', 'preview', 'file', 'terminal', 'widget', 'mission'] as const;
export type ArtifactKind = (typeof ARTIFACT_KINDS)[number];

export type SwiftUIPlatform = 'macos' | 'ios';

/** One discovered `#Preview` or `PreviewProvider` inside a session's Swift/Xcode repository. */
export interface SwiftUIProjectPreviewItem {
  id: string;
  title: string;
  filePath: string;
  relativePath: string;
  line: number;
  previewIndex: number;
  kind: 'macro' | 'provider';
  declarationName?: string;
  packageRoot?: string;
  moduleName?: string;
  xcodeProject?: string;
  xcodeWorkspace?: string;
  xcodeScheme?: string;
  xcodeTarget?: string;
  platformHint: SwiftUIPlatform;
}

/** One available Apple iOS/iPadOS Simulator reported by `xcrun simctl`. */
export interface SimulatorDeviceItem {
  udid: string;
  name: string;
  state: string;
  runtime: string;
  osVersion: string;
  deviceFamily: 'iphone' | 'ipad' | 'other';
  isAvailable: boolean;
}

export const SURFACE_TONES = ['neutral', 'accent', 'good', 'warn', 'bad'] as const;
export type SurfaceTone = (typeof SURFACE_TONES)[number];

export const SURFACE_STEP_STATUSES = ['done', 'active', 'pending', 'blocked'] as const;
export type SurfaceStepStatus = (typeof SURFACE_STEP_STATUSES)[number];

export const PRESENT_STAGE_MODES = ['side', 'focus', 'takeover'] as const;
export type PresentStageMode = (typeof PRESENT_STAGE_MODES)[number];

export interface SurfaceMetricItem {
  label: string;
  value: string;
  delta?: string;
  tone?: SurfaceTone;
}

export interface SurfaceCompareRow {
  label: string;
  cells: string[];
  highlight?: number;
}

export interface SurfaceBarItem {
  label: string;
  value: number;
  max?: number;
  display?: string;
  tone?: SurfaceTone;
}

export interface SurfaceStepItem {
  title: string;
  detail?: string;
  status: SurfaceStepStatus;
}

export interface SurfaceKvItem {
  key: string;
  value: string;
  mono?: boolean;
}

export type SurfaceBlock =
  | { kind: 'metrics'; title?: string; items: SurfaceMetricItem[] }
  | { kind: 'compare'; title?: string; columns: string[]; rows: SurfaceCompareRow[] }
  | { kind: 'bars'; title?: string; items: SurfaceBarItem[] }
  | { kind: 'steps'; title?: string; items: SurfaceStepItem[] }
  | { kind: 'kv'; title?: string; items: SurfaceKvItem[] }
  | { kind: 'callout'; title?: string; body: string; tone?: SurfaceTone };

/** JSON content shape stored on a Tier-1 instant native `surface` artifact. */
export interface SurfacePayload {
  subtitle?: string;
  blocks: SurfaceBlock[];
}

/**
 * Structured non-privileged user intent emitted from a sandboxed interactive artifact or widget
 * (`window.superspaceEmit(action, detail)`). Always requires Oskar's explicit click on host-owned
 * chrome before delivery to a session — never auto-sends or approves anything.
 */
export interface ArtifactIntent {
  action: string;
  detail?: string;
}

export const FILE_PREVIEW_KINDS = ['image', 'video', 'audio', 'pdf', 'html', 'svg', 'mermaid', 'code'] as const;
export type FilePreviewKind = (typeof FILE_PREVIEW_KINDS)[number];

/** JSON content shape stored on a `preview` artifact (live local dev server). */
export interface PreviewTarget {
  /** Local loopback port (1024..65535) of the dev server being previewed. */
  port: number;
  /** Optional initial URL path/query starting with `/` (defaults to `/`). */
  path?: string;
}

/** JSON content shape stored on a `file` artifact (workspace file preview). */
export interface FilePreviewTarget {
  /** Session-relative path inside `session.cwd`. */
  path: string;
  /** Optional resolved preview kind. */
  kind?: FilePreviewKind;
  /** Optional verified MIME type. */
  mime?: string;
}

/** Response from `GET /api/sessions/:id/file?meta=1` describing a workspace file preview. */
export interface FilePreviewMeta {
  path: string;
  name: string;
  kind: FilePreviewKind;
  mime: string;
  size: number;
  /** UTF-8 text payload returned for `html`, `svg`, `mermaid`, and `code` files (never served raw as HTML on Superspace's origin). */
  text?: string;
  truncated?: boolean;
}

/** A detected loopback TCP listener owned by the current user. */
export interface DetectedPort {
  port: number;
  pid: number;
  command: string;
  cwd?: string;
  sessionId?: string;
  sessionTitle?: string;
}

/** Live website preview proxy status returned by `GET /api/previews`. */
export interface PreviewStatus {
  enabled: boolean;
  /** Currently active loopback port routed through the separate-origin preview proxy. */
  activePort?: number;
  /** Monotonic activation generation for the active preview target (changes on every activate/deactivate). */
  activeGen?: number;
  /** Cryptographic per-activation reset token used by Tailnet previews to unlock `/__superspace_preview_activate`. */
  resetToken?: string;
  /** Separate-origin preview base URL matching how the client connected (local per-activation origin or tailnet). */
  origin?: string;
  /** When connected over Tailscale, whether the dedicated Tailscale Serve preview port is configured & listening. */
  tailnetConfigured?: boolean;
  /** One-time CLI command to configure Tailscale Serve preview port when not yet configured. */
  setupHint?: string;
  /** Loopback dev servers detected for the current user. */
  ports: DetectedPort[];
}

export const EDGE_RELATIONS = ['spawned', 'handoff', 'diff-of', 'evidence', 'related'] as const;
export type EdgeRelation = (typeof EDGE_RELATIONS)[number];

export interface Space {
  id: string;
  name: string;
  createdAt: number;
  updatedAt: number;
}

export const ARTIFACT_REVIEW_STATES = ['draft', 'review', 'approved', 'changes_requested', 'withdrawn'] as const;
export type ArtifactReviewState = (typeof ARTIFACT_REVIEW_STATES)[number];

export interface DecisionOption {
  id: string;
  label: string;
  description?: string;
  recommended?: boolean;
}

export interface DecisionPayload {
  question: string;
  reason?: string;
  options: DecisionOption[];
  /** Optional same-space comparison visual/surface/document artifact id shown alongside the decision. */
  artifactId?: string;
  /** Optional worker session ids affected by this decision. */
  sessionIds?: string[];
  selectedOptionId?: string;
  customNote?: string;
  resolvedAt?: number;
  resolvedBy?: string;
  withdrawnAt?: number;
  withdrawnReason?: string;
  withdrawnBy?: string;
}

export const VISUAL_ASPECT_RATIOS = ['1:1', '4:3', '16:9', '2:1'] as const;
export type VisualAspectRatio = (typeof VISUAL_ASPECT_RATIOS)[number];

export interface VisualLintWarning {
  code: 'external_script' | 'external_stylesheet' | 'external_url' | 'stripped_tag' | 'stripped_attr' | 'network_api' | 'size_large';
  message: string;
}

export const VISUAL_APPEARANCES = ['system', 'custom'] as const;
export type VisualAppearance = (typeof VISUAL_APPEARANCES)[number];

/**
 * Resolves the default visual styling mode from authored HTML when `appearance` is not explicitly set:
 * - Full documents (`<!doctype` / `<html`) default to `'custom'` (clean blank canvas, zero injected kit resets).
 * - HTML fragments default to `'system'` (Superspace's layered Quiet Obsidian / Nordic Daylight Design Kit).
 */
export function detectVisualAppearance(rawHtml: string | undefined): VisualAppearance {
  if (!rawHtml) return 'system';
  const trimmed = rawHtml.replace(/^\uFEFF/, '').trimStart();
  // Ignore leading HTML comments before checking for full-document markers.
  const withoutComments = trimmed.replace(/^(?:<!--[\s\S]*?-->\s*)+/, '');
  return /^<!doctype\b|^<html(?:\s|>|$)/i.test(withoutComments) ? 'custom' : 'system';
}

export interface Artifact {
  id: string;
  kind: ArtifactKind;
  title: string;
  /** Bound Superspace session id for live thread / decision / diff artifacts. */
  sessionId?: string;
  /** Structured content payload (markdown for `document`, HTML for sandboxed `visual`, JSON for `decision`/`preview`/`file`). */
  content?: string;
  /** When true on a `visual` artifact, runs inside an opaque-origin `<iframe sandbox="allow-scripts">` (never `allow-same-origin`, zero network). */
  interactive?: boolean;
  /** Visual styling mode for `visual` artifacts: `'system'` (Quiet Obsidian/Nordic kit) or `'custom'` (authored blank canvas). */
  appearance?: VisualAppearance;
  /** Optional declarative embed aspect ratio hint for visual/preview artifacts. */
  aspectRatio?: VisualAspectRatio;
  /** Optional advisory lint warnings emitted when sanitizing visual artifacts at publish time. */
  lintWarnings?: VisualLintWarning[];
  /** Optional review workflow state for reviewable `document`/plan and `decision` artifacts. */
  reviewState?: ArtifactReviewState;
  /** True when the artifact requests Oskar's explicit Proceed / Request changes feedback. */
  requestFeedback?: boolean;
  /** Last human feedback note when changes were requested. */
  reviewNote?: string;
  /** Persisted clientId of an undelivered review notification (for idempotent retry after reload). */
  reviewClientId?: string;
  /** True when a bound session's review notification has not yet been confirmed delivered. */
  reviewPendingDelivery?: boolean;
  revision: number;
  /** Latest stored snapshot revision available in `artifact_revisions` for 1-click Undo/restore, when one exists. */
  previousRevision?: number;
  createdAt: number;
  updatedAt: number;
}

export interface Placement {
  id: string;
  spaceId: string;
  artifactId: string;
  x: number;
  y: number;
  w: number;
  h: number;
  z: number;
  pinned?: boolean;
  collapsed?: boolean;
  updatedAt: number;
}

export interface SpaceEdge {
  id: string;
  spaceId: string;
  fromId: string;
  toId: string;
  relation: EdgeRelation;
}

export interface SpaceSnapshot {
  spaces: Space[];
  space: Space;
  artifacts: Artifact[];
  placements: Placement[];
  edges: SpaceEdge[];
  /** Total placements in this Space before page bounding (`placements.length <= totalPlacements`). */
  totalPlacements: number;
  /** True when additional lower-priority placements exist beyond this snapshot window. */
  truncated: boolean;
}

// ---- Milestone 7A: Host-Owned Mission Reliability Engine -------------------------------

export const MISSION_TASK_STATUSES = ['pending', 'in_progress', 'blocked', 'done', 'failed', 'canceled'] as const;
export type MissionTaskStatus = (typeof MISSION_TASK_STATUSES)[number];

/** One durable mission task in Superspace's SQLite workboard. */
export interface MissionTask {
  id: string;
  spaceId: string;
  title: string;
  description?: string;
  status: MissionTaskStatus;
  /** Session currently owning or executing this task. */
  ownerSession?: string;
  /** Session (or 'oskar') that created this task. */
  creatorSession?: string;
  /** Optional cohort id grouping parallel child sessions that settle together. */
  cohortId?: string;
  /** Task IDs that must reach 'done' before this task is unblocked. */
  dependsOn: string[];
  /** Optional linked Space artifact id (plan, visual, decision, preview, file). */
  outcomeArtifactId?: string;
  /** Short outcome or failure summary (max 500 chars). */
  outcomeNote?: string;
  createdAt: number;
  updatedAt: number;
}

export interface MissionCohortMember {
  childSession: string;
  settled: boolean;
  settledAt?: number;
  summary?: string;
}

export interface MissionCohort {
  cohortId: string;
  parentSession: string;
  createdAt: number;
  settledAt?: number;
  members: MissionCohortMember[];
}

export type MissionAlertKind = 'task_stalled' | 'child_waiting' | 'mail_blocked' | 'tool_loop';

/** Deterministic zero-token stall or loop alert surfaced by the host watchdog. */
export interface MissionAlert {
  id: string;
  kind: MissionAlertKind;
  sessionId?: string;
  taskId?: string;
  title: string;
  detail: string;
  since: number;
  /** Number of times this incident has been surfaced (capped at 3). */
  alertCount: number;
  dismissed?: boolean;
}

export interface MissionSnapshot {
  tasks: MissionTask[];
  cohorts: MissionCohort[];
  alerts: MissionAlert[];
}

// ---- Canonical Work Ledger (`work_items` / `work_links` / `work_operations`) -----------

export const WORK_STATUSES = ['pending', 'active', 'blocked', 'review', 'done', 'canceled'] as const;
export type WorkStatus = (typeof WORK_STATUSES)[number];

export const WORK_KINDS = ['task', 'milestone'] as const;
export type WorkKind = (typeof WORK_KINDS)[number];

export const WORK_LINK_KINDS = ['thread', 'worktree', 'goal', 'artifact', 'pr'] as const;
export type WorkLinkKind = (typeof WORK_LINK_KINDS)[number];

export const WORK_LINK_ROLES = ['builder', 'reviewer', 'proof', 'outcome', 'linked'] as const;
export type WorkLinkRole = (typeof WORK_LINK_ROLES)[number];

export const WORK_AGENT_ACTIONS = [
  'list',
  'get',
  'create_child',
  'claim',
  'report',
  'attach',
  'submit',
  'release',
] as const;
export type WorkAgentAction = (typeof WORK_AGENT_ACTIONS)[number];

export interface WorkLink {
  workId: string;
  kind: WorkLinkKind;
  target: string;
  role: WorkLinkRole;
  /** Optional git OID, diff digest, or artifact revision for freshness validation. */
  version?: string;
  createdBy: string;
  createdAt: number;
}

export interface WorkItem {
  id: string;
  spaceId: string;
  /** Structural kind: `'task'` (default) or top-level `'milestone'` container (max 2 levels: Milestone → Task). */
  kind?: WorkKind;
  projectKey?: string;
  parentId?: string;
  title: string;
  description?: string;
  status: WorkStatus;
  creatorSession?: string;
  delegateThread?: string;
  cohortId?: string;
  dependsOn: string[];
  outcomeNote?: string;
  blockedNote?: string;
  revision: number;
  shippedAt?: number;
  shippedBy?: string;
  archivedAt?: number;
  /** Durable pre-launch reservation attempt key (cleared on commit, failure, or startup orphan reap). */
  launchAttemptId?: string;
  reservedAt?: number;
  createdAt: number;
  updatedAt: number;
  /** Attached links (`thread`, `worktree`, `goal`, `artifact`, `pr`), when hydrated. */
  links?: WorkLink[];
}

export type WorkOperationStatus = 'pending' | 'completed' | 'failed';

export interface WorkOperation {
  actor: string;
  operationId: string;
  requestHash: string;
  workId: string;
  resultJson: string;
  status?: WorkOperationStatus;
  createdAt: number;
}

// ---- Milestone 7B: In-Thread Multi-Model Switching & Delta Handoffs --------------------

export type ThreadHandoffMode = 'initial' | 'full_brief' | 'delta_since_target_last_seen';

/** One provider/backend segment inside a unified logical thread timeline. */
export interface ProviderSegment {
  /** Monotonic 0-based order of segments within this logical thread. */
  seq: number;
  /** The logical thread root id (matches segment 0's sessionId). */
  threadId: string;
  /** Detached runner session id backing this segment. */
  sessionId: string;
  backend: BackendId;
  /** Optional Claude profile name when not main. */
  profile?: string;
  model?: string;
  effort?: Effort;
  handoffMode: ThreadHandoffMode;
  startedAt: number;
  /** Last time this segment was active or saw turns (used for delta_since_target_last_seen). */
  lastSeenAt: number;
  /** Number of turns/entries already seen by this segment at its last boundary. */
  lastSeenEntryCount?: number;
}

/** Full switching state for any session belonging to a multi-model logical thread. */
export interface ThreadSwitchState {
  threadId: string;
  activeSessionId: string;
  activeBackend: BackendId;
  activeProfile?: string;
  segments: ProviderSegment[];
}

export interface ThreadSwitchRequest {
  targetBackend: BackendId;
  profile?: string;
  model?: string;
  effort?: Effort;
  note?: string;
  /** Optional optimistic-lock guard: reject with 409 if the thread's active segment changed. */
  expectedActiveSessionId?: string;
  clientId: string;
}

export interface ThreadSwitchResult {
  ok: true;
  threadId: string;
  activeSessionId: string;
  handoffMode: ThreadHandoffMode;
  /** True when an earlier segment on the same backend+profile was resumed with a delta brief. */
  reusedSegment: boolean;
  /** Number of intermediate turns carried over in the delta/full brief. */
  carriedTurns: number;
  state: ThreadSwitchState;
}

// ---- Milestone 8A: Authenticated Interactive PTY Terminal ------------------------------

export interface TerminalInfo {
  id: string;
  /** Bound Superspace session id (exports SUPERSPACE_SESSION_ID in child shell). */
  sessionId?: string;
  cwd: string;
  shell: string;
  cols: number;
  rows: number;
  running: boolean;
  exitCode?: number | null;
  exitSignal?: string | null;
  createdAt: number;
  /** Latest monotonic output chunk sequence number in the ring buffer. */
  lastSeq: number;
}

export interface TerminalChunk {
  seq: number;
  /** UTF-8 terminal output chunk (may include ANSI escape codes). */
  data: string;
}

export type TerminalStreamEvent =
  | { type: 'snapshot'; info: TerminalInfo; chunks: TerminalChunk[]; truncated?: boolean }
  | { type: 'output'; chunk: TerminalChunk }
  | { type: 'exit'; code: number | null; signal: string | null };

/** JSON content shape stored on a `terminal` artifact. */
export interface TerminalTarget {
  terminalId?: string;
  sessionId?: string;
  cwd?: string;
}

// ---- Milestone 8B: Malleable Declarative Sandboxed Widgets -----------------------------

/** Closed allowlist of read-only host projections a sandboxed widget may declare. */
export const WIDGET_SCOPES = ['sessions', 'missions', 'quota', 'previews'] as const;
export type WidgetScope = (typeof WIDGET_SCOPES)[number];

/** Persisted declarative widget definition (runs strictly in opaque-origin SandboxFrame). */
export interface WidgetManifest {
  id: string;
  spaceId: string;
  name: string;
  description?: string;
  /** Read-only host data scopes this widget is allowed to receive via postMessage. */
  scopes: WidgetScope[];
  /** Self-contained HTML/CSS/JS source rendered inside opaque-origin SandboxFrame. */
  html: string;
  /** True when a previous revision is stored for 1-click rollback. */
  hasRollback: boolean;
  revision: number;
  /** Must be explicitly enabled by Oskar (agent-proposed widgets always start false). */
  enabled: boolean;
  creatorSession?: string;
  createdAt: number;
  updatedAt: number;
}

/** Sanitized read-only projection pushed into enabled widgets via `postMessage`. */
export interface WidgetProjection {
  sessions?: Array<{
    id: string;
    title: string;
    backend?: BackendId;
    status: SessionStatus;
    attention?: AttentionKind;
    projectName: string;
    lastActivity: number;
    glance?: string;
  }>;
  missions?: {
    tasks: Array<{
      id: string;
      title: string;
      status: MissionTaskStatus;
      ownerSession?: string;
      dependsOn: string[];
    }>;
    alertCount: number;
  };
  quota?: QuotaSnapshot;
  previews?: {
    enabled: boolean;
    activePort?: number;
    ports: Array<{ port: number; command: string; sessionTitle?: string }>;
  };
}

/** JSON content shape stored on a `widget` artifact linking to a WidgetManifest. */
export interface WidgetArtifactTarget {
  widgetId: string;
}

// ---- Milestone 12: Workspace-as-a-Live-Artifact (Declarative Agent-Mutatable Stage) ----

export const WORKSPACE_MODES = ['focus', 'split', 'grid', 'takeover'] as const;
export type WorkspaceMode = (typeof WORKSPACE_MODES)[number];

export const WORKSPACE_ENVIRONMENTS = ['twilight', 'obsidian', 'dawn', 'midnight'] as const;
export type WorkspaceEnvironment = (typeof WORKSPACE_ENVIRONMENTS)[number];

export const WORKSPACE_SLOT_KINDS = [
  'thread',
  'artifact',
  'changes',
  'terminal',
  'mission',
  'widget',
  'preview',
] as const;
export type WorkspaceSlotKind = (typeof WORKSPACE_SLOT_KINDS)[number];

/** One non-overlapping surface slot on the single-plane declarative Space stage. */
export interface WorkspaceSlot {
  /** Stable slot identifier within the Space spec (e.g., 'main', 'side', 'diff'). */
  id: string;
  kind: WorkspaceSlotKind;
  /** Optional plain-text heading override (<= 80 chars). */
  title?: string;
  /** Target session id (for thread, changes, terminal). */
  sessionId?: string;
  /** Target Space artifact id (for artifact, preview, widget, mission). */
  artifactId?: string;
  /** Target widget id (for widget). */
  widgetId?: string;
  /** Relative size weight (1..4). */
  weight?: number;
  /** When true, slot is protected from overflow parking or eviction by competing tools. */
  pinned?: boolean;
}

/** Versioned, host-validated declarative Space composition that Oskar or an agent can mutate live. */
export interface WorkspaceSpec {
  spaceId: string;
  /** Revision counter (0 = built-in default, >= 1 = customized/agent-mutated). */
  revision: number;
  /** Short label describing the active composition (e.g., "PR Review Cockpit"). */
  title?: string;
  mode: WorkspaceMode;
  environment: WorkspaceEnvironment;
  showRail: boolean;
  /** Ordered slots rendered on the single non-overlapping stage (max 4). */
  slots: WorkspaceSlot[];
  updatedBy: 'default' | 'human' | 'agent';
  updatedBySession?: string;
  /** Optional one-line rationale for the mutation. */
  note?: string;
  updatedAt: number;
}

export interface WorkspaceMutationPatch {
  title?: string | null;
  mode?: WorkspaceMode;
  environment?: WorkspaceEnvironment;
  showRail?: boolean;
  slots?: WorkspaceSlot[];
  note?: string | null;
}

export interface WorkspaceStateResponse {
  spec: WorkspaceSpec;
  canUndo: boolean;
  historyCount: number;
}

// ---- Autonomous Goal Contract & Native Cross-Model Council ----

export const GOAL_STATUSES = ['active', 'verifying', 'paused', 'needs_human', 'met', 'exhausted', 'stopped'] as const;
export type GoalStatus = (typeof GOAL_STATUSES)[number];

/** Opt-in blind cross-model verification choice (`undefined` = Off, `'auto'` = fluid cross-family with healthy quota). */
export type GoalVerifyChoice = BackendId | 'auto';

/** Host-executed shell verification check receipt bound to a specific working-tree diff digest. */
export interface GoalCheckRecord {
  command: string;
  exitCode: number | null;
  passed: boolean;
  timedOut: boolean;
  durationMs: number;
  diffDigest: string;
  outputTail: string;
  ranAt: number;
  /** True when macOS strict deny-default Seatbelt + proxy lock enforced this check; false on nested exit-71 degradation or failure. */
  strictSandboxEnforced?: boolean;
}

export interface GoalAuditRecord {
  id: string;
  goalId: string;
  round: number;
  auditorSessionId: string;
  backend: BackendId;
  status: 'running' | 'approved' | 'changes_required' | 'failed' | 'superseded';
  verdictExcerpt?: string;
  evidenceHeadOid?: string;
  evidenceDiffDigest?: string;
  createdAt: number;
  settledAt?: number;
}

export interface GoalRecord {
  id: string;
  sessionId: string;
  spaceId: string;
  /** Optional canonical Work Ledger item linked to this Goal (`goals.work_id`). */
  workId?: string;
  objective: string;
  verification: string;
  constraints: string;
  /** Optional human-authored shell verification command (max 500 chars; never settable by agent tools). */
  checkCommand?: string;
  status: GoalStatus;
  maxTurns: number;
  turnsUsed: number;
  maxWallMs: number;
  /** Optional cross-model auditor choice explicitly opted into by Oskar (undefined = Off, 'auto' = fluid cross-family). */
  verifyBackend?: GoalVerifyChoice;
  /** Concrete backend resolved for the latest/active audit when `verifyBackend === 'auto'`. */
  resolvedVerifyBackend?: BackendId;
  verifyProfile?: string;
  verifyRoundsUsed: number;
  maxVerifyRounds: number;
  activeAuditSessionId?: string;
  /** Latest host-run verification check receipt. */
  lastCheck?: GoalCheckRecord;
  /** Concise non-blocking quota pace warning surfaced when usage tone is orange/red or projected to run out before reset. */
  quotaPaceWarning?: string;
  stagnantTurns: number;
  revision: number;
  summary?: string;
  pauseReason?: string;
  createdBy: string;
  createdAt: number;
  updatedAt: number;
  completedAt?: number;
  audits: GoalAuditRecord[];
}

export interface CreateGoalRequest {
  objective: string;
  verification?: string;
  constraints?: string;
  /** Optional human-authored shell verification command (max 500 chars; never settable by agent tools). */
  checkCommand?: string;
  maxTurns?: number;
  maxWallMs?: number;
  /** Opt-in blind cross-model verification choice (default unset / Off, `'auto'`, or explicit BackendId). */
  verifyBackend?: GoalVerifyChoice;
  verifyProfile?: string;
  /** Optional canonical Work Ledger item id to attach this Goal to (auto-creates one if omitted). */
  workId?: string;
  clientId?: string;
}

/** Human-only live Goal patch (`PATCH /api/goals/:id`). */
export interface UpdateGoalRequest {
  verifyBackend?: GoalVerifyChoice | null;
  verifyProfile?: string | null;
  checkCommand?: string | null;
  addTurns?: number;
  expectedRevision?: number;
}

export interface CouncilMemberResult {
  sessionId: string;
  backend: BackendId;
  profile?: string;
  title: string;
  evidenceHeadOid?: string;
  evidenceDiffDigest?: string;
  evidencePacketDigest?: string;
  revisionMismatch?: boolean;
}

export interface CouncilLaunchResult {
  ok: true;
  sourceSessionId: string;
  auditors: CouncilMemberResult[];
  skipped?: Array<{ backend: BackendId; reason: string }>;
  evidenceHeadOid?: string;
  evidenceDiffDigest?: string;
  evidencePacketDigest?: string;
  evidenceTruncated?: boolean;
  revisionMismatch?: boolean;
}

export type OrchestrationEventKind =
  | 'spawn'
  | 'message'
  | 'cohort_settled'
  | 'audit_started'
  | 'audit_verdict'
  | 'goal_status'
  | 'needs_you'
  | 'stopped';

export type OrchestrationNodeRole = 'orchestrator' | 'worker' | 'auditor';

export type OrchestrationNodeStatus = 'working' | 'idle' | 'needs_you' | 'done' | 'error' | 'exited';

export interface OrchestrationNode {
  id: string;
  title: string;
  backend: BackendId;
  model?: string;
  role: OrchestrationNodeRole;
  parentId?: string;
  reviewOf?: string;
  status: OrchestrationNodeStatus;
  statusNote?: string;
  cohortId?: string;
  createdAt: number;
  lastActivity: number;
}

export interface OrchestrationEdge {
  from: string;
  to: string;
  kind: 'spawn' | 'message' | 'audit';
  count: number;
  lastAt: number;
}

export interface OrchestrationEvent {
  id: string;
  rootSessionId: string;
  at: number;
  kind: OrchestrationEventKind;
  fromSession?: string;
  toSession?: string;
  cohortId?: string;
  label: string;
  summary: string;
  stateHint?: OrchestrationNodeStatus;
}

export interface OrchestrationSnapshot {
  rootSessionId: string;
  nodes: OrchestrationNode[];
  edges: OrchestrationEdge[];
  events: OrchestrationEvent[];
  goal?: GoalRecord | null;
  activeCount: number;
  needsYouCount: number;
}

// ---- Adaptive Surface Flow Projection (Host-Derived, Disposable) -----------------------

export type FlowItemKind = 'approval' | 'plan' | 'question' | 'goal' | 'decision' | 'hold' | 'outcome';

export type FlowProofKind = 'diffs' | 'artifact' | 'swiftui' | 'simulator' | 'preview' | 'constellation';

export interface FlowProofRef {
  kind: FlowProofKind;
  label: string;
  sessionId: string;
  artifactId?: string;
  artifactKind?: ArtifactKind;
  port?: number;
}

/** One stable-ID actionable item or completed outcome projected into the Calm Adaptive Surface. */
export interface FlowItem {
  /** Stable identity (never list index) so withdrawals/advances never shift selection. */
  id: string;
  kind: FlowItemKind;
  sessionId: string;
  sessionTitle: string;
  projectName: string;
  backend?: BackendId;
  /** Source revision used for optimistic snooze / stale-click protection. */
  revision: string;
  title: string;
  /** Concise plain-text context or executive summary (strictly untrusted data, never elevates attention). */
  summary: string;
  createdAt: number;
  /** True when the item is a high-risk runtime approval (`defaultToNo`). */
  defaultToNo?: boolean;
  /** Set for runtime `PendingRequest` items (`approval` / `plan` / `question`). */
  requestId?: string;
  /** Structured sandbox egress scope metadata when `requestId` starts with `'sandbox:'`. */
  sandboxScope?: {
    heldId: string;
    host: string;
    port: number;
    protocol: string;
    projectKey?: string;
  };
  /** Concise non-blocking quota pace warning when `kind === 'goal'`. */
  quotaPaceWarning?: string;
  /** Set for structured `decision` artifacts. */
  artifactId?: string;
  /** Canonical Work Ledger item id when this FlowItem belongs to a tracked work item (single-owner dedupe). */
  workId?: string;
  /** Goal metadata (set when `kind === 'goal'`). */
  goalId?: string;
  goalRevision?: number;
  goalStatus?: GoalStatus;
  /** True ONLY when host `lastCheck?.passed === true` AND/OR blind auditor verdict is `'approved'`. */
  goalVerified?: boolean;
  goalCheckPassed?: boolean;
  goalCheckCommand?: string;
  /** Concise plain-text summary/tail of the latest host check output (max 280 chars). */
  goalCheckOutput?: string;
  goalAuditVerdict?: 'approved' | 'changes_required';
  goalAuditBackend?: BackendId;
  /** Concise Goal progress label (e.g. `"Turn 4/10 · verified"`). */
  goalProgress?: string;
  /** True when the Goal is paused, blocked, or exhausted and can be resumed or given more turns. */
  goalCanResume?: boolean;
  /** Optional linked live proof (diff, comparison artifact, SwiftUI preview, Simulator). */
  proof?: FlowProofRef;
  /** Non-nil when snoozed by Oskar until `snoozedUntil` (ms epoch). */
  snoozedUntil?: number;
}

export type FlowStreamState = 'needs_you' | 'working' | 'ready' | 'idle';

/** One logical workstream (root session + rolled-up workers/cohorts/goal) in Overview mode. */
export interface FlowStream {
  sessionId: string;
  title: string;
  projectName: string;
  backend?: BackendId;
  state: FlowStreamState;
  /** Concise single-line live glance or committed TurnBrief excerpt. */
  summary: string;
  /** Active tool or step whisper while working (ephemeral). */
  ephemeralStep?: string;
  workerCount: number;
  activeWorkers: number;
  needsYouCount: number;
  openDecisionCount: number;
  goalObjective?: string;
  goalProgress?: string;
  proof?: FlowProofRef;
  lastActivity: number;
  /** Root builder session's own last activity (excludes spawned auditor/worker activity). */
  sourceLastActivity?: number;
  /** Canonical Work Ledger item id when this stream is tracked in the Work Ledger. */
  workId?: string;
  /** True when this stream is a completed non-auditor workstream eligible for 1-click blind cross-model audit. */
  canBlindAudit?: boolean;
}

export type FlowWorkProofKind = 'uncommittedChanges' | 'commits' | 'pullRequest' | 'artifact' | 'preview';

/** Typed proof output projected onto a FlowWorkItem (derived strictly from host runtime + links). */
export interface FlowWorkProof {
  kind: FlowWorkProofKind;
  label: string;
  sessionId?: string;
  artifactId?: string;
  artifactKind?: ArtifactKind;
  port?: number;
  target?: string;
  version?: string;
}

/** Host-derived live state of a work item (never persisted on `work_items`). */
export type FlowWorkDerivedState =
  | 'needs_you'
  | 'working'
  | 'review'
  | 'blocked'
  | 'active'
  | 'pending'
  | 'done'
  | 'canceled';

/** Unfinished same-space dependency resolved by the host onto a `FlowWorkItem` (bounded, sanitized). */
export interface FlowWorkBlockingDependency {
  id: string;
  title: string;
  status: WorkStatus;
  /** True when the unmet dependency is archived (still blocks completion on host; non-navigable in UI). */
  archived?: boolean;
}

/** Single-owner Work Ledger projection enriched with live runtime truth, Goal verification, and typed proofs. */
export interface FlowWorkItem {
  id: string;
  spaceId: string;
  /** Structural kind: `'task'` (default) or top-level `'milestone'` container. */
  kind: WorkKind;
  projectKey?: string;
  projectName: string;
  parentId?: string;
  /** Parent milestone id when this task belongs to a `kind: 'milestone'` parent. */
  milestoneId?: string;
  /** Sanitized single-line parent milestone title for subtle context in `Now`. */
  milestoneTitle?: string;
  title: string;
  description?: string;
  /** Persisted canonical status on `work_items`. */
  status: WorkStatus;
  /** Host-derived live state (never persisted on `work_items`). */
  derivedState: FlowWorkDerivedState;
  /** Host-derived Goal verification badge (`isGoalVerified`); never persisted on `work_items`. */
  verified?: boolean;
  /** Host-derived stall flag (active item with idle/missing delegate past threshold); never persisted. */
  stale?: boolean;
  /** Host-derived snooze expiry from `FlowSnoozeStore`; never persisted on `work_items`. */
  snoozedUntil?: number;
  /** Host-derived monotonic snooze mutation version from `FlowSnoozeStore` (for cross-device Undo safety). */
  snoozeVersion?: number;
  /** Strictly host-owned runtime needs-you count for linked sessions (never from work item text). */
  needsYouCount: number;
  /** True when at least one linked session is actively working. */
  working: boolean;
  /** Short sanitized live step whisper (<= 72 chars) strictly while `working === true`; omitted when idle. */
  ephemeralStep?: string;
  /** Distinct backends actively running on linked/descendant working sessions; omitted when idle. */
  activeBackends?: BackendId[];
  /** Count of actively running linked/descendant worker sessions when > 1; omitted otherwise. */
  activeWorkerCount?: number;
  /** Host-derived agent-stuck flag (strictly distinct from human `needs_you`); never persisted. */
  stuck?: boolean;
  /** Crisp bounded host-derived reason (<= 72 chars, sanitized) when `stuck === true`. */
  stuckReason?: string;
  /**
   * True when a task is `stuck === true` solely because of `blockingDependencies` AND at least one
   * unfinished dependency is already actively working or actionable in `Now` (zero independent failure).
   */
  isDownstreamBlockedOnly?: boolean;
  /** Derived count of non-archived, non-canceled child tasks for milestones and parent items. */
  milestoneTotalCount?: number;
  /** Derived count of completed (`status === 'done'`) child tasks for milestones and parent items. */
  milestoneDoneCount?: number;
  /** Derived completion flag (`milestoneTotalCount >= 1 && milestoneDoneCount === milestoneTotalCount`). */
  milestoneCompleted?: boolean;
  /** Resolved unfinished same-space `dependsOn` items (max 3, sanitized single-line titles <= 80 chars). */
  blockingDependencies?: FlowWorkBlockingDependency[];
  sessionId?: string;
  delegateThread?: string;
  backend?: BackendId;
  goalId?: string;
  goalRevision?: number;
  goalStatus?: GoalStatus;
  goalCheckPassed?: boolean;
  goalCheckCommand?: string;
  goalCheckOutput?: string;
  goalAuditVerdict?: 'approved' | 'changes_required';
  goalAuditBackend?: BackendId;
  goalProgress?: string;
  goalCanResume?: boolean;
  hasUnlandedWorktree?: boolean;
  worktreePath?: string;
  proofs: FlowWorkProof[];
  proof?: FlowProofRef;
  dependsOn: string[];
  outcomeNote?: string;
  blockedNote?: string;
  revision: number;
  shippedAt?: number;
  shippedBy?: string;
  archivedAt?: number;
  createdAt: number;
  updatedAt: number;
  subItems: FlowWorkItem[];
  links: WorkLink[];
}

/** Casual active root session not linked to any Work Ledger item (eligible for 1-click Promote to Work). */
export interface FlowUnlinkedSession {
  sessionId: string;
  title: string;
  projectName: string;
  backend?: BackendId;
  status: SessionStatus;
  lastActivity: number;
  summary?: string;
}

export interface FlowSnoozeEntry {
  itemId: string;
  revision: string;
  snoozedUntil: number;
  createdAt: number;
  /** Monotonic per-item snooze mutation version (advances on every snooze & unsnooze for safe cross-device Undo). */
  snoozeVersion?: number;
}

export type FlowDigestHighlightKind = 'needs_you' | 'decision' | 'ready' | 'working';

export interface FlowDigestHighlight {
  id: string;
  kind: FlowDigestHighlightKind;
  sessionId: string;
  projectName: string;
  title: string;
  summary: string;
  /** Optional canonical Work Ledger item id when this highlight maps to a tracked work item. */
  workId?: string;
}

/** One bounded, strictly sanitized canonical Work item surfaced in the Living Catch-Up Brief. */
export interface FlowWorkBriefItem {
  /** 1-based ordinal in priority order (1..5) for calm review and read-only Ari voice navigation. */
  ordinal: number;
  workId: string;
  status: WorkStatus;
  derivedState: FlowWorkDerivedState;
  /** Plain single-line bounded label (max 110 chars; control/bidi/markdown chars stripped). */
  label: string;
  projectName: string;
  verified?: boolean;
  proofKind?: FlowWorkProofKind;
  hasUnlandedWorktree?: boolean;
  sessionId?: string;
}

export interface FlowDigest {
  readyCount: number;
  distinctProjects: string[];
  highlights: FlowDigestHighlight[];
  spokenBrief: string;
  /** Top-N (max 5) highest-signal canonical Work items in priority order (waiting/blocked -> verified review -> active/shipped). */
  workBriefItems?: FlowWorkBriefItem[];
  /** Canonical Work-grounded counts (derived strictly from non-snoozed `work_items` + host runtime state). */
  reviewWorkCount?: number;
  verifiedWorkCount?: number;
  blockedWorkCount?: number;
  needsYouWorkCount?: number;
  stuckWorkCount?: number;
  runningWorkCount?: number;
  /** Exact unlinked/unrepresented counts so mixed tracked + unlinked flows never mask outstanding work. */
  unlinkedReadyCount?: number;
  unlinkedNeedsYouCount?: number;
  unlinkedGoalsWaitingCount?: number;
}

export interface FlowSnapshot {
  generatedAt: number;
  /** Recommended top focus item (first unsnoozed actionable item, if any). */
  focus?: FlowItem;
  /** Ordered unsnoozed actionable items (approvals, plans, questions, holds, open decisions). */
  decisions: FlowItem[];
  /** Currently snoozed actionable items (resurface automatically when `snoozedUntil` passes or revision changes). */
  snoozed: FlowItem[];
  /** Active logical workstreams grouped for Linear-grade Overview clarity. */
  streams: FlowStream[];
  /** Recent completed outcomes / committed briefs ready for calm review. */
  outcomes: FlowItem[];
  /** Plain counts for quiet status text ("All clear — 3 agents working quietly"). */
  workingCount: number;
  needsYouCount: number;
  openDecisionCount: number;
  /** Unsnoozed Goal review items awaiting Oskar (blocked, exhausted, paused, or recently met). */
  goalsWaitingCount?: number;
  /** Canonical single-owner Work Ledger projection (top-level items with nested subItems, live state, and typed proofs). */
  workItems?: FlowWorkItem[];
  /** Casual active root sessions with no linked Work Ledger item (eligible for 1-click Promote to Work). */
  unlinkedActiveSessions?: FlowUnlinkedSession[];
  /** Count of active Work Ledger items currently running (for collapsed running band). */
  runningWorkCount?: number;
  /** Host-computed calm "Since You Were Away" catch-up digest (zero LLM calls, strictly sanitized). */
  digest?: FlowDigest;
}

// ---- Read-Only Local Host System Status (for Safe Parallel Orchestration) --------------

export interface SystemStatusSnapshot {
  capturedAt: number;
  cpuCount: number;
  loadAvg1m: number;
  loadPerCore: number;
  memoryTotalBytes: number;
  memoryFreeBytes: number;
  memoryPressure: 'nominal' | 'elevated' | 'high';
  diskFreeBytes?: number;
  activeSessions: number;
  workingSessions: number;
  activeWorktrees: number;
}

// ---- Embodied iOS Simulator AX Snapshot & Explicit Human Grants ------------------------

export interface SimSnapshotElement {
  /** Snapshot-bound short ref (e.g. `e1`, `e2`), valid only for the snapshotId it came from. */
  ref: string;
  role: string;
  label?: string;
  /** Redacted to `"[redacted]"` for `AXSecureTextField` or password fields. */
  value?: string;
  enabled: boolean;
  secure?: boolean;
  frame: { x: number; y: number; w: number; h: number };
}

export interface SimSnapshotResult {
  snapshotId: string;
  udid: string;
  deviceName?: string;
  capturedAt: number;
  widthPt: number;
  heightPt: number;
  elements: SimSnapshotElement[];
  truncated?: boolean;
}

export interface SimGrantRecord {
  id: string;
  sessionId: string;
  udid: string;
  deviceName?: string;
  grantedBy: 'human' | 'super_session';
  createdAt: number;
  expiresAt: number;
  revokedAt?: number;
}

// ---- Superspace Embodied Desktop (Time-Bounded Human Grants & Multimodal Control) ------

export const DESKTOP_POSTURES = ['guide', 'app', 'desktop'] as const;
export type DesktopPosture = (typeof DESKTOP_POSTURES)[number];

export const DESKTOP_CALLOUT_KINDS = ['ring', 'arrow', 'label', 'ghost_cursor'] as const;
export type DesktopCalloutKind = (typeof DESKTOP_CALLOUT_KINDS)[number];

export const DESKTOP_SCRIPTING_OPS = ['finder_selection', 'safari_current_tab', 'notes_list', 'calendar_today'] as const;
export type DesktopScriptingOp = (typeof DESKTOP_SCRIPTING_OPS)[number];

export const DESKTOP_MOUSE_BUTTONS = ['left', 'right', 'middle'] as const;
export type DesktopMouseButton = (typeof DESKTOP_MOUSE_BUTTONS)[number];

export const DESKTOP_KEY_MODIFIERS = ['cmd', 'shift', 'opt', 'ctrl'] as const;
export type DesktopKeyModifier = (typeof DESKTOP_KEY_MODIFIERS)[number];

export const DESKTOP_ALLOWED_KEYS = [
  'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm',
  'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z',
  '0', '1', '2', '3', '4', '5', '6', '7', '8', '9',
  'return', 'enter', 'tab', 'space', 'escape', 'backspace', 'delete', 'forwarddelete',
  'up', 'down', 'left', 'right', 'home', 'end', 'pageup', 'pagedown',
  'f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8', 'f9', 'f10', 'f11', 'f12',
  '-', '=', '[', ']', '\\', ';', "'", ',', '.', '/', '`',
  'cmd', 'shift', 'opt', 'ctrl',
] as const;
export type DesktopAllowedKey = (typeof DESKTOP_ALLOWED_KEYS)[number];

export interface DesktopControlSettings {
  allowDesktopMode: boolean;
  mlxPointerEnabled: boolean;
  mlxPointerURL?: string;
}

export type DesktopPointSource = 'mlx_pointer' | 'vision_ocr' | 'ax_fallback';

export interface DesktopPointResult {
  ok: boolean;
  grantId?: string;
  deviceId?: string;
  readOnly?: boolean;
  frameId: string;
  x: number;
  y: number;
  confidence: number;
  source: DesktopPointSource;
  matchedText?: string;
  label?: string;
  verifiedWithinPt?: boolean;
  matchedRef?: number;
  distancePt?: number;
}

export interface DesktopPeekResult {
  ok: boolean;
  frameId: string;
  mimeType: 'image/jpeg' | 'image/png' | 'image/webp';
  bytes: number;
  width?: number;
  height?: number;
}

export interface DesktopRemoteRpcEnvelope {
  op: 'req' | 'event';
  reqId?: string;
  method?: 'list_targets' | 'observe' | 'act' | 'point' | 'peek';
  params?: unknown;
  event?: 'release_all';
  reason?: string;
}

export interface PhysicalPointerLeaseRecord {
  deviceId: string;
  sessionId: string;
  grantId: string;
  acquiredAt: number;
  expiresAt: number;
}

export interface DesktopDeicticContext {
  inkRevision?: number;
  pointerX?: number;
  pointerY?: number;
  elementSummary?: string;
}

export type DesktopScriptingPrimitive = string | number | boolean | null;
export type DesktopScriptingRecord = Record<string, DesktopScriptingPrimitive>;
export type DesktopScriptingOutput =
  | string
  | DesktopScriptingPrimitive[]
  | DesktopScriptingRecord[]
  | Record<string, DesktopScriptingPrimitive | DesktopScriptingPrimitive[] | DesktopScriptingRecord[]>;

export type DesktopStoryboardKind = 'observation' | 'workspace_edit' | 'external_action';
export type DesktopReversibility = 'none' | 'git_checkpoint' | 'irreversible_external';
export type DesktopStoryboardClassification = 'observation' | 'non_destructive' | 'irreversible_external';

export interface DesktopStoryboardEntry {
  id: string;
  sessionId: string;
  grantId: string;
  at: number;
  kind: DesktopStoryboardKind;
  reversibility: DesktopReversibility;
  classification?: DesktopStoryboardClassification;
  appName: string;
  bundleId?: string;
  posture?: DesktopPosture;
  actionType?: string;
  operation?: string;
  executedCount?: number;
  elementCount?: number;
  hasScreenshot?: boolean;
  imageBytes?: number;
  summary: string;
  frameId?: string;
  axDiffSummary?: string;
  checkpointTurn?: number;
  ok: boolean;
}

export interface DesktopGrantRecord {
  id: string;
  sessionId: string;
  deviceId: string;
  posture: DesktopPosture;
  appName: string;
  bundleId?: string;
  pid?: number;
  windowId?: number;
  allowFocusEscalation?: boolean;
  /** Human-only opt-in allowing direct depth-1 child worker sessions to inherit this App/Guide grant (NEVER Desktop). */
  delegatable?: boolean;
  /** Present on projected child views of an inherited parent grant (never stored as a separate mutable copy). */
  delegatedFromSessionId?: string;
  grantedBy: 'human' | 'super_session';
  createdAt: number;
  expiresAt: number;
  revokedAt?: number;
}
export type DesktopGrant = DesktopGrantRecord;

export interface DesktopTargetInfo {
  deviceId: string;
  appName: string;
  bundleId?: string;
  pid: number;
  windowId?: number;
  windowTitle?: string;
  isLiveRunnerChild?: boolean;
}

export interface DesktopElementRef {
  n: number;
  role: string;
  name: string;
  x: number;
  y: number;
  w: number;
  h: number;
  enabled?: boolean;
  focused?: boolean;
}

export const MIN_DESKTOP_COORD_PT = -32768;
export const MAX_DESKTOP_COORD_PT = 32768;
export const MIN_DESKTOP_CROP_DIM_PT = 16;
export const MAX_DESKTOP_CROP_DIM_PT = 4096;
export const MAX_DESKTOP_DISPLAY_ID = 0xffffffff;

export interface DesktopRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface DesktopFrameFence {
  frameId: string;
  displayTimeMs: number;
  deviceId: string;
  pid: number;
  windowId?: number;
  axRevision: number;
  inkRevision?: number;
  scaleFactor: number;
}

export type DesktopGuideActionSpec =
  | {
      type: 'callout';
      kind: DesktopCalloutKind;
      x: number;
      y: number;
      w?: number;
      h?: number;
      label?: string;
      summary: string;
    }
  | {
      type: 'wait';
      ms: number;
      summary: string;
    };

export type DesktopAppActionSpec =
  | {
      type: 'el_press';
      ref: number;
      summary: string;
    }
  | {
      type: 'el_type';
      ref: number;
      text: string;
      summary: string;
    }
  | {
      type: 'el_focus';
      ref: number;
      summary: string;
    }
  | {
      type: 'scroll';
      dx: number;
      dy: number;
      x?: number;
      y?: number;
      summary: string;
    }
  | {
      type: 'wait_for_change';
      timeoutMs?: number;
      summary: string;
    }
  | {
      type: 'assert_text';
      ref?: number;
      contains: string;
      summary: string;
    }
  | {
      type: 'scripting';
      op: DesktopScriptingOp;
      summary: string;
    }
  | {
      type: 'request_focus_escalation';
      action: 'click' | 'type';
      ref?: number;
      x?: number;
      y?: number;
      text?: string;
      summary: string;
    };

export type DesktopRawActionSpec =
  | {
      type: 'move';
      x: number;
      y: number;
      paced?: boolean;
      summary: string;
    }
  | {
      type: 'click';
      x: number;
      y: number;
      button?: DesktopMouseButton;
      modifiers?: DesktopKeyModifier[];
      paced?: boolean;
      summary: string;
    }
  | {
      type: 'double';
      x: number;
      y: number;
      modifiers?: DesktopKeyModifier[];
      paced?: boolean;
      summary: string;
    }
  | {
      type: 'drag';
      fromX: number;
      fromY: number;
      toX: number;
      toY: number;
      durationMs?: number;
      summary: string;
    }
  | {
      type: 'type';
      text: string;
      paced?: boolean;
      summary: string;
    }
  | {
      type: 'press';
      key: DesktopAllowedKey;
      modifiers?: DesktopKeyModifier[];
      summary: string;
    }
  | {
      type: 'hold';
      key?: DesktopAllowedKey;
      button?: DesktopMouseButton;
      x?: number;
      y?: number;
      summary: string;
    }
  | {
      type: 'release';
      key?: DesktopAllowedKey;
      button?: DesktopMouseButton;
      releaseAll?: boolean;
      summary: string;
    }
  | {
      type: 'confirm';
      prompt: string;
      summary: string;
    };

export type DesktopActionSpec = DesktopGuideActionSpec | DesktopAppActionSpec | DesktopRawActionSpec;

export interface DesktopBridgeCapabilities {
  screenRecording: boolean;
  accessibility: boolean;
  inputMonitoring: boolean;
}

export interface DesktopConnectedClientInfo {
  deviceId: string;
  label?: string;
  deviceName?: string;
  connectedAt: number;
  capabilities: DesktopBridgeCapabilities;
  transport?: 'unix' | 'remote';
}

// ---- Structured Second-Opinion Review Findings & Revision-Bound Fix Selected -----------

export const REVIEW_FINDING_PRIORITIES = [0, 1, 2, 3] as const;
export type ReviewFindingPriority = (typeof REVIEW_FINDING_PRIORITIES)[number];

export const REVIEW_FINDING_CATEGORIES = ['bug', 'test-gap', 'improvement'] as const;
export type ReviewFindingCategory = (typeof REVIEW_FINDING_CATEGORIES)[number];

export const REVIEW_FINDING_TAGS = [
  'security',
  'privacy',
  'data-loss',
  'crash',
  'performance',
  'accessibility',
] as const;
export type ReviewFindingTag = (typeof REVIEW_FINDING_TAGS)[number];

export const REVIEW_FINDING_STATES = ['open', 'sent', 'addressed', 'dismissed'] as const;
export type ReviewFindingState = (typeof REVIEW_FINDING_STATES)[number];

export interface ReviewFindingAnchor {
  path: string;
  startLine: number;
  endLine: number;
  lineHash?: string;
  revisionDigest?: string;
}

export interface ReviewFindingVote {
  backend: string;
  verdict: 'agree' | 'disagree';
  note?: string;
}

export interface ReviewFinding {
  id: string;
  reviewId: string;
  sourceSessionId: string;
  title: string;
  body: string;
  priority: ReviewFindingPriority;
  category?: ReviewFindingCategory;
  tags: ReviewFindingTag[];
  confidence: number;
  anchor?: ReviewFindingAnchor;
  outdated: boolean;
  excerpt?: string;
  suggestion?: string;
  raisedBy: string[];
  votes: ReviewFindingVote[];
  state: ReviewFindingState;
  /** All persisted finding IDs folded into this finding when merged across a Council cohort. */
  mergedIds?: string[];
  /** All distinct auditor review IDs contributing to this finding (for cohort staleness checks). */
  reviewIds?: string[];
  createdAt: number;
  updatedAt: number;
}

export interface ForwardSelectedFindingsResult {
  ok: true;
  targetId: string;
  findingIds: string[];
  sentCount: number;
  omittedIds?: string[];
  stale?: boolean;
}

// ---- Scheduled Autonomous Routines (Host RoutineScheduler + Quiet ADHD Surfacing) ------

export const ROUTINE_SCHEDULE_KINDS = ['daily', 'weekdays', 'weekly', 'interval', 'cron'] as const;
export type RoutineScheduleKind = (typeof ROUTINE_SCHEDULE_KINDS)[number];

/** Parsed schedule specification (`days` uses JS `Date.prototype.getDay()` 0=Sun..6=Sat). */
export interface RoutineScheduleSpec {
  kind: RoutineScheduleKind;
  hour?: number;
  minute?: number;
  days?: number[];
  intervalMinutes?: number;
  cron?: string;
  label: string;
}

export const ROUTINE_SESSION_MODES = ['fresh_worktree', 'rolling_session'] as const;
export type RoutineSessionMode = (typeof ROUTINE_SESSION_MODES)[number];

export const ROUTINE_RUN_TRIGGERS = ['schedule', 'manual', 'catchup'] as const;
export type RoutineRunTrigger = (typeof ROUTINE_RUN_TRIGGERS)[number];

export const ROUTINE_RUN_STATUSES = [
  'running',
  'completed_quiet',
  'surfaced',
  'needs_human',
  'failed',
  'deferred_quota',
  'skipped_overlap',
  'cancelled',
] as const;
export type RoutineRunStatus = (typeof ROUTINE_RUN_STATUSES)[number];

export interface RoutineRecord {
  id: string;
  spaceId: string;
  title: string;
  prompt: string;
  cwd: string;
  projectKey?: string;
  backend: BackendId;
  profile?: string;
  model?: string;
  sessionMode: RoutineSessionMode;
  scheduleText: string;
  scheduleSpec: RoutineScheduleSpec;
  timezone: string;
  enabled: boolean;
  draftedBy?: string;
  skipWhenQuotaTight: boolean;
  checkCommand?: string;
  maxTurns: number;
  maxWallMs: number;
  rollingSessionId?: string;
  nextRunAt?: number;
  lastRunAt?: number;
  lastRunId?: string;
  lastRunStatus?: RoutineRunStatus;
  lastSummary?: string;
  revision: number;
  createdAt: number;
  updatedAt: number;
  archivedAt?: number;
}

export interface RoutineRunRecord {
  id: string;
  routineId: string;
  trigger: RoutineRunTrigger;
  status: RoutineRunStatus;
  startedAt: number;
  finishedAt?: number;
  sessionId?: string;
  goalId?: string;
  workId?: string;
  worktreePath?: string;
  summary?: string;
  reason?: string;
  hasChanges?: boolean;
  surfacedToNow?: boolean;
}

export interface CreateRoutineRequest {
  spaceId?: string;
  title?: string;
  prompt: string;
  cwd: string;
  projectKey?: string;
  backend?: BackendId;
  profile?: string;
  model?: string;
  sessionMode?: RoutineSessionMode;
  scheduleText: string;
  timezone?: string;
  enabled?: boolean;
  skipWhenQuotaTight?: boolean;
  checkCommand?: string;
  maxTurns?: number;
  maxWallMs?: number;
}

export interface UpdateRoutineRequest {
  title?: string;
  prompt?: string;
  cwd?: string;
  projectKey?: string | null;
  backend?: BackendId;
  profile?: string | null;
  model?: string | null;
  sessionMode?: RoutineSessionMode;
  scheduleText?: string;
  timezone?: string;
  enabled?: boolean;
  skipWhenQuotaTight?: boolean;
  checkCommand?: string | null;
  maxTurns?: number;
  maxWallMs?: number;
  rollingSessionId?: string | null;
  expectedRevision?: number;
}

export type ParseRoutineScheduleResult =
  | { ok: true; scheduleText: string; scheduleSpec: RoutineScheduleSpec; nextRunAt: number }
  | { ok: false; error: string };

// ---- Inline Cross-Model @Mentions (Host MentionCoordinator + Sticky Sidekicks) ---------

export const INLINE_MENTION_STATUSES = ['running', 'completed', 'failed', 'dismissed'] as const;
export type InlineMentionStatus = (typeof INLINE_MENTION_STATUSES)[number];

export interface InlineMentionRecord {
  id: string;
  parentSessionId: string;
  childSessionId: string;
  handle: string;
  backend: BackendId;
  profile?: string;
  model?: string;
  prompt: string;
  rawInput: string;
  replyToExcerpt?: string;
  status: InlineMentionStatus;
  replyText?: string;
  error?: string;
  reusedSession?: boolean;
  forwardedAt?: number;
  createdAt: number;
  updatedAt: number;
  finishedAt?: number;
  dismissedAt?: number;
}
