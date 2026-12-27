// Superspace host: shows and drives Superspace's own sessions, the ones it starts and the
// conversations Oskar imports one at a time as forked copies, through the unmodified `claude`
// on the claude.ai login. Binds to 127.0.0.1 only. It never writes to sessions it didn't
// start and never calls the Claude API.

import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { connect } from 'node:net';
import { execFileSync, spawn } from 'node:child_process';
import { createReadStream, existsSync, lstatSync, realpathSync, statSync, watch } from 'node:fs';
import { homedir, tmpdir, userInfo } from 'node:os';
import { chmod, mkdir, readdir, readFile, rm } from 'node:fs/promises';
import { extname, isAbsolute, join, normalize, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createHash, createHmac, randomUUID } from 'node:crypto';
import { BACKENDS, EFFORTS, MISSION_TASK_STATUSES, PERMISSION_MODES, permissionModeRank, PRIMARY_PERMISSION_MODES, sanitizeModelId, WIDGET_SCOPES, WORK_KINDS, WORK_STATUSES, type Answer, type BackendId, type BackendOption, type ConversationEvent, type CouncilLaunchResult, type CouncilMemberResult, type CreateGoalRequest, type Entry, type GoalVerifyChoice, type LiveState, type MissionTaskStatus, type ModelOption, type Page, type PendingRequest, type PermissionMode, type PrimaryPermissionMode, type ProviderQuota, type SessionSettings, type SessionSummary, type StartOptions, type TerminalStreamEvent, type UpdateGoalRequest, type WidgetScope, type WorkItem, type WorkKind, type WorkStatus } from '../shared/types.ts';
import { GoalEngine, runHostGoalCheckCommand } from './goals.ts';
import { dispatchRoutinesHttp, RoutineScheduler } from './routines.ts';
import { isHeldDecisionScope, parseApprovalPayload, parseSandboxRequestId, SandboxHost } from './sandboxHost.ts';
import { deriveFlow, FlowSnoozeStore } from './flow.ts';
import { normalizeProfile } from '../shared/profiles.ts';
import { Driver, DriveError, type DrivenMeta } from './driver.ts';
import { authoritativePermissionMode, HandoffCoordinator, safeSlice } from './handoff.ts';
import { Messaging } from './messaging.ts';
import { ClientDeviceRegistry } from './clientDevices.ts';
import { MissionEngine } from './missions.ts';
import {
  backfillWorkProjectKeys,
  DEFAULT_WORK_AUTO_ARCHIVE_MS,
  isLinkedGitWorktreeSync,
  resolveProjectKey,
  resolveWorktreeRootSync,
} from './work.ts';
import { OrchestrationStore, buildOrchestrationSnapshot, resolveRootSessionId } from './orchestration.ts';
import { listSimulators, performSimulatorAction, readSwiftUIPreviewSource, scanSwiftUIPreviews, shutdownSimulator } from './swiftui.ts';
import { SwiftUIHostPreviewManager, type SwiftUIHostInputEvent } from './swiftuiHost.ts';
import {
  SimAgentController,
  SimGrantStore,
  SimHostError,
  SimulatorLifecycleTracker,
  SimulatorStreamManager,
  type SimulatorStreamInputEvent,
} from './simHost.ts';
import { SANDBOX_PERMISSIONS_POLICY } from '../shared/visualSandbox.ts';
import { computeChangesDiffDigest, digestReviewReply, ReviewCoordinator } from './review.ts';
import { dispatchMentionsHttp, MentionCoordinator } from './mentions.ts';
import { countFindingDisagreements } from './reviewFindings.ts';
import { TerminalManager } from './terminal.ts';
import { ThreadSwitchService } from './threadSwitch.ts';
import { BUILTIN_WIDGET_TEMPLATES, WidgetRegistry, buildWidgetProjection } from './widgets.ts';
import { WORKSPACE_PRESETS, WorkspaceStore } from './workspace.ts';
import { DEFAULT_SPACE_ID, Spaces } from './spaces.ts';
import { attachmentsOf } from './attachments.ts';
import { findFiles } from './files.ts';
import { discoverLocalCommands, mergeCommands } from './commands.ts';
import { GoalPushNotifier, PushManager } from './push.ts';
import { PairingManager } from './pairing.ts';
import { getTranscribeStatus, MAX_AUDIO_BYTES, TranscribeError, transcribeAudio } from './transcribe.ts';
import { TtsBridge, TtsError } from './tts.ts';
import { BriefStore } from './briefs.ts';
import { Archive } from './archive.ts';
import {
  DesktopAgentController,
  DesktopApprovalCropCache,
  DesktopBridgeServer,
  MAX_EPHEMERAL_CROP_BYTES,
} from './desktopBridge.ts';
import { DESKTOP_DEVICE_ID_RE, DesktopControlError, DesktopGrantStore } from './desktopGrants.ts';
import { validateLoopbackPointerURL } from './desktopPointer.ts';
import { listDelta } from './listDelta.ts';
import { Db, MigrationError, clearStopped, recordStopped } from './db.ts';
import { changesIn } from './changes.ts';
import { branchDiffIn, finishFastForward, finishPreviewIn, resolveMainCheckout } from './branch.ts';
import { CheckpointError, checkpointDiff, commitChanges, listCheckpoints, restoreCheckpoint } from './checkpoints.ts';
import { CheckoutBusyError, withCheckoutReservation, withCheckoutReservations } from './checkoutLock.ts';
import { FilePreviewError, readFilePreviewMeta, streamFilePreview } from './filePreview.ts';
import { findRepo, readHead } from './isolatedGit.ts';
import { DEFAULT_TAILNET_PREVIEW_PORT, PreviewProxy } from './preview.ts';
import {
  collectOpenWorktreePaths,
  listWorktrees,
  removeWorktree,
  resolveRollbackWorktreeTarget,
  WorktreeError,
  worktreePortEnvForSession,
} from './worktrees.ts';
import { codexVersion } from './codex.ts';
import { agyVersion, readAgyUsage } from './acp.ts';
import { deriveAttention, deriveGlance } from './attention.ts';
import { QuotaTracker, expireStaleQuota, sqliteQuotaStore, withQuotaFreshness } from './quota.ts';
import { codexItemsPath, CodexTranscript, readCodexSummary } from './codexEntries.ts';
import { IMAGE_KEY, imageFrom } from './images.ts';
import { logTo } from './log.ts';
import { installSecret, matches } from './secret.ts';
import { RUNNER_PROTOCOL } from './runner.ts';
import { errorCode, oplog, oplogThrottled } from './oplog.ts';
import { claudeVersion, diskSpace, loginProblem, LOW_DISK_BYTES } from './health.ts';
import { lockStateDir, REAL_STATE_DIR, stateDirFor } from './stateDir.ts';
import { slugOf } from './paths.ts';
import { claudeDir, inGitRepo, SESSION_ID } from './paths.ts';
import { projectOf, TranscriptIndex } from './sessions.ts';
import { Conversations } from './conversations.ts';
import { backendSupportsNamedProfiles, CodexProfileAuth, createProfile, listProfiles, loginCommand, MAIN, openLogin, profileConfigFile, profileNamed, PROFILE_NAME, ProfileAuth, type Profile } from './profiles.ts';
import { liveness } from './registry.ts';
import { forwardedClient, Tailnet, type Device } from './tailnet.ts';
import { Transcript } from './transcript.ts';

const HOST = '127.0.0.1';
const PORT = Number(process.env.PORT) || 4317;
const DEV = process.argv.includes('--dev');
const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const ALLOWED_HOSTS = new Set([`127.0.0.1:${PORT}`, `localhost:${PORT}`]);

/**
 * Prepends lightweight voice-native conversational framing (and optional interruption truncation
 * excerpt, matching Realtime `conversation.item.truncate`) when a turn originates from dedicated
 * Voice Mode. Clients strip `<superspace-voice-context>...</superspace-voice-context>` on display.
 */
function formatVoiceModeTurnText(
  rawText: string,
  voiceMode: boolean,
  interruptedAfterSpoken?: unknown,
): string {
  if (!voiceMode || !rawText.trim()) return rawText;
  const rawExcerpt = typeof interruptedAfterSpoken === 'string' ? interruptedAfterSpoken : '';
  const cleanExcerpt = rawExcerpt
    .replace(/[\r\n<>]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 180);
  const interruptNote = cleanExcerpt
    ? ` The user interrupted your previous spoken reply right after: "${cleanExcerpt}" — continue naturally from what they actually heard.`
    : '';
  return `<superspace-voice-context>Live Voice Mode: reply naturally in concise, conversational spoken English (2-4 crisp sentences; avoid reading markdown bullets, tables, code blocks, or raw file paths aloud — put code, tables, or UI into artifacts/previews instead). When delegating parallel work or a cross-model council, spawn workers immediately, briefly narrate who is working on what in one sentence, and speak the synthesized verdict once they finish.${interruptNote}</superspace-voice-context>\n${rawText}`;
}

/** Running as the background service (tools/service.ts sets this). */
const SERVICE = process.env.SUPERSPACE_SERVICE === '1';
// As a service, the host keeps its own rotating log (tools/service.ts sets the path).
if (process.env.SUPERSPACE_LOG_FILE) logTo(process.env.SUPERSPACE_LOG_FILE);
// Only the service uses the real state folder unless told otherwise; one host per folder.
const STATE_DIR = stateDirFor(process.env, PORT);
try {
  const release = lockStateDir(STATE_DIR);
  process.on('exit', release);
  // Signals end the host through process.exit, so the lock is released (runners keep going).
  // The exit code still says "ended by a signal" (128 + its number), so launchd restarts the
  // service after a stray kill, as it did before.
  for (const [signal, n] of [['SIGTERM', 15], ['SIGINT', 2], ['SIGHUP', 1]] as const) process.on(signal, () => process.exit(128 + n));
} catch (err) {
  console.error(`${(err as Error).message}. Use another PORT, or SUPERSPACE_STATE_DIR for another folder.`);
  process.exit(1);
}
// Superspace's own database, in its state folder (after the lock: one host per folder).
const db = (() => {
  try {
    const opened = Db.in(STATE_DIR);
    clearStopped(STATE_DIR);
    return opened;
  } catch (err) {
    if (!(err instanceof MigrationError)) throw err;
    // Superspace's own data couldn't be updated: stop, say why (in the log and for
    // `service.ts status`), and exit cleanly so the service isn't restarted into the same failure.
    const reason = `${err.message}. That step was undone; earlier steps stay. Superspace stays stopped until this is fixed (see docs/TESTING.md).`;
    console.error(reason);
    try {
      recordStopped(STATE_DIR, reason);
    } catch {
      // The log has it; exiting cleanly matters more than the note.
    }
    process.exit(0);
  }
})();
// What Superspace's own sessions' transcripts say (kept in its database), and the
// conversations Oskar may import (read only while he picks one).
const own = new TranscriptIndex(db);
const conversations = new Conversations();
const archive = new Archive(db, STATE_DIR);
const spaces = new Spaces(db);
const SECRET = installSecret(STATE_DIR);
const COMMIT = (() => {
  try {
    return execFileSync('git', ['rev-parse', 'HEAD'], { cwd: ROOT, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  } catch {
    return undefined;
  }
})();
const CLAUDE_BIN = process.env.SUPERSPACE_CLAUDE_BIN || 'claude';
const CODEX_BIN = process.env.SUPERSPACE_CODEX_BIN || 'codex';
const AGY_BIN = process.env.SUPERSPACE_AGY_BIN || 'agy';
const profileAuth = new ProfileAuth(CLAUDE_BIN);
const codexProfileAuth = new CodexProfileAuth(CODEX_BIN);
function codexAuthStatus(fresh = false, profile?: Profile): Promise<{ ok: boolean; reason?: string }> {
  return codexProfileAuth.status(profile, fresh);
}
const quotaTracker = new QuotaTracker({ store: sqliteQuotaStore(db) });
function observeSessionQuota(meta: DrivenMeta | undefined, quota: ProviderQuota | undefined): void {
  if (!quota) return;
  const profile = normalizeProfile(quota.backend, meta?.profile ?? quota.profile);
  const clean: ProviderQuota = profile ? { ...quota, profile } : { ...quota };
  if (!profile) delete clean.profile;
  quotaTracker.observe(clean);
}
let agyUsageCompleted: { at: number; res: Awaited<ReturnType<typeof readAgyUsage>> } | undefined;
let agyUsageInFlight: Promise<Awaited<ReturnType<typeof readAgyUsage>>> | undefined;
function readAgyUsageCached(fresh = false, ttlMs = 60_000): Promise<Awaited<ReturnType<typeof readAgyUsage>>> {
  // Always coalesce an already-running CLI read; `fresh` only bypasses completed cached results.
  if (agyUsageInFlight) return agyUsageInFlight;
  if (!fresh && agyUsageCompleted && Date.now() - agyUsageCompleted.at < ttlMs) {
    return Promise.resolve(agyUsageCompleted.res);
  }
  const run = readAgyUsage(AGY_BIN)
    .then((res) => {
      agyUsageCompleted = { at: Date.now(), res };
      if (res.quota) quotaTracker.observe(res.quota);
      return res;
    })
    .finally(() => {
      if (agyUsageInFlight === run) agyUsageInFlight = undefined;
    });
  agyUsageInFlight = run;
  return run;
}
function agyAuthStatus(fresh = false): Promise<{ ok: boolean; reason?: string }> {
  return readAgyUsageCached(fresh, 30_000).then((res) => res.auth);
}
// Every start asks again whether its profile is logged in; the options page may use a recent answer.
// Sessions may not read or change any Superspace host's state (keys, the service's code, runner
// keys), the Serve socket folder, or the service's launch agent.
const serveSocket = process.env.SUPERSPACE_SERVE_SOCKET;
const GUARDED = [
  ...new Set([
    STATE_DIR,
    REAL_STATE_DIR,
    join(homedir(), 'Library', 'Application Support', 'Superspace Dev'),
    join(homedir(), '.superspace'),
    // A moved socket's own folder too, but never a shared one (a socket in /tmp, or a relative path).
    ...(serveSocket && serveSocket !== 'off' && isAbsolute(serveSocket) && !['/', '/tmp', '/private/tmp', tmpdir(), homedir()].includes(dirname(serveSocket)) ? [dirname(serveSocket)] : []),
  ]),
].map((p) => (existsSync(p) ? realpathSync(p) : p));
const GUARDED_FILES = [join(homedir(), 'Library', 'LaunchAgents', 'dev.superspace.host.plist'), ...(process.env.SUPERSPACE_SERVICE_LABEL ? [join(homedir(), 'Library', 'LaunchAgents', `${process.env.SUPERSPACE_SERVICE_LABEL}.plist`)] : [])];
const push = new PushManager(STATE_DIR);
const pairing = new PairingManager();
const driver = new Driver({
  stateDir: STATE_DIR,
  claudeBin: CLAUDE_BIN,
  codexBin: CODEX_BIN,
  agyBin: AGY_BIN,
  checkFork: checkCanCopy,
  auth: (p) => profileAuth.status(p ?? profileNamed(MAIN)!, true),
  codexAuth: (p) => codexAuthStatus(true, p),
  agyAuth: () => agyAuthStatus(true),
  findTranscript: (id) => conversations.locate(id),
  guarded: GUARDED,
  guardedFiles: GUARDED_FILES,
});
// Coalesced Adaptive Flow SSE invalidation notifications (throttled cleanly so rapid events never flood).
const flowSnoozes = new FlowSnoozeStore(db);
let flowBroadcastTimer: NodeJS.Timeout | undefined;
let flowSnoozeWakeTimer: NodeJS.Timeout | undefined;
function scheduleNextSnoozeWake(): void {
  if (flowSnoozeWakeTimer) {
    clearTimeout(flowSnoozeWakeTimer);
    flowSnoozeWakeTimer = undefined;
  }
  const now = Date.now();
  const active = flowSnoozes.listAll();
  if (active.length === 0) return;
  let earliest = Infinity;
  for (const s of active) {
    if (s.snoozedUntil > now && s.snoozedUntil < earliest) earliest = s.snoozedUntil;
  }
  if (!Number.isFinite(earliest)) return;
  // Cap single timer delay at 24h (well below Node's 32-bit signed int limit).
  const delayMs = Math.max(50, Math.min(earliest - now + 25, 24 * 60 * 60 * 1000));
  flowSnoozeWakeTimer = setTimeout(() => {
    flowSnoozeWakeTimer = undefined;
    scheduleFlowBroadcast();
    scheduleNextSnoozeWake();
  }, delayMs);
  flowSnoozeWakeTimer.unref();
}
function scheduleFlowBroadcast(): void {
  if (flowBroadcastTimer) return;
  flowBroadcastTimer = setTimeout(() => {
    flowBroadcastTimer = undefined;
    const raw = JSON.stringify({ type: 'flow', at: Date.now() });
    for (const res of listClients) send(res, 'flow', raw);
  }, 60);
  flowBroadcastTimer.unref();
}

// Lightweight TTL cache for live `dirtySessionIds` in Flow/Work projections so `uncommittedChanges`
// proof badges reflect real checkout state without stalling `/api/flow` on huge repos.
const DIRTY_CACHE_TTL_MS = 2_000;
const DIRTY_PROBE_BUDGET_MS = 350;
const MAX_DIRTY_CACHE_ENTRIES = 256;
const MAX_DIRTY_PROBES_PER_REQUEST = 32;
const cwdDirtyCache = new Map<string, { dirty: boolean; checkedAt: number; dirMtimeMs?: number }>();
const cwdDirtyInFlight = new Map<string, Promise<boolean>>();

function safeDirMtimeMs(cwd: string): number | undefined {
  try {
    return statSync(cwd).mtimeMs;
  } catch {
    return undefined;
  }
}

function invalidateDirtyCache(cwd?: string): void {
  if (!cwd) {
    cwdDirtyCache.clear();
    return;
  }
  cwdDirtyCache.delete(cwd);
  try {
    cwdDirtyCache.delete(realpathSync(cwd));
  } catch {
    // Ignore missing path.
  }
}

function probeCwdDirty(cwd: string): Promise<boolean> {
  const existing = cwdDirtyInFlight.get(cwd);
  if (existing) return existing;
  const startMtime = safeDirMtimeMs(cwd);
  const p = changesIn(cwd)
    .then((c) => {
      const dirty = Boolean(c.git && c.files.length > 0);
      if (cwdDirtyCache.size >= MAX_DIRTY_CACHE_ENTRIES) {
        const oldestKey = cwdDirtyCache.keys().next().value;
        if (oldestKey !== undefined) cwdDirtyCache.delete(oldestKey);
      }
      cwdDirtyCache.set(cwd, { dirty, checkedAt: Date.now(), dirMtimeMs: safeDirMtimeMs(cwd) ?? startMtime });
      return dirty;
    })
    .catch(() => {
      cwdDirtyCache.set(cwd, { dirty: false, checkedAt: Date.now(), dirMtimeMs: startMtime });
      return false;
    })
    .finally(() => {
      cwdDirtyInFlight.delete(cwd);
    });
  cwdDirtyInFlight.set(cwd, p);
  return p;
}

async function collectDirtySessionIds(sessions: SessionSummary[]): Promise<Set<string>> {
  const now = Date.now();
  const dirtySessionIds = new Set<string>();
  const cwdToSessions = new Map<string, string[]>();
  for (const s of sessions) {
    if (s.archived || !s.cwd) continue;
    let list = cwdToSessions.get(s.cwd);
    if (!list) {
      if (cwdToSessions.size >= MAX_DIRTY_PROBES_PER_REQUEST) continue;
      list = [];
      cwdToSessions.set(s.cwd, list);
    }
    list.push(s.id);
  }
  if (cwdToSessions.size === 0) return dirtySessionIds;

  const staleCwds: string[] = [];
  for (const [cwd, sids] of cwdToSessions) {
    const cached = cwdDirtyCache.get(cwd);
    const curMtime = cached ? safeDirMtimeMs(cwd) : undefined;
    if (
      cached &&
      now - cached.checkedAt < DIRTY_CACHE_TTL_MS &&
      (cached.dirMtimeMs === undefined || curMtime === cached.dirMtimeMs)
    ) {
      if (cached.dirty) {
        for (const sid of sids) dirtySessionIds.add(sid);
      }
    } else {
      staleCwds.push(cwd);
    }
  }

  if (staleCwds.length > 0) {
    const probes = Promise.allSettled(staleCwds.map((cwd) => probeCwdDirty(cwd)));
    let timer: NodeJS.Timeout | undefined;
    await Promise.race([
      probes,
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, DIRTY_PROBE_BUDGET_MS);
        timer.unref();
      }),
    ]);
    if (timer) clearTimeout(timer);
    for (const cwd of staleCwds) {
      const updated = cwdDirtyCache.get(cwd);
      if (updated?.dirty) {
        for (const sid of cwdToSessions.get(cwd) ?? []) dirtySessionIds.add(sid);
      }
    }
  }
  return dirtySessionIds;
}
scheduleNextSnoozeWake();

// Coalesced Space SSE notifications (prevents refresh floods during rapid agent/drag updates).
const spaceBroadcastTimers = new Map<string, NodeJS.Timeout>();
const spaceBroadcastPayloads = new Map<string, { spaceId: string; artifactId?: string; sessionId?: string; kind?: string; fromAgent?: boolean }>();

function scheduleSpaceBroadcast(
  spaceId: string,
  meta: { artifactId?: string; sessionId?: string; kind?: string; fromAgent?: boolean } = {},
): void {
  scheduleFlowBroadcast();
  const prev = spaceBroadcastPayloads.get(spaceId);
  spaceBroadcastPayloads.set(spaceId, {
    spaceId,
    artifactId: meta.artifactId ?? prev?.artifactId,
    sessionId: meta.sessionId ?? prev?.sessionId,
    kind: meta.kind ?? prev?.kind,
    fromAgent: meta.fromAgent || prev?.fromAgent,
  });
  if (spaceBroadcastTimers.has(spaceId)) return;
  const timer = setTimeout(() => {
    spaceBroadcastTimers.delete(spaceId);
    const payload = spaceBroadcastPayloads.get(spaceId);
    spaceBroadcastPayloads.delete(spaceId);
    if (!payload) return;
    const raw = JSON.stringify(payload);
    for (const res of listClients) send(res, 'space', raw);
  }, 50);
  timer.unref();
  spaceBroadcastTimers.set(spaceId, timer);
}

// Host-owned Mission Reliability Engine (SQLite tasks, cohort settlement, zero-token stall watchdog, tool-loop guard).
const missions = new MissionEngine(db);
let missionBroadcastTimer: NodeJS.Timeout | undefined;
function scheduleMissionBroadcast(spaceId?: string): void {
  scheduleFlowBroadcast();
  if (missionBroadcastTimer) return;
  missionBroadcastTimer = setTimeout(() => {
    missionBroadcastTimer = undefined;
    const raw = JSON.stringify({ spaceId: spaceId ?? DEFAULT_SPACE_ID });
    for (const res of listClients) send(res, 'missions', raw);
  }, 60);
  missionBroadcastTimer.unref();
}

let routinesBroadcastTimer: NodeJS.Timeout | undefined;
function scheduleRoutinesBroadcast(): void {
  if (routinesBroadcastTimer) return;
  routinesBroadcastTimer = setTimeout(() => {
    routinesBroadcastTimer = undefined;
    const raw = JSON.stringify({ type: 'routines_updated', at: Date.now() });
    for (const res of listClients) send(res, 'routines_updated', raw);
  }, 50);
  routinesBroadcastTimer.unref();
}

function broadcastMentionsUpdated(ev: { sessionId: string; mentionId: string }): void {
  const raw = JSON.stringify({
    type: 'mentions_updated',
    sessionId: ev.sessionId,
    mentionId: ev.mentionId,
  });
  for (const res of listClients) send(res, 'mentions_updated', raw);
}

// Host-owned Multi-Agent Orchestration log & Constellation projection.
let orchestrationBroadcastTimer: NodeJS.Timeout | undefined;
const pendingOrchestrationRoots = new Set<string>();
function resolveOrchestrationRoot(sessionId: string): string {
  return resolveRootSessionId(sessionId, (sid) => {
    const m = driver.meta(sid);
    return m ? { parent: m.parent, reviewOf: m.reviewOf } : undefined;
  });
}
function scheduleOrchestrationBroadcast(sessionOrRootId: string): void {
  pendingOrchestrationRoots.add(resolveOrchestrationRoot(sessionOrRootId));
  if (orchestrationBroadcastTimer) return;
  orchestrationBroadcastTimer = setTimeout(() => {
    orchestrationBroadcastTimer = undefined;
    const roots = [...pendingOrchestrationRoots];
    pendingOrchestrationRoots.clear();
    for (const rootSessionId of roots) {
      const payload = JSON.stringify({ rootSessionId });
      for (const res of listClients) send(res, 'orchestration', payload);
    }
  }, 60);
  orchestrationBroadcastTimer.unref();
}
const orchestration = new OrchestrationStore(db, {
  onChange: (rootSessionId) => scheduleOrchestrationBroadcast(rootSessionId),
});

// Host-owned Interactive PTY Terminals & Malleable Declarative Sandboxed Widgets.
const terminals = new TerminalManager();
const swiftuiHostPreviews = new SwiftUIHostPreviewManager();
const simStreams = new SimulatorStreamManager();
const simGrants = new SimGrantStore();
const simLifecycle = new SimulatorLifecycleTracker({
  shutdownFn: (udid) => shutdownSimulator(udid),
  isProtected: (udid) => simStreams.hasActiveRunForUdid(udid) || simGrants.hasAnyActiveGrantForUdid(udid),
});
const simAgent = new SimAgentController({
  grants: simGrants,
  lifecycle: simLifecycle,
  streams: simStreams,
  listDevices: () => listSimulators(),
  captureScreenshot: async (udid) => {
    const res = await performSimulatorAction({ udid, action: 'screenshot', lifecycle: simLifecycle });
    return { screenshotBase64: res.screenshotBase64 ?? '' };
  },
});
// Host-owned Embodied Desktop grants + dedicated token-authenticated Unix socket & remote Tailscale
// execution bridge (strictly separate from clientDevices.ts presentation broadcast).
const DESKTOP_ALLOW_MODE_KEY = 'desktop_allow_desktop_mode';
const DESKTOP_MLX_POINTER_ENABLED_KEY = 'desktop_mlx_pointer_enabled';
const DESKTOP_MLX_POINTER_URL_KEY = 'desktop_mlx_pointer_url';

function readDesktopSettings(): {
  allowDesktopMode: boolean;
  mlxPointerEnabled: boolean;
  mlxPointerURL?: string;
} {
  const allowRow = db.sql.prepare('SELECT value FROM agent_meta WHERE key = ?').get(DESKTOP_ALLOW_MODE_KEY) as
    | { value?: unknown }
    | undefined;
  const mlxEnabledRow = db.sql
    .prepare('SELECT value FROM agent_meta WHERE key = ?')
    .get(DESKTOP_MLX_POINTER_ENABLED_KEY) as { value?: unknown } | undefined;
  const mlxUrlRow = db.sql
    .prepare('SELECT value FROM agent_meta WHERE key = ?')
    .get(DESKTOP_MLX_POINTER_URL_KEY) as { value?: unknown } | undefined;

  let mlxPointerURL: string | undefined;
  if (typeof mlxUrlRow?.value === 'string' && mlxUrlRow.value.trim()) {
    try {
      mlxPointerURL = validateLoopbackPointerURL(mlxUrlRow.value);
    } catch {
      mlxPointerURL = undefined;
    }
  }
  return {
    // Enabled by default so Desktop posture works smoothly unless explicitly turned off in Settings.
    allowDesktopMode: allowRow?.value !== 'false',
    mlxPointerEnabled: mlxEnabledRow?.value === 'true',
    ...(mlxPointerURL ? { mlxPointerURL } : {}),
  };
}

function writeDesktopSettings(
  settings: { allowDesktopMode: boolean; mlxPointerEnabled: boolean; mlxPointerURL?: string },
  by: string,
): void {
  db.sql
    .prepare('INSERT OR REPLACE INTO agent_meta (key, value) VALUES (?, ?)')
    .run(DESKTOP_ALLOW_MODE_KEY, settings.allowDesktopMode ? 'true' : 'false');
  db.sql
    .prepare('INSERT OR REPLACE INTO agent_meta (key, value) VALUES (?, ?)')
    .run(DESKTOP_MLX_POINTER_ENABLED_KEY, settings.mlxPointerEnabled ? 'true' : 'false');
  if (settings.mlxPointerURL) {
    db.sql
      .prepare('INSERT OR REPLACE INTO agent_meta (key, value) VALUES (?, ?)')
      .run(DESKTOP_MLX_POINTER_URL_KEY, settings.mlxPointerURL);
  } else {
    db.sql.prepare('DELETE FROM agent_meta WHERE key = ?').run(DESKTOP_MLX_POINTER_URL_KEY);
  }
  oplog('desktop-settings-update', {
    allowDesktopMode: settings.allowDesktopMode,
    mlxPointerEnabled: settings.mlxPointerEnabled,
    hasMlxPointerURL: Boolean(settings.mlxPointerURL),
    by,
  });
}

const initialDesktopSettings = readDesktopSettings();
const desktopGrants = new DesktopGrantStore({
  allowDesktopMode: initialDesktopSettings.allowDesktopMode,
  mlxPointerEnabled: initialDesktopSettings.mlxPointerEnabled,
  mlxPointerURL: initialDesktopSettings.mlxPointerURL,
  resolveSessionLineage: (sid) => {
    if (!sid || !driver.has(sid) || archive.has(sid)) return null;
    const meta = driver.meta(sid);
    if (!meta || meta.reviewOf) return null;
    const live = driver.live(sid);
    if (live?.phase === 'exited') return null;
    const persisted = meta.settings?.permissionMode ?? 'default';
    const rawLive = live?.permissionMode;
    const liveMode =
      typeof rawLive === 'string' && (PERMISSION_MODES as readonly string[]).includes(rawLive)
        ? (rawLive as PermissionMode)
        : undefined;
    const permissionMode =
      liveMode && permissionModeRank(liveMode) < permissionModeRank(persisted) ? liveMode : persisted;
    return {
      ...(meta.parent ? { parentSessionId: meta.parent } : {}),
      permissionMode,
    };
  },
});
const desktopBridge = new DesktopBridgeServer({
  stateDir: STATE_DIR,
  onDeviceDisconnect: (deviceId) => {
    desktopGrants.releasePointerLease(deviceId, undefined, undefined, 'device_disconnected');
  },
});
desktopGrants.setOnPointerLeaseReleased((lease, reason) => {
  desktopBridge.notifyReleaseAll(lease.deviceId, reason);
});
// In-memory ephemeral approval crop cache (max 16 entries, 5m TTL, ZERO disk/JSONL/SQLite persistence).
const desktopApprovalCrops = new DesktopApprovalCropCache();
const desktopAgent = new DesktopAgentController({
  grants: desktopGrants,
  bridge: desktopBridge,
  approvalCrops: desktopApprovalCrops,
  resolveDeviceLabel: (deviceId) =>
    clientDevices.listOnline().find((d) => d.deviceId === deviceId)?.deviceName,
  resolvePreferredDeviceId: (sessionId) => clientDevices.deviceForSession(sessionId),
});
const sandboxHost = new SandboxHost({
  db,
  onHeldChanged: (sid) => {
    liveChanged(sid);
    scheduleList(0);
    scheduleFlowBroadcast();
  },
});
process.on('exit', () => {
  swiftuiHostPreviews.stopAll(true);
  simStreams.stopAll(true);
  simLifecycle.stop();
  desktopBridge.closeSync();
  sandboxHost.stopSync();
});
const widgets = new WidgetRegistry(db);
let widgetBroadcastTimer: NodeJS.Timeout | undefined;
function scheduleWidgetBroadcast(spaceId?: string): void {
  if (widgetBroadcastTimer) return;
  widgetBroadcastTimer = setTimeout(() => {
    widgetBroadcastTimer = undefined;
    const raw = JSON.stringify({ spaceId: spaceId ?? DEFAULT_SPACE_ID });
    for (const res of listClients) send(res, 'widgets', raw);
  }, 60);
  widgetBroadcastTimer.unref();
}

// Host-owned Declarative Workspace Spec store (live agent-mutatable Space stage with Undo/Reset).
const workspaces = new WorkspaceStore(db);
let workspaceBroadcastTimer: NodeJS.Timeout | undefined;
function scheduleWorkspaceBroadcast(spaceId?: string): void {
  if (workspaceBroadcastTimer) return;
  workspaceBroadcastTimer = setTimeout(() => {
    workspaceBroadcastTimer = undefined;
    const raw = JSON.stringify({ spaceId: spaceId ?? DEFAULT_SPACE_ID });
    for (const res of listClients) send(res, 'workspace', raw);
  }, 50);
  workspaceBroadcastTimer.unref();
}

// Ephemeral in-memory registry of connected client Macs (app names only) + live SSE action relay.
const clientDevices = new ClientDeviceRegistry({
  onDispatch: (event) => {
    const raw = JSON.stringify(event);
    for (const res of listClients) send(res, 'client_action', raw);
  },
});

// Resident native Swift MLX TTS daemon bridge (0700 Unix socket, zero Python, zero cloud keys).
const tts = new TtsBridge({ stateDir: STATE_DIR });
if (process.env.SUPERSPACE_DISABLE_TTS !== '1') tts.warmStart();

// Durable turn-linked agent-authored spoken briefs (pure presentation data; host-owned lifecycle).
const briefs = new BriefStore({
  db,
  onCommitted: (brief) => {
    const raw = JSON.stringify({ brief });
    for (const res of listClients) send(res, 'voice_brief', raw);
    scheduleFlowBroadcast();
  },
});

// Superspace's sessions talking to each other (server/messaging.ts): only its own sessions.
const messaging = new Messaging(driver, {
  db,
  stateDir: STATE_DIR,
  hidden: (id) => archive.has(id),
  missions,
  onMissionChange: (spaceId) => scheduleMissionBroadcast(spaceId),
  onOrchestrationEvent: (ev) => {
    orchestration.record({
      rootSessionId: resolveOrchestrationRoot(ev.fromSession ?? ev.toSession ?? ev.sessionId),
      kind: ev.kind,
      fromSession: ev.fromSession,
      toSession: ev.toSession,
      cohortId: ev.cohortId,
      label: ev.label,
      summary: ev.summary,
      stateHint: ev.stateHint,
    });
  },
  widgets,
  onWidgetChange: (spaceId) => scheduleWidgetBroadcast(spaceId),
  workspaces,
  onWorkspaceChange: (spaceId) => scheduleWorkspaceBroadcast(spaceId),
  handleGoalTool: (caller, args) => goals.handleGoalTool(caller, args),
  draftRoutine: async (caller, args) => {
    try {
      const callerMeta = driver.meta(caller);
      const drafted = await routines.draftRoutine(caller, args, {
        defaultCwd: callerMeta?.cwd,
        defaultBackend: callerMeta?.backend,
        defaultProfile: callerMeta?.profile,
      });
      return {
        text: JSON.stringify(
          {
            id: drafted.id,
            title: drafted.title,
            schedule: drafted.scheduleSpec.label,
            enabled: false,
            draftedBy: drafted.draftedBy,
            note: 'Draft saved (disabled). The user must review and enable it in Tasks → Routines before it can run automatically.',
          },
          null,
          2,
        ),
      };
    } catch (err) {
      return { text: err instanceof Error ? err.message : String(err), error: true };
    }
  },
  listClientApps: (caller, opts) => clientDevices.formatListForAgent(caller, opts?.query),
  presentClientApp: (caller, args) =>
    clientDevices.dispatchPresentApp({
      sessionId: caller,
      appName: args.appName,
      focus: args.focus,
      deviceId: args.deviceId,
    }),
  submitBrief: (caller, callKey, text) => briefs.submitDraft(caller, callKey, text),
  briefStore: briefs,
  withdrawDecision: (caller, callId, { id, reason, expectedRevision }) => {
    const res = spaces.withdrawDecision({ id, reason, expectedRevision, callerSession: caller, callId });
    if (!res.replayed) {
      // Broadcast withdrawals as plain space/flow invalidations only (never fromAgent auto-presentation).
      for (const sid of res.spaceIds) {
        scheduleSpaceBroadcast(sid);
      }
      scheduleFlowBroadcast();
    }
    return res;
  },
  onPresenceEvent: (ev) => {
    const raw = JSON.stringify(ev);
    for (const res of listClients) send(res, 'presence', raw);
  },
  listBackends: async (caller) => {
    const [profiles, codexAuth, agyAuth] = await Promise.all([
      profileAuth.options(),
      codexAuthStatus(),
      agyAuthStatus(),
    ]);
    const callerMeta = driver.meta(caller);
    const effectiveClaudeProfile = (callerMeta?.backend ?? 'claude') === 'claude' ? (callerMeta?.profile ?? MAIN) : MAIN;
    const claudeModels = driver.models('claude', effectiveClaudeProfile) ?? DEFAULT_MODELS;
    const codexModels = driver.models('codex') ?? DEFAULT_CODEX_MODELS;
    const agyModels = driver.models('antigravity') ?? DEFAULT_AGY_MODELS;
    const claudeReady = profiles.some((p) => p.name === effectiveClaudeProfile && p.ready);
    const safeModels = (backend: BackendId, list: ModelOption[]) =>
      list
        .map((m) => {
          const val = sanitizeModelId(m.value, backend);
          return val ? { value: val, label: val } : undefined;
        })
        .filter((m): m is { value: string; label: string } => Boolean(m));
    return [
      { id: 'claude' as const, label: 'Claude Code', ready: claudeReady, models: safeModels('claude', claudeModels) },
      { id: 'codex' as const, label: 'Codex', ready: codexAuth.ok, models: safeModels('codex', codexModels) },
      { id: 'antigravity' as const, label: 'Antigravity', ready: agyAuth.ok, models: safeModels('antigravity', agyModels) },
    ];
  },
  presentArtifact: (caller, callKey, { id, kind, title, content, interactive, appearance, aspectRatio, space, requestFeedback, decision, preview, file, surface }) => {
    const res = spaces.presentFromAgent(caller, callKey, {
      id,
      kind,
      title,
      content,
      interactive,
      appearance,
      aspectRatio,
      space,
      requestFeedback,
      decision,
      preview,
      file,
      surface,
    });
    if (!res.replayed) {
      scheduleSpaceBroadcast(res.space, { artifactId: res.id, sessionId: caller, kind, fromAgent: true });
    }
    return res;
  },
  listArtifacts: (space) => spaces.listSpaceArtifacts(space),
  readArtifact: (artifactId, opts) => spaces.readArtifactById(artifactId, opts),
  patchArtifact: (caller, callKey, { id, edits, title, interactive, appearance, aspectRatio, space }) => {
    const res = spaces.patchFromAgent(caller, callKey, { id, edits, title, interactive, appearance, aspectRatio, space });
    if (!res.replayed) {
      for (const sid of res.spaceIds) {
        scheduleSpaceBroadcast(sid, { artifactId: res.id, sessionId: caller, kind: res.kind, fromAgent: true });
      }
    }
    return res;
  },
  simAgent,
  desktopAgent,
});
/** A session's live state, with anything its agent's requests to other sessions need Oskar for. */
function liveOf(id: string): LiveState | null {
  const live = driver.live(id);
  if (!live) return null;
  const note = messaging.note(id);
  const now = Date.now();
  const activeQuota = live.quota ? expireStaleQuota(live.quota, now) : undefined;
  const freshQuota = activeQuota ? withQuotaFreshness(activeQuota, now) : undefined;
  const activeDeviceId = clientDevices.deviceForSession(id);
  const sandboxPending = sandboxHost.pendingRequestsForSession(id);
  if (!note && freshQuota === live.quota && !activeDeviceId && sandboxPending.length === 0) return live;
  const out: LiveState = { ...live };
  if (sandboxPending.length > 0) out.pending = [...live.pending, ...sandboxPending];
  if (freshQuota) out.quota = freshQuota;
  else delete out.quota;
  if (note) out.agentNote = note;
  if (activeDeviceId) out.activeDeviceId = activeDeviceId;
  return out;
}

/**
 * A copy works in the same checkout, so it never starts from an original that may still be
 * running: one of Superspace's own sessions mid-turn, or an imported conversation that may be
 * live in the Claude app, a terminal or the background. Unknown counts as running.
 */
async function checkCanCopy(copy: DrivenMeta): Promise<void> {
  const id = copy.forkOf!;
  if (driver.has(id)) {
    if (driver.live(id)?.phase === 'working') throw new DriveError(409, 'Wait for this session to finish its turn first');
    return;
  }
  // Copies made before imports kept their original's path find it by id.
  await checkStopped(id, copy.source ?? copy.forkPath ?? (await conversations.locate(id)), 'copy');
}

/** Refuses a conversation that may still be running elsewhere; unknown counts as running. */
async function checkStopped(id: string, path: string | undefined, why: 'import' | 'copy'): Promise<void> {
  const where = path ? conversations.profileOf(path) : undefined;
  const mtime = path ? statSync(path, { throwIfNoEntry: false })?.mtimeMs : undefined;
  const state = where ? await liveness(where.registry, id, mtime) : 'unknown';
  // A copy that never got going starts from its original again, under the same rule.
  const subject = why === 'import' ? 'This conversation' : 'This copy’s original conversation';
  const then = why === 'import' ? 'Import it once it has stopped.' : 'Send again once it has stopped.';
  if (state === 'live') throw new DriveError(409, `${subject} is running (in the Claude app, a terminal or the background). ${then}`);
  if (state === 'unknown') throw new DriveError(409, `Superspace can’t tell whether ${subject.charAt(0).toLowerCase() + subject.slice(1)} is still running, so it waits. Try again a couple of minutes after it was last used; if this persists, a session record Superspace can’t read may be the cause.`);
}
const tailnet = new Tailnet();
/**
 * Owner-only Unix socket that Tailscale Serve forwards to; nothing else reaches the host
 * remotely. Only the service opens it by default, so a dev host can't take it over.
 */
const SERVE_SOCKET = process.env.SUPERSPACE_SERVE_SOCKET ?? (SERVICE ? join(homedir(), '.superspace', 'serve.sock') : 'off');
const SERVE_PUBLIC_PORT = (() => {
  const raw = process.env.SUPERSPACE_SERVE_PUBLIC_PORT?.trim();
  if (!raw || raw === '443') return undefined;
  const n = Number(raw);
  if (!Number.isInteger(n) || n < 1024 || n > 65535) throw new Error(`Invalid SUPERSPACE_SERVE_PUBLIC_PORT: ${raw}`);
  return n;
})();
const SERVE_TCP_PORT = (() => {
  const m = /^tcp:(\d+)$/.exec(SERVE_SOCKET);
  return m ? Number(m[1]) : undefined;
})();
const PREVIEW_DISABLED = process.env.SUPERSPACE_PREVIEW_PORT?.trim() === 'off';
const PREVIEW_LOCAL_PORT = (() => {
  if (PREVIEW_DISABLED) return undefined;
  const raw = process.env.SUPERSPACE_PREVIEW_PORT?.trim();
  if (!raw) return PORT + 2;
  const n = Number(raw);
  if (!Number.isInteger(n) || n < 1024 || n > 65535 || n === PORT || n === SERVE_TCP_PORT) {
    throw new Error(`Invalid SUPERSPACE_PREVIEW_PORT: ${raw}`);
  }
  return n;
})();
const PREVIEW_SERVE_PORT = (() => {
  if (PREVIEW_DISABLED || SERVE_SOCKET === 'off') return undefined;
  const raw = process.env.SUPERSPACE_PREVIEW_SERVE_PORT?.trim();
  if (raw === 'off') return undefined;
  if (!raw) return PORT + 3;
  const n = Number(raw);
  if (!Number.isInteger(n) || n < 1024 || n > 65535 || n === PORT || n === SERVE_TCP_PORT || n === PREVIEW_LOCAL_PORT) {
    throw new Error(`Invalid SUPERSPACE_PREVIEW_SERVE_PORT: ${raw}`);
  }
  return n;
})();
const PREVIEW_PUBLIC_PORT = (() => {
  const raw = process.env.SUPERSPACE_PREVIEW_PUBLIC_PORT?.trim();
  if (!raw) return DEFAULT_TAILNET_PREVIEW_PORT;
  const n = Number(raw);
  if (!Number.isInteger(n) || n < 1024 || n > 65535) {
    throw new Error(`Invalid SUPERSPACE_PREVIEW_PUBLIC_PORT: ${raw}`);
  }
  return n;
})();
const previewProxy = PREVIEW_DISABLED
  ? undefined
  : new PreviewProxy({
      superspacePort: PORT,
      servePort: SERVE_TCP_PORT,
      localPort: PREVIEW_LOCAL_PORT,
      serveProxyPort: PREVIEW_SERVE_PORT,
      tailnetPublicPort: PREVIEW_PUBLIC_PORT,
      superspacePublicPort: SERVE_PUBLIC_PORT,
      tailnet,
    });
let previewReady = false;

/** Where a request came from. Approvals record `by`. */
interface RequestContext {
  via: 'local' | 'tailnet';
  device?: Device;
  /** The Origin this app's own pages send. */
  origin: string;
  by: string;
}
const contexts = new WeakMap<IncomingMessage, RequestContext>();
const contextOf = (req: IncomingMessage): RequestContext => contexts.get(req)!;

/** Where Claude Code keeps a session's transcript: its profile's folder, under its folder's name. */
function drivenPath(id: string): string | undefined {
  const meta = driver.meta(id);
  const dir = meta && (meta.profile ? profileNamed(meta.profile)?.dir : claudeDir());
  return meta && dir && join(dir, 'projects', slugOf(meta.cwd), `${id}.jsonl`);
}

/**
 * Where a session's transcript turned up when it wasn't where expected (say, a worktree's folder
 * not reported yet). Looked for at most every 10 s while the session runs, and once after it ended.
 */
const located = new Map<string, { path?: string; at: number }>();

/** The transcript of one of Superspace's own sessions, once there is one. */
async function transcriptOf(id: string): Promise<string | undefined> {
  if (!driver.has(id)) {
    located.delete(id);
    return undefined;
  }
  const expected = drivenPath(id);
  if (expected && existsSync(expected)) return expected;
  const known = located.get(id);
  if (known?.path && existsSync(known.path)) return known.path;
  if (known && (driver.live(id)?.phase === 'exited' || Date.now() - known.at < 10_000)) return undefined;
  const path = await conversations.locate(id);
  located.set(id, { path, at: Date.now() });
  return path;
}

/** The original a copy shows until it has a transcript of its own. */
async function originalOf(meta: DrivenMeta): Promise<string | undefined> {
  if (!meta.forkOf) return undefined;
  for (const path of [meta.source, meta.forkPath]) if (path && existsSync(path)) return path;
  return (await transcriptOf(meta.forkOf)) ?? (await conversations.locate(meta.forkOf));
}

/** Superspace's own sessions are attached again (after a restart) before the list is first made. */
let attached: Promise<void>;

/** Superspace's own sessions: what their transcripts say, and their status from the host. */
async function sessionList(): Promise<SessionSummary[]> {
  await attached;
  const kept = new Set<string>();
  for (const id of located.keys()) if (!driver.has(id)) located.delete(id);
  const list = await Promise.all(
    driver.ids().map(async (id): Promise<SessionSummary> => {
      const meta = driver.meta(id)!;
      const live = liveOf(id) ?? driver.live(id)!;
      const usesItems = meta.backend === 'codex' || meta.backend === 'antigravity';
      const path = usesItems ? undefined : await transcriptOf(id);
      const t = usesItems ? await readCodexSummary(driver.sessionDir(id)) : path ? await own.read(path) : undefined;
      if (path && t) kept.add(path);
      const cwd = t?.cwd ?? meta.cwd;
      const checklist = usesItems ? driver.checklist(id) : t?.checklist;
      const checklistMeta = usesItems
        ? driver.checklistMeta(id)
        : checklist?.length
          ? { source: 'claude' as const, stale: false, updatedAt: t?.mtime }
          : undefined;
      const s: SessionSummary = {
        id,
        ...(meta.backend && meta.backend !== 'claude' ? { backend: meta.backend } : {}),
        project: projectOf(cwd, slugOf(cwd)),
        cwd,
        title: meta.title || t?.title || meta.firstPrompt || 'New session',
        lastActivity: t?.mtime ?? meta.createdAt,
        size: t?.size ?? 0,
        status: live.phase === 'exited' ? 'not-running' : live.phase === 'working' ? 'working' : 'idle',
        ...(meta.profile ? { profile: meta.profile } : {}),
        ...(checklist ? { checklist } : {}),
        ...(checklistMeta ? { checklistMeta } : {}),
        ...(t?.outcome ? { outcome: t.outcome } : {}),
        ...(archive.has(id) ? { archived: true } : {}),
        ...(meta.parent ? { parent: meta.parent } : {}),
        ...(meta.handoffFrom ? { handoffFrom: meta.handoffFrom } : {}),
        ...(meta.reviewOf ? { reviewOf: meta.reviewOf } : {}),
      };
      // Needing Oskar: a prompt, a question or a plan waiting for him, or an error to see.
      const waiting = live.pending[0];
      const note = archive.has(id) ? undefined : messaging.note(id);
      observeSessionQuota(meta, live.quota);
      const attention = deriveAttention(live, note);
      if (attention !== 'none') s.attention = attention;
      const glance = deriveGlance(live, checklist);
      if (glance) s.glance = glance;
      if (waiting) {
        const livePending = live.pending.filter((p) => !p.ended);
        const oldestPool = livePending.length ? livePending : live.pending;
        let pendingSince: number | undefined;
        for (const p of oldestPool) {
          if (typeof p.since === 'number' && Number.isFinite(p.since)) {
            pendingSince = pendingSince === undefined ? p.since : Math.min(pendingSince, p.since);
          }
        }
        s.status = 'waiting';
        s.waitingFor = waiting.kind === 'question' ? 'a question' : waiting.kind === 'plan' ? 'a plan to approve' : 'permission prompt';
        s.pendingCount = live.pending.length;
        s.pendingLiveCount = livePending.length;
        if (pendingSince !== undefined) s.pendingSince = pendingSince;
        s.pendingVersion = live.pending.map((p) => `${p.requestId}:${p.revision ?? ''}:${p.ended ? '1' : '0'}`).join(',');
      } else if (live.error && live.phase !== 'working') {
        s.status = 'waiting';
        s.waitingFor = live.limit ? 'a usage limit' : live.lost?.length ? 'an unread message' : 'an error';
        s.error = live.error.slice(0, 240);
      } else if (note && live.phase !== 'exited') {
        // Superspace refused its agent something, or holds other sessions' mail until Oskar writes.
        s.status = 'waiting';
        s.waitingFor = 'a word from you';
        s.agentNote = note.slice(0, 240);
      }
      return s;
    }),
  );
  // The index keeps only Superspace's own transcripts (earlier versions kept every one they mirrored).
  // Pruned even if some failed to load: it's a cache, and their rows are simply read again later.
  own.prune(kept);
  return list.sort((a, b) => b.lastActivity - a.lastActivity);
}

// ---- Session list, pushed to every open page on change -------------------------------

const listClients = new Set<ServerResponse>();
let listJson = '[]';
let listTimer: NodeJS.Timeout | undefined;
let listDue = Infinity;
let listRun: Promise<void> = Promise.resolve();

/** Each session's summary as last sent, to send only what changed. */
let sent = new Map<string, string>();
let lastTimeOnly = 0;
const TIME_ONLY_EVERY = 2000;
let pushAlertBooted = false;
let lastPushActionable = new Map<string, string>();

function evaluatePushAlerts(list: SessionSummary[]): void {
  const next = new Map<string, string>();
  let hasNewBlocker = false;
  for (const s of list) {
    if (!driver.has(s.id)) continue;
    const actionable =
      s.status === 'waiting' ||
      (s.pendingLiveCount ?? 0) > 0 ||
      Boolean(s.attention && s.attention !== 'none');
    if (!actionable) continue;
    const fp = `${s.attention ?? 'waiting'}:${s.pendingVersion ?? s.pendingCount ?? 0}:${s.error ? 1 : 0}:${s.agentNote ? 1 : 0}`;
    next.set(s.id, fp);
    if (pushAlertBooted && lastPushActionable.get(s.id) !== fp) {
      hasNewBlocker = true;
    }
  }
  lastPushActionable = next;
  if (!pushAlertBooted) {
    pushAlertBooted = true;
    return;
  }
  if (hasNewBlocker && push.subscriptionCount() > 0) {
    void push.sendPing({ n: next.size }).catch(() => {});
  }
}

/**
 * Rescans the list; runs one at a time so an older scan never overwrites a newer one. Open
 * pages get only what changed, and a change that's only activity times at most every 2 s.
 */
function refreshList(): Promise<void> {
  listRun = listRun.then(async () => {
    const list = await sessionList();
    evaluatePushAlerts(list);
    const delta = listDelta(sent, list);
    if (!delta.upsert.length && !delta.remove.length) return;
    if (delta.timeOnly && Date.now() - lastTimeOnly < TIME_ONLY_EVERY) {
      scheduleList(TIME_ONLY_EVERY - (Date.now() - lastTimeOnly));
      return;
    }
    if (delta.timeOnly) lastTimeOnly = Date.now();
    sent = delta.next;
    listJson = JSON.stringify(list);
    const event = JSON.stringify({ upsert: delta.upsert, remove: delta.remove });
    for (const res of listClients) send(res, 'sessions-delta', event);
    if (!delta.timeOnly) scheduleFlowBroadcast();
  }).catch((err) => oplog('list-failed', { error: errorCode(err) }));
  return listRun;
}

/** Throttled: a pending refresh keeps its earlier deadline, so busy transcripts can't delay a status change. */
function scheduleList(delay = 150): void {
  const due = Date.now() + delay;
  if (listTimer && listDue <= due) return;
  clearTimeout(listTimer);
  listDue = due;
  listTimer = setTimeout(() => {
    listTimer = undefined;
    listDue = Infinity;
    void refreshList();
  }, delay);
}

// Transcripts change while their sessions run, which the driver reports; titles Claude Code
// sets afterwards are picked up by a regular look.
setInterval(() => scheduleList(0), 3000).unref();

// Zero-token deterministic host stall watchdog: periodically checks stalled tasks, long-waiting
// children, and blocked mail, broadcasting a 'missions' SSE ping whenever active alerts change.
let lastMissionAlertKey = '';
setInterval(() => {
  try {
    const sessions = JSON.parse(listJson) as SessionSummary[];
    const active = missions.evaluateStalls({
      sessions: sessions.map((s) => ({
        id: s.id,
        title: s.title,
        status: s.status,
        lastActivity: s.lastActivity,
        waitingFor: s.waitingFor,
        attention: s.attention,
        parent: s.parent,
        error: s.error,
      })),
      blockedMail: messaging.blockedMailSignals(),
    });
    const nextKey = active.map((a) => `${a.id}:${a.alertCount}`).join('|');
    if (nextKey !== lastMissionAlertKey) {
      lastMissionAlertKey = nextKey;
      scheduleMissionBroadcast();
    }
  } catch {
    // Non-fatal: watchdog retries next tick.
  }
}, 30_000).unref();

// ---- Conversation streams -------------------------------------------------------------

interface TranscriptReader {
  load(): Promise<Page>;
  earlier(cursor: string): Promise<Page>;
  poll(): Promise<ConversationEvent | undefined>;
}

const START_SESSION_RESULT_RE = /^Started “[^”]*” \(([a-zA-Z0-9_-]{8,64})(?:,\s*[^)]+)?\)/;

function isStartSessionToolUse(e: Extract<Entry, { kind: 'tool-use' }>): boolean {
  if (e.mcpServer) return false;
  if (e.hostTool === 'start_session') return true;
  if (e.name === 'start_session' || e.name === 'mcp__superspace__start_session') return true;
  if (e.name === 'call_mcp_tool') {
    const srv = typeof e.input?.ServerName === 'string' ? e.input.ServerName.trim().toLowerCase() : '';
    const tn = typeof e.input?.ToolName === 'string' ? e.input.ToolName.trim().toLowerCase() : '';
    if ((!srv || srv === 'superspace') && tn === 'start_session') return true;
  }
  return false;
}

/**
 * Wraps a TranscriptReader to attach host-verified `childSessionId` onto `start_session` tool-result
 * entries across Claude, Codex, and Antigravity (checking authoritative `driver.meta(child).parent === parentId`).
 */
function withChildSessionEnrichment(parentId: string, inner: TranscriptReader): TranscriptReader {
  const startToolUseIds = new Set<string>();
  const pendingChildByToolUseId = new Map<string, string>();
  const enrich = (entries: Entry[]): Entry[] => {
    for (const e of entries) {
      if (e.kind === 'tool-use' && isStartSessionToolUse(e)) {
        startToolUseIds.add(e.toolUseId);
      }
    }
    return entries.map((e) => {
      if (e.kind === 'tool-use' && isStartSessionToolUse(e)) {
        const pending = pendingChildByToolUseId.get(e.toolUseId);
        if (pending && !e.childSessionId) {
          pendingChildByToolUseId.delete(e.toolUseId);
          if (driver.meta(pending)?.parent === parentId) {
            return { ...e, childSessionId: pending };
          }
        }
        return e;
      }
      if (e.kind !== 'tool-result' || e.isError || e.childSessionId) return e;
      const m = START_SESSION_RESULT_RE.exec(e.text.trim());
      const candidate = m?.[1];
      if (!candidate) return e;
      if (driver.meta(candidate)?.parent !== parentId) return e;
      if (!startToolUseIds.has(e.toolUseId)) {
        if (pendingChildByToolUseId.size >= 500) {
          const oldest = pendingChildByToolUseId.keys().next().value;
          if (oldest !== undefined) pendingChildByToolUseId.delete(oldest);
        }
        pendingChildByToolUseId.set(e.toolUseId, candidate);
        return e;
      }
      return { ...e, childSessionId: candidate };
    });
  };
  return {
    async load() {
      const page = await inner.load();
      return { ...page, entries: enrich(page.entries) };
    },
    async earlier(cursor: string) {
      const page = await inner.earlier(cursor);
      return { ...page, entries: enrich(page.entries) };
    },
    async poll() {
      const ev = await inner.poll();
      if (!ev) return undefined;
      if (ev.type === 'reset' || ev.type === 'append') {
        return { ...ev, entries: enrich(ev.entries) };
      }
      return ev;
    },
  };
}

function codexReader(sessionDir: string): TranscriptReader {
  const ct = new CodexTranscript(sessionDir);
  return {
    load: () => ct.load(),
    earlier: (cursor) => ct.earlier(cursor),
    async poll() {
      const res = await ct.poll();
      if (res === 'reset') return { type: 'reset', ...(await ct.load()) };
      return res.length ? { type: 'append', entries: res } : undefined;
    },
  };
}

interface Stream {
  sessionId: string;
  transcript: TranscriptReader;
  res: ServerResponse;
}
const streams = new Map<string, Stream>();

let goalBroadcastTimer: NodeJS.Timeout | undefined;
const pendingGoalSessions = new Set<string>();
function scheduleGoalBroadcast(sessionId: string): void {
  pendingGoalSessions.add(sessionId);
  scheduleOrchestrationBroadcast(sessionId);
  scheduleFlowBroadcast();
  if (goalBroadcastTimer) return;
  goalBroadcastTimer = setTimeout(() => {
    goalBroadcastTimer = undefined;
    const ids = [...pendingGoalSessions];
    pendingGoalSessions.clear();
    for (const sid of ids) {
      const payload = JSON.stringify({ sessionId: sid, goal: goals.latestGoalForSession(sid) ?? null });
      for (const res of listClients) send(res, 'goal', payload);
    }
  }, 40);
  goalBroadcastTimer.unref();
}

let hostStartupReady = false;
const liveChanged = (id: string) => {
  const current = liveOf(id);
  observeSessionQuota(driver.meta(id), current?.quota);
  const live = JSON.stringify({ type: 'live', live: current } satisfies ConversationEvent);
  for (const s of streams.values()) if (s.sessionId === id) send(s.res, 'conversation', live);
  scheduleList(0);
  scheduleFlowBroadcast();
  const changedMeta = driver.meta(id);
  if (changedMeta?.parent || changedMeta?.reviewOf || goals.latestGoalForSession(id)) {
    scheduleOrchestrationBroadcast(id);
  } else {
    for (const otherId of driver.ids()) {
      const om = driver.meta(otherId);
      if (om?.parent === id || om?.reviewOf === id) {
        scheduleOrchestrationBroadcast(id);
        break;
      }
    }
  }
  if (!hostStartupReady) return;
  const isMentionChild = mentions.isMentionChildSession(id);
  if (isMentionChild) {
    mentions.onChildSessionUpdate(id);
  }
  if (current?.phase === 'idle') {
    const meta = driver.meta(id);
    if (meta?.reviewOf) {
      if (!isMentionChild) {
        const turn = driver.lastTurn(id);
        if (turn.at !== undefined) {
          void reviews.recordAuditorCompletion(id).catch(() => {});
          void goals.onAuditorTurnEnded(id, turn.reply ?? '').catch(() => {});
        }
      }
    } else {
      void goals.onSessionIdle(id).catch(() => {});
      if (meta?.parent) {
        const parentId = meta.parent;
        setImmediate(() => {
          const parentPhase = driver.live(parentId)?.phase;
          const hasExplicitResume =
            goals.hasPendingExitedResume(parentId) || goals.activeGoalForSession(parentId)?.status === 'verifying';
          if (
            (parentPhase === 'idle' && messaging.waiting(parentId).length === 0) ||
            ((parentPhase === 'exited' || parentPhase === 'idle') && hasExplicitResume)
          ) {
            void goals.onSessionIdle(parentId).catch(() => {});
          }
        });
      }
    }
  } else if (current?.phase === 'exited') {
    simGrants.revokeForSession(id);
    desktopGrants.revokeSession(id);
    desktopApprovalCrops.clearSession(id);
    driver.cancelHostApprovals(id, 'session_exited');
    const meta = driver.meta(id);
    if (meta?.reviewOf) {
      if (!isMentionChild) {
        goals.onAuditorExited(id);
      }
    } else {
      // Standalone exited builders carrying an explicit durable Turn 1 / resume authorization OR queued
      // blind verification (`verifying` with no active auditor) must recover cleanly at startup!
      if (goals.hasPendingExitedResume(id) || goals.activeGoalForSession(id)?.status === 'verifying') {
        void goals.onSessionIdle(id).catch(() => {});
      }
      if (meta?.parent) {
        const parentId = meta.parent;
        // Defer past synchronous driver 'change' listeners so Messaging.observe(id) queues any final
        // turn/cohort notice before GoalEngine checks mailbox & idle readiness.
        setImmediate(() => {
          const parentPhase = driver.live(parentId)?.phase;
          const hasExplicitResume =
            goals.hasPendingExitedResume(parentId) || goals.activeGoalForSession(parentId)?.status === 'verifying';
          if (
            (parentPhase === 'idle' && messaging.waiting(parentId).length === 0) ||
            ((parentPhase === 'exited' || parentPhase === 'idle') && hasExplicitResume)
          ) {
            void goals.onSessionIdle(parentId).catch(() => {});
          }
        });
      }
    }
  }
};
driver.on('change', liveChanged);
driver.on('session-stopped', (id: string) => {
  goals.onSessionStopped(id);
  simGrants.revokeForSession(id);
  desktopGrants.revokeSession(id);
  desktopApprovalCrops.clearSession(id);
  driver.cancelHostApprovals(id, 'session_stopped');
});
messaging.on('attention', liveChanged);
driver.on('sessions', () => scheduleList(0));
// Authoritative synchronous turn lifecycle hooks (before tool dispatch & independent of 80ms UI coalescing).
driver.on('turn-started', (id: string, ev: { turnStartedAt?: number }) => {
  if (mentions.isMentionChildSession(id)) {
    mentions.onChildTurnStarted(id, ev);
    return;
  }
  if (driver.meta(id)?.reviewOf) return;
  briefs.onTurnStarted(id, ev);
});
driver.on('turn-ended', (id: string, ev: { phase: LiveState['phase']; error?: string; pendingCount: number; lastTurnAt?: number; turnStartedAt?: number; lastTurnStartedAt?: number; reply?: string; interrupted?: boolean }) => {
  invalidateDirtyCache(driver.meta(id)?.cwd);
  if (mentions.isMentionChildSession(id)) {
    mentions.onChildTurnEnded(id, ev);
    return;
  }
  if (driver.meta(id)?.reviewOf) return;
  briefs.onTurnEnded(id, ev);
});
driver.on('turn-interrupted', (id: string) => {
  if (mentions.isMentionChildSession(id)) {
    mentions.onChildTurnInterrupted(id);
    return;
  }
  if (driver.meta(id)?.reviewOf) return;
  briefs.markInterrupted(id);
});
driver.on('session-reconciled', (id: string, ev: { phase: LiveState['phase']; error?: string; pendingCount: number; lastTurnAt?: number; turnStartedAt?: number; lastTurnStartedAt?: number; reply?: string; interrupted?: boolean }) => {
  if (mentions.isMentionChildSession(id)) {
    mentions.onChildSessionReconciled(id, ev);
    return;
  }
  if (driver.meta(id)?.reviewOf) return;
  briefs.reconcileOnAttach(id, ev);
});

function send(res: ServerResponse, event: string, data: string): void {
  res.write(`event: ${event}\ndata: ${data}\n\n`);
}

function sseHeaders(res: ServerResponse): void {
  res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-store', connection: 'keep-alive' });
  res.write(': ok\n\n');
}

async function openStream(id: string, req: IncomingMessage, res: ServerResponse): Promise<void> {
  // Register cleanup before any await: a close that happens earlier is never reported again.
  let closed = false;
  const cleanups: (() => void)[] = [];
  res.on('close', () => {
    closed = true;
    for (const fn of cleanups) fn();
  });

  const backend = driver.meta(id)?.backend;
  const usesItems = backend === 'codex' || backend === 'antigravity';
  const path = !driver.has(id) ? undefined : usesItems ? codexItemsPath(driver.sessionDir(id)) : ((await transcriptOf(id)) ?? drivenPath(id));
  if (closed) return;
  if (!path) return notFound(res);
  let file = path;

  const streamId = randomUUID();
  let transcript: TranscriptReader = withChildSessionEnrichment(
    id,
    usesItems ? codexReader(driver.sessionDir(id)) : new Transcript(file),
  );
  sseHeaders(res);
  send(res, 'hello', JSON.stringify({ streamId }));

  let polling = false;
  let again = false;
  let missing = false;
  const emit = (ev: ConversationEvent | undefined) => {
    if (!ev || closed) return;
    // Report a missing transcript once, not on every poll.
    if (ev.type === 'missing' && missing) return;
    missing = ev.type === 'missing';
    send(res, 'conversation', JSON.stringify(ev));
  };
  // A session Superspace just started has no transcript until its first message.
  const waitingForFile = () => {
    if (!driver.has(id) || existsSync(file)) return false;
    if (usesItems) return true;
    // A session started in a new worktree keeps its transcript under the worktree's folder,
    // which is known only once Claude Code reports it.
    const now = drivenPath(id);
    if (now && now !== file) {
      file = now;
      transcript = withChildSessionEnrichment(id, new Transcript(file));
      if (streams.has(streamId)) {
        streams.set(streamId, { sessionId: id, transcript, res });
      }
      return waitingForFile();
    }
    return true;
  };
  let watching = false;
  const watchFile = () => {
    if (watching || closed) return;
    try {
      const watcher = watch(file, () => void poll());
      cleanups.push(() => watcher.close());
      watching = true;
    } catch {
      // Not there yet, or unwatchable: the interval polls.
    }
  };
  const poll = async () => {
    if (waitingForFile()) return;
    watchFile();
    if (polling) {
      again = true;
      return;
    }
    polling = true;
    try {
      do {
        again = false;
        emit(await transcript.poll());
      } while (again && !closed);
    } catch {
      emit({ type: 'missing' });
    } finally {
      polling = false;
    }
  };

  if (waitingForFile()) {
    // A copy has no transcript of its own until its first message: show the original meanwhile.
    const original = await originalOf(driver.meta(id)!);
    let page: { entries: Entry[] } = { entries: [] };
    if (original) page = await new Transcript(original).load().catch(() => page);
    emit({ type: 'reset', entries: page.entries });
  } else {
    try {
      emit({ type: 'reset', ...(await transcript.load()) });
    } catch {
      emit({ type: 'missing' });
    }
  }
  if (driver.has(id)) emit({ type: 'live', live: liveOf(id), baseline: true });
  if (closed) return;
  // Register for live broadcasts ONLY after initial `reset` and baseline `live` snapshot have been sent,
  // so live updates never race ahead of reconnect baseline initialization.
  streams.set(streamId, { sessionId: id, transcript, res });
  cleanups.push(() => streams.delete(streamId));
  watchFile();
  const interval = setInterval(() => void poll(), 1000);
  const keepAlive = setInterval(() => send(res, 'ping', '{}'), 15_000);
  cleanups.push(() => clearInterval(interval), () => clearInterval(keepAlive));
}

/** Transcript of the subagent a tool call started, found through the subagents' meta files. */
async function subagentFile(sessionPath: string, toolUseId: string, agentId: string | null): Promise<string | undefined> {
  const dir = join(sessionPath.slice(0, -'.jsonl'.length), 'subagents');
  if (agentId && SESSION_ID.test(agentId)) return join(dir, `agent-${agentId}.jsonl`);
  let files: string[];
  try {
    files = (await readdir(dir)).filter((f) => f.endsWith('.meta.json'));
  } catch {
    return undefined;
  }
  for (const f of files) {
    try {
      const meta = JSON.parse(await readFile(join(dir, f), 'utf8'));
      if (meta?.toolUseId === toolUseId) return join(dir, f.replace(/\.meta\.json$/, '.jsonl'));
    } catch {
      // Skip unreadable meta files.
    }
  }
  return undefined;
}

// ---- HTTP -----------------------------------------------------------------------------

function json(res: ServerResponse, body: unknown, status = 200): void {
  res.writeHead(status, { 'content-type': 'application/json', 'cache-control': 'no-store' });
  res.end(JSON.stringify(body));
}

function notFound(res: ServerResponse): void {
  json(res, { error: 'not found' }, 404);
}

const MIME: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript',
  '.css': 'text/css',
  '.svg': 'image/svg+xml',
  '.wasm': 'application/wasm',
  '.json': 'application/json',
  '.webmanifest': 'application/manifest+json',
  '.png': 'image/png',
};

async function serveStatic(pathname: string, res: ServerResponse): Promise<void> {
  const dist = join(ROOT, 'dist');
  const file = normalize(join(dist, pathname === '/' ? 'index.html' : pathname));
  const target = file.startsWith(dist + '/') ? file : join(dist, 'index.html');
  try {
    const body = await readFile(target);
    const headers: Record<string, string> = { 'content-type': MIME[extname(target)] ?? 'application/octet-stream' };
    if (pathname === '/sw.js') {
      headers['cache-control'] = 'no-cache';
      headers['service-worker-allowed'] = '/';
    }
    res.writeHead(200, headers);
    res.end(body);
  } catch {
    try {
      // Read first: headers already sent can't become an error response.
      const index = await readFile(join(dist, 'index.html'));
      res.writeHead(200, { 'content-type': MIME['.html'] });
      res.end(index);
    } catch {
      res.writeHead(500).end('Run `npm run build` first, or use `npm run dev`.');
    }
  }
}

const MAX_BODY = 256 * 1024;
// Accommodates worst-case JSON escaping (\n, \uXXXX) for a valid 256 KiB UTF-8 artifact payload + envelope metadata;
// decoded UTF-8 byte length is enforced strictly at 256 KiB by Spaces.
const MAX_ARTIFACT_BODY = 2 * 1024 * 1024;
// Remote desktop RPC responses may carry a <= 1.5 MiB image (~2.0 MiB base64) + JSON envelope + AX elements.
const MAX_DESKTOP_REMOTE_RESPOND_BODY = 4 * 1024 * 1024;
// A message with attachments, base64-encoded (a third larger than the files).
const MAX_MESSAGE_BODY = 34 * 1024 * 1024;

function assertWriteAuth(req: IncomingMessage): void {
  // Only this app's own pages may act: other sites can't send mutations with our Origin.
  if (String(req.headers.origin ?? '') !== contextOf(req).origin) throw new DriveError(403, 'Forbidden origin');
  // Every change needs the install's key, which only paired browsers have.
  if (!matches(SECRET, req.headers['x-superspace-key'])) throw new DriveError(401, 'This browser isn’t paired with Superspace yet');
}

async function readRawBody(req: IncomingMessage, max: number): Promise<Buffer> {
  assertWriteAuth(req);
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    size += (chunk as Buffer).length;
    if (size > max) throw new DriveError(413, 'Too large');
    chunks.push(chunk as Buffer);
  }
  return chunks.length ? Buffer.concat(chunks) : Buffer.alloc(0);
}

async function readOriginCheckedJson(req: IncomingMessage, max = 4096): Promise<any> {
  if (String(req.headers.origin ?? '') !== contextOf(req).origin) throw new DriveError(403, 'Forbidden origin');
  if (!String(req.headers['content-type'] ?? '').startsWith('application/json')) throw new DriveError(415, 'Expected JSON');
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    size += (chunk as Buffer).length;
    if (size > max) throw new DriveError(413, 'Too large');
    chunks.push(chunk as Buffer);
  }
  try {
    return chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {};
  } catch {
    throw new DriveError(400, 'Invalid JSON');
  }
}

async function readJson(req: IncomingMessage, max = MAX_BODY): Promise<any> {
  assertWriteAuth(req);
  if (!String(req.headers['content-type'] ?? '').startsWith('application/json')) throw new DriveError(415, 'Expected JSON');
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    size += (chunk as Buffer).length;
    if (size > max) throw new DriveError(413, 'Too large');
    chunks.push(chunk as Buffer);
  }
  try {
    return chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {};
  } catch {
    throw new DriveError(400, 'Invalid JSON');
  }
}

/**
 * Paired + private-network (localhost or Tailscale Serve) JSON reader for native remote macOS
 * desktop execution bridge clients (`POST /api/desktop/remote/*`).
 * Requires the pairing key (`x-superspace-key`), strictly enforces same-origin if a browser Origin
 * or Sec-Fetch-Site header is present, and never allows public-internet callers.
 */
async function readPairedDesktopRemoteJson(req: IncomingMessage, max = MAX_BODY): Promise<any> {
  const ctx = contextOf(req);
  if (ctx.via !== 'local' && ctx.via !== 'tailnet') {
    throw new DriveError(403, 'Desktop remote execution requires localhost or Tailscale.');
  }
  if (req.headers.origin !== undefined && String(req.headers.origin) !== ctx.origin) {
    throw new DriveError(403, 'Forbidden origin');
  }
  const fetchSite = req.headers['sec-fetch-site'];
  if (typeof fetchSite === 'string' && fetchSite !== 'same-origin' && fetchSite !== 'none') {
    throw new DriveError(403, 'Forbidden cross-site request');
  }
  if (!matches(SECRET, req.headers['x-superspace-key'])) {
    throw new DriveError(401, 'This device isn’t paired with Superspace yet');
  }
  if (!String(req.headers['content-type'] ?? '').startsWith('application/json')) {
    throw new DriveError(415, 'Expected JSON');
  }
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    size += (chunk as Buffer).length;
    if (size > max) throw new DriveError(413, 'Too large');
    chunks.push(chunk as Buffer);
  }
  try {
    return chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {};
  } catch {
    throw new DriveError(400, 'Invalid JSON');
  }
}

/** Folders a new session may start in: where Oskar already works with Claude Code. */
async function knownFolders(): Promise<string[]> {
  const recent = new Map<string, number>();
  for (const s of JSON.parse(listJson) as SessionSummary[]) {
    if (s.cwd && !/\/(?:\.claude|\.superspace)\/worktrees\//.test(s.cwd)) recent.set(s.cwd, Math.max(recent.get(s.cwd) ?? 0, s.lastActivity));
  }
  // Claude Code's own record (per profile) of folders whose trust prompt was accepted (read only).
  for (const profile of listProfiles()) {
    try {
      const config = JSON.parse(await readFile(profileConfigFile(profile), 'utf8'));
      for (const [path, p] of Object.entries<any>(config?.projects ?? {})) {
        if (p?.hasTrustDialogAccepted === true && !recent.has(path)) recent.set(path, 0);
      }
    } catch {
      // No config: sessions alone decide.
    }
  }
  return [...recent.entries()].filter(([p]) => existsSync(p)).sort((a, b) => b[1] - a[1]).map(([p]) => p);
}

// Until a session has reported Claude Code's or Codex's own list.
const DEFAULT_MODELS: ModelOption[] = [
  { value: 'default', label: 'Default' },
  { value: 'opus', label: 'Opus' },
  { value: 'sonnet', label: 'Sonnet' },
  { value: 'haiku', label: 'Haiku' },
];
const DEFAULT_CODEX_MODELS: ModelOption[] = [{ value: 'default', label: 'Default' }];
const DEFAULT_AGY_MODELS: ModelOption[] = [{ value: 'default', label: 'Default' }];

const DEFAULT_PERMISSION_MODE_KEY = 'default_permission_mode';

/**
 * Reads the host-wide default permission mode for fresh UI-created sessions.
 * - Unset row -> `'super'` (Oskar's explicit default).
 * - Valid primary mode -> that mode.
 * - Malformed/corrupt value -> fails safe to `'default'` (never silently grants `'super'`).
 */
function readDefaultPermissionMode(): PermissionMode {
  const row = db.sql.prepare('SELECT value FROM agent_meta WHERE key = ?').get(DEFAULT_PERMISSION_MODE_KEY) as { value?: unknown } | undefined;
  if (!row) return 'super';
  if (typeof row.value === 'string' && PRIMARY_PERMISSION_MODES.includes(row.value as PrimaryPermissionMode)) {
    return row.value as PermissionMode;
  }
  return 'default';
}

function writeDefaultPermissionMode(mode: PrimaryPermissionMode, by: string): PermissionMode {
  db.sql.prepare('INSERT OR REPLACE INTO agent_meta (key, value) VALUES (?, ?)').run(DEFAULT_PERMISSION_MODE_KEY, mode);
  oplog('default-permission-mode', { permissionMode: mode, by });
  return mode;
}

async function startOptions(cwd?: string): Promise<StartOptions> {
  const [folders, profiles, codexProfiles, agyAuth] = await Promise.all([
    knownFolders().then((list) => list.map((path) => ({ path, git: inGitRepo(path) }))),
    profileAuth.options(),
    codexProfileAuth.options(),
    agyAuthStatus(),
  ]);
  const claudeModels = driver.models('claude') ?? DEFAULT_MODELS;
  const codexModels = driver.models('codex') ?? DEFAULT_CODEX_MODELS;
  const agyModels = driver.models('antigravity') ?? DEFAULT_AGY_MODELS;
  const mainClaude = profiles.find((p) => p.name === MAIN) ?? profiles[0];
  const anyClaudeReady = profiles.some((p) => p.ready);
  const mainCodex = codexProfiles.find((p) => p.name === MAIN) ?? codexProfiles[0];
  const anyCodexReady = codexProfiles.some((p) => p.ready);
  const backends: BackendOption[] = [
    {
      id: 'claude',
      label: 'Claude Code',
      ready: anyClaudeReady,
      ...(anyClaudeReady ? {} : { reason: mainClaude?.reason, login: mainClaude?.login }),
      models: claudeModels,
    },
    {
      id: 'codex',
      label: 'Codex',
      ready: anyCodexReady,
      ...(anyCodexReady ? {} : { reason: mainCodex?.reason, login: mainCodex?.login ?? 'codex login' }),
      models: codexModels,
    },
    { id: 'antigravity', label: 'Antigravity', ready: agyAuth.ok, ...(agyAuth.ok ? {} : { reason: agyAuth.reason, login: 'agy' }), models: agyModels },
  ];
  const localCommands = await discoverLocalCommands(cwd).catch(() => []);
  return {
    folders,
    models: claudeModels,
    commands: mergeCommands(driver.commands(undefined, cwd), localCommands),
    profiles,
    codexProfiles,
    backends,
    defaultPermissionMode: readDefaultPermissionMode(),
  };
}

function backendParamOf(body: any): BackendId | undefined {
  if (body?.backend === undefined) return undefined;
  if (typeof body.backend === 'string' && BACKENDS.includes(body.backend as BackendId)) return body.backend as BackendId;
  throw new DriveError(400, `Unknown backend: ${String(body.backend)}`);
}

function verifyBackendParamOf(raw: unknown): GoalVerifyChoice | undefined {
  if (raw === undefined) return undefined;
  if (raw === 'auto') return 'auto';
  if (typeof raw === 'string' && BACKENDS.includes(raw as BackendId)) return raw as BackendId;
  throw new DriveError(400, `Unknown verification backend: ${String(raw)}`);
}

/** The client's id for a request, which makes asking again safe; anything else is refused. */
function clientIdOf(body: any): string | undefined {
  if (body?.clientId === undefined) return undefined;
  if (typeof body.clientId === 'string' && /^[\w-]{8,64}$/.test(body.clientId)) return body.clientId;
  throw new DriveError(400, 'Invalid client id');
}

/** A profile named in a request body: one that exists for `backend`, or none (main). */
function profileOf(body: any, backend: BackendId = 'claude'): string | undefined {
  if (body?.profile === undefined || body.profile === MAIN) return undefined;
  if (!backendSupportsNamedProfiles(backend)) {
    const label = backend === 'antigravity' ? 'Antigravity' : backend;
    throw new DriveError(400, `${label} does not support named profiles`);
  }
  if (typeof body.profile !== 'string' || !PROFILE_NAME.test(body.profile) || !profileNamed(body.profile, backend)) {
    throw new DriveError(400, 'Unknown profile');
  }
  return body.profile;
}

/** Backend selector for profile management routes (`claude` default, plus `codex`). */
function profileBackendParamOf(body: any): 'claude' | 'codex' {
  const raw = body?.backend;
  if (raw === undefined || raw === 'claude') return 'claude';
  if (raw === 'codex') return 'codex';
  if (raw === 'antigravity' || raw === 'acp') {
    throw new DriveError(400, 'Antigravity does not support named profiles');
  }
  throw new DriveError(400, `Unknown backend: ${String(raw)}`);
}

/** Mode, model and effort from a request body; anything else is refused. */
function settingsOf(body: any): SessionSettings {
  const out: SessionSettings = {};
  if (body?.permissionMode !== undefined) {
    if (!PERMISSION_MODES.includes(body.permissionMode)) throw new DriveError(400, 'Unknown permission mode');
    out.permissionMode = body.permissionMode;
  }
  if (body?.effort === null) out.effort = undefined; // Back to Claude Code's default.
  else if (body?.effort !== undefined) {
    if (!EFFORTS.includes(body.effort)) throw new DriveError(400, 'Unknown effort');
    out.effort = body.effort;
  }
  if (body?.model !== undefined) {
    // An alias or a model id; never anything that could read as a flag.
    if (typeof body.model !== 'string' || !/^[\w.:\[\]-]{1,80}$/.test(body.model) || body.model.startsWith('-')) throw new DriveError(400, 'Unknown model');
    out.model = body.model;
  }
  return out;
}

/** The copy each imported conversation became, by the original's id (the latest, if imported twice). */
function importedCopies(): Map<string, string> {
  const copies = new Map<string, { id: string; at: number }>();
  for (const id of driver.ids()) {
    const meta = driver.meta(id)!;
    // Copies of Superspace's own sessions aren't imports.
    if (!meta.forkOf || driver.has(meta.forkOf)) continue;
    const was = copies.get(meta.forkOf);
    if (!was || meta.createdAt > was.at) copies.set(meta.forkOf, { id, at: meta.createdAt });
  }
  return new Map([...copies].map(([k, v]) => [k, v.id]));
}

/**
 * Imports one Claude app or terminal conversation, on Oskar's explicit pick: Superspace makes
 * its own branched copy (`--resume <id> --fork-session`), under the chosen profile, and never
 * writes the original. Refused while the original may still be running; unknown counts as
 * running. Asked again with the same client id, it returns the copy that request made; a
 * conversation imported already (or being imported) returns its copy, so there's one per conversation.
 */
/** Explicit cross-model session handoffs, serialized per clientId. */
const handoffs = new HandoffCoordinator(driver, async (id, meta) => {
  const usesItems = meta.backend === 'codex' || meta.backend === 'antigravity';
  if (usesItems) {
    const [page, summary, changes] = await Promise.all([
      new CodexTranscript(driver.sessionDir(id), { pageSize: 200 }).load().catch(() => ({ entries: [] as Entry[] })),
      readCodexSummary(driver.sessionDir(id)).catch(() => undefined),
      changesIn(meta.cwd).catch(() => undefined),
    ]);
    return {
      title: meta.title || summary?.title || meta.firstPrompt || 'Session',
      entries: page.entries,
      checklist: driver.checklist(id),
      changes,
    };
  }
  const path = await transcriptOf(id);
  const [page, summary, changes] = await Promise.all([
    path && existsSync(path) ? new Transcript(path, { pageSize: 200 }).load().catch(() => ({ entries: [] as Entry[] })) : Promise.resolve({ entries: [] as Entry[] }),
    path && existsSync(path) ? own.read(path).catch(() => undefined) : Promise.resolve(undefined),
    changesIn(meta.cwd).catch(() => undefined),
  ]);
  return {
    title: meta.title || summary?.title || meta.firstPrompt || 'Session',
    entries: page.entries,
    checklist: summary?.checklist,
    changes,
  };
});

/** Blind cross-model Second Opinion coordinator (strict read-only audits). */
const reviews = new ReviewCoordinator(driver, async (id, turn) => {
  const meta = driver.meta(id);
  if (!meta) throw new DriveError(404, 'Session not found');
  const usesItems = meta.backend === 'codex' || meta.backend === 'antigravity';
  const loadEntries = async (): Promise<{ title: string; entries: Entry[] }> => {
    if (usesItems) {
      const [page, summary] = await Promise.all([
        new CodexTranscript(driver.sessionDir(id), { pageSize: 200 }).load().catch(() => ({ entries: [] as Entry[] })),
        readCodexSummary(driver.sessionDir(id)).catch(() => undefined),
      ]);
      return { title: meta.title || summary?.title || meta.firstPrompt || 'Session', entries: page.entries };
    }
    const path = await transcriptOf(id);
    const [page, summary] = await Promise.all([
      path && existsSync(path) ? new Transcript(path, { pageSize: 200 }).load().catch(() => ({ entries: [] as Entry[] })) : Promise.resolve({ entries: [] as Entry[] }),
      path && existsSync(path) ? own.read(path).catch(() => undefined) : Promise.resolve(undefined),
    ]);
    return { title: meta.title || summary?.title || meta.firstPrompt || 'Session', entries: page.entries };
  };
  const [loaded, changes, workspaceChanges, cpList] = await Promise.all([
    loadEntries(),
    turn !== undefined
      ? checkpointDiff(meta.cwd, id, turn).catch(() => undefined)
      : changesIn(meta.cwd).catch(() => undefined),
    turn !== undefined ? changesIn(meta.cwd).catch(() => undefined) : Promise.resolve(undefined),
    listCheckpoints(meta.cwd, id).catch(() => undefined),
  ]);
  const checkpoints = cpList?.checkpoints ?? [];
  const latestCheckpointTurn = checkpoints.length ? checkpoints[checkpoints.length - 1]!.turn : undefined;
  return {
    title: loaded.title,
    entries: loaded.entries,
    changes,
    ...(workspaceChanges ? { workspaceChanges } : {}),
    latestCheckpointTurn,
    checkpointChanges: (t) => checkpointDiff(meta.cwd, id, t).catch(() => undefined),
    checkpointCreatedAt: async (t) => checkpoints.find((c) => c.turn === t)?.createdAt,
    desktopEvidence: (opts) => {
      const ev = desktopAgent.storyboard.buildEvidenceForBlindReview(id, opts);
      return ev.entries.length > 0 ? ev : undefined;
    },
    isArchived: (sid) => archive.has(sid),
  };
}, db);

/** Inline cross-model @Mentions coordinator (strict read-only sticky sidekicks). */
const mentions = new MentionCoordinator({
  driver,
  db,
  loadSource: async (id) => {
    const meta = driver.meta(id);
    if (!meta) throw new DriveError(404, 'Session not found');
    const usesItems = meta.backend === 'codex' || meta.backend === 'antigravity';
    const loadEntries = async (): Promise<{ title: string; entries: Entry[]; transcriptUnavailable?: boolean }> => {
      if (usesItems) {
        let transcriptUnavailable = false;
        const [page, summary] = await Promise.all([
          new CodexTranscript(driver.sessionDir(id), { pageSize: 200 }).load().catch(() => {
            transcriptUnavailable = true;
            return { entries: [] as Entry[] };
          }),
          readCodexSummary(driver.sessionDir(id)).catch(() => undefined),
        ]);
        return {
          title: meta.title || summary?.title || meta.firstPrompt || 'Session',
          entries: page.entries,
          ...(transcriptUnavailable ? { transcriptUnavailable: true } : {}),
        };
      }
      const ownPath = await transcriptOf(id);
      const resolvedPath =
        ownPath && existsSync(ownPath) ? ownPath : await originalOf(meta);
      if (!resolvedPath || !existsSync(resolvedPath)) {
        return {
          title: meta.title || meta.firstPrompt || 'Session',
          entries: [],
        };
      }
      let transcriptUnavailable = false;
      const [page, summary] = await Promise.all([
        new Transcript(resolvedPath, { pageSize: 200 }).load().catch(() => {
          transcriptUnavailable = true;
          return { entries: [] as Entry[] };
        }),
        own.read(resolvedPath).catch(() => undefined),
      ]);
      return {
        title: meta.title || summary?.title || meta.firstPrompt || 'Session',
        entries: page.entries,
        ...(transcriptUnavailable ? { transcriptUnavailable: true } : {}),
      };
    };
    const [loaded, changes] = await Promise.all([
      loadEntries(),
      changesIn(meta.cwd).catch(() => undefined),
    ]);
    return {
      title: loaded.title,
      entries: loaded.entries,
      ...(loaded.transcriptUnavailable ? { transcriptUnavailable: true } : {}),
      changes,
      isArchived: (sid) => archive.has(sid),
    };
  },
  modelsForBackend: (backend, profile) => {
    if (backend === 'codex') return driver.models('codex', profile) ?? DEFAULT_CODEX_MODELS;
    if (backend === 'antigravity') return driver.models('antigravity') ?? DEFAULT_AGY_MODELS;
    return driver.models('claude', profile) ?? DEFAULT_MODELS;
  },
  resolveProfile: (backend, requested) => {
    if (!requested || !backendSupportsNamedProfiles(backend)) return undefined;
    return profileOf({ profile: requested }, backend);
  },
  onUpdate: broadcastMentionsUpdated,
});

const goalPush = new GoalPushNotifier(push, db);

async function workingTreeDiffDigest(sessionId: string): Promise<string | undefined> {
  const cwd = driver.meta(sessionId)?.cwd;
  if (!cwd) return undefined;
  const changes = await changesIn(cwd).catch(() => undefined);
  // Fail closed whenever git inspection fails, reports an unstable/unreadable snapshot,
  // or is not a verifiable git working tree — never return a bogus hash over empty input!
  return computeChangesDiffDigest(changes);
}

async function workingTreeHeadOid(sessionId: string): Promise<string | undefined> {
  const cwd = driver.meta(sessionId)?.cwd;
  if (!cwd) return undefined;
  const repo = await findRepo(cwd).catch(() => undefined);
  if (!repo) return undefined;
  const head = await readHead(repo).catch(() => undefined);
  return head?.commit;
}

async function collectActiveWorktreePaths(excludeSessionId?: string): Promise<Set<string>> {
  const activeWorktreePaths = new Set<string>();
  for (const sid of driver.ids()) {
    if (excludeSessionId && sid === excludeSessionId) continue;
    const live = driver.live(sid);
    if (!live || live.phase === 'exited') continue;
    const scwd = driver.meta(sid)?.cwd;
    if (!scwd) continue;
    activeWorktreePaths.add(scwd);
    try {
      activeWorktreePaths.add(realpathSync(scwd));
    } catch {
      // Ignore missing path.
    }
    const repo = await findRepo(scwd).catch(() => undefined);
    if (repo?.root) {
      activeWorktreePaths.add(repo.root);
      try {
        activeWorktreePaths.add(realpathSync(repo.root));
      } catch {
        // Ignore missing path.
      }
    }
  }
  return activeWorktreePaths;
}

/** Host-owned Autonomous Goal Contract engine (bounded turns, no-progress guard, host check gate, opt-in blind audit). */
const goals = new GoalEngine({
  db,
  sendToSession: (sessionId, prompt, cid, assertBeforeWrite, opts) =>
    driver.send(sessionId, prompt, 'superspace', cid, undefined, {
      idleOnly: true,
      allowResume: opts?.allowResume ?? false,
      ...(opts?.allowFreshStarting ? { allowFreshStarting: true } : {}),
      ...(assertBeforeWrite ? { assertBeforeWrite } : {}),
    }),
  deliveryState: (sessionId, cid) => driver.delivery(sessionId, cid),
  isStopPending: (sessionId) => messaging.hasPendingStop(sessionId) || driver.isStopping(sessionId),
  interruptSession: (sessionId, by) => driver.interrupt(sessionId, by),
  sessionMeta: (sessionId) => driver.meta(sessionId),
  sessionLive: (sessionId) => liveOf(sessionId) ?? undefined,
  sessionLastTurn: (sessionId) => driver.lastTurn(sessionId),
  sessionNeedsHuman: (live) => Boolean(live && (live.pending.length > 0 || live.error || live.limit || live.agentNote)),
  reconcileAbandonedCohorts: (sessionId) => messaging.reconcileAbandonedCohortsForParent(sessionId),
  hasUnsettledWorkers: (sessionId, opts) => {
    if (missions.hasUnsettledCohortForParent(sessionId)) return true;
    const queuedMail = messaging.waiting(sessionId);
    if (queuedMail.length > 0) {
      const phase = driver.live(sessionId)?.phase;
      const allowNoticeOnly =
        opts?.allowExitedResume === true &&
        (phase === 'exited' || phase === 'idle') &&
        queuedMail.every((m) => m.kind === 'notice');
      if (!allowNoticeOnly) return true;
    }
    for (const id of driver.ids()) {
      const meta = driver.meta(id);
      if (!meta || meta.parent !== sessionId || meta.reviewOf) continue;
      const phase = driver.live(id)?.phase;
      if (phase === 'working' || phase === 'starting') return true;
    }
    return false;
  },
  sessionChecklist: (sessionId) => {
    const meta = driver.meta(sessionId);
    if (!meta) return undefined;
    if (meta.backend === 'codex' || meta.backend === 'antigravity') return driver.checklist(sessionId);
    try {
      const parsed = JSON.parse(listJson) as SessionSummary[];
      return parsed.find((s) => s.id === sessionId)?.checklist;
    } catch {
      return undefined;
    }
  },
  progressFingerprint: async (sessionId, checklist) => {
    const diffDigest = await workingTreeDiffDigest(sessionId);
    const hasher = createHash('sha256');
    hasher.update(`diff:${diffDigest ?? 'unavailable'}\n--\n`);
    if (checklist?.length) {
      for (const c of checklist) hasher.update(`${c.state}:${c.text}\n`);
    }
    return hasher.digest('hex').slice(0, 24);
  },
  diffDigest: (sessionId) => workingTreeDiffDigest(sessionId),
  headOid: (sessionId) => workingTreeHeadOid(sessionId),
  quotaStatus: (backend, profile) => {
    const snap = quotaTracker.snapshot();
    const normProfile = normalizeProfile(backend, profile);
    const match = snap.providers.find((p) => p.backend === backend && (p.profile ?? undefined) === normProfile);
    return match?.status ?? 'unknown';
  },
  quotaProvider: (backend, profile) => quotaTracker.get(backend, profile),
  availableBackends: async (opts) => {
    const [profiles, codexAuth, agyAuth] = await Promise.all([
      profileAuth.options().catch(() => []),
      codexAuthStatus().catch(() => ({ ok: false })),
      agyAuthStatus().catch(() => ({ ok: false })),
    ]);
    const out: BackendId[] = [];
    // Verify readiness specifically for the Claude profile that will be launched (defaulting to MAIN),
    // never letting an authenticated secondary profile trigger a logged-out Main profile launch!
    const targetClaudeProfile = opts?.claudeProfile || MAIN;
    if (profiles.some((p) => p.name === targetClaudeProfile && p.ready)) out.push('claude');
    if (codexAuth.ok) out.push('codex');
    if (agyAuth.ok) out.push('antigravity');
    return out;
  },
  runCheckCommand: async (goal, opts) => {
    const cwd = driver.meta(goal.sessionId)?.cwd;
    if (!cwd || !existsSync(cwd)) {
      throw new Error('Session working directory is unavailable for verification check.');
    }
    return runHostGoalCheckCommand({
      command: goal.checkCommand!,
      cwd,
      computeDiffDigest: () => workingTreeDiffDigest(goal.sessionId),
      guardedPaths: GUARDED,
      guardedFiles: GUARDED_FILES,
      sandbox: sandboxHost.goalCheckSandboxOptions(goal.sessionId, cwd),
      signal: opts?.signal,
      assertBeforeSpawn: opts?.assertBeforeSpawn,
    });
  },
  launchBlindAudit: async ({ goal, round, targetBackend, targetProfile, assertBeforeLaunch }) => {
    const desktopEvidence = desktopAgent.getReviewEvidence(goal.sessionId);
    const result = await reviews.startReview({
      sourceId: goal.sessionId,
      targetBackend,
      profile: targetProfile,
      clientId: `goal-audit-${goal.id.slice(0, 12)}-r${round}`,
      by: 'superspace',
      titlePrefix: `Goal audit #${round}`,
      assertBeforeStart: assertBeforeLaunch,
      hostGoalBrief: {
        objective: goal.objective,
        verification: goal.verification,
        constraints: goal.constraints,
        round,
        ...(goal.lastCheck ? { lastCheck: goal.lastCheck } : {}),
      },
      ...(desktopEvidence.entries.length > 0 ? { desktopEvidence } : {}),
    });
    const evidence = reviews.getReviewEvidence(result.id);
    scheduleList(0);
    return {
      auditorSessionId: result.id,
      backend: targetBackend,
      evidenceHeadOid: evidence?.evidenceHeadOid,
      evidenceDiffDigest: evidence?.evidenceDiffDigest,
    };
  },
  onChange: (sessionId) => scheduleGoalBroadcast(sessionId),
  onGoalTransition: (goal) => {
    // P2 #11: Recognize routine-owned Goals even before `routine_runs.goal_id` is persisted so an
    // early-completing quiet Goal never fires `goalPush.notify` prematurely (push notifications for
    // routine runs are emitted strictly from `routines.onRunSettled` after quiet/surfaced classification).
    if (routines.hasRunForGoal(goal.id) || goal.createdBy.startsWith('routine:')) {
      void routines.handleGoalTransition(goal).catch(() => {});
      return;
    }
    void goalPush.notify(goal).catch(() => {});
  },
});

/** Host-owned scheduled Routines engine (15s timer, Quota-Pace Guard, wall-clock cap, quiet-by-default surfacing). */
const routines = new RoutineScheduler({
  db,
  isAllowedCwd: async (realCwd, ctx) => {
    const home = realpathSync(homedir());
    const insideHome = realCwd === home || realCwd.startsWith(`${home}/`);
    const folders = await knownFolders().catch(() => []);
    // P1 #2: NEVER authorize a replaced symlink folder via `realpathSync(f)`! Only match genuine
    // non-symlink workspace roots (skipping any folder entry that is itself a symlink).
    const matchesKnownNonSymlink = folders.some((f) => {
      try {
        if (lstatSync(f).isSymbolicLink()) return false;
        const rf = realpathSync(f);
        return realCwd === rf || realCwd.startsWith(`${rf}/`);
      } catch {
        return false;
      }
    });
    if (matchesKnownNonSymlink) return true;
    if (ctx.callerSessionId) {
      const callerCwd = driver.meta(ctx.callerSessionId)?.cwd;
      if (callerCwd && existsSync(callerCwd)) {
        try {
          if (lstatSync(callerCwd).isSymbolicLink()) return false;
          const callerRoot = resolveProjectKey(callerCwd);
          if (callerRoot && !lstatSync(callerRoot).isSymbolicLink() && (realCwd === callerRoot || realCwd.startsWith(`${callerRoot}/`))) {
            return true;
          }
        } catch {
          // Ignore resolution failure.
        }
      }
      return false;
    }
    return insideHome;
  },
  quotaProvider: (backend, profile) => quotaTracker.get(backend, profile),
  isSessionBusy: (sessionId) => {
    const live = liveOf(sessionId);
    if (live && (live.phase === 'working' || live.phase === 'starting')) return true;
    const latestGoal = goals.getLatestGoalForSession(sessionId);
    return Boolean(
      latestGoal &&
        (latestGoal.status === 'active' ||
          latestGoal.status === 'verifying' ||
          latestGoal.status === 'paused' ||
          latestGoal.status === 'needs_human'),
    );
  },
  getGoal: (goalId) => goals.getGoal(goalId),
  isSessionAlive: (sessionId) => {
    if (!driver.has(sessionId)) return false;
    const live = liveOf(sessionId);
    return Boolean(live && live.phase !== 'exited');
  },
  hasSession: (sessionId) => driver.has(sessionId),
  stopRun: async ({ routine, run, reason }) => {
    const actor = `routine:${routine.id}`;
    if (run.goalId) {
      const g = goals.getGoal(run.goalId);
      if (g && (g.status === 'active' || g.status === 'verifying')) {
        await goals.stopGoal(run.goalId, actor, g.revision).catch(() => {});
      }
    }
    if (run.sessionId && driver.has(run.sessionId)) {
      const live = liveOf(run.sessionId);
      if (live && live.phase !== 'exited') {
        await driver.interrupt(run.sessionId, actor).catch(() => {});
      }
    }
    if (run.workId) {
      try {
        missions.work.updateWorkItem(run.workId, {
          status: 'blocked',
          blockedNote: reason || `Routine exceeded wall-clock budget (${Math.round(routine.maxWallMs / 60_000)}m).`,
          force: true,
          actor,
        });
        scheduleMissionBroadcast(routine.spaceId);
      } catch {
        // Ignore if work item was already archived.
      }
    }
  },
  launchRun: async ({ routine, runId, resolvedCwd }) => {
    const actor = `routine:${routine.id}`;
    // P1 #5: Fail closed when fresh_worktree mode targets a non-Git directory — never mutate original folder silently!
    if (routine.sessionMode === 'fresh_worktree' && !inGitRepo(resolvedCwd)) {
      throw new DriveError(400, 'Fresh worktree mode requires a Git repository.');
    }

    const { data: work } = missions.work.createWorkItem({
      spaceId: routine.spaceId,
      projectKey: resolveProjectKey(resolvedCwd) || routine.projectKey,
      cwd: resolvedCwd,
      title: routine.title,
      description: routine.prompt,
      creatorSession: actor,
      actor,
    });

    const configuredMode = readDefaultPermissionMode();
    const routinePermMode: PermissionMode = configuredMode === 'super' ? 'auto' : configuredMode;
    const settings: SessionSettings = {
      permissionMode: routinePermMode,
      ...(routine.model ? { model: routine.model } : {}),
    };

    let sessionId: string | undefined;
    let isFreshSession = false;
    let worktreePath: string | undefined;

    // P1 #3: Verify live rolling-session metadata (cwd, backend, profile, model, safe mode) before reusing.
    let canReuseRolling = false;
    if (
      routine.sessionMode === 'rolling_session' &&
      routine.rollingSessionId &&
      driver.has(routine.rollingSessionId) &&
      !archive.has(routine.rollingSessionId)
    ) {
      const rm = driver.meta(routine.rollingSessionId);
      const rmLive = liveOf(routine.rollingSessionId);
      if (rm && rm.cwd && existsSync(rm.cwd)) {
        try {
          const rmRealCwd = realpathSync(rm.cwd);
          const sameCwd = rmRealCwd === resolvedCwd;
          const sameBackend = (rm.backend ?? 'claude') === routine.backend;
          const sameProfile = (rm.profile ?? undefined) === (routine.profile ?? undefined);
          // P1 #3: Verify live model (`live.model` & `live.settings.model`) AND queued/live permission mode (never reuse `super`).
          const configuredModel = rmLive?.settings?.model ?? rm.settings?.model ?? undefined;
          const liveModel = rmLive?.model ?? configuredModel;
          const sameModel =
            routine.model === undefined
              ? configuredModel === undefined
              : configuredModel === routine.model || liveModel === routine.model;
          const safePerm =
            rm.settings?.permissionMode !== 'super' &&
            rmLive?.permissionMode !== 'super' &&
            rmLive?.settings?.permissionMode !== 'super';
          canReuseRolling = sameCwd && sameBackend && sameProfile && sameModel && safePerm;
        } catch {
          canReuseRolling = false;
        }
      }
    }

    if (canReuseRolling && routine.rollingSessionId) {
      sessionId = routine.rollingSessionId;
      missions.work.addLink({ workId: work.id, kind: 'thread', target: sessionId, role: 'builder', actor });
      missions.work.updateWorkItem(work.id, { delegateThread: sessionId, status: 'active', force: true, actor });
    } else {
      const wantsWorktree = routine.sessionMode === 'fresh_worktree';
      const attemptId = `rtn-${runId}`;
      missions.work.reserveForLaunch(work.id, attemptId);
      let committed = false;
      try {
        sessionId = await driver.start({
          cwd: resolvedCwd,
          backend: routine.backend,
          title: routine.title.slice(0, 120),
          by: actor,
          settings,
          worktree: wantsWorktree,
          profile: routine.profile,
          clientId: attemptId,
        });
        isFreshSession = true;
        const startedMeta = driver.meta(sessionId);
        if (startedMeta?.cwd && (startedMeta.worktree || isLinkedGitWorktreeSync(startedMeta.cwd))) {
          worktreePath = resolveWorktreeRootSync(startedMeta.cwd);
        }
        missions.work.commitLaunchReservation(work.id, attemptId, sessionId, {
          worktreePath,
          actor,
        });
        committed = true;
      } finally {
        if (!committed) {
          missions.work.releaseLaunchReservation(work.id, attemptId);
          missions.work.rollbackUncommittedWorkShell(work.id);
        }
      }
    }

    let goal;
    try {
      goal = await goals.createGoal(
        sessionId,
        routine.spaceId,
        {
          objective: routine.prompt,
          ...(routine.checkCommand ? { checkCommand: routine.checkCommand } : {}),
          maxTurns: routine.maxTurns,
          maxWallMs: routine.maxWallMs,
          workId: work.id,
          clientId: `rtn-goal-${runId}`,
        },
        actor,
        { allowFreshStarting: isFreshSession },
      );
    } catch (err) {
      // Surface failure cleanly on the linked WorkItem if a session was already committed.
      try {
        missions.work.updateWorkItem(work.id, {
          status: 'blocked',
          blockedNote: err instanceof Error ? err.message : String(err),
          force: true,
          actor,
        });
        scheduleMissionBroadcast(routine.spaceId);
      } catch {
        // Ignore secondary work update failure.
      }
      throw err;
    }

    scheduleMissionBroadcast(routine.spaceId);
    scheduleList(0);
    return {
      sessionId,
      goalId: goal.id,
      workId: work.id,
      ...(worktreePath ? { worktreePath } : {}),
    };
  },
  detectChanges: async ({ routine, run, goal }) => {
    // P1 #7: Prefer the session's live adopted `driver.meta(sessionId)?.cwd` over initial pre-adoption worktreePath.
    const liveMeta = driver.meta(goal.sessionId);
    const liveCwd = liveMeta?.cwd;
    const targetCwd = liveCwd ?? run.worktreePath ?? routine.cwd;
    if (!targetCwd || !existsSync(targetCwd)) {
      throw new Error(`Routine working directory unavailable: ${targetCwd || '(empty)'}`);
    }

    const resolvedWorktreePath =
      liveCwd && (liveMeta?.worktree || isLinkedGitWorktreeSync(liveCwd))
        ? resolveWorktreeRootSync(liveCwd)
        : run.worktreePath;

    // P1 #8: Fail closed (throw) on git inspection failure rather than silently auto-archiving!
    const uncommitted = await changesIn(targetCwd);
    if (!uncommitted.git) {
      if (routine.sessionMode === 'fresh_worktree') {
        throw new Error(uncommitted.note || 'Working directory is no longer a valid Git worktree.');
      }
      // For non-git rolling_session folders, surface conservatively rather than claiming zero changes.
      throw new Error(uncommitted.note || 'Cannot verify changes outside a Git repository.');
    }
    if (uncommitted.files.length > 0) {
      return { hasChanges: true, ...(resolvedWorktreePath ? { resolvedWorktreePath } : {}) };
    }
    // P1 #4: Any git warning/failure `note` alongside zero files fails conservatively (never auto-archive as clean).
    if (uncommitted.note && uncommitted.note.trim()) {
      throw new Error(uncommitted.note.trim());
    }

    // P2 #18: Pass storedBaseBranch so switching the main checkout branch never skews ahead-commit detection.
    const branch = await branchDiffIn(targetCwd, {
      ...(liveMeta?.baseBranch ? { storedBaseBranch: liveMeta.baseBranch } : {}),
    });
    if (!branch.git) {
      throw new Error(branch.note || 'Could not inspect branch diff for routine worktree.');
    }
    if (branch.isWorktree && branch.ahead > 0) {
      return { hasChanges: true, ...(resolvedWorktreePath ? { resolvedWorktreePath } : {}) };
    }
    if (branch.note && branch.note.trim()) {
      throw new Error(branch.note.trim());
    }
    return { hasChanges: false, ...(resolvedWorktreePath ? { resolvedWorktreePath } : {}) };
  },
  archiveWorkItem: (workId, actor) => {
    missions.work.archiveWorkItem(workId, { actor });
    scheduleMissionBroadcast();
    scheduleFlowBroadcast();
  },
  onRunSettled: (settled, goal) => {
    // Quiet-by-default: ONLY push-notify routine runs that actually surfaced or need the human!
    if (settled.status !== 'completed_quiet' && settled.status !== 'cancelled') {
      void goalPush.notify(goal).catch(() => {});
    }
  },
  onChange: () => {
    scheduleRoutinesBroadcast();
    scheduleFlowBroadcast();
  },
});

/** In-thread multi-model switching with delta_since_target_last_seen ping-pong handoffs. */
const threadSwitch = new ThreadSwitchService({
  db,
  driver,
  readEntries: async (id) => {
    const meta = driver.meta(id);
    if (!meta) return [];
    const usesItems = meta.backend === 'codex' || meta.backend === 'antigravity';
    if (usesItems) {
      const page = await new CodexTranscript(driver.sessionDir(id), { pageSize: 5000 }).load().catch(() => ({ entries: [] as Entry[] }));
      return page.entries;
    }
    const path = await transcriptOf(id);
    if (!path || !existsSync(path)) return [];
    const page = await new Transcript(path, { pageSize: 5000 }).load().catch(() => ({ entries: [] as Entry[] }));
    return page.entries;
  },
  readChanges: (cwd) => changesIn(cwd).catch(() => ({ git: false, files: [] })),
  readChecklist: async (id) => {
    const meta = driver.meta(id);
    if (!meta) return undefined;
    if (meta.backend === 'codex' || meta.backend === 'antigravity') return driver.checklist(id);
    const path = await transcriptOf(id);
    if (!path || !existsSync(path)) return undefined;
    const summary = await own.read(path).catch(() => undefined);
    return summary?.checklist;
  },
});

/** Imports in progress, by the original's id: a second request (another tap, another device) waits for the first. */
const importing = new Map<string, Promise<string>>();

async function importConversation(body: any, by: string): Promise<string> {
  const clientId = clientIdOf(body);
  if (!clientId) throw new DriveError(400, 'Invalid client id');
  const id = String(body?.id ?? '');
  if (!SESSION_ID.test(id)) throw new DriveError(400, 'Pick a conversation');
  const target = body?.profile === undefined ? undefined : (profileOf(body) ?? MAIN);
  const made = driver.startedBy(clientId);
  if (made) {
    if (made.forkOf !== id || (target && target !== (made.profile ?? MAIN))) throw new DriveError(409, 'That request id was already used for something else');
    return made.id;
  }
  if (driver.has(id)) throw new DriveError(409, 'That conversation is already one of Superspace’s sessions');
  // One copy per conversation: imported already (or being imported), it's that copy.
  const copy = importedCopies().get(id);
  if (copy) return copy;
  const pending = importing.get(id);
  if (pending) return pending;
  const started = importNew(id, body, by, clientId).finally(() => importing.delete(id));
  importing.set(id, started);
  return started;
}

async function importNew(id: string, body: any, by: string, clientId: string): Promise<string> {
  const from = body?.from === undefined || body.from === MAIN ? undefined : String(body.from);
  const found = await conversations.find(id, from);
  if (!found) throw new DriveError(404, 'That conversation isn’t there any more');
  await checkStopped(id, found.path, 'import');
  const info = await conversations.read(found.path);
  if (!info?.cwd || !existsSync(info.cwd)) throw new DriveError(400, 'The conversation’s folder is gone');
  const profile = body?.profile === undefined ? (found.profile.name === MAIN ? undefined : found.profile.name) : profileOf(body);
  // In another profile, or when it ended up in another folder (a worktree) than the one its
  // transcript is kept under, Claude Code resumes it by its transcript's path, reading that file only.
  const sameFolder = dirname(found.path).endsWith(`/${slugOf(info.cwd)}`);
  const forkPath = (profile ?? MAIN) === found.profile.name && sameFolder ? undefined : found.path;
  const copy = await driver.start({ cwd: info.cwd, forkOf: id, forkPath, source: found.path, profile, title: info.title?.slice(0, 160), by, clientId });
  oplog('session-imported', { session: copy, profile: profile ?? MAIN, by });
  return copy;
}

/**
 * Checks whether landing a worktree branch onto `mainRoot` would conflict with a live or busy
 * session. Uses the stricter live-runner policy on `mainRoot` (even idle runners block landing
 * because `git merge --ff-only` updates the main working tree) and refuses any busy or sibling
 * live runner in `sourceRoot`.
 */
async function findBusyFinishCheckout(
  currentSessionId: string,
  mainRoot: string,
  sourceRoot: string,
): Promise<string | undefined> {
  for (const sid of driver.ids()) {
    const live = driver.live(sid);
    const isLive = Boolean(live && live.phase !== 'exited');
    const busy = await driver.isBusy(sid);
    if (!isLive && !busy) continue;
    const scwd = driver.meta(sid)?.cwd;
    if (!scwd) continue;
    const otherRepo = await findRepo(scwd).catch(() => undefined);
    if (!otherRepo) continue;
    let otherRoot: string;
    try {
      otherRoot = realpathSync(otherRepo.root);
    } catch {
      continue;
    }
    if (otherRoot === mainRoot) {
      return busy
        ? 'Wait for the active session running in the main checkout to finish before landing.'
        : 'Stop the live session open on the main checkout before landing into it.';
    }
    if (otherRoot === sourceRoot) {
      if (busy) return 'Wait for the active turn in this worktree to finish before landing.';
      if (sid !== currentSessionId) return 'Another live session is attached to this worktree. Stop it before landing.';
    }
  }
  return undefined;
}

async function handlePost(req: IncomingMessage, res: ServerResponse, parts: string[]): Promise<void> {
  // Single-use pairing redemption (called by an unpaired browser on localhost or Tailscale; Origin-checked + lockout-protected).
  if (parts[1] === 'pair' && parts[2] === 'redeem' && parts.length === 3) {
    const body = await readOriginCheckedJson(req, 4096);
    const by = contextOf(req).by;
    const result = pairing.redeem({ code: body?.code, token: body?.token, clientKey: by });
    if (!result.ok) {
      if (result.lockoutJustTriggered) {
        oplogThrottled('pair-lockout', `${result.lockoutScope ?? 'client'}:${by}`, {
          by,
          scope: result.lockoutScope,
        }, 30_000);
      }
      return json(res, { error: result.error }, result.status);
    }
    oplog('pair-redeemed', { by, ticketId: result.ticketId });
    return json(res, { ok: true, key: SECRET });
  }
  // Raw audio upload for local Metal Whisper voice transcription (strictly bounded at 15 MiB).
  if (parts[1] === 'transcribe' && parts.length === 2) {
    const audio = await readRawBody(req, MAX_AUDIO_BYTES);
    const contentType = typeof req.headers['content-type'] === 'string' ? req.headers['content-type'] : undefined;
    const hint = typeof req.headers['x-superspace-hint'] === 'string' ? req.headers['x-superspace-hint'] : undefined;
    try {
      const result = await transcribeAudio(audio, contentType, { hint });
      return json(res, result);
    } catch (err) {
      if (err instanceof TranscribeError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  // 3-Stage FastCU relay (BiencWhen 22.7M gate + post-trained Valen-2B /v1/decisions & /v1/systemone).
  // Strictly localhost/Tailscale paired-client auth -> loopback-only sidecar (`fastcu-service.json`, 0600).
  if (
    parts[1] === 'desktop'
    && parts[2] === 'fast-cu'
    && parts.length === 4
    && (parts[3] === 'screen' || parts[3] === 'step' || parts[3] === 'audio' || parts[3] === 'vision')
  ) {
    const endpoint = parts[3];
    const bodyLimit = endpoint === 'vision' ? 1_500_000 : endpoint === 'screen' ? 512 * 1024 : 256 * 1024;
    const fastBody = await readPairedDesktopRemoteJson(req, bodyLimit);
    if (!fastBody || typeof fastBody !== 'object') {
      return json(res, { ok: false, error: 'Invalid fast-cu payload.' }, 400);
    }

    const resolveLoopbackFastCU = async (): Promise<{ baseUrl: string; token: string } | null> => {
      const validateLoopbackBase = (rawUrl: unknown, rawToken: unknown): { baseUrl: string; token: string } | null => {
        if (typeof rawUrl !== 'string' || typeof rawToken !== 'string') return null;
        const token = rawToken.trim();
        if (!token) return null;
        try {
          const u = new URL(rawUrl.trim());
          if (u.protocol !== 'http:') return null;
          if (u.hostname !== '127.0.0.1' && u.hostname !== 'localhost' && u.hostname !== '[::1]') return null;
          return { baseUrl: `${u.protocol}//${u.host}`, token };
        } catch {
          return null;
        }
      };

      const fromEnv = validateLoopbackBase(process.env.SUPERSPACE_FASTCU_URL, process.env.SUPERSPACE_FASTCU_TOKEN);
      if (fromEnv) return fromEnv;

      const discoveryFile = join(STATE_DIR, 'fastcu-service.json');
      try {
        const st = statSync(discoveryFile);
        if (!st.isFile() || (st.mode & 0o077) !== 0) return null;
        const parsed = JSON.parse(await readFile(discoveryFile, 'utf8'));
        return validateLoopbackBase(parsed?.url, parsed?.token);
      } catch {
        return null;
      }
    };

    const fastCfg = await resolveLoopbackFastCU();
    if (!fastCfg) {
      return json(res, { ok: false, error: 'fastcu_service_not_running' }, 503);
    }

    const t0 = Date.now();
    try {
      const upstream = await fetch(`${fastCfg.baseUrl}/v1/${endpoint}`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${fastCfg.token}`,
        },
        redirect: 'error',
        signal: AbortSignal.timeout(endpoint === 'vision' ? 5000 : 4000),
        body: JSON.stringify(fastBody),
      });
      if (!upstream.ok) {
        return json(res, { ok: false, error: `fastcu_upstream_http_${upstream.status}` }, 502);
      }
      const data = (await upstream.json()) as Record<string, unknown>;
      const elapsedMs = Date.now() - t0;
      if (
        endpoint === 'step'
        || endpoint === 'vision'
        || (endpoint === 'audio' && typeof data.action === 'string' && !data.action.startsWith('@'))
      ) {
        oplog('desktop-fast-cu', {
          endpoint,
          action: endpoint === 'vision'
            ? (data.found ? 'vision_bbox' : 'vision_miss')
            : (typeof data.action === 'string' ? data.action.slice(0, 48) : 'unknown'),
          stage: endpoint === 'vision' ? 'valen_vision' : (typeof data.stage === 'string' ? data.stage : 'unknown'),
          firedMid: Boolean(data.firedMid),
          earlybirdMs: typeof data.earlybirdMs === 'number' ? data.earlybirdMs : 0,
          biencMs: typeof data.biencMs === 'number' ? data.biencMs : 0,
          valenMs: typeof data.valenMs === 'number' ? data.valenMs : 0,
          elapsedMs,
          by: contextOf(req).by,
        });
      }
      return json(res, { ok: true, ...data, proxyElapsedMs: elapsedMs });
    } catch {
      return json(res, { ok: false, error: 'fastcu_service_unreachable' }, 503);
    }
  }
  // Dedicated device-bound Tailscale/localhost remote desktop execution channel (NEVER clientDevices.ts broadcast!).
  if (parts[1] === 'desktop' && parts[2] === 'remote' && parts.length === 4) {
    const action = parts[3];
    const maxBytes = action === 'respond' ? MAX_DESKTOP_REMOTE_RESPOND_BODY : MAX_BODY;
    const remoteBody = await readPairedDesktopRemoteJson(req, maxBytes);
    const remoteCtx = contextOf(req);
    const remoteBy = remoteCtx.by;
    try {
      if (action === 'register') {
        const rawDeviceId = typeof remoteBody?.deviceId === 'string' ? remoteBody.deviceId.trim() : '';
        const bodyLabel =
          typeof remoteBody?.label === 'string' && remoteBody.label.trim() ? remoteBody.label.trim() : undefined;
        const bodyDeviceName =
          typeof remoteBody?.deviceName === 'string' && remoteBody.deviceName.trim()
            ? remoteBody.deviceName.trim()
            : undefined;
        const tailnetName = remoteCtx.device?.name?.trim() || undefined;
        const registryName = rawDeviceId
          ? clientDevices.listOnline().find((d) => d.deviceId === rawDeviceId)?.deviceName
          : undefined;
        const resolvedLabel = bodyLabel ?? bodyDeviceName ?? tailnetName ?? registryName;
        const reg = desktopBridge.registerRemoteClient({
          deviceId: typeof remoteBody?.deviceId === 'string' ? remoteBody.deviceId : '',
          ...(resolvedLabel ? { label: resolvedLabel } : {}),
          ...(bodyDeviceName ? { deviceName: bodyDeviceName } : {}),
          capabilities: remoteBody?.capabilities,
          idleTimeoutMs:
            typeof remoteBody?.idleTimeoutMs === 'number' && Number.isFinite(remoteBody.idleTimeoutMs)
              ? remoteBody.idleTimeoutMs
              : undefined,
        });
        oplog('desktop-remote-register', {
          deviceId: reg.deviceId,
          ...(resolvedLabel ? { label: resolvedLabel } : {}),
          by: remoteBy,
        });
        return json(res, reg);
      }
      if (action === 'poll') {
        const polled = await desktopBridge.pollRemoteClient({
          deviceId: typeof remoteBody?.deviceId === 'string' ? remoteBody.deviceId : '',
          remoteToken: typeof remoteBody?.remoteToken === 'string' ? remoteBody.remoteToken : '',
          timeoutMs:
            typeof remoteBody?.timeoutMs === 'number' && Number.isFinite(remoteBody.timeoutMs)
              ? remoteBody.timeoutMs
              : undefined,
          capabilities: remoteBody?.capabilities,
        });
        return json(res, polled);
      }
      if (action === 'respond') {
        const ack = desktopBridge.respondRemoteClient({
          deviceId: typeof remoteBody?.deviceId === 'string' ? remoteBody.deviceId : '',
          remoteToken: typeof remoteBody?.remoteToken === 'string' ? remoteBody.remoteToken : '',
          reqId: typeof remoteBody?.reqId === 'string' ? remoteBody.reqId : '',
          ok: remoteBody?.ok === true,
          result: remoteBody?.result,
          error: typeof remoteBody?.error === 'string' ? remoteBody.error : undefined,
          status: typeof remoteBody?.status === 'number' ? remoteBody.status : undefined,
          code: typeof remoteBody?.code === 'string' ? remoteBody.code : undefined,
        });
        return json(res, ack);
      }
      return notFound(res);
    } catch (err) {
      if (err instanceof DesktopControlError) {
        return json(res, { error: err.message, ...(err.code ? { code: err.code } : {}) }, err.status);
      }
      throw err;
    }
  }
  // Ephemeral in-memory mobile/web approval crop upload (paired local/Tailscale client only; ZERO disk persistence).
  if (parts[1] === 'desktop' && parts[2] === 'approvals' && parts[4] === 'crop' && parts.length === 5) {
    const cropBody = await readPairedDesktopRemoteJson(req, MAX_ARTIFACT_BODY);
    let requestId = '';
    try {
      requestId = decodeURIComponent(parts[3] ?? '');
    } catch {
      return json(res, { error: 'Invalid requestId' }, 400);
    }
    const mimeType =
      cropBody?.mimeType === 'image/jpeg' ||
      cropBody?.mimeType === 'image/png' ||
      cropBody?.mimeType === 'image/webp'
        ? cropBody.mimeType
        : 'image/jpeg';
    const imageBase64 = typeof cropBody?.imageBase64 === 'string' ? cropBody.imageBase64.trim() : '';
    if (!imageBase64 || !/^[A-Za-z0-9+/]+={0,2}$/.test(imageBase64)) {
      return json(res, { error: 'Provide a valid base64 imageBase64 string.' }, 400);
    }
    const decoded = Buffer.from(imageBase64, 'base64');
    if (decoded.byteLength <= 0 || decoded.byteLength > MAX_EPHEMERAL_CROP_BYTES) {
      return json(res, { error: `Approval crop must be between 1 and ${MAX_EPHEMERAL_CROP_BYTES} bytes.` }, 413);
    }
    try {
      const saved = desktopApprovalCrops.set({
        requestId,
        sessionId: typeof cropBody?.sessionId === 'string' ? cropBody.sessionId : undefined,
        grantId: typeof cropBody?.grantId === 'string' ? cropBody.grantId : undefined,
        mimeType,
        data: decoded,
        width: typeof cropBody?.width === 'number' ? cropBody.width : undefined,
        height: typeof cropBody?.height === 'number' ? cropBody.height : undefined,
      });
      return json(res, {
        ok: true,
        requestId: saved.requestId,
        bytes: saved.data.byteLength,
        expiresAt: saved.expiresAt,
      });
    } catch (err) {
      if (err instanceof DesktopControlError) {
        return json(res, { error: err.message, ...(err.code ? { code: err.code } : {}) }, err.status);
      }
      throw err;
    }
  }
  // Messages may carry attachments; artifact content may be up to 256 KiB plus JSON overhead.
  const withFiles = parts[1] === 'sessions' && (parts.length === 2 || (parts.length === 4 && parts[3] === 'messages'));
  const isArtifactWrite =
    (parts[1] === 'spaces' && parts[3] === 'artifacts' && (parts.length === 4 || parts.length === 5)) ||
    parts[1] === 'widgets';
  const body = await readJson(req, withFiles ? MAX_MESSAGE_BODY : isArtifactWrite ? MAX_ARTIFACT_BODY : MAX_BODY);
  const by = contextOf(req).by;
  if (parts[1] === 'pair' && parts.length === 3) {
    if (parts[2] === 'create') {
      const replaceId = typeof body?.replaceId === 'string' && body.replaceId.trim() ? body.replaceId.trim() : undefined;
      const ticket = pairing.create({ replaceId });
      // Only advertise a Tailscale HTTPS QR URL when THIS host instance is actually serving over Tailscale Serve.
      const serveActive = SERVE_SOCKET !== 'off' && serveServer.listening;
      const self = serveActive ? await tailnet.self().catch(() => undefined) : undefined;
      const tailnetBase = self
        ? `https://${SERVE_PUBLIC_PORT ? `${self.dnsName}:${SERVE_PUBLIC_PORT}` : self.dnsName}`
        : undefined;
      const base = tailnetBase ?? contextOf(req).origin;
      const url = `${base}/#pair-code=${ticket.token}`;
      const remoteReachable = Boolean(tailnetBase);
      oplog('pair-created', { by, ticketId: ticket.id, viaTailnet: remoteReachable });
      return json(res, {
        id: ticket.id,
        code: ticket.code,
        displayCode: ticket.displayCode,
        url,
        tailnetUrl: tailnetBase,
        remoteReachable,
        expiresAt: ticket.expiresAt,
        ttlMs: ticket.ttlMs,
      });
    }
    if (parts[2] === 'cancel') {
      const id = typeof body?.id === 'string' && body.id.trim() ? body.id.trim() : undefined;
      pairing.cancel(id);
      return json(res, { ok: true });
    }
    return notFound(res);
  }
  if (parts[1] === 'push' && parts.length === 3) {
    if (parts[2] === 'subscribe') {
      try {
        return json(res, { ok: true, ...push.subscribe(body?.subscription, by) });
      } catch (err) {
        throw new DriveError(400, err instanceof Error ? err.message : 'Invalid push subscription');
      }
    }
    if (parts[2] === 'unsubscribe') {
      const endpoint = typeof body?.endpoint === 'string' ? body.endpoint.trim() : '';
      return json(res, { ok: true, ...push.unsubscribe(endpoint) });
    }
    if (parts[2] === 'test') {
      const targetEndpoint = typeof body?.endpoint === 'string' && body.endpoint.trim() ? body.endpoint.trim() : undefined;
      const result = await push.sendPing({ test: true }, { force: true, targetEndpoint });
      return json(res, { ok: true, ...result });
    }
    return notFound(res);
  }
  if (parts[1] === 'sandbox' && parts[2] === 'held' && parts.length === 5 && parts[4] === 'resolve') {
    let heldId: string;
    try {
      heldId = decodeURIComponent(parts[3] ?? '').trim();
    } catch {
      throw new DriveError(400, 'Invalid sandbox held request id');
    }
    if (!heldId) throw new DriveError(400, 'Invalid sandbox held request id');
    const decision = body?.decision;
    if (!isHeldDecisionScope(decision)) {
      throw new DriveError(
        400,
        'decision must be one of allow_once, allow_session, allow_project, allow_global, deny, deny_always',
      );
    }
    const reason = typeof body?.reason === 'string' && body.reason.trim() ? body.reason.trim().slice(0, 500) : undefined;
    const ok = sandboxHost.resolveHeld(heldId, decision, by, reason);
    if (!ok) throw new DriveError(404, 'Held sandbox request not found or already resolved');
    return json(res, { ok: true, id: heldId, decision });
  }
  if (parts[1] === 'flow' && parts[2] === 'approve' && parts.length === 3) {
    const requestId = typeof body?.requestId === 'string' ? body.requestId.trim() : '';
    const sessionId = typeof body?.sessionId === 'string' && body.sessionId.trim() ? body.sessionId.trim() : undefined;
    if (!requestId) throw new DriveError(400, 'Missing requestId');
    const { answer, explicitDecision } = parseApprovalPayload(body);
    const expectedRevision =
      typeof body?.expectedRevision === 'string' && body.expectedRevision.trim()
        ? body.expectedRevision.trim()
        : undefined;
    if (parseSandboxRequestId(requestId)) {
      const result = sandboxHost.resolveFromSessionAnswer(sessionId, requestId, answer, by, {
        expectedRevision,
        explicitDecision,
      });
      return json(res, { ...result, confirmed: true });
    }
    if (!sessionId || !SESSION_ID.test(sessionId)) throw new DriveError(400, 'Missing valid sessionId');
    const outcome = await driver.answer(sessionId, requestId, answer, by, { expectedRevision });
    desktopApprovalCrops.delete(requestId);
    return json(res, { ok: true, confirmed: outcome.confirmed }, outcome.confirmed ? 200 : 202);
  }
  if (parts[1] === 'flow' && parts[2] === 'snooze' && parts.length === 3) {
    const snooze = flowSnoozes.snooze({
      itemId: body?.itemId,
      revision: body?.revision,
      durationMs: body?.durationMs,
      expectedSnoozeVersion: body?.expectedSnoozeVersion,
    });
    scheduleNextSnoozeWake();
    scheduleFlowBroadcast();
    return json(res, { ok: true, snooze });
  }
  if (parts[1] === 'goals' && parts.length === 4) {
    const goalId = parts[2];
    const act = parts[3];
    if (!SESSION_ID.test(goalId)) throw new DriveError(404, 'Goal not found');
    const expectedRevision = typeof body?.revision === 'number' && Number.isInteger(body.revision) ? body.revision : undefined;
    if (act === 'pause') return json(res, { goal: goals.pauseGoal(goalId, by, expectedRevision, typeof body?.reason === 'string' ? body.reason : undefined) });
    if (act === 'resume') return json(res, { goal: await goals.resumeGoal(goalId, by, expectedRevision) });
    if (act === 'stop') return json(res, { goal: await goals.stopGoal(goalId, by, expectedRevision) });
    return notFound(res);
  }
  if (parts[1] === 'swiftui' && parts[2] === 'simulators' && parts[3] === 'grants' && parts.length === 4) {
    const sessionId = typeof body?.sessionId === 'string' ? body.sessionId.trim() : '';
    const udid = typeof body?.udid === 'string' ? body.udid.trim() : '';
    const ttlMs = typeof body?.ttlMs === 'number' && Number.isFinite(body.ttlMs) ? body.ttlMs : undefined;
    const isSessionEligible = (sid: string): boolean => {
      if (!sid || !SESSION_ID.test(sid) || !driver.has(sid) || archive.has(sid)) return false;
      const live = driver.live(sid);
      return live?.phase !== 'exited';
    };
    if (!isSessionEligible(sessionId)) {
      throw new DriveError(409, 'Session is not active or has been archived/exited.');
    }
    const sims = await listSimulators();
    // Re-check session eligibility right before issuance so grant creation cannot race session exit/archival.
    if (!isSessionEligible(sessionId)) {
      throw new DriveError(409, 'Session ended or was archived before Simulator grant could be issued.');
    }
    const deviceName = sims.find((d) => d.udid.toUpperCase() === udid.toUpperCase())?.name;
    const grant = simGrants.grant({ sessionId, udid, deviceName, ttlMs });
    oplog('swiftui-sim-grant-create', { id: grant.id, sessionId, udid, expiresAt: grant.expiresAt, by });
    return json(res, { grant });
  }
  if (parts[1] === 'desktop' && parts[2] === 'grants' && parts.length === 3) {
    const sessionId = typeof body?.sessionId === 'string' ? body.sessionId.trim() : '';
    const isSessionEligible = (sid: string): boolean => {
      if (!sid || !SESSION_ID.test(sid) || !driver.has(sid) || archive.has(sid)) return false;
      const live = driver.live(sid);
      return live?.phase !== 'exited';
    };
    if (!isSessionEligible(sessionId)) {
      throw new DriveError(409, 'Session is not active or has been archived/exited.');
    }
    try {
      const grant = desktopGrants.grant({
        sessionId,
        deviceId: typeof body?.deviceId === 'string' ? body.deviceId : '',
        posture: body?.posture,
        appName: typeof body?.appName === 'string' ? body.appName : undefined,
        bundleId: typeof body?.bundleId === 'string' ? body.bundleId : undefined,
        pid: typeof body?.pid === 'number' ? body.pid : undefined,
        windowId: typeof body?.windowId === 'number' ? body.windowId : undefined,
        allowFocusEscalation:
          typeof body?.allowFocusEscalation === 'boolean' ? body.allowFocusEscalation : undefined,
        delegatable: body?.delegatable !== undefined ? body.delegatable : undefined,
        ttlMs: typeof body?.ttlMs === 'number' && Number.isFinite(body.ttlMs) ? body.ttlMs : undefined,
      });
      oplog('desktop-grant-create', {
        id: grant.id,
        sessionId: grant.sessionId,
        deviceId: grant.deviceId,
        posture: grant.posture,
        appName: grant.appName,
        delegatable: grant.delegatable,
        expiresAt: grant.expiresAt,
        by,
      });
      return json(res, { grant });
    } catch (err) {
      if (err instanceof DesktopControlError) {
        return json(res, { error: err.message, ...(err.code ? { code: err.code } : {}) }, err.status);
      }
      throw err;
    }
  }
  if (parts[1] === 'desktop' && parts[2] === 'pointer-lease' && parts[3] === 'release' && parts.length === 4) {
    const deviceId = typeof body?.deviceId === 'string' ? body.deviceId.trim() : '';
    if (body?.deviceId !== undefined && !DESKTOP_DEVICE_ID_RE.test(deviceId)) {
      throw new DriveError(400, 'Provide a valid deviceId.');
    }
    const sessionId = typeof body?.sessionId === 'string' && body.sessionId.trim() ? body.sessionId.trim() : undefined;
    const grantId = typeof body?.grantId === 'string' && body.grantId.trim() ? body.grantId.trim() : undefined;
    const released = deviceId
      ? desktopGrants.releasePointerLease(deviceId, sessionId, grantId)
        ? 1
        : 0
      : desktopGrants.releaseAllPointerLeases();
    oplog('desktop-pointer-lease-release', {
      ...(deviceId ? { deviceId } : {}),
      ...(sessionId ? { sessionId } : {}),
      ...(grantId ? { grantId } : {}),
      released,
      by,
    });
    return json(res, { ok: true, released });
  }
  if (parts[1] === 'desktop' && (parts[2] === 'stop' || parts[2] === 'emergency-stop') && parts.length === 3) {
    const revoked = desktopGrants.revokeAll();
    const cancelledApprovals = driver.cancelHostApprovals(undefined, 'emergency_stop');
    const notifiedClients = desktopBridge.notifyReleaseAllConnected('emergency_stop');
    const clearedCrops = desktopApprovalCrops.clearAll();
    oplog('desktop-emergency-stop', { revoked, cancelledApprovals, notifiedClients, clearedCrops, by });
    return json(res, { ok: true, revoked, cancelledApprovals, notifiedClients, clearedCrops });
  }
  if (parts[1] === 'swiftui' && parts[2] === 'simulators' && parts[3] === 'action' && parts.length === 4) {
    const udid = typeof body?.udid === 'string' ? body.udid.trim() : '';
    const action =
      body?.action === 'boot' || body?.action === 'open' || body?.action === 'appearance' || body?.action === 'screenshot'
        ? body.action
        : undefined;
    if (!udid || !action) throw new DriveError(400, 'Provide valid udid and action ("boot" | "open" | "appearance" | "screenshot").');
    // Allow authenticated remote Tailscale clients to grab Simulator screenshots & appearance sync; keep GUI `open` local-only.
    if (action === 'open' && contexts.get(req)?.via !== 'local') {
      throw new DriveError(403, 'Opening Simulator.app is local-only on the host Mac.');
    }
    const appearance = body?.appearance === 'light' ? 'light' : body?.appearance === 'dark' ? 'dark' : undefined;
    try {
      const result = await performSimulatorAction({ udid, action, appearance, lifecycle: simLifecycle });
      return json(res, result);
    } catch (err) {
      if (err instanceof SimHostError) throw new DriveError(err.status, err.message);
      throw new DriveError(400, err instanceof Error ? err.message : 'Simulator action failed.');
    }
  }
  if (parts[1] === 'swiftui' && parts[2] === 'simulators' && parts[3] === 'stream') {
    if (parts[4] === 'start' && parts.length === 5) {
      const udid = typeof body?.udid === 'string' ? body.udid.trim() : '';
      if (!udid) throw new DriveError(400, 'Provide a valid Simulator udid.');
      try {
        simLifecycle.touchActivity(udid);
        const started = simStreams.start({
          udid,
          appearance: body?.appearance === 'light' ? 'light' : 'dark',
        });
        oplog('swiftui-sim-stream-start', { udid, runId: started.runId, by });
        return json(res, started);
      } catch (err) {
        throw new DriveError(400, err instanceof Error ? err.message : 'Could not start headless Simulator stream.');
      }
    }
    if (parts.length === 6 && parts[5] === 'input') {
      const runId = parts[4] ?? '';
      const event = body as SimulatorStreamInputEvent;
      if (!runId || !event || typeof event.type !== 'string') {
        throw new DriveError(400, 'Invalid simulator input event.');
      }
      const ok = simStreams.sendInput(runId, event);
      if (!ok) return json(res, { ok: false, error: 'Simulator stream is not active.' }, 404);
      return json(res, { ok: true });
    }
    if (parts.length === 6 && parts[5] === 'stop') {
      const runId = parts[4] ?? '';
      const ok = runId ? simStreams.stopRun(runId) : false;
      return json(res, { ok });
    }
  }
  if (parts[1] === 'settings' && parts.length === 3 && parts[2] === 'default-mode') {
    const mode = body?.permissionMode;
    if (typeof mode !== 'string' || !PRIMARY_PERMISSION_MODES.includes(mode as PrimaryPermissionMode)) {
      throw new DriveError(400, 'Choose Super, Auto, Ask, or Plan as the default permission mode');
    }
    const defaultPermissionMode = writeDefaultPermissionMode(mode as PrimaryPermissionMode, by);
    return json(res, { ok: true, defaultPermissionMode });
  }
  if (parts[1] === 'client' && parts.length === 3 && parts[2] === 'heartbeat') {
    const deviceId = typeof body.deviceId === 'string' ? body.deviceId.trim() : '';
    if (!ClientDeviceRegistry.isValidDeviceId(deviceId)) {
      throw new DriveError(400, 'Invalid deviceId');
    }
    clientDevices.heartbeat({
      deviceId,
      deviceName: typeof body.deviceName === 'string' ? body.deviceName : undefined,
      platform: typeof body.platform === 'string' ? body.platform : undefined,
      canCaptureWindows: body.canCaptureWindows === true,
      screenRecordingGranted: body.screenRecordingGranted === true,
      openApps: body.openApps,
      installedApps: body.installedApps,
      activeApp: body.activeApp,
    });
    return json(res, { ok: true, serverTime: Date.now() });
  }
  if (parts[1] === 'client' && parts.length === 3 && parts[2] === 'action-result') {
    const actionId = typeof body.actionId === 'string' ? body.actionId.trim() : '';
    if (!actionId) throw new DriveError(400, 'Missing actionId');
    const matched = clientDevices.resolveActionResult({
      actionId,
      ok: body.ok === true,
      status: typeof body.status === 'string' ? body.status : undefined,
      appName: typeof body.appName === 'string' ? body.appName : undefined,
      error: typeof body.error === 'string' ? body.error : undefined,
    });
    return json(res, { ok: true, matched });
  }
  if (parts[1] === 'tts' && parts.length === 3 && parts[2] === 'stream') {
    try {
      await tts.streamSynthesize(body, req, res);
      return;
    } catch (err) {
      if (err instanceof TtsError) {
        if (!res.headersSent) return json(res, { error: err.message }, err.status);
        if (!res.writableEnded) res.end();
        return;
      }
      throw err;
    }
  }
  if (parts[1] === 'sessions' && parts.length === 2) {
    const cwd = String(body.cwd ?? '');
    const rawPrompt = typeof body.prompt === 'string' ? body.prompt : '';
    const prompt = formatVoiceModeTurnText(
      rawPrompt,
      body.voiceMode === true,
      body.interruptedAfterSpoken,
    );
    const attachments = attachmentsOf(body.attachments);
    if (!rawPrompt.trim() && !attachments.length) throw new DriveError(400, 'Write a first message');
    if (!(await knownFolders()).includes(cwd)) throw new DriveError(400, 'Pick a folder you already use with Claude Code');
    const backend = backendParamOf(body);
    const worktree = body.worktree === true;
    if (worktree && !inGitRepo(cwd)) throw new DriveError(400, 'That folder is not in a git repository, so it can’t have a worktree');
    const voiceTitle = body.voiceMode === true && rawPrompt.trim() ? rawPrompt.trim().replace(/\s+/g, ' ').slice(0, 120) : undefined;
    const effectiveBackend: BackendId = backend ?? 'claude';
    const profile = profileOf(body, effectiveBackend);
    const id = await driver.start({ cwd, backend, prompt, attachments, title: voiceTitle, by, settings: settingsOf(body), worktree, profile, clientId: clientIdOf(body) });
    if (worktree) {
      const startedMeta = driver.meta(id);
      const wtTitle = voiceTitle || rawPrompt.trim().replace(/\s+/g, ' ').slice(0, 120) || 'Worktree session';
      const autoWork = missions.work.ensureAutoWorkForThread({
        rootSessionId: id,
        title: wtTitle,
        cwd: startedMeta?.cwd ?? cwd,
        worktreePath: resolveWorktreeRootSync(startedMeta?.cwd ?? cwd),
        actor: by,
      });
      scheduleMissionBroadcast(autoWork.spaceId);
    }
    const reqDeviceId = Array.isArray(req.headers['x-superspace-device-id'])
      ? req.headers['x-superspace-device-id'][0]
      : req.headers['x-superspace-device-id'];
    if (reqDeviceId) clientDevices.noteSessionDevice(id, reqDeviceId.trim());
    briefs.bindInitialSessionInput(id, {
      inputClientId: clientIdOf(body),
      deviceId: reqDeviceId?.trim() || undefined,
      voiceRequested: body.voicePrompt === true,
    });
    return json(res, { id });
  }
  if (parts[1] === 'profiles' && parts.length === 2) {
    // A new profile's empty folder; Oskar logs it in through the provider's own official CLI flow.
    const targetBackend = profileBackendParamOf(body);
    const name = String(body.name ?? '');
    if (!PROFILE_NAME.test(name) || name === MAIN) throw new DriveError(400, 'Use lowercase letters, digits and dashes');
    if (profileNamed(name, targetBackend)) throw new DriveError(409, 'There’s already a profile with that name');
    let created: Profile;
    try {
      created = createProfile(name, targetBackend);
    } catch (err) {
      throw new DriveError(400, (err as Error).message);
    }
    scheduleList(0);
    if (targetBackend === 'codex') {
      return json(res, {
        backend: 'codex',
        profile: { name: created.name, ready: false, login: loginCommand(created) },
        profiles: await codexProfileAuth.options(),
      });
    }
    return json(res, { profiles: await profileAuth.options() });
  }
  if (parts[1] === 'profiles' && parts.length === 4 && parts[3] === 'login') {
    // Only at the Mac itself: it opens Terminal there, which a phone couldn't see.
    const targetBackend = profileBackendParamOf(body);
    const profile = profileNamed(parts[2], targetBackend);
    if (!profile) throw new DriveError(404, 'Unknown profile');
    if (contextOf(req).via !== 'local') throw new DriveError(403, 'Log in at the Mac: open Terminal there and run the command shown');
    quotaTracker.invalidate(targetBackend, profile.name);
    await openLogin(profile, join(STATE_DIR, 'login'));
    return json(res, { ok: true });
  }
  if (parts[1] === 'previews' && parts.length === 3 && parts[2] === 'activate') {
    if (!previewProxy || !previewReady) {
      throw new DriveError(503, 'Live website preview proxy is not enabled on this host.');
    }
    if (body.port === null) {
      previewProxy.deactivate();
      const evPayload = JSON.stringify({ activePort: undefined, activeGen: undefined });
      for (const client of listClients) send(client, 'preview', evPayload);
      return json(res, { ok: true, activePort: undefined, activeGen: undefined });
    }
    const ctx = contextOf(req);
    const activated = await previewProxy.activate(Number(body.port), { via: ctx.via, ownerDeviceId: ctx.device?.id });
    oplog('preview-activated', { port: activated.port, pid: activated.pid, gen: activated.gen, command: activated.command, by });
    const evPayload = JSON.stringify({ activePort: activated.port, activeGen: activated.gen });
    for (const client of listClients) send(client, 'preview', evPayload);
    await refreshList();
    const sessions = (JSON.parse(listJson) as SessionSummary[]).map((s) => ({
      id: s.id,
      title: s.title,
      cwd: s.cwd,
    }));
    const status = await previewProxy.status(ctx.via, req.headers.host ?? '', sessions, {
      callerDeviceId: ctx.device?.id,
      includeResetToken: true,
    });
    return json(res, { ok: true, ...status });
  }
  if (parts[1] === 'import' && parts.length === 2) return json(res, { id: await importConversation(body, by) });
  if (parts[1] === 'terminals') {
    const TERM_ID = /^term[_-][\w-]{4,48}$/;
    if (parts.length === 2) {
      const cols = typeof body.cols === 'number' ? body.cols : undefined;
      const rows = typeof body.rows === 'number' ? body.rows : undefined;
      const sessionId = typeof body.sessionId === 'string' && body.sessionId.trim() ? body.sessionId.trim() : undefined;
      if (sessionId) {
        if (!SESSION_ID.test(sessionId) || !driver.has(sessionId)) throw new DriveError(404, 'Session not found');
        const meta = driver.meta(sessionId);
        const cwd = meta?.cwd;
        if (!cwd || !existsSync(cwd)) throw new DriveError(400, 'Session folder is unavailable');
        const wtPortEnv = worktreePortEnvForSession(meta);
        const info = terminals.getOrCreateForSession(sessionId, cwd, {
          cols,
          rows,
          ...(wtPortEnv ? { env: { ...process.env, ...wtPortEnv } } : {}),
        });
        return json(res, info);
      }
      const rawCwd = typeof body.cwd === 'string' && body.cwd.trim() ? body.cwd.trim() : undefined;
      const allowedFolders = new Set<string>([
        ...(await knownFolders()),
        ...driver.ids().map((sid) => driver.meta(sid)?.cwd).filter((p): p is string => Boolean(p)),
      ]);
      const cwd = rawCwd ?? [...allowedFolders][0];
      if (!cwd || !allowedFolders.has(cwd) || !existsSync(cwd)) {
        throw new DriveError(400, 'Pick a known workspace folder to open a terminal');
      }
      const info = terminals.create({ cwd, cols, rows });
      return json(res, info);
    }
    const termId = parts[2] ?? '';
    if (!TERM_ID.test(termId)) throw new DriveError(404, 'Terminal not found');
    if (parts.length === 4 && parts[3] === 'input') {
      if (typeof body.data !== 'string') throw new DriveError(400, 'Terminal input data must be a string');
      terminals.write(termId, body.data);
      return json(res, { ok: true });
    }
    if (parts.length === 4 && parts[3] === 'resize') {
      const cols = Number(body.cols);
      const rows = Number(body.rows);
      if (!Number.isFinite(cols) || !Number.isFinite(rows)) throw new DriveError(400, 'Invalid terminal dimensions');
      const info = terminals.resize(termId, cols, rows);
      return json(res, info);
    }
    if (parts.length === 4 && parts[3] === 'close') {
      const closed = terminals.close(termId);
      if (!closed) throw new DriveError(404, 'Terminal not found');
      return json(res, { ok: true });
    }
    return notFound(res);
  }
  if (parts[1] === 'workspace') {
    const spaceId = typeof body.spaceId === 'string' && /^[\w-]{1,64}$/.test(body.spaceId)
      ? body.spaceId
      : typeof body.space === 'string' && /^[\w-]{1,64}$/.test(body.space)
        ? body.space
        : DEFAULT_SPACE_ID;
    if (parts.length === 3 && parts[2] === 'mutate') {
      const actorBy = body.by === 'agent' ? 'agent' : 'human';
      const sessionId = typeof body.sessionId === 'string' ? body.sessionId : undefined;
      const state = workspaces.mutate(spaceId, body.patch ?? body, { by: actorBy, sessionId });
      scheduleWorkspaceBroadcast(state.spec.spaceId);
      return json(res, state);
    }
    if (parts.length === 3 && parts[2] === 'undo') {
      const state = workspaces.undo(spaceId);
      scheduleWorkspaceBroadcast(state.spec.spaceId);
      return json(res, state);
    }
    if (parts.length === 3 && parts[2] === 'reset') {
      const state = workspaces.reset(spaceId);
      scheduleWorkspaceBroadcast(state.spec.spaceId);
      return json(res, state);
    }
    return notFound(res);
  }
  if (parts[1] === 'widgets') {
    const SAFE_WIDGET_ID = /^[\w:.-]{1,80}$/;
    if (parts.length === 2) {
      const spaceId = typeof body.spaceId === 'string' && /^[\w-]{1,64}$/.test(body.spaceId) ? body.spaceId : DEFAULT_SPACE_ID;
      if (typeof body.templateId === 'string' && body.templateId.trim()) {
        const tpl = BUILTIN_WIDGET_TEMPLATES.find((t) => t.id === body.templateId.trim());
        if (!tpl) throw new DriveError(404, `Unknown widget template: ${body.templateId}`);
        const created = widgets.createWidget({
          spaceId,
          name: tpl.name,
          description: tpl.description,
          scopes: [...tpl.scopes],
          html: tpl.html,
          enabled: true,
        });
        scheduleWidgetBroadcast(created.spaceId);
        return json(res, { widget: created });
      }
      const rawScopes = Array.isArray(body.scopes) ? body.scopes : [];
      const scopes = rawScopes.filter((s: unknown): s is WidgetScope => typeof s === 'string' && (WIDGET_SCOPES as readonly string[]).includes(s));
      if (scopes.length !== rawScopes.length) throw new DriveError(400, `Scopes must be from: ${WIDGET_SCOPES.join(', ')}`);
      const created = widgets.createWidget({
        spaceId,
        name: String(body.name ?? ''),
        description: typeof body.description === 'string' ? body.description : undefined,
        scopes,
        html: String(body.html ?? ''),
        enabled: body.enabled === true,
      });
      scheduleWidgetBroadcast(created.spaceId);
      return json(res, { widget: created });
    }
    let widgetId = '';
    try {
      widgetId = decodeURIComponent(parts[2] ?? '');
    } catch {
      return notFound(res);
    }
    if (!SAFE_WIDGET_ID.test(widgetId)) return notFound(res);
    if (parts.length === 4 && parts[3] === 'enable') {
      if (typeof body.enabled !== 'boolean') throw new DriveError(400, 'Specify enabled: true or false');
      const updated = widgets.setEnabled(widgetId, body.enabled);
      scheduleWidgetBroadcast(updated.spaceId);
      return json(res, { widget: updated });
    }
    if (parts.length === 4 && parts[3] === 'rollback') {
      const rolled = widgets.rollbackWidget(widgetId);
      scheduleWidgetBroadcast(rolled.spaceId);
      return json(res, { widget: rolled });
    }
    if (parts.length === 4 && parts[3] === 'delete') {
      const existing = widgets.getWidget(widgetId);
      if (!existing) throw new DriveError(404, 'Widget not found');
      widgets.deleteWidget(widgetId);
      scheduleWidgetBroadcast(existing.spaceId);
      return json(res, { ok: true });
    }
    return notFound(res);
  }
  if (parts[1] === 'routines') {
    const result = await dispatchRoutinesHttp({
      scheduler: routines,
      method: 'POST',
      parts,
      searchParams: new URLSearchParams(),
      body: body ?? {},
      actor: by,
    });
    if (!result) return notFound(res);
    return json(res, result.body, result.status);
  }
  if (parts[1] === 'work') {
    const SAFE_WORK_ID = /^[\w:.-]{1,80}$/;
    const buildAndValidateGoalReq = (
      goalBody: any,
      fallbackObjective: string,
      fallbackVerification: string | undefined,
      workId: string | undefined,
      metaForValidation: { backend?: BackendId; reviewOf?: string },
    ): CreateGoalRequest => {
      if (goalBody?.checkCommand !== undefined && goalBody?.checkCommand !== null && typeof goalBody.checkCommand !== 'string') {
        throw new DriveError(400, 'Verification command must be a string.');
      }
      const goalReq: CreateGoalRequest = {
        objective: typeof goalBody?.objective === 'string' && goalBody.objective.trim() ? goalBody.objective : fallbackObjective,
        verification: typeof goalBody?.verification === 'string' ? goalBody.verification : fallbackVerification,
        constraints: typeof goalBody?.constraints === 'string' ? goalBody.constraints : undefined,
        checkCommand: typeof goalBody?.checkCommand === 'string' ? goalBody.checkCommand : undefined,
        maxTurns: typeof goalBody?.maxTurns === 'number' ? goalBody.maxTurns : undefined,
        maxWallMs: typeof goalBody?.maxWallMs === 'number' ? goalBody.maxWallMs : undefined,
        verifyBackend: goalBody?.verifyBackend !== undefined ? verifyBackendParamOf(goalBody.verifyBackend) : undefined,
        verifyProfile: goalBody?.verifyProfile === undefined ? undefined : profileOf({ profile: goalBody.verifyProfile }),
        ...(workId ? { workId } : {}),
        clientId: clientIdOf(goalBody ?? {}),
      };
      goals.validateCreateGoalRequest(goalReq, metaForValidation);
      return goalReq;
    };

    const launchGoalForWorkItem = async (workId: string, goalBody: any) => {
      const existing = missions.work.getWorkItem(workId, { includeLinks: true });
      if (!existing) throw new DriveError(404, `Work item not found: ${workId}`);
      if (existing.kind === 'milestone') {
        throw new DriveError(
          400,
          'Milestones are grouping containers and cannot launch a Goal — start a Goal on a child task instead.',
        );
      }
      if (existing.archivedAt != null) throw new DriveError(409, 'Archived work items cannot launch Goals.');
      if (existing.status === 'canceled') throw new DriveError(409, 'Canceled work items cannot launch Goals.');

      // P2 #11: Check `clientId` idempotent replay BEFORE enforcing new-launch dependency checks so an
      // identical replay of a previously succeeded Goal launch never turns into 409 if a dep later reopened!
      const rawClientId = clientIdOf(goalBody ?? {});
      if (rawClientId) {
        const prevGoal = goals.findGoalByClientId(rawClientId);
        if (prevGoal && prevGoal.workId === existing.id) {
          const prevMeta = driver.meta(prevGoal.sessionId);
          const replayReq = buildAndValidateGoalReq(
            goalBody,
            existing.title,
            existing.description,
            existing.id,
            {
              backend: prevMeta?.backend ?? backendParamOf(goalBody ?? {}) ?? 'claude',
              reviewOf: prevMeta?.reviewOf,
            },
          );
          const replayedGoal = await goals.createGoal(prevGoal.sessionId, existing.spaceId, replayReq, by);
          const refreshedWork = missions.work.getWorkItem(existing.id, { includeLinks: true }) ?? existing;
          return { workItem: refreshedWork, goal: replayedGoal, sessionId: replayedGoal.sessionId };
        }
      }

      missions.work.assertDependenciesMetForGoal(existing, 'start');

      const createWt = goalBody?.createWorktree === true;
      const requestedSessionId = typeof goalBody?.sessionId === 'string' && goalBody.sessionId.trim() ? goalBody.sessionId.trim() : undefined;
      let sessionId: string | undefined;

      if (!createWt && requestedSessionId) {
        if (!SESSION_ID.test(requestedSessionId) || !driver.has(requestedSessionId)) {
          throw new DriveError(404, 'Session not found');
        }
        const requestedThreadId = missions.work.resolveThreadId(requestedSessionId);
        if (
          existing.status === 'blocked' &&
          existing.delegateThread &&
          existing.delegateThread !== requestedThreadId
        ) {
          throw new DriveError(
            409,
            `Work item ${existing.id} is blocked on thread ${existing.delegateThread}; release or reclaim it before launching a Goal on a different session.`,
          );
        }
        sessionId = requestedSessionId;
      } else if (!createWt && existing.delegateThread) {
        const activeSeg = threadSwitch.getState(existing.delegateThread)?.activeSessionId ?? existing.delegateThread;
        if (driver.has(activeSeg)) sessionId = activeSeg;
      }

      // Validate ALL Goal parameters BEFORE reserving or spawning a worktree/session!
      const requestedBackend = backendParamOf(goalBody ?? {});
      const existingMeta = sessionId ? driver.meta(sessionId) : undefined;
      const goalReq = buildAndValidateGoalReq(
        goalBody,
        existing.title,
        existing.description,
        existing.id,
        {
          backend: existingMeta?.backend ?? requestedBackend ?? 'claude',
          reviewOf: existingMeta?.reviewOf,
        },
      );

      // Fail-fast: reject duplicate open Goals on the same work item BEFORE spawning any session/worktree!
      const openGoalOnWork = goals.getOpenGoalForWork(existing.id);
      if (openGoalOnWork) {
        if (!goalReq.clientId || !sessionId || openGoalOnWork.sessionId !== sessionId) {
          throw new DriveError(409, 'This work item already has an open Goal. Stop it before starting a new one.');
        }
      }

      let freshlySpawnedSessionId: string | undefined;
      let freshlySpawnedWorktreeTarget: { path: string; expectedBranch?: string } | undefined;
      const previousStatus = existing.status;
      const previousDelegate = existing.delegateThread;
      const previousBlockedNote = existing.blockedNote;

      if (!sessionId) {
        const linkedCwd = existing.delegateThread ? driver.meta(existing.delegateThread)?.cwd : undefined;
        const candidateCwd =
          (typeof goalBody?.cwd === 'string' && goalBody.cwd.trim()) ||
          existing.projectKey ||
          linkedCwd ||
          '';
        if (!candidateCwd || !existsSync(candidateCwd)) {
          throw new DriveError(400, 'Provide a valid project folder (cwd) to start a Goal for this work item.');
        }
        const folders = await knownFolders();
        const realCandidate = realpathSync(candidateCwd);
        const allowedFolder =
          folders.some((f) => {
            try {
              return realpathSync(f) === realCandidate;
            } catch {
              return f === candidateCwd;
            }
          }) || (existing.projectKey !== undefined && resolveProjectKey(realCandidate) === existing.projectKey);
        if (!allowedFolder) {
          throw new DriveError(400, 'Pick a folder you already use with Superspace');
        }
        if (createWt && !inGitRepo(realCandidate)) {
          throw new DriveError(400, 'That folder is not in a git repository, so it can’t have a worktree');
        }
        const profile = requestedBackend && requestedBackend !== 'claude' ? undefined : profileOf(goalBody ?? {});
        // Always mint a fresh launch attemptId for driver.start() so a caller's Goal `clientId` can
        // NEVER resolve to a pre-existing session and put it at risk during rollback.
        const attemptId = `work-goal-${randomUUID().slice(0, 12)}`;
        missions.work.reserveForLaunch(workId, attemptId);
        let committed = false;
        const preExistingSessions = new Set(driver.ids());
        try {
          sessionId = await driver.start({
            cwd: realCandidate,
            backend: requestedBackend,
            title: existing.title.slice(0, 120),
            by,
            settings: settingsOf(goalBody ?? {}),
            worktree: createWt,
            profile,
            clientId: attemptId,
            assertBeforeWrite: () => missions.work.assertDependenciesMetForGoal(workId, 'start'),
          });
          const isFreshSession = !preExistingSessions.has(sessionId);
          freshlySpawnedSessionId = isFreshSession ? sessionId : undefined;
          const startedMeta = driver.meta(sessionId);
          const originWorktreeRoot = isLinkedGitWorktreeSync(realCandidate)
            ? resolveWorktreeRootSync(realCandidate)
            : undefined;
          const wtPath =
            startedMeta?.cwd && (startedMeta.worktree || isLinkedGitWorktreeSync(startedMeta.cwd))
              ? resolveWorktreeRootSync(startedMeta.cwd)
              : undefined;
          // Rollback may ONLY remove a worktree provably created by THIS launch (`createdWorktreeRoot`
          // distinct from `realCandidate` / `originWorktreeRoot`) — never an existing Claude checkout!
          freshlySpawnedWorktreeTarget = resolveRollbackWorktreeTarget({
            isFreshSession,
            createWt,
            originCwd: realCandidate,
            originWorktreeRoot,
            startedMeta,
          });
          missions.work.commitLaunchReservation(workId, attemptId, sessionId, {
            worktreePath: wtPath,
            actor: by,
          });
          committed = true;
        } finally {
          if (!committed) {
            missions.work.releaseLaunchReservation(workId, attemptId);
          }
        }
      }

      const priorGoalIds = new Set(goals.listGoalsForWork(existing.id).map((g) => g.id));
      let goal;
      try {
        goal = await goals.createGoal(sessionId, existing.spaceId, goalReq, by, {
          allowFreshStarting: Boolean(freshlySpawnedSessionId),
        });
      } catch (err) {
        // If `createGoal` already persisted a Goal (e.g. paused it & synced work to 'blocked' on
        // Turn-1 dispatch failure), NEVER destroy the session/worktree or overwrite GoalEngine's state!
        const persistedGoal =
          goals.listGoalsForWork(existing.id).find((g) => !priorGoalIds.has(g.id)) ??
          (freshlySpawnedSessionId !== undefined ? goals.getLatestGoalForSession(freshlySpawnedSessionId) : undefined);
        if (!persistedGoal && freshlySpawnedSessionId) {
          const confirmedStopped = await driver.stop(freshlySpawnedSessionId, by).catch(() => false);
          let worktreeCleaned = !freshlySpawnedWorktreeTarget;
          // Only remove the freshly created worktree when stop explicitly confirmed exit AND pass
          // REAL live activeWorktreePaths + expectedBranch so pre-existing checkouts are never touched!
          if (confirmedStopped && freshlySpawnedWorktreeTarget) {
            const liveActivePaths = await collectActiveWorktreePaths(freshlySpawnedSessionId);
            worktreeCleaned = await removeWorktree(freshlySpawnedWorktreeTarget.path, {
              activeWorktreePaths: liveActivePaths,
              force: true,
              deleteBranch: Boolean(freshlySpawnedWorktreeTarget.expectedBranch),
              ...(freshlySpawnedWorktreeTarget.expectedBranch
                ? { expectedBranch: freshlySpawnedWorktreeTarget.expectedBranch }
                : {}),
            })
              .then(() => true)
              .catch(() => false);
          }
          // Only clear builder links & restore previous delegateThread when BOTH session stop AND
          // worktree cleanup succeeded. If either survived, keep links & delegate intact so retry
          // reconciles cleanly onto the surviving resource instead of orphaning it!
          if (confirmedStopped && worktreeCleaned) {
            try {
              missions.work.removeLink(existing.id, 'thread', freshlySpawnedSessionId, { role: 'builder', actor: by });
              if (freshlySpawnedWorktreeTarget) {
                missions.work.removeLink(existing.id, 'worktree', freshlySpawnedWorktreeTarget.path, {
                  role: 'builder',
                  actor: by,
                });
              }
              missions.work.updateWorkItem(existing.id, {
                delegateThread: previousDelegate ?? null,
                status: previousStatus,
                blockedNote: previousBlockedNote ?? null,
                force: true,
                actor: by,
              });
            } catch {
              // Best-effort rollback on pre-persistence createGoal error.
            }
          }
        }
        throw err;
      }
      const updatedWork = missions.work.getWorkItem(existing.id, { includeLinks: true })!;
      scheduleMissionBroadcast(updatedWork.spaceId);
      scheduleList(0);
      return { workItem: updatedWork, goal, sessionId };
    };

    // POST /api/work — 1-line Quick Capture (+ optional 1-Step Goal-in-Worktree via `startGoal`)
    if (parts.length === 2) {
      const spaceId = typeof body?.spaceId === 'string' && /^[\w-]{1,64}$/.test(body.spaceId) ? body.spaceId : DEFAULT_SPACE_ID;
      const cwd = typeof body?.cwd === 'string' && body.cwd.trim() ? body.cwd.trim() : undefined;
      if (cwd && !existsSync(cwd)) {
        throw new DriveError(400, `Folder not found: ${cwd}`);
      }
      const operationId = typeof body?.operationId === 'string' ? body.operationId : undefined;
      const workKind: WorkKind | undefined =
        body?.kind === undefined
          ? undefined
          : typeof body.kind === 'string' && WORK_KINDS.includes(body.kind as WorkKind)
            ? (body.kind as WorkKind)
            : (() => {
                throw new DriveError(400, `Invalid work kind: ${String(body.kind)} (expected "task" or "milestone").`);
              })();
      const sg =
        body?.startGoal && typeof body.startGoal === 'object' && body.startGoal !== null
          ? body.startGoal
          : body?.startGoal
            ? {}
            : undefined;
      if (sg !== undefined && workKind === 'milestone') {
        throw new DriveError(
          400,
          'Milestones are grouping containers and cannot launch a Goal — start a Goal on a child task instead.',
        );
      }
      if (sg !== undefined) {
        const wantsWt = sg.createWorktree === true || (body.createWorktree === true && sg.createWorktree === undefined);
        const mergedGoalBody = {
          ...sg,
          ...(wantsWt ? { createWorktree: true } : {}),
          ...(cwd && sg.cwd === undefined ? { cwd } : {}),
        };
        const goalSettings = settingsOf(mergedGoalBody);
        const goalProfile = profileOf(mergedGoalBody);
        const fullOpPayload = {
          op: 'createWorkWithGoal',
          spaceId,
          projectKey: typeof body?.projectKey === 'string' ? body.projectKey.trim() : null,
          cwd: cwd ?? null,
          parentId: typeof body?.parentId === 'string' ? body.parentId.trim() : null,
          title: typeof body?.title === 'string' ? body.title.trim() : '',
          description: typeof body?.description === 'string' ? body.description.trim() : null,
          createWorktree: wantsWt,
          startGoal: {
            objective: typeof mergedGoalBody.objective === 'string' ? mergedGoalBody.objective.trim() : null,
            verification: typeof mergedGoalBody.verification === 'string' ? mergedGoalBody.verification.trim() : null,
            constraints: typeof mergedGoalBody.constraints === 'string' ? mergedGoalBody.constraints.trim() : null,
            checkCommand: typeof mergedGoalBody.checkCommand === 'string' ? mergedGoalBody.checkCommand.trim() : null,
            maxTurns: typeof mergedGoalBody.maxTurns === 'number' ? mergedGoalBody.maxTurns : null,
            maxWallMs: typeof mergedGoalBody.maxWallMs === 'number' ? mergedGoalBody.maxWallMs : null,
            verifyBackend: mergedGoalBody.verifyBackend ?? null,
            verifyProfile: mergedGoalBody.verifyProfile ?? null,
            backend: mergedGoalBody.backend ?? null,
            permissionMode: goalSettings.permissionMode ?? null,
            model: goalSettings.model ?? null,
            effort: goalSettings.effort ?? null,
            profile: goalProfile ?? null,
            cwd: typeof mergedGoalBody.cwd === 'string' ? mergedGoalBody.cwd.trim() : null,
            createWorktree: mergedGoalBody.createWorktree === true,
            sessionId: typeof mergedGoalBody.sessionId === 'string' ? mergedGoalBody.sessionId.trim() : null,
            clientId: typeof mergedGoalBody.clientId === 'string' ? mergedGoalBody.clientId.trim() : null,
          },
        };
        const isRecoverableInitialPause = (g: { status: string; turnsUsed: number; pauseReason?: string }): boolean =>
          g.status === 'paused' &&
          g.turnsUsed === 0 &&
          typeof g.pauseReason === 'string' &&
          /^(?:Could not (?:start|dispatch next) Goal turn:|.+ usage limit reached\.)/i.test(g.pauseReason);
        type QuickCaptureGoalReceipt = {
          workId: string;
          goalId?: string;
          sessionId?: string;
        };
        // Atomically reserve `(by, operationId)` + create the work shell in ONE transaction before any
        // `await` so overlapping identical requests coalesce onto a single work item + Goal launch, and
        // partial launch failures (e.g. persisted paused Goal or surviving worktree session) reconcile
        // against the exact same `workId`.
        const opRes = await missions.work.runAsyncWorkOperation<QuickCaptureGoalReceipt>({
          actor: by,
          operationId,
          payload: fullOpPayload,
          createShell: () => {
            const goalBackend = backendParamOf(mergedGoalBody) ?? 'claude';
            const fallbackTitle = typeof body?.title === 'string' ? body.title : '';
            const fallbackDesc = typeof body?.description === 'string' ? body.description : undefined;
            buildAndValidateGoalReq(mergedGoalBody, fallbackTitle, fallbackDesc, undefined, { backend: goalBackend });
            const goalCwd =
              (typeof mergedGoalBody.cwd === 'string' && mergedGoalBody.cwd.trim()) ||
              cwd ||
              (typeof body?.projectKey === 'string' ? body.projectKey : '');
            if (wantsWt && goalCwd && existsSync(goalCwd) && !inGitRepo(realpathSync(goalCwd))) {
              throw new DriveError(400, 'That folder is not in a git repository, so it can’t have a worktree');
            }
            const { data: created } = missions.work.createWorkItem({
              spaceId,
              projectKey: typeof body?.projectKey === 'string' ? body.projectKey : undefined,
              cwd,
              parentId: typeof body?.parentId === 'string' ? body.parentId : undefined,
              title: typeof body?.title === 'string' ? body.title : '',
              description: typeof body?.description === 'string' ? body.description : undefined,
              creatorSession: by,
              actor: by,
            });
            return { workId: created.id };
          },
          execute: async (workId, ctx) => {
            if (ctx.isRetryReconcile) {
              const existingGoal =
                (ctx.previousResult?.goalId ? goals.getGoal(ctx.previousResult.goalId) : undefined) ??
                goals.getLatestGoalForWork(workId);
              if (existingGoal) {
                // P1 #2 + #3 + Pass-2 #2/#3/#4:
                // - ONLY auto-resume a Goal that failed its initial Turn-1 dispatch (turnsUsed === 0 & recoverable pause).
                // - Refuse auto-resume if linked work item is now terminal/archived.
                // - Pass `existingGoal.revision` so a concurrent manual Pause is never overwritten.
                // - If resumed Goal is still paused with 0 turns dispatched (including quota pause), keep receipt 'failed'!
                if (isRecoverableInitialPause(existingGoal)) {
                  const curWork = missions.work.getWorkItem(workId);
                  if (
                    !curWork ||
                    curWork.archivedAt != null ||
                    curWork.status === 'canceled' ||
                    curWork.status === 'done'
                  ) {
                    throw new DriveError(
                      409,
                      `Cannot resume Goal because work item ${workId} is ${curWork?.archivedAt != null ? 'archived' : (curWork?.status ?? 'missing')}.`,
                    );
                  }
                  const resumed = await goals.resumeGoal(existingGoal.id, by, existingGoal.revision);
                  if (resumed.status === 'paused' && resumed.turnsUsed === 0) {
                    throw new DriveError(502, resumed.pauseReason || 'Could not start Goal turn.');
                  }
                  return {
                    workId,
                    data: {
                      workId,
                      goalId: resumed.id,
                      sessionId: resumed.sessionId,
                    },
                  };
                }
                return {
                  workId,
                  data: {
                    workId,
                    goalId: existingGoal.id,
                    sessionId: existingGoal.sessionId,
                  },
                };
              }
              // P1 #1: If a worktree/session already attached to `workId` before a crash/failure (prior to
              // Goal persistence), attach the Goal directly to that surviving session rather than spawning a second!
              const curWork = missions.work.getWorkItem(workId, { includeLinks: true });
              const survivingThread = curWork?.delegateThread ?? ctx.previousResult?.sessionId;
              if (survivingThread) {
                const activeSeg = threadSwitch.getState(survivingThread)?.activeSessionId ?? survivingThread;
                if (driver.has(activeSeg)) {
                  const launchedOnSurviving = await launchGoalForWorkItem(workId, {
                    ...mergedGoalBody,
                    createWorktree: false,
                    sessionId: activeSeg,
                  });
                  return {
                    workId: launchedOnSurviving.workItem.id,
                    data: {
                      workId: launchedOnSurviving.workItem.id,
                      goalId: launchedOnSurviving.goal.id,
                      sessionId: launchedOnSurviving.sessionId,
                    },
                  };
                }
              }
            }
            const launched = await launchGoalForWorkItem(workId, mergedGoalBody);
            return {
              workId: launched.workItem.id,
              data: {
                workId: launched.workItem.id,
                goalId: launched.goal.id,
                sessionId: launched.sessionId,
              },
            };
          },
          onFailure: (workId) => {
            const persistedGoal = goals.getLatestGoalForWork(workId);
            if (persistedGoal) {
              return {
                keepReceipt: true,
                data: {
                  workId,
                  goalId: persistedGoal.id,
                  sessionId: persistedGoal.sessionId,
                },
              };
            }
            // P1 #1: Never delete the work item or receipt if a worktree/delegate session survived!
            const curWork = missions.work.getWorkItem(workId, { includeLinks: true });
            const hasCommittedSession = Boolean(
              curWork &&
                (curWork.delegateThread ||
                  curWork.links?.some((l) => l.kind === 'thread' || l.kind === 'worktree')),
            );
            if (hasCommittedSession && curWork) {
              const linkedSession =
                curWork.delegateThread ?? curWork.links?.find((l) => l.kind === 'thread')?.target;
              return {
                keepReceipt: true,
                data: {
                  workId,
                  ...(linkedSession ? { sessionId: linkedSession } : {}),
                },
              };
            }
            missions.work.rollbackUncommittedWorkShell(workId);
            return { keepReceipt: false };
          },
        });
        const refreshed = missions.work.getWorkItem(opRes.data.workId, { includeLinks: true });
        if (!opRes.replayed && refreshed) {
          scheduleMissionBroadcast(refreshed.spaceId);
          scheduleList(0);
        }
        const existingGoal =
          (opRes.data.goalId ? goals.getGoal(opRes.data.goalId) : undefined) ??
          goals.getLatestGoalForWork(opRes.data.workId);
        return json(res, {
          workItem: refreshed,
          ...(existingGoal
            ? { goal: existingGoal, sessionId: existingGoal.sessionId }
            : opRes.data.sessionId
              ? { sessionId: opRes.data.sessionId }
              : {}),
          replayed: opRes.replayed,
        });
      }

      const { data: created, replayed } = missions.work.createWorkItem({
        spaceId,
        ...(workKind ? { kind: workKind } : {}),
        projectKey: typeof body?.projectKey === 'string' ? body.projectKey : undefined,
        cwd,
        parentId: typeof body?.parentId === 'string' ? body.parentId : undefined,
        title: typeof body?.title === 'string' ? body.title : '',
        description: typeof body?.description === 'string' ? body.description : undefined,
        creatorSession: by,
        actor: by,
        operationId,
      });
      if (!replayed) scheduleMissionBroadcast(created.spaceId);
      return json(res, { workItem: created, replayed });
    }

    if (parts[2]) {
      let targetId = '';
      try {
        targetId = decodeURIComponent(parts[2]);
      } catch {
        return notFound(res);
      }
      if (!SAFE_WORK_ID.test(targetId)) return notFound(res);

      // POST /api/work/:id/goal — launch Goal on a work item (optionally in a fresh isolated CoW worktree)
      if (parts.length === 4 && parts[3] === 'goal') {
        const launched = await launchGoalForWorkItem(targetId, body ?? {});
        return json(res, launched);
      }

      // POST /api/work/:id/archive — archive work item cleanly without deleting history
      if (parts.length === 4 && parts[3] === 'archive') {
        const expectedRevision = typeof body?.expectedRevision === 'number' ? body.expectedRevision : undefined;
        const operationId = typeof body?.operationId === 'string' ? body.operationId : undefined;
        const { data: archived, replayed } = missions.work.archiveWorkItem(targetId, {
          expectedRevision,
          actor: by,
          operationId,
        });
        if (!replayed) scheduleMissionBroadcast(archived.spaceId);
        return json(res, { workItem: archived, replayed });
      }

      // POST /api/work/:id/promote-session — 1-click Promote to Work for an unlinked active session
      // Supports either `:id` = unlinked `sessionId`, or `:id` = existing `workId` with `{ sessionId }`.
      if (parts.length === 4 && parts[3] === 'promote-session') {
        const operationId = typeof body?.operationId === 'string' ? body.operationId : undefined;
        const rawSessionId = typeof body?.sessionId === 'string' ? body.sessionId.trim() : undefined;
        const rawTitle = typeof body?.title === 'string' ? body.title : undefined;
        const rawDescription = typeof body?.description === 'string' ? body.description : undefined;
        const rawSpaceId = typeof body?.spaceId === 'string' ? body.spaceId : undefined;
        const rawExpectedRevision = typeof body?.expectedRevision === 'number' ? body.expectedRevision : undefined;

        // Hash ONLY raw caller inputs (never dynamic `cwd` or live `status`) so identical retries replay cleanly.
        const { data: promoted, replayed } = missions.work.runWorkOperation({
          actor: by,
          operationId,
          payload: {
            op: 'promoteSession',
            targetId,
            sessionId: rawSessionId ?? null,
            title: rawTitle ?? null,
            description: rawDescription ?? null,
            spaceId: rawSpaceId ?? null,
            expectedRevision: rawExpectedRevision ?? null,
          },
          run: () => {
            const existingWork = missions.work.getWorkItem(targetId, { includeLinks: true });
            if (existingWork) {
              const sid = rawSessionId ?? '';
              if (!sid || !SESSION_ID.test(sid) || !driver.has(sid)) {
                throw new DriveError(404, 'Session not found');
              }
              const meta = driver.meta(sid)!;
              const threadId = missions.work.resolveThreadId(sid);
              const { data: updated } = missions.work.updateWorkItem(existingWork.id, {
                delegateThread: threadId,
                ...(existingWork.projectKey ? {} : { cwd: meta.cwd }),
                ...(existingWork.status === 'pending' ? { status: 'active' } : {}),
                expectedRevision: rawExpectedRevision,
                actor: by,
              });
              if (meta.cwd && (meta.worktree || isLinkedGitWorktreeSync(meta.cwd))) {
                missions.work.addLink({
                  workId: updated.id,
                  kind: 'worktree',
                  target: resolveWorktreeRootSync(meta.cwd),
                  role: 'builder',
                  createdBy: by,
                  actor: by,
                });
              }
              const refreshed = missions.work.getWorkItem(updated.id, { includeLinks: true })!;
              return { workId: refreshed.id, data: refreshed };
            }

            // Treat `:id` as an unlinked `sessionId` to promote into a new Work Ledger item.
            if (!SESSION_ID.test(targetId) || !driver.has(targetId)) {
              throw new DriveError(404, 'Session or work item not found');
            }
            const meta = driver.meta(targetId)!;
            const alreadyLinked = missions.work.findWorkIdsForSession(targetId, { includeTerminal: false });
            if (alreadyLinked.length > 0) {
              const existing = missions.work.getWorkItem(alreadyLinked[0]!, { includeLinks: true })!;
              return { workId: existing.id, data: existing };
            }
            const effectiveTitle =
              (rawTitle && rawTitle.trim()) ||
              meta.title ||
              meta.firstPrompt ||
              'Promoted session';
            const { data: created } = missions.work.createWorkItem({
              spaceId: rawSpaceId && /^[\w-]{1,64}$/.test(rawSpaceId) ? rawSpaceId : DEFAULT_SPACE_ID,
              cwd: meta.cwd,
              title: effectiveTitle.replace(/\s+/g, ' ').trim().slice(0, 160),
              description: rawDescription,
              status: 'active',
              creatorSession: by,
              delegateThread: missions.work.resolveThreadId(targetId),
              actor: by,
            });
            if (meta.cwd && (meta.worktree || isLinkedGitWorktreeSync(meta.cwd))) {
              missions.work.addLink({
                workId: created.id,
                kind: 'worktree',
                target: resolveWorktreeRootSync(meta.cwd),
                role: 'builder',
                createdBy: by,
                actor: by,
              });
            }
            const refreshed = missions.work.getWorkItem(created.id, { includeLinks: true })!;
            return { workId: refreshed.id, data: refreshed };
          },
        });
        if (!replayed) scheduleMissionBroadcast(promoted.spaceId);
        return json(res, { workItem: promoted, replayed });
      }
    }
    return notFound(res);
  }
  if (parts[1] === 'missions') {
    const SAFE_ID = /^[\w:.-]{1,80}$/;
    if (parts[2] === 'tasks' && parts.length === 3) {
      const spaceId = typeof body.spaceId === 'string' && /^[\w-]{1,64}$/.test(body.spaceId) ? body.spaceId : DEFAULT_SPACE_ID;
      const task = missions.createTask({
        spaceId,
        title: String(body.title ?? ''),
        description: typeof body.description === 'string' ? body.description : undefined,
        ownerSession: typeof body.ownerSession === 'string' ? body.ownerSession : undefined,
        creatorSession: 'owner',
        cohortId: typeof body.cohortId === 'string' ? body.cohortId : undefined,
        dependsOn: Array.isArray(body.dependsOn) ? body.dependsOn.filter((d: unknown): d is string => typeof d === 'string') : undefined,
        outcomeArtifactId: typeof body.outcomeArtifactId === 'string' ? body.outcomeArtifactId : undefined,
      });
      scheduleMissionBroadcast(task.spaceId);
      return json(res, { task });
    }
    if (parts[2] === 'tasks' && parts[3]) {
      let taskId = '';
      try {
        taskId = decodeURIComponent(parts[3]);
      } catch {
        return notFound(res);
      }
      if (!SAFE_ID.test(taskId)) return notFound(res);
      if (parts.length === 4) {
        const status =
          body.status === undefined
            ? undefined
            : typeof body.status === 'string' && MISSION_TASK_STATUSES.includes(body.status as MissionTaskStatus)
              ? (body.status as MissionTaskStatus)
              : (() => {
                  throw new DriveError(400, `Unknown mission task status: ${String(body.status)}`);
                })();
        const task = missions.updateTask(
          taskId,
          {
            ...(typeof body.title === 'string' ? { title: body.title } : {}),
            ...(body.description === null || typeof body.description === 'string' ? { description: body.description } : {}),
            ...(status ? { status } : {}),
            ...(body.ownerSession === null || typeof body.ownerSession === 'string' ? { ownerSession: body.ownerSession } : {}),
            ...(body.cohortId === null || typeof body.cohortId === 'string' ? { cohortId: body.cohortId } : {}),
            ...(Array.isArray(body.dependsOn) ? { dependsOn: body.dependsOn.filter((d: unknown): d is string => typeof d === 'string') } : {}),
            ...(body.outcomeArtifactId === null || typeof body.outcomeArtifactId === 'string' ? { outcomeArtifactId: body.outcomeArtifactId } : {}),
            ...(body.outcomeNote === null || typeof body.outcomeNote === 'string' ? { outcomeNote: body.outcomeNote } : {}),
          },
          { force: body.force === true },
        );
        scheduleMissionBroadcast(task.spaceId);
        return json(res, { task });
      }
      if (parts.length === 5 && parts[4] === 'delete') {
        const existing = missions.getTask(taskId);
        if (!existing) throw new DriveError(404, 'Mission task not found');
        missions.deleteTask(taskId);
        scheduleMissionBroadcast(existing.spaceId);
        return json(res, { ok: true });
      }
    }
    if (parts[2] === 'alerts' && parts[3] && parts.length === 5 && parts[4] === 'dismiss') {
      let alertId = '';
      try {
        alertId = decodeURIComponent(parts[3]);
      } catch {
        return notFound(res);
      }
      if (!SAFE_ID.test(alertId)) return notFound(res);
      const dismissed = missions.dismissAlert(alertId);
      if (!dismissed) throw new DriveError(404, 'Mission alert not found');
      scheduleMissionBroadcast();
      return json(res, { ok: true });
    }
    return notFound(res);
  }
  if (parts[1] === 'threads' && parts.length === 4 && parts[3] === 'switch') {
    const id = parts[2];
    if (!id || !SESSION_ID.test(id)) throw new DriveError(404, 'Thread not found');
    if (driver.meta(id)?.reviewOf) throw new DriveError(409, 'Second-opinion sessions are read-only and cannot switch backends');
    const clientId = clientIdOf(body);
    if (!clientId) throw new DriveError(400, 'Invalid client id');
    const targetBackend = backendParamOf({ backend: body?.targetBackend ?? body?.backend });
    if (!targetBackend) throw new DriveError(400, 'Pick an agent backend to switch to');
    const profile = profileOf(body, targetBackend);
    const model = typeof body?.model === 'string' && body.model.trim() ? body.model.trim().slice(0, 80) : undefined;
    const effort =
      body?.effort === undefined
        ? undefined
        : typeof body.effort === 'string' && EFFORTS.includes(body.effort as (typeof EFFORTS)[number])
          ? (body.effort as (typeof EFFORTS)[number])
          : (() => {
              throw new DriveError(400, `Unknown effort: ${String(body.effort)}`);
            })();
    const note = typeof body?.note === 'string' && body.note.trim() ? safeSlice(body.note.trim(), 4000) : undefined;
    const expectedActiveSessionId =
      typeof body?.expectedActiveSessionId === 'string' && body.expectedActiveSessionId.trim()
        ? body.expectedActiveSessionId.trim().slice(0, 128)
        : undefined;
    const result = await threadSwitch.switchBackend({
      sessionId: id,
      targetBackend,
      profile,
      model,
      effort,
      note,
      expectedActiveSessionId,
      clientId,
      by,
    });
    scheduleList(0);
    return json(res, result);
  }
  if (parts[1] === 'spaces') {
    const SAFE_ID = /^[\w:-]{1,64}$/;
    if (parts.length === 2) {
      const space = spaces.createSpace(String(body.name ?? ''));
      scheduleSpaceBroadcast(space.id);
      return json(res, { space });
    }
    const spaceId = parts[2];
    if (!spaceId || !SAFE_ID.test(spaceId)) throw new DriveError(404, 'Space not found');
    if (parts[3] === 'rename' && parts.length === 4) {
      const space = spaces.renameSpace(spaceId, String(body.name ?? ''));
      scheduleSpaceBroadcast(spaceId);
      return json(res, { space });
    }
    if (parts[3] === 'tidy' && parts.length === 4) {
      const placements = spaces.tidySpace(spaceId, body.includePinned === true);
      scheduleSpaceBroadcast(spaceId);
      return json(res, { placements });
    }
    if (parts[3] === 'artifacts' && parts.length === 4) {
      const sessionId = typeof body.sessionId === 'string' && body.sessionId ? body.sessionId : undefined;
      if (sessionId && (!SESSION_ID.test(sessionId) || !driver.has(sessionId))) {
        throw new DriveError(404, 'Session not found');
      }
      const appearance =
        body.appearance === undefined
          ? undefined
          : body.appearance === 'system' || body.appearance === 'custom'
            ? body.appearance
            : (() => {
                throw new DriveError(400, 'appearance must be "system" or "custom".');
              })();
      const created = spaces.createArtifact(spaceId, {
        kind: body.kind,
        title: typeof body.title === 'string' ? body.title : '',
        sessionId,
        content: typeof body.content === 'string' ? body.content : undefined,
        interactive: body.interactive === true ? true : undefined,
        appearance,
        decision: body.decision,
        surface: body.surface,
        preview: body.preview,
        file: body.file,
        requestFeedback: body.requestFeedback === true ? true : undefined,
        nearArtifactId: typeof body.nearArtifactId === 'string' && SAFE_ID.test(body.nearArtifactId) ? body.nearArtifactId : undefined,
        relation: typeof body.relation === 'string' ? (body.relation as any) : undefined,
        x: typeof body.x === 'number' ? body.x : undefined,
        y: typeof body.y === 'number' ? body.y : undefined,
        w: typeof body.w === 'number' ? body.w : undefined,
        h: typeof body.h === 'number' ? body.h : undefined,
      });
      scheduleSpaceBroadcast(spaceId, { artifactId: created.artifact.id, kind: created.artifact.kind });
      return json(res, created);
    }
    if (parts[3] === 'artifacts' && parts.length === 5) {
      let artifactId = '';
      try {
        artifactId = decodeURIComponent(parts[4] ?? '');
      } catch {
        throw new DriveError(400, 'Invalid artifact id');
      }
      if (!SAFE_ID.test(artifactId)) throw new DriveError(404, 'Not found');
      const { artifact, spaceIds } = spaces.updateArtifact(spaceId, artifactId, {
        title: typeof body.title === 'string' ? body.title : undefined,
        content: typeof body.content === 'string' ? body.content : undefined,
      });
      for (const sid of spaceIds) scheduleSpaceBroadcast(sid, { artifactId: artifact.id, kind: artifact.kind });
      return json(res, { artifact });
    }
    if (parts[3] === 'artifacts' && parts.length === 6 && parts[5] === 'restore') {
      let artifactId = '';
      try {
        artifactId = decodeURIComponent(parts[4] ?? '');
      } catch {
        throw new DriveError(400, 'Invalid artifact id');
      }
      if (!SAFE_ID.test(artifactId)) throw new DriveError(404, 'Not found');
      const targetRev = typeof body.revision === 'number' && Number.isInteger(body.revision) ? body.revision : 0;
      if (targetRev < 1) throw new DriveError(400, 'Provide a valid positive revision number');
      const expectedRevision =
        body.expectedRevision === undefined
          ? undefined
          : typeof body.expectedRevision === 'number' && Number.isInteger(body.expectedRevision) && body.expectedRevision >= 1
            ? body.expectedRevision
            : -1;
      if (expectedRevision === -1) throw new DriveError(400, 'expectedRevision must be a positive integer');
      const { artifact, spaceIds } = spaces.restoreArtifactRevision(spaceId, artifactId, targetRev, expectedRevision);
      for (const sid of spaceIds) scheduleSpaceBroadcast(sid, { artifactId: artifact.id, kind: artifact.kind });
      return json(res, { artifact });
    }
    if (parts[3] === 'placements' && parts.length === 5 && SAFE_ID.test(parts[4])) {
      const placement = spaces.updatePlacement(spaceId, parts[4], {
        x: typeof body.x === 'number' ? body.x : undefined,
        y: typeof body.y === 'number' ? body.y : undefined,
        w: typeof body.w === 'number' ? body.w : undefined,
        h: typeof body.h === 'number' ? body.h : undefined,
        z: typeof body.z === 'number' ? body.z : undefined,
        pinned: typeof body.pinned === 'boolean' ? body.pinned : undefined,
        collapsed: typeof body.collapsed === 'boolean' ? body.collapsed : undefined,
      });
      scheduleSpaceBroadcast(spaceId);
      return json(res, { placement });
    }
    if (parts[3] === 'placements' && parts.length === 6 && SAFE_ID.test(parts[4]) && parts[5] === 'remove') {
      spaces.removePlacement(spaceId, parts[4]);
      scheduleSpaceBroadcast(spaceId);
      return json(res, { ok: true });
    }
    throw new DriveError(404, 'Not found');
  }
  if (parts[1] === 'reviews' && parts[2] === 'findings' && parts[4] === 'state' && parts.length === 5) {
    let findingId = '';
    try {
      findingId = decodeURIComponent(parts[3] ?? '').trim();
    } catch {
      throw new DriveError(400, 'Invalid finding id');
    }
    if (!findingId) throw new DriveError(400, 'Missing finding id');
    const state = body?.state;
    if (state !== 'open' && state !== 'dismissed' && state !== 'addressed') {
      throw new DriveError(400, 'Invalid finding state (expected open, dismissed, or addressed)');
    }
    const finding = reviews.updateFindingState(findingId, state);
    return json(res, { ok: true, finding });
  }
  if (parts[1] === 'artifacts' && parts.length === 4 && parts[3] === 'review') {
    const SAFE_ID = /^[\w:-]{1,64}$/;
    let artifactId = '';
    try {
      artifactId = decodeURIComponent(parts[2] ?? '');
    } catch {
      throw new DriveError(400, 'Invalid artifact id');
    }
    if (!SAFE_ID.test(artifactId)) throw new DriveError(404, 'Artifact not found');
    const action = body.action;
    if (action !== 'approve' && action !== 'changes_requested' && action !== 'decide') {
      throw new DriveError(400, 'Invalid review action');
    }
    if (typeof body.expectedRevision !== 'number' || !Number.isInteger(body.expectedRevision)) {
      throw new DriveError(400, 'Missing expectedRevision');
    }
    const clientId = typeof body.clientId === 'string' && body.clientId.trim() ? body.clientId.trim() : undefined;
    const reviewed = spaces.reviewArtifact(artifactId, {
      action,
      note: typeof body.note === 'string' ? body.note : undefined,
      optionId: typeof body.optionId === 'string' ? body.optionId : undefined,
      by,
      expectedRevision: body.expectedRevision,
      clientId,
    });
    for (const sid of reviewed.spaceIds) {
      scheduleSpaceBroadcast(sid, { artifactId: reviewed.artifact.id, sessionId: reviewed.artifact.sessionId, kind: reviewed.artifact.kind });
    }
    let delivered = Boolean(reviewed.alreadyDelivered);
    let deliveryError: string | undefined;
    let finalArtifact = reviewed.artifact;
    const targetSession = reviewed.artifact.sessionId;
    if (!delivered && targetSession) {
      if (driver.has(targetSession)) {
        try {
          await driver.send(targetSession, reviewed.messageText, by, reviewed.clientId);
          finalArtifact = spaces.markReviewDelivered(reviewed.artifact.id, reviewed.clientId) ?? finalArtifact;
          delivered = true;
          for (const sid of reviewed.spaceIds) {
            scheduleSpaceBroadcast(sid, { artifactId: finalArtifact.id, sessionId: finalArtifact.sessionId, kind: finalArtifact.kind });
          }
        } catch (err) {
          deliveryError = err instanceof Error ? err.message : 'Could not deliver feedback to session';
        }
      } else {
        deliveryError = 'Bound session is no longer available';
      }
    }
    return json(res, { artifact: finalArtifact, delivered, ...(deliveryError ? { deliveryError } : {}) });
  }
  if (parts[1] === 'worktrees' && parts.length === 3 && parts[2] === 'remove') {
    await attached;
    const rawPath = typeof body.path === 'string' ? body.path.trim() : '';
    if (!rawPath) throw new DriveError(400, 'Worktree path is required');
    const expectedBranch =
      typeof body.expectedBranch === 'string' && body.expectedBranch.trim() ? body.expectedBranch.trim() : undefined;
    const removed = await withCheckoutReservation(rawPath, async () => {
      const activeWorktreePaths = await collectActiveWorktreePaths();
      const knownManagedPaths = new Set(
        driver.worktrees().map((w) => resolveWorktreeRootSync(w.path) ?? w.path).filter(Boolean),
      );
      return removeWorktree(rawPath, {
        activeWorktreePaths,
        force: body.force === true,
        deleteBranch: body.deleteBranch === true,
        ...(expectedBranch ? { expectedBranch } : {}),
        knownManagedPaths,
      });
    });
    oplog('worktree-removed', {
      path: removed.removedPath,
      branch: removed.branchName,
      branchDeleted: removed.branchDeleted,
      branchKept: removed.branchKept,
      deleteBranch: body.deleteBranch === true,
      force: body.force === true,
      by,
    });
    return json(res, { ok: true, ...removed });
  }
  const id = parts[2];
  if (parts[1] !== 'sessions' || !id || !SESSION_ID.test(id)) throw new DriveError(404, 'Not found');
  if (parts[3] === 'mentions') {
    const routed = await dispatchMentionsHttp({
      coordinator: mentions,
      hasSession: (sid) => driver.has(sid),
      method: 'POST',
      parts,
      searchParams: new URLSearchParams(),
      body,
      actor: by,
    });
    if (routed) {
      scheduleList(0);
      return json(res, routed.body, routed.status);
    }
  }
  const action = parts.slice(3).join('/');
  if (action === 'fork') {
    // Asked again (the reply was lost): the copy that request made, whatever has changed since.
    const clientId = clientIdOf(body);
    const made = clientId ? driver.startedBy(clientId) : undefined;
    if (made?.forkOf === id) return json(res, { id: made.id });
    // Continue one of Superspace's sessions as a copy (e.g. in another profile at a usage limit).
    if (!driver.has(id)) throw new DriveError(404, 'Not found');
    const srcMeta = driver.meta(id);
    if (srcMeta?.reviewOf) throw new DriveError(409, 'Second-opinion sessions are read-only and cannot be forked');
    if ((srcMeta?.backend ?? 'claude') !== 'claude') {
      throw new DriveError(400, 'Forking is currently supported for Claude Code sessions only');
    }
    if (await driver.isBusy(id)) throw new DriveError(409, 'Wait for the current turn and open prompts to finish before copying this session');
    await refreshList();
    const original = (JSON.parse(listJson) as SessionSummary[]).find((s) => s.id === id);
    if (!original?.cwd || !existsSync(original.cwd)) throw new DriveError(400, 'The session’s folder is gone');
    const prompt = typeof body.prompt === 'string' && body.prompt.trim() ? body.prompt : undefined;
    // A copy runs under the original's profile unless another is chosen (e.g. at a usage limit).
    // In another profile, Claude Code resumes the original by its transcript's path: it reads
    // that file and writes the copy into the new profile's folder, never touching the original.
    const profile = body.profile === undefined ? original.profile : profileOf(body);
    let forkPath: string | undefined;
    if (profile !== original.profile) {
      forkPath = await transcriptOf(id);
      if (!forkPath || !existsSync(forkPath)) throw new DriveError(400, 'This session has no conversation to carry over yet');
    }
    // Preserve authoritative source permission mode so forking never escalates e.g. plan -> default.
    const carriedMode = authoritativePermissionMode(driver.live(id), srcMeta?.settings);
    const carriedSettings: SessionSettings = { ...(srcMeta?.settings ?? {}), permissionMode: carriedMode };
    // Carried on in another profile, it keeps its name (the menu says which profile); a copy in the same one is "Copy of".
    const title = forkPath || original.title.startsWith('Copy of ') ? original.title : `Copy of ${original.title}`.slice(0, 160);
    const forkId = await driver.start({ backend: 'claude', cwd: original.cwd, prompt, forkOf: id, forkPath, profile, title, settings: carriedSettings, by, clientId });
    return json(res, { id: forkId });
  }
  if (action === 'handoff') {
    const clientId = clientIdOf(body);
    if (!clientId) throw new DriveError(400, 'Invalid client id');
    if (driver.meta(id)?.reviewOf) throw new DriveError(409, 'Second-opinion sessions are read-only and cannot be handed off');
    const backend = backendParamOf(body);
    if (!backend) throw new DriveError(400, 'Pick an agent to hand off to');
    if (body?.permissionMode !== undefined) throw new DriveError(400, 'Permission mode is carried over from the source session');
    const profile = profileOf(body, backend);
    const note = typeof body?.note === 'string' && body.note.trim() ? safeSlice(body.note.trim(), 4000) : undefined;
    const newId = await handoffs.handoff({ sourceId: id, targetBackend: backend, profile, note, clientId, by });
    return json(res, { id: newId });
  }
  if (action === 'goal') {
    const spaceId = typeof body?.spaceId === 'string' && /^[\w-]{1,64}$/.test(body.spaceId) ? body.spaceId : DEFAULT_SPACE_ID;
    if (body?.checkCommand !== undefined && body?.checkCommand !== null && typeof body.checkCommand !== 'string') {
      throw new DriveError(400, 'Verification command must be a string.');
    }
    const reqPayload: CreateGoalRequest = {
      objective: typeof body?.objective === 'string' ? body.objective : '',
      verification: typeof body?.verification === 'string' ? body.verification : undefined,
      constraints: typeof body?.constraints === 'string' ? body.constraints : undefined,
      checkCommand: typeof body?.checkCommand === 'string' ? body.checkCommand : undefined,
      maxTurns: typeof body?.maxTurns === 'number' ? body.maxTurns : undefined,
      maxWallMs: typeof body?.maxWallMs === 'number' ? body.maxWallMs : undefined,
      verifyBackend: body?.verifyBackend !== undefined ? verifyBackendParamOf(body.verifyBackend) : undefined,
      verifyProfile: body?.verifyProfile === undefined ? undefined : profileOf({ profile: body.verifyProfile }),
      workId: typeof body?.workId === 'string' && body.workId.trim() ? body.workId.trim() : undefined,
      clientId: clientIdOf(body),
    };
    const goal = await goals.createGoal(id, spaceId, reqPayload, by);
    scheduleMissionBroadcast(spaceId);
    return json(res, { goal });
  }
  if (action === 'council') {
    const clientId = clientIdOf(body);
    if (!clientId) throw new DriveError(400, 'Invalid client id');
    const sourceMeta = driver.meta(id);
    if (!sourceMeta) throw new DriveError(404, 'Session not found');
    if (sourceMeta.reviewOf) throw new DriveError(409, 'Cannot launch a council on a read-only second-opinion session');
    const sourceBackend: BackendId = sourceMeta.backend ?? 'claude';
    const opts = await startOptions(sourceMeta.cwd);
    const otherBackends = BACKENDS.filter((b) => b !== sourceBackend);
    const skipped: Array<{ backend: BackendId; reason: string }> = [];
    const readyTargets = otherBackends.filter((b) => {
      const opt = opts.backends?.find((x) => x.id === b);
      if (opt && !opt.ready) {
        skipped.push({ backend: b, reason: opt.reason ?? 'Not signed in' });
        return false;
      }
      return true;
    });
    if (!readyTargets.length) {
      throw new DriveError(412, 'No other model families are signed in for a cross-model council.');
    }
    const desktopEvidence = desktopAgent.getReviewEvidence(id);
    const payload = await reviews.launchCouncil({
      sourceId: id,
      targetBackends: readyTargets,
      clientId,
      by,
      skipped,
      ...(desktopEvidence.entries.length > 0 ? { desktopEvidence } : {}),
    });
    scheduleList(0);
    return json(res, payload);
  }
  if (action === 'review') {
    const clientId = clientIdOf(body);
    if (!clientId) throw new DriveError(400, 'Invalid client id');
    const backend = backendParamOf(body);
    if (!backend) throw new DriveError(400, 'Pick a model family for the second opinion');
    const profile = profileOf(body, backend);
    const turn =
      body?.turn === undefined || body?.turn === null
        ? undefined
        : typeof body.turn === 'number' && Number.isInteger(body.turn) && body.turn >= 0
          ? body.turn
          : (() => {
              throw new DriveError(400, 'Invalid checkpoint turn');
            })();
    const desktopEvidence = turn === undefined ? desktopAgent.getReviewEvidence(id) : undefined;
    const result = await reviews.startReview({
      sourceId: id,
      targetBackend: backend,
      turn,
      profile,
      clientId,
      by,
      ...(desktopEvidence && desktopEvidence.entries.length > 0 ? { desktopEvidence } : {}),
    });
    scheduleList(0);
    return json(res, result);
  }
  if (action === 'forward-review') {
    const clientId = clientIdOf(body);
    if (!clientId) throw new DriveError(400, 'Invalid client id');
    const expectedTargetId = typeof body?.expectedTargetId === 'string' ? body.expectedTargetId.trim() : '';
    const expectedReplyDigest = typeof body?.expectedReplyDigest === 'string' ? body.expectedReplyDigest.trim() : '';
    const allowResume = body?.allowResume === true;
    const allowStale = body?.allowStale === true;
    const expectedCurrentDiffDigest =
      typeof body?.expectedCurrentDiffDigest === 'string' && body.expectedCurrentDiffDigest.trim()
        ? body.expectedCurrentDiffDigest.trim()
        : undefined;
    const expectedCurrentHeadOid =
      typeof body?.expectedCurrentHeadOid === 'string' && body.expectedCurrentHeadOid.trim()
        ? body.expectedCurrentHeadOid.trim()
        : undefined;
    const result = await reviews.forwardReview({
      auditorId: id,
      expectedTargetId,
      expectedReplyDigest,
      allowResume,
      allowStale,
      ...(expectedCurrentDiffDigest ? { expectedCurrentDiffDigest } : {}),
      ...(expectedCurrentHeadOid ? { expectedCurrentHeadOid } : {}),
      clientId,
      by,
    });
    scheduleList(0);
    return json(res, result);
  }
  if (action === 'review-fix-selected') {
    const clientId = clientIdOf(body);
    if (!clientId) throw new DriveError(400, 'Invalid client id');
    const expectedTargetId = typeof body?.expectedTargetId === 'string' ? body.expectedTargetId.trim() : '';
    const findingIds = Array.isArray(body?.findingIds)
      ? body.findingIds.filter((fid: unknown): fid is string => typeof fid === 'string')
      : [];
    const allowResume = body?.allowResume === true;
    const allowStale = body?.allowStale === true;
    const expectedCurrentDiffDigest =
      typeof body?.expectedCurrentDiffDigest === 'string' && body.expectedCurrentDiffDigest.trim()
        ? body.expectedCurrentDiffDigest.trim()
        : undefined;
    const expectedCurrentHeadOid =
      typeof body?.expectedCurrentHeadOid === 'string' && body.expectedCurrentHeadOid.trim()
        ? body.expectedCurrentHeadOid.trim()
        : undefined;
    const result = await reviews.forwardSelectedFindings({
      auditorId: id,
      findingIds,
      expectedTargetId,
      allowResume,
      allowStale,
      ...(expectedCurrentDiffDigest ? { expectedCurrentDiffDigest } : {}),
      ...(expectedCurrentHeadOid ? { expectedCurrentHeadOid } : {}),
      clientId,
      by,
    });
    scheduleList(0);
    return json(res, result);
  }
  if (action === 'messages') {
    const reqDeviceId = Array.isArray(req.headers['x-superspace-device-id'])
      ? req.headers['x-superspace-device-id'][0]
      : req.headers['x-superspace-device-id'];
    if (reqDeviceId) clientDevices.noteSessionDevice(id, reqDeviceId.trim());
    const rollbackBriefInput = briefs.noteTurnInput(id, {
      inputClientId: clientIdOf(body),
      deviceId: reqDeviceId?.trim() || undefined,
      voiceRequested: body.voicePrompt === true,
    });
    try {
      const turnText = formatVoiceModeTurnText(
        String(body.text ?? ''),
        body.voiceMode === true,
        body.interruptedAfterSpoken,
      );
      await driver.send(id, turnText, by, clientIdOf(body), attachmentsOf(body.attachments));
    } catch (err) {
      rollbackBriefInput();
      throw err;
    }
    return json(res, { ok: true });
  }
  if (action === 'settings') {
    await driver.configure(id, settingsOf(body), by);
    return json(res, { ok: true });
  }
  if (action === 'interrupt') {
    briefs.markInterrupted(id);
    await driver.interrupt(id, by);
    return json(res, { ok: true });
  }
  if (action === 'archive') {
    // Hidden or shown again; it changes nothing but Superspace's list.
    if (!driver.has(id)) throw new DriveError(404, 'Not found');
    if (typeof body.archived !== 'boolean') throw new DriveError(400, 'Say whether to archive');
    await archive.set(id, body.archived, by);
    if (body.archived) {
      simGrants.revokeForSession(id);
      sandboxHost.clearSession(id);
      desktopGrants.revokeSession(id);
      desktopApprovalCrops.clearSession(id);
      driver.cancelHostApprovals(id, 'session_archived');
    }
    scheduleList(0);
    return json(res, { ok: true });
  }
  if (action === 'title') {
    const title = typeof body.title === 'string' ? body.title.replace(/\s+/g, ' ').trim().slice(0, 160) : '';
    if (!title) throw new DriveError(400, 'Write a title');
    await driver.rename(id, title, by);
    scheduleList(0);
    return json(res, { ok: true });
  }
  if (action === 'lost/dismiss') {
    await driver.dismissLost(id, by);
    return json(res, { ok: true });
  }
  if (action === 'delete') {
    // Superspace's own record only; the transcript (and so the conversation) stays.
    const deletedMeta = driver.meta(id);
    const parentOrTarget = deletedMeta?.parent ?? deletedMeta?.reviewOf;
    swiftuiHostPreviews.stopSession(id);
    simGrants.revokeForSession(id);
    desktopGrants.revokeSession(id);
    sandboxHost.clearSession(id);
    desktopAgent.clearSession(id);
    desktopApprovalCrops.clearSession(id);
    driver.cancelHostApprovals(id, 'session_deleted');
    orchestration.deleteForSession(id);
    await driver.remove(id, by);
    mentions.deleteForSession(id);
    scheduleList(0);
    if (parentOrTarget) scheduleOrchestrationBroadcast(parentOrTarget);
    return json(res, { ok: true });
  }
  if (parts[3] === 'swiftui' && parts[4] === 'host-preview') {
    if (parts[5] === 'start' && parts.length === 6) {
      if (body?.confirmed !== true) {
        throw new DriveError(400, 'Explicit human build confirmation (confirmed: true) is required.');
      }
      const cwd = driver.meta(id)?.cwd ?? '';
      const previewId = typeof body?.previewId === 'string' ? body.previewId.trim() : '';
      if (!cwd || !previewId) throw new DriveError(400, 'Missing session workspace or previewId.');
      const expectedBuildKind =
        body?.expectedBuildKind === 'xcode' || body?.expectedBuildKind === 'swiftpm' || body?.expectedBuildKind === 'standalone'
          ? body.expectedBuildKind
          : undefined;
      const expectedContainer = typeof body?.expectedContainer === 'string' ? body.expectedContainer.trim() : undefined;
      const expectedScheme = typeof body?.expectedScheme === 'string' ? body.expectedScheme.trim() : undefined;
      try {
        const started = await swiftuiHostPreviews.start({
          sessionId: id,
          cwd,
          previewId,
          expectedBuildKind,
          expectedContainer,
          expectedScheme,
          width: typeof body?.width === 'number' ? body.width : undefined,
          height: typeof body?.height === 'number' ? body.height : undefined,
          scale: typeof body?.scale === 'number' ? body.scale : undefined,
          appearance: body?.appearance === 'light' ? 'light' : 'dark',
        });
        oplog('swiftui-host-preview-start', { session: id, runId: started.runId, previewId, by });
        return json(res, started);
      } catch (err) {
        throw new DriveError(400, err instanceof Error ? err.message : 'Failed to start host SwiftUI preview.');
      }
    }
    if (parts.length === 7 && parts[6] === 'input') {
      const runId = parts[5] ?? '';
      const event = body as SwiftUIHostInputEvent;
      if (!runId || !event || typeof event.type !== 'string') {
        throw new DriveError(400, 'Invalid host preview input event.');
      }
      const ok = swiftuiHostPreviews.sendInput(id, runId, event);
      if (!ok) return json(res, { ok: false, error: 'Host preview run is not active.' }, 404);
      return json(res, { ok: true });
    }
    if (parts.length === 7 && parts[6] === 'stop') {
      const runId = parts[5] ?? '';
      const ok = runId ? swiftuiHostPreviews.stopRun(id, runId) : false;
      return json(res, { ok });
    }
  }
  if (action === 'stop') {
    briefs.markInterrupted(id);
    simGrants.revokeForSession(id);
    desktopGrants.revokeSession(id);
    desktopApprovalCrops.clearSession(id);
    sandboxHost.clearSession(id);
    driver.cancelHostApprovals(id, 'session_stopped');
    await driver.stop(id, by);
    return json(res, { ok: true });
  }
  if (parts[3] === 'checkpoints' && parts.length === 6 && parts[5] === 'revert') {
    const cwd = driver.meta(id)?.cwd;
    if (!cwd || !existsSync(cwd)) throw new DriveError(404, 'Session folder not found');
    const rawTurn = parts[4] ?? '';
    if (!/^[1-9]\d{0,6}$/.test(rawTurn)) throw new DriveError(400, 'Invalid checkpoint turn');
    await driver.flushCheckpoints(id);
    const targetRepo = await findRepo(cwd);
    if (!targetRepo) throw new DriveError(400, 'That folder is not a git repository');
    const targetRoot = realpathSync(targetRepo.root);
    const result = await withCheckoutReservation(targetRoot, async () => {
      for (const sid of driver.ids()) {
        if (!(await driver.isBusy(sid))) continue;
        const scwd = driver.meta(sid)?.cwd;
        if (!scwd) continue;
        const otherRepo = sid === id ? targetRepo : await findRepo(scwd).catch(() => undefined);
        if (otherRepo && realpathSync(otherRepo.root) === targetRoot) {
          throw new DriveError(409, 'Wait for active sessions in this checkout to finish their turn before reverting.');
        }
      }
      return restoreCheckpoint(cwd, id, Number(rawTurn));
    });
    invalidateDirtyCache(cwd);
    oplog('checkpoint-reverted', { session: id, turn: result.revertedToTurn, oid: result.revertedToOid, by });
    return json(res, result);
  }
  if (action === 'commit') {
    const cwd = driver.meta(id)?.cwd;
    if (!cwd || !existsSync(cwd)) throw new DriveError(404, 'Session folder not found');
    const expectedState = typeof body.expectedState === 'string' ? body.expectedState.trim() : '';
    if (!/^[0-9a-f]{20}$/.test(expectedState)) {
      throw new DriveError(400, 'Refresh changes before committing (missing snapshot token).');
    }
    await driver.flushCheckpoints(id);
    const targetRepo = await findRepo(cwd);
    if (!targetRepo) throw new DriveError(400, 'That folder is not a git repository');
    const targetRoot = realpathSync(targetRepo.root);
    const result = await withCheckoutReservation(targetRoot, async () => {
      for (const sid of driver.ids()) {
        if (!(await driver.isBusy(sid))) continue;
        const scwd = driver.meta(sid)?.cwd;
        if (!scwd) continue;
        const otherRepo = sid === id ? targetRepo : await findRepo(scwd).catch(() => undefined);
        if (otherRepo && realpathSync(otherRepo.root) === targetRoot) {
          throw new DriveError(409, 'Wait for active sessions in this checkout to finish their turn before committing.');
        }
      }
      return commitChanges(cwd, {
        message: typeof body.message === 'string' ? body.message : '',
        expectedBranch: typeof body.expectedBranch === 'string' ? body.expectedBranch : undefined,
        expectedState,
      });
    });
    invalidateDirtyCache(cwd);
    oplog('changes-committed', { session: id, oid: result.oid, branch: result.branch, files: result.filesCommitted, by });
    return json(res, result);
  }
  if (action === 'finish') {
    const cwd = driver.meta(id)?.cwd;
    if (!cwd || !existsSync(cwd)) throw new DriveError(404, 'Session folder not found');
    const expectedBaseBranch = typeof body.expectedBaseBranch === 'string' ? body.expectedBaseBranch.trim() : '';
    const expectedBaseOid = typeof body.expectedBaseOid === 'string' ? body.expectedBaseOid.trim() : '';
    const expectedSourceOid = typeof body.expectedSourceOid === 'string' ? body.expectedSourceOid.trim() : '';
    const confirmTarget = typeof body.confirmTarget === 'string' ? body.confirmTarget.trim() : '';
    if (!expectedBaseBranch || !expectedBaseOid || !expectedSourceOid || !confirmTarget) {
      throw new DriveError(400, 'Missing required landing confirmation parameters');
    }
    await driver.flushCheckpoints(id);
    const sourceRepo = await findRepo(cwd);
    if (!sourceRepo) throw new DriveError(400, 'That folder is not a git repository');
    const main = await resolveMainCheckout(sourceRepo);
    if (!main) throw new DriveError(400, 'This session is not running in a linked git worktree');
    const sourceRoot = realpathSync(sourceRepo.root);
    // Atomically reserve both mainRoot and sourceRoot (deduplicating nested managed worktrees
    // while also locking external linked worktrees outside mainRoot).
    const result = await withCheckoutReservations([main.mainRoot, sourceRoot], () =>
      finishFastForward(
        cwd,
        { expectedBaseBranch, expectedBaseOid, expectedSourceOid, confirmTarget },
        (mainRoot, sourceRoot) => findBusyFinishCheckout(id, mainRoot, sourceRoot),
      ),
    );
    invalidateDirtyCache(sourceRoot);
    invalidateDirtyCache(main.mainRoot);
    const landedWork = missions.work.recordLandingReceipt({
      sessionId: id,
      worktreePath: sourceRoot,
      sourceBranch: result.sourceBranch,
      baseBranch: result.baseBranch,
      landedOid: result.landedOid,
      commitsLanded: result.commitsLanded,
      actor: by,
    });
    if (landedWork.length > 0) scheduleMissionBroadcast();
    oplog('worktree-finished', {
      session: id,
      sourceBranch: result.sourceBranch,
      baseBranch: result.baseBranch,
      oid: result.landedOid,
      commits: result.commitsLanded,
      landedWorkIds: landedWork.map((w) => w.id).join(','),
      by,
    });
    return json(res, result);
  }
  if (parts[3] === 'approve' && parts.length === 4) {
    const requestId = typeof body?.requestId === 'string' ? body.requestId.trim() : '';
    if (!requestId) throw new DriveError(400, 'Missing requestId');
    const { answer, explicitDecision } = parseApprovalPayload(body);
    const expectedRevision = typeof body?.expectedRevision === 'string' && body.expectedRevision.trim() ? body.expectedRevision.trim() : undefined;
    if (parseSandboxRequestId(requestId)) {
      const result = sandboxHost.resolveFromSessionAnswer(id, requestId, answer, by, {
        expectedRevision,
        explicitDecision,
      });
      return json(res, { ...result, confirmed: true });
    }
    const outcome = await driver.answer(id, requestId, answer, by, { expectedRevision });
    desktopApprovalCrops.delete(requestId);
    return json(res, { ok: true, confirmed: outcome.confirmed }, outcome.confirmed ? 200 : 202);
  }
  if (parts[3] === 'requests' && parts.length === 5) {
    let requestId: string;
    try {
      requestId = decodeURIComponent(parts[4] ?? '');
    } catch {
      throw new DriveError(400, 'Invalid request id');
    }
    if (!requestId) throw new DriveError(400, 'Invalid request id');
    const isSandboxReq = Boolean(parseSandboxRequestId(requestId));
    const { answer, explicitDecision } = parseApprovalPayload(body, { allowAnswerBehavior: !isSandboxReq });
    const expectedRevision = typeof body.expectedRevision === 'string' && body.expectedRevision.trim() ? body.expectedRevision.trim() : undefined;
    if (isSandboxReq) {
      const result = sandboxHost.resolveFromSessionAnswer(id, requestId, answer, by, {
        expectedRevision,
        explicitDecision,
      });
      return json(res, { ...result, confirmed: true });
    }
    const outcome = await driver.answer(id, requestId, answer, by, { expectedRevision });
    desktopApprovalCrops.delete(requestId);
    return json(res, { ok: true, confirmed: outcome.confirmed }, outcome.confirmed ? 200 : 202);
  }
  throw new DriveError(404, 'Not found');
}

async function handleApi(req: IncomingMessage, res: ServerResponse, url: URL): Promise<void> {
  const parts = url.pathname.split('/').filter(Boolean); // ['api', ...]
  if (req.method === 'POST') {
    if (!ready) {
      res.setHeader('Retry-After', '1');
      return json(res, { error: 'Superspace is starting; try again in a moment' }, 503);
    }
    try {
      return await handlePost(req, res, parts);
    } catch (err) {
      if (err instanceof DriveError) {
        return json(
          res,
          {
            error: err.message,
            ...(err.code ? { code: err.code } : {}),
            ...(err.payload ?? {}),
          },
          err.status,
        );
      }
      if (
        err instanceof CheckpointError ||
        err instanceof WorktreeError ||
        err instanceof CheckoutBusyError ||
        err instanceof FilePreviewError ||
        err instanceof SimHostError
      ) {
        return json(res, { error: err.message }, err.status);
      }
      throw err;
    }
  }
  if (req.method === 'DELETE' && parts[1] === 'flow' && parts[2] === 'snooze' && parts.length === 4) {
    try {
      assertWriteAuth(req);
      let itemId = '';
      try {
        itemId = decodeURIComponent(parts[3] ?? '');
      } catch {
        return json(res, { error: 'Invalid itemId' }, 400);
      }
      const rawExpVer = url.searchParams.get('expectedSnoozeVersion');
      let expectedSnoozeVersion: number | undefined;
      if (rawExpVer !== null && rawExpVer.trim() !== '') {
        const parsed = Number(rawExpVer);
        if (!Number.isInteger(parsed) || parsed < 0) {
          throw new DriveError(400, 'expectedSnoozeVersion must be a non-negative integer.');
        }
        expectedSnoozeVersion = parsed;
      }
      const prevPrimarySnooze = flowSnoozes.getEntry(itemId);
      const { snoozeVersion } = flowSnoozes.unsnoozeWithVersion(itemId, { expectedSnoozeVersion });
      if (itemId.startsWith('goal:')) {
        const g = goals.getGoal(itemId.slice(5));
        if (g?.workId) {
          const linkedKey = `work:${g.workId}`;
          const linkedEntry = flowSnoozes.getEntry(linkedKey);
          if (
            linkedEntry &&
            (expectedSnoozeVersion === undefined || linkedEntry.createdAt <= (prevPrimarySnooze?.createdAt ?? 0))
          ) {
            flowSnoozes.unsnooze(linkedKey);
          }
        }
      } else if (itemId.startsWith('work:')) {
        const wid = itemId.slice(5);
        for (const g of goals.listGoalsForWork(wid)) {
          const linkedKey = `goal:${g.id}`;
          const linkedEntry = flowSnoozes.getEntry(linkedKey);
          if (
            linkedEntry &&
            (expectedSnoozeVersion === undefined || linkedEntry.createdAt <= (prevPrimarySnooze?.createdAt ?? 0))
          ) {
            flowSnoozes.unsnooze(linkedKey);
          }
        }
      }
      scheduleNextSnoozeWake();
      scheduleFlowBroadcast();
      return json(res, { ok: true, snoozeVersion });
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (req.method === 'DELETE' && parts[1] === 'swiftui' && parts[2] === 'simulators' && parts[3] === 'grants' && parts.length === 5) {
    try {
      assertWriteAuth(req);
      let grantId = '';
      try {
        grantId = decodeURIComponent(parts[4] ?? '');
      } catch {
        return json(res, { error: 'Invalid grant id' }, 400);
      }
      if (!grantId || !simGrants.revoke(grantId)) {
        return notFound(res);
      }
      oplog('swiftui-sim-grant-revoke', { id: grantId });
      return json(res, { ok: true });
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (req.method === 'PATCH' && parts[1] === 'work' && parts.length === 3) {
    if (!ready) {
      res.setHeader('Retry-After', '1');
      return json(res, { error: 'Superspace is starting; try again in a moment' }, 503);
    }
    try {
      const SAFE_WORK_ID = /^[\w:.-]{1,80}$/;
      let workId = '';
      try {
        workId = decodeURIComponent(parts[2] ?? '');
      } catch {
        return json(res, { error: 'Invalid work item id' }, 400);
      }
      if (!SAFE_WORK_ID.test(workId)) throw new DriveError(404, 'Work item not found');
      const body = await readJson(req);
      const by = contextOf(req).by;
      const expectedRevision = typeof body?.expectedRevision === 'number' ? body.expectedRevision : undefined;
      const expectedSnoozeVersion =
        body?.expectedSnoozeVersion === undefined || body?.expectedSnoozeVersion === null
          ? undefined
          : typeof body.expectedSnoozeVersion === 'number' &&
              Number.isInteger(body.expectedSnoozeVersion) &&
              body.expectedSnoozeVersion >= 0
            ? body.expectedSnoozeVersion
            : (() => {
                throw new DriveError(400, 'expectedSnoozeVersion must be a non-negative integer.');
              })();
      const operationId = typeof body?.operationId === 'string' ? body.operationId : undefined;

      let workItem = missions.work.getWorkItem(workId, { includeLinks: true });
      if (!workItem) throw new DriveError(404, `Work item not found: ${workId}`);
      let replayed = false;
      let snoozeVersion: number | undefined;

      const applyWorkSnooze = (target: typeof workItem): number | undefined => {
        if (body?.snooze === undefined || !target) return undefined;
        const snoozeId = `work:${target.id}`;
        let nextVer: number | undefined;
        if (body.snooze === null || body.snooze === false) {
          const prevWorkSnooze = flowSnoozes.getEntry(snoozeId);
          const resUnsnooze = flowSnoozes.unsnoozeWithVersion(snoozeId, { expectedSnoozeVersion });
          nextVer = resUnsnooze.snoozeVersion;
          for (const g of goals.listGoalsForWork(target.id)) {
            const goalSnoozeId = `goal:${g.id}`;
            const goalEntry = flowSnoozes.getEntry(goalSnoozeId);
            if (
              goalEntry &&
              (expectedSnoozeVersion === undefined || goalEntry.createdAt <= (prevWorkSnooze?.createdAt ?? 0))
            ) {
              flowSnoozes.unsnooze(goalSnoozeId);
            }
          }
        } else {
          const durationMs =
            typeof body.snooze === 'object' && body.snooze !== null && typeof body.snooze.durationMs === 'number'
              ? body.snooze.durationMs
              : undefined;
          const entry = flowSnoozes.snooze({
            itemId: snoozeId,
            revision: String(target.revision),
            durationMs,
            expectedSnoozeVersion,
          });
          nextVer = entry.snoozeVersion;
        }
        scheduleNextSnoozeWake();
        return nextVer;
      };

      const hasFieldPatch =
        body?.title !== undefined ||
        body?.description !== undefined ||
        body?.kind !== undefined ||
        body?.status !== undefined ||
        body?.projectKey !== undefined ||
        body?.cwd !== undefined ||
        body?.parentId !== undefined ||
        body?.outcomeNote !== undefined ||
        body?.blockedNote !== undefined ||
        body?.delegateThread !== undefined ||
        body?.dependsOn !== undefined;

      if (body?.archive === true) {
        missions.work.runInTransaction(() => {
          if (body?.snooze !== undefined && expectedSnoozeVersion !== undefined) {
            flowSnoozes.assertExpectedVersion(`work:${workId}`, expectedSnoozeVersion);
          }
          const resArch = missions.work.archiveWorkItem(workId, { expectedRevision, actor: by, operationId });
          workItem = resArch.data;
          replayed = resArch.replayed;
          if (!replayed) snoozeVersion = applyWorkSnooze(workItem);
        });
      } else if (body?.archive === false) {
        missions.work.runInTransaction(() => {
          if (body?.snooze !== undefined && expectedSnoozeVersion !== undefined) {
            flowSnoozes.assertExpectedVersion(`work:${workId}`, expectedSnoozeVersion);
          }
          const resUnarch = missions.work.unarchiveWorkItem(workId, { expectedRevision, actor: by, operationId });
          workItem = resUnarch.data;
          replayed = resUnarch.replayed;
          if (!replayed) snoozeVersion = applyWorkSnooze(workItem);
        });
      } else if (hasFieldPatch) {
        const status =
          body.status === undefined
            ? undefined
            : typeof body.status === 'string' && WORK_STATUSES.includes(body.status as WorkStatus)
              ? (body.status as WorkStatus)
              : (() => {
                  throw new DriveError(400, `Unknown work status: ${String(body.status)}`);
                })();
        const patchKind: WorkKind | undefined =
          body.kind === undefined
            ? undefined
            : typeof body.kind === 'string' && WORK_KINDS.includes(body.kind as WorkKind)
              ? (body.kind as WorkKind)
              : (() => {
                  throw new DriveError(400, `Invalid work kind: ${String(body.kind)} (expected "task" or "milestone").`);
                })();
        missions.work.runInTransaction(() => {
          if (body?.snooze !== undefined && expectedSnoozeVersion !== undefined) {
            flowSnoozes.assertExpectedVersion(`work:${workId}`, expectedSnoozeVersion);
          }
          const resUpd = missions.work.updateWorkItem(workId, {
            ...(typeof body.title === 'string' ? { title: body.title } : {}),
            ...(body.description === null || typeof body.description === 'string' ? { description: body.description } : {}),
            ...(patchKind ? { kind: patchKind } : {}),
            ...(status ? { status } : {}),
            ...(status === 'done' ? { shippedBy: 'human' } : {}),
            ...(body.projectKey === null || typeof body.projectKey === 'string' ? { projectKey: body.projectKey } : {}),
            ...(typeof body.cwd === 'string' ? { cwd: body.cwd } : {}),
            ...(body.parentId === null || typeof body.parentId === 'string' ? { parentId: body.parentId } : {}),
            ...(body.outcomeNote === null || typeof body.outcomeNote === 'string' ? { outcomeNote: body.outcomeNote } : {}),
            ...(body.blockedNote === null || typeof body.blockedNote === 'string' ? { blockedNote: body.blockedNote } : {}),
            ...(body.delegateThread === null || typeof body.delegateThread === 'string' ? { delegateThread: body.delegateThread } : {}),
            ...(Array.isArray(body.dependsOn) ? { dependsOn: body.dependsOn.filter((d: unknown): d is string => typeof d === 'string') } : {}),
            expectedRevision,
            force: body.force === true,
            actor: by,
            operationId,
          });
          workItem = resUpd.data;
          replayed = resUpd.replayed;
          if (!replayed) snoozeVersion = applyWorkSnooze(workItem);
        });
      } else if (body?.snooze !== undefined) {
        const resSnooze = missions.work.runWorkOperation<{ workItem: WorkItem; snoozeVersion?: number }>({
          actor: by,
          operationId,
          payload: {
            op: 'patchWorkSnooze',
            id: workId,
            snooze: body.snooze,
            expectedRevision: expectedRevision ?? null,
            ...(expectedSnoozeVersion !== undefined ? { expectedSnoozeVersion } : {}),
          },
          run: () => {
            const cur = missions.work.getWorkItem(workId, { includeLinks: true });
            if (!cur) throw new DriveError(404, `Work item not found: ${workId}`);
            if (expectedRevision !== undefined && cur.revision !== expectedRevision) {
              throw new DriveError(
                409,
                `Work item revision conflict for ${workId}: expected ${expectedRevision}, current is ${cur.revision}.`,
              );
            }
            const nextVer = applyWorkSnooze(cur);
            return { workId: cur.id, data: { workItem: cur, ...(nextVer !== undefined ? { snoozeVersion: nextVer } : {}) } };
          },
        });
        // Backward-compat if an older work_operations row stored the WorkItem directly.
        const payload = resSnooze.data as { workItem?: WorkItem; snoozeVersion?: number } & Partial<WorkItem>;
        workItem = payload.workItem ?? (payload as WorkItem);
        snoozeVersion = payload.snoozeVersion;
        replayed = resSnooze.replayed;
      } else if (expectedRevision !== undefined && workItem.revision !== expectedRevision) {
        throw new DriveError(
          409,
          `Work item revision conflict for ${workId}: expected ${expectedRevision}, current is ${workItem.revision}.`,
        );
      }

      if (!replayed) {
        scheduleMissionBroadcast(workItem.spaceId);
        scheduleFlowBroadcast();
      }
      return json(res, {
        workItem,
        replayed,
        ...(snoozeVersion !== undefined ? { snoozeVersion } : {}),
      });
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (req.method === 'PATCH' && parts[1] === 'goals' && parts.length === 3) {
    if (!ready) {
      res.setHeader('Retry-After', '1');
      return json(res, { error: 'Superspace is starting; try again in a moment' }, 503);
    }
    try {
      const goalId = parts[2];
      if (!SESSION_ID.test(goalId)) throw new DriveError(404, 'Goal not found');
      const body = await readJson(req);
      const patch: UpdateGoalRequest = {};
      if (body?.verifyBackend !== undefined) {
        patch.verifyBackend = body.verifyBackend === null ? null : verifyBackendParamOf(body.verifyBackend);
      }
      if (body?.verifyProfile !== undefined) {
        patch.verifyProfile = body.verifyProfile === null ? null : (profileOf({ profile: body.verifyProfile }) ?? null);
      }
      if (body?.checkCommand !== undefined) {
        if (body.checkCommand !== null && typeof body.checkCommand !== 'string') {
          throw new DriveError(400, 'Verification command must be a string or null.');
        }
        patch.checkCommand = body.checkCommand;
      }
      if (body?.addTurns !== undefined) {
        if (typeof body.addTurns !== 'number' || !Number.isInteger(body.addTurns)) {
          throw new DriveError(400, 'addTurns must be an integer.');
        }
        patch.addTurns = body.addTurns;
      }
      const rawExpected = body?.expectedRevision ?? body?.revision;
      if (rawExpected !== undefined) {
        if (typeof rawExpected !== 'number' || !Number.isInteger(rawExpected)) {
          throw new DriveError(400, 'expectedRevision must be an integer.');
        }
        patch.expectedRevision = rawExpected;
      }
      const goal = await goals.updateGoal(goalId, patch, contextOf(req).by);
      return json(res, { goal });
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (req.method === 'PATCH' && parts[1] === 'routines' && parts.length === 3) {
    if (!ready) {
      res.setHeader('Retry-After', '1');
      return json(res, { error: 'Superspace is starting; try again in a moment' }, 503);
    }
    try {
      const body = await readJson(req);
      const result = await dispatchRoutinesHttp({
        scheduler: routines,
        method: 'PATCH',
        parts,
        searchParams: url.searchParams,
        body: body ?? {},
        actor: contextOf(req).by,
      });
      if (!result) return notFound(res);
      return json(res, result.body, result.status);
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (req.method === 'PATCH' && parts[1] === 'desktop' && parts[2] === 'settings' && parts.length === 3) {
    if (!ready) {
      res.setHeader('Retry-After', '1');
      return json(res, { error: 'Superspace is starting; try again in a moment' }, 503);
    }
    try {
      const body = await readJson(req);
      const hasAllowDesktop = body?.allowDesktopMode !== undefined;
      const hasMlxEnabled = body?.mlxPointerEnabled !== undefined;
      const hasMlxUrl = body?.mlxPointerURL !== undefined;
      if (!hasAllowDesktop && !hasMlxEnabled && !hasMlxUrl) {
        return json(
          res,
          { error: 'Provide at least one setting: allowDesktopMode, mlxPointerEnabled, or mlxPointerURL.' },
          400,
        );
      }
      if (hasAllowDesktop && typeof body.allowDesktopMode !== 'boolean') {
        return json(res, { error: 'Provide boolean allowDesktopMode.' }, 400);
      }
      if (hasMlxEnabled && typeof body.mlxPointerEnabled !== 'boolean') {
        return json(res, { error: 'Provide boolean mlxPointerEnabled.' }, 400);
      }
      if (hasMlxUrl && body.mlxPointerURL !== null && typeof body.mlxPointerURL !== 'string') {
        return json(res, { error: 'Provide string or null mlxPointerURL.' }, 400);
      }
      const settings = desktopGrants.updateSettings({
        ...(hasAllowDesktop ? { allowDesktopMode: body.allowDesktopMode } : {}),
        ...(hasMlxEnabled ? { mlxPointerEnabled: body.mlxPointerEnabled } : {}),
        ...(hasMlxUrl ? { mlxPointerURL: body.mlxPointerURL } : {}),
      });
      writeDesktopSettings(settings, contextOf(req).by);
      return json(res, settings);
    } catch (err) {
      if (err instanceof DriveError || err instanceof DesktopControlError) {
        return json(
          res,
          { error: err.message, ...(err instanceof DesktopControlError && err.code ? { code: err.code } : {}) },
          err.status,
        );
      }
      throw err;
    }
  }
  if (req.method === 'PATCH' && parts[1] === 'desktop' && parts[2] === 'grants' && parts.length === 4) {
    if (!ready) {
      res.setHeader('Retry-After', '1');
      return json(res, { error: 'Superspace is starting; try again in a moment' }, 503);
    }
    try {
      const body = await readJson(req);
      let grantId = '';
      try {
        grantId = decodeURIComponent(parts[3] ?? '');
      } catch {
        return json(res, { error: 'Invalid grant id' }, 400);
      }
      if (!grantId) return json(res, { error: 'Invalid grant id' }, 400);
      const hasFocus = body?.allowFocusEscalation !== undefined;
      const hasDelegatable = body?.delegatable !== undefined;
      if (!hasFocus && !hasDelegatable) {
        return json(res, { error: 'Provide boolean allowFocusEscalation and/or delegatable.' }, 400);
      }
      if (hasFocus && typeof body.allowFocusEscalation !== 'boolean') {
        return json(res, { error: 'Provide boolean allowFocusEscalation.' }, 400);
      }
      if (hasDelegatable && typeof body.delegatable !== 'boolean') {
        return json(res, { error: 'Provide boolean delegatable.' }, 400);
      }
      let grant = desktopGrants.getById(grantId);
      if (!grant) {
        return notFound(res);
      }
      if (hasDelegatable) {
        grant = desktopGrants.setDelegatable(grantId, body.delegatable);
        if (!grant) return notFound(res);
      }
      if (hasFocus) {
        grant = desktopGrants.setFocusEscalation(grantId, body.allowFocusEscalation);
        if (!grant) return notFound(res);
      }
      oplog('desktop-grant-update', {
        id: grant.id,
        sessionId: grant.sessionId,
        allowFocusEscalation: grant.allowFocusEscalation,
        delegatable: grant.delegatable,
        by: contextOf(req).by,
      });
      return json(res, { grant });
    } catch (err) {
      if (err instanceof DriveError || err instanceof DesktopControlError) {
        return json(
          res,
          { error: err.message, ...(err instanceof DesktopControlError && err.code ? { code: err.code } : {}) },
          err.status,
        );
      }
      throw err;
    }
  }
  if (req.method === 'DELETE' && parts[1] === 'desktop' && parts[2] === 'grants' && parts.length === 4) {
    try {
      assertWriteAuth(req);
      let grantId = '';
      try {
        grantId = decodeURIComponent(parts[3] ?? '');
      } catch {
        return json(res, { error: 'Invalid grant id' }, 400);
      }
      if (!grantId || !desktopGrants.revoke(grantId)) {
        return notFound(res);
      }
      desktopApprovalCrops.clearGrant(grantId);
      oplog('desktop-grant-revoke', { id: grantId });
      return json(res, { ok: true });
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (req.method === 'DELETE' && parts[1] === 'terminals' && parts.length === 3) {
    try {
      assertWriteAuth(req);
      const termId = decodeURIComponent(parts[2] ?? '');
      if (!/^term[_-][\w-]{4,48}$/.test(termId)) return notFound(res);
      const closed = terminals.close(termId);
      if (!closed) return notFound(res);
      return json(res, { ok: true });
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  const isFileRoute = req.method === 'HEAD' && parts[1] === 'sessions' && parts.length === 4 && parts[3] === 'file';
  if (req.method !== 'GET' && !isFileRoute) return json(res, { error: 'Method not allowed' }, 405);

  if (parts[1] === 'health' && parts.length === 2) return json(res, await health());
  // Which code is running, for tools/service.ts status.
  if (parts[1] === 'version' && parts.length === 2) return json(res, { commit: COMMIT, protocol: RUNNER_PROTOCOL });
  // Challenge-response proof for the local desktop app so a port-4317 squatter can never trick it into releasing the pairing key.
  if (parts[1] === 'pair' && parts[2] === 'prove' && parts.length === 3) {
    const nonce = url.searchParams.get('nonce') ?? '';
    if (!/^[0-9a-f]{16,64}$/i.test(nonce)) return json(res, { error: 'Invalid nonce' }, 400);
    const proof = createHmac('sha256', SECRET).update(`superspace-host-proof:${nonce.toLowerCase()}`).digest('hex');
    return json(res, { ok: true, proof });
  }
  // Thin desktop shell sync endpoints (strictly gated by local/Tailscale admission) for 1-second MacBook updates.
  if (parts[1] === 'desktop' && parts.length === 3) {
    const desktopDir = join(ROOT, 'desktop');
    if (parts[2] === 'shell.json') {
      try {
        const pkg = JSON.parse(await readFile(join(desktopDir, 'package.json'), 'utf8')) as { version?: string };
        const runtimePkg = JSON.stringify(
          { name: 'superspace', version: pkg.version ?? '0.1.0', type: 'module', main: 'main.mjs' },
          null,
          2,
        ) + '\n';
        const files: Record<string, string> = {
          'package.json': runtimePkg,
          'main.mjs': await readFile(join(desktopDir, 'main.mjs'), 'utf8'),
          'preload.cjs': await readFile(join(desktopDir, 'preload.cjs'), 'utf8'),
          'offline.html': await readFile(join(desktopDir, 'offline.html'), 'utf8'),
        };
        const binaryFiles: Record<string, string> = {};
        const stateDesktopDir = join(STATE_DIR, 'desktop');
        for (const icon of ['trayTemplate.png', 'trayTemplate@2x.png', 'dock-icon-dark.png', 'dock-icon-light.png']) {
          const statePath = join(stateDesktopDir, icon);
          const repoPath = join(desktopDir, 'assets', icon);
          const iconPath = existsSync(statePath) ? statePath : repoPath;
          if (existsSync(iconPath)) {
            binaryFiles[`assets/${icon}`] = (await readFile(iconPath)).toString('base64');
          }
        }
        const stateIcns = join(stateDesktopDir, 'icon.icns');
        const repoIcns = join(desktopDir, 'assets', 'icon.icns');
        const icnsPath = existsSync(stateIcns) ? stateIcns : repoIcns;
        const iconIcns = existsSync(icnsPath) ? (await readFile(icnsPath)).toString('base64') : undefined;
        const stateCar = join(stateDesktopDir, 'Assets.car');
        const repoCar = join(desktopDir, 'assets', 'Assets.car');
        const carPath = existsSync(stateCar) ? stateCar : repoCar;
        const assetsCar = existsSync(carPath) ? (await readFile(carPath)).toString('base64') : undefined;
        return json(res, { commit: COMMIT, version: pkg.version ?? '0.1.0', files, binaryFiles, iconIcns, assetsCar });
      } catch {
        return json(res, { error: 'Desktop shell sources unavailable on this host' }, 404);
      }
    }
    if (parts[2] === 'sync.sh') {
      const scriptPath = join(ROOT, 'tools', 'sync-desktop-macbook.sh');
      if (!existsSync(scriptPath)) return notFound(res);
      const body = await readFile(scriptPath, 'utf8');
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store' });
      res.end(body);
      return;
    }
    if (parts[2] === 'app.zip') {
      const stateZip = join(STATE_DIR, 'desktop', 'Superspace-macOS.zip');
      const repoZip = join(desktopDir, 'dist', 'Superspace-macOS.zip');
      const zipPath = existsSync(stateZip) ? stateZip : existsSync(repoZip) ? repoZip : undefined;
      if (!zipPath) {
        return json(res, { error: 'Superspace-macOS.zip not built yet (run `npm run desktop:build` on the host)' }, 404);
      }
      const st = statSync(zipPath);
      res.writeHead(200, {
        'content-type': 'application/zip',
        'content-length': String(st.size),
        'content-disposition': 'attachment; filename="Superspace-macOS.zip"',
        'cache-control': 'no-store',
      });
      createReadStream(zipPath).pipe(res);
      return;
    }
  }
  if (parts[1] === 'previews' && parts.length === 2) {
    if (!previewProxy || !previewReady) {
      return json(res, { enabled: false, ports: [] });
    }
    await refreshList();
    const sessions = (JSON.parse(listJson) as SessionSummary[]).map((s) => ({
      id: s.id,
      title: s.title,
      cwd: s.cwd,
    }));
    const ctx = contextOf(req);
    return json(
      res,
      await previewProxy.status(ctx.via, req.headers.host ?? '', sessions, {
        callerDeviceId: ctx.device?.id,
        includeResetToken: false,
      }),
    );
  }
  if (parts[1] === 'terminals' && parts.length === 2) {
    const sid = url.searchParams.get('sessionId') ?? undefined;
    return json(res, { terminals: terminals.list(sid) });
  }
  if (parts[1] === 'terminals' && parts.length === 4 && parts[3] === 'stream') {
    const termId = parts[2] ?? '';
    if (!/^term[_-][\w-]{4,48}$/.test(termId)) return notFound(res);
    const rawSince = Number(url.searchParams.get('sinceSeq') ?? '0');
    const sinceSeq = Number.isInteger(rawSince) && rawSince >= 0 ? rawSince : 0;
    const snap = terminals.readSince(termId, sinceSeq);
    if (!snap) return notFound(res);
    sseHeaders(res);
    let closed = false;
    const onOutput = (id: string, chunk: { seq: number; data: string }) => {
      if (closed || id !== termId) return;
      const ev: TerminalStreamEvent = { type: 'output', chunk };
      send(res, 'terminal', JSON.stringify(ev));
    };
    const onExit = (id: string, info: { code: number | null; signal: string | null }) => {
      if (closed || id !== termId) return;
      const ev: TerminalStreamEvent = { type: 'exit', code: info.code, signal: info.signal };
      send(res, 'terminal', JSON.stringify(ev));
    };
    const keepAlive = setInterval(() => {
      if (!closed) send(res, 'ping', '{}');
    }, 15_000);
    res.on('close', () => {
      closed = true;
      clearInterval(keepAlive);
      terminals.off('output', onOutput);
      terminals.off('exit', onExit);
    });
    terminals.on('output', onOutput);
    terminals.on('exit', onExit);
    const snapEv: TerminalStreamEvent = {
      type: 'snapshot',
      info: snap.info,
      chunks: snap.chunks,
      ...(snap.truncated ? { truncated: true } : {}),
    };
    send(res, 'terminal', JSON.stringify(snapEv));
    return;
  }
  if (parts[1] === 'workspace' && parts.length === 2) {
    const spaceId = url.searchParams.get('space') ?? undefined;
    if (spaceId && !/^[\w-]{1,64}$/.test(spaceId)) return notFound(res);
    return json(res, { ...workspaces.getState(spaceId), presets: WORKSPACE_PRESETS });
  }
  if (parts[1] === 'widgets' && parts.length === 2) {
    await refreshList();
    const spaceId = url.searchParams.get('space') ?? undefined;
    if (spaceId && !/^[\w-]{1,64}$/.test(spaceId)) return notFound(res);
    const list = widgets.listWidgets(spaceId);
    const sessions = JSON.parse(listJson) as SessionSummary[];
    const missionSnap = missions.snapshot(spaceId);
    const quota = quotaTracker.snapshot();
    const ctx = contextOf(req);
    const previews =
      previewProxy && previewReady
        ? await previewProxy
            .status(
              ctx.via,
              req.headers.host ?? '',
              sessions.map((s) => ({ id: s.id, title: s.title, cwd: s.cwd })),
              { callerDeviceId: ctx.device?.id, includeResetToken: false },
            )
            .catch(() => undefined)
        : undefined;
    const projections: Record<string, ReturnType<typeof buildWidgetProjection>> = {};
    for (const w of list) {
      if (w.enabled) {
        projections[w.id] = buildWidgetProjection(w.scopes, {
          sessions,
          missions: missionSnap,
          quota,
          previews,
        });
      }
    }
    return json(res, {
      widgets: list,
      projections,
      templates: BUILTIN_WIDGET_TEMPLATES.map(({ id, name, description, scopes }) => ({ id, name, description, scopes })),
    });
  }
  if (parts[1] === 'sandbox' && parts[2] === 'status' && parts.length === 3) {
    return json(res, sandboxHost.status());
  }
  if (parts[1] === 'transcribe' && parts[2] === 'status' && parts.length === 3) {
    return json(res, getTranscribeStatus());
  }
  if (parts[1] === 'tts' && parts[2] === 'status' && parts.length === 3) {
    return json(res, await tts.getStatus());
  }
  if (parts[1] === 'push' && parts[2] === 'status' && parts.length === 3) {
    const endpoint = url.searchParams.get('endpoint') ?? '';
    return json(res, {
      publicKey: push.publicKey(),
      count: push.subscriptionCount(),
      subscribed: endpoint ? push.hasEndpoint(endpoint) : false,
    });
  }
  if (parts[1] === 'routines') {
    const result = await dispatchRoutinesHttp({
      scheduler: routines,
      method: 'GET',
      parts,
      searchParams: url.searchParams,
      actor: 'human',
    });
    if (!result) return notFound(res);
    return json(res, result.body, result.status);
  }
  if (parts[1] === 'work' && parts.length === 2) {
    await refreshList();
    missions.work.archiveStaleTerminalItems(DEFAULT_WORK_AUTO_ARCHIVE_MS);
    const includeDone = url.searchParams.get('includeDone') === '1' || url.searchParams.get('includeDone') === 'true';
    const includeArchived =
      url.searchParams.get('includeArchived') === '1' || url.searchParams.get('includeArchived') === 'true';
    const spaceId = url.searchParams.get('space') ?? undefined;
    if (spaceId && !/^[\w-]{1,64}$/.test(spaceId)) return notFound(res);
    const projectKey = url.searchParams.get('projectKey') ?? undefined;

    const sessions = JSON.parse(listJson) as SessionSummary[];
    const pendingBySession = new Map<string, PendingRequest[]>();
    const liveBySession = new Map<string, LiveState>();
    for (const s of sessions) {
      const live = liveOf(s.id);
      if (live) {
        liveBySession.set(s.id, live);
        if (live.pending.length > 0) pendingBySession.set(s.id, live.pending);
      }
    }
    const rawItems = missions.work.listWorkItems({
      spaceId,
      projectKey,
      includeArchived,
      includeLinks: true,
    });
    const foreignSessionIds = spaceId ? missions.work.listForeignSpaceSessionIds(spaceId) : undefined;
    const dirtySessionIds = await collectDirtySessionIds(sessions);
    const flowSnap = deriveFlow({
      sessions,
      pendingBySession,
      liveBySession,
      artifacts: spaces.listAllArtifacts(),
      cohorts: missions.listCohorts(),
      goals: goals.listGoals(),
      suppressedGoalIds: routines.listQuietGoalIds(),
      workItems: rawItems,
      resolveWorkItemById: (id) => missions.work.getWorkItem(id),
      ...(foreignSessionIds ? { foreignSessionIds } : {}),
      includeArchivedWork: includeArchived,
      includeDoneWork: includeDone,
      dirtySessionIds,
      latestBriefBySession: briefs.latestBySession(),
      snoozes: flowSnoozes.listAll(),
      now: Date.now(),
    });
    const projected = flowSnap.workItems ?? [];
    return json(res, {
      generatedAt: flowSnap.generatedAt,
      workItems: projected,
      items: projected,
      unlinkedActiveSessions: flowSnap.unlinkedActiveSessions ?? [],
      runningWorkCount: flowSnap.runningWorkCount ?? 0,
    });
  }
  if (parts[1] === 'flow' && parts.length === 2) {
    await refreshList();
    const sessions = JSON.parse(listJson) as SessionSummary[];
    const pendingBySession = new Map<string, PendingRequest[]>();
    const liveBySession = new Map<string, LiveState>();
    for (const s of sessions) {
      const live = liveOf(s.id);
      if (live) {
        liveBySession.set(s.id, live);
        if (live.pending.length > 0) pendingBySession.set(s.id, live.pending);
      }
    }
    const dirtySessionIds = await collectDirtySessionIds(sessions);
    const snapshot = deriveFlow({
      sessions,
      pendingBySession,
      liveBySession,
      artifacts: spaces.listAllArtifacts(),
      cohorts: missions.listCohorts(),
      goals: goals.listGoals(),
      suppressedGoalIds: routines.listQuietGoalIds(),
      workItems: missions.work.listWorkItems({ includeLinks: true }),
      resolveWorkItemById: (id) => missions.work.getWorkItem(id),
      dirtySessionIds,
      latestBriefBySession: briefs.latestBySession(),
      snoozes: flowSnoozes.listAll(),
      now: Date.now(),
    });
    return json(res, snapshot);
  }
  if (parts[1] === 'missions' && parts.length === 2) {
    await refreshList();
    const spaceId = url.searchParams.get('space') ?? undefined;
    if (spaceId && !/^[\w-]{1,64}$/.test(spaceId)) return notFound(res);
    const sessions = JSON.parse(listJson) as SessionSummary[];
    missions.evaluateStalls({
      sessions: sessions.map((s) => ({
        id: s.id,
        title: s.title,
        status: s.status,
        lastActivity: s.lastActivity,
        waitingFor: s.waitingFor,
        attention: s.attention,
        parent: s.parent,
        error: s.error,
      })),
      blockedMail: messaging.blockedMailSignals(),
    });
    return json(res, missions.snapshot(spaceId));
  }
  if (parts[1] === 'threads' && parts.length === 4 && parts[3] === 'segments') {
    const id = parts[2];
    if (!id || !SESSION_ID.test(id)) return notFound(res);
    const state = threadSwitch.getState(id);
    if (!state) return notFound(res);
    return json(res, state);
  }
  if (parts[1] === 'worktrees' && parts.length === 2) {
    await refreshList();
    const sessions = JSON.parse(listJson) as SessionSummary[];
    // Only probe historical Claude folders that actually have a `.superspace` or `.claude/worktrees`
    // directory so a headless LaunchAgent never triggers macOS TCC `open()` prompts on unrelated volumes.
    const foldersWithWorktrees = (await knownFolders()).filter(
      (p) => existsSync(join(p, '.superspace')) || existsSync(join(p, '.claude', 'worktrees')),
    );
    const openWorktreePaths = collectOpenWorktreePaths({
      db,
      sessions,
      sessionCwdById: (sid) => driver.meta(sid)?.cwd,
      resolveWorktreeRoot: (cwd) => (isLinkedGitWorktreeSync(cwd) ? resolveWorktreeRootSync(cwd) : undefined),
    });
    const repoRoots = [
      ...foldersWithWorktrees,
      ...sessions.flatMap((s) => [s.project.path, s.cwd].filter(Boolean)),
      ...driver.worktrees().map((w) => w.origin),
      ...openWorktreePaths,
    ];
    const knownManagedPaths = new Set(
      driver.worktrees().map((w) => resolveWorktreeRootSync(w.path) ?? w.path).filter(Boolean),
    );
    return json(res, { worktrees: await listWorktrees(repoRoots, sessions, { openWorktreePaths, knownManagedPaths }) });
  }
  if (parts[1] === 'whoami' && parts.length === 2) {
    const ctx = contextOf(req);
    const rawUser = (() => {
      try {
        return userInfo().username;
      } catch {
        return '';
      }
    })();
    const owner = rawUser ? rawUser.charAt(0).toUpperCase() + rawUser.slice(1) : 'Workspace';
    return json(res, { via: ctx.via, device: ctx.device?.name, owner });
  }
  if (parts[1] === 'options' && parts.length === 2) {
    await refreshList();
    return json(res, await startOptions(url.searchParams.get('cwd') ?? undefined));
  }
  // Paths in a folder a new session may start in, for @-mentions.
  if (parts[1] === 'files' && parts.length === 2) {
    const cwd = url.searchParams.get('cwd') ?? '';
    if (!(await knownFolders()).includes(cwd)) return notFound(res);
    return json(res, await findFiles(cwd, url.searchParams.get('q') ?? ''));
  }

  if (parts[1] === 'sessions' && parts.length === 2) {
    await refreshList();
    return json(res, JSON.parse(listJson));
  }
  if (parts[1] === 'quota' && parts.length === 2) {
    await attached;
    // Refresh latest live runner quota observations + 60s-cached official `agy usage --json`.
    for (const id of driver.ids()) {
      observeSessionQuota(driver.meta(id), driver.live(id)?.quota);
    }
    await quotaTracker.refreshAgy(() => readAgyUsageCached(false, 60_000).then((r) => r.quota)).catch(() => {});
    return json(res, quotaTracker.snapshot());
  }
  if (parts[1] === 'spaces' && parts.length === 6 && parts[3] === 'artifacts' && parts[5] === 'revisions') {
    const spaceId = parts[2] ?? '';
    if (!/^[\w-]{1,40}$/.test(spaceId)) return notFound(res);
    let artifactId = '';
    try {
      artifactId = decodeURIComponent(parts[4] ?? '');
    } catch {
      return json(res, { error: 'Invalid artifact id' }, 400);
    }
    if (!/^[\w:-]{1,64}$/.test(artifactId)) return notFound(res);
    try {
      return json(res, { revisions: spaces.listArtifactRevisions(spaceId, artifactId) });
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (parts[1] === 'spaces' && parts.length === 2) {
    await refreshList();
    const spaceId = url.searchParams.get('space') || DEFAULT_SPACE_ID;
    if (!/^[\w-]{1,40}$/.test(spaceId)) return notFound(res);
    const rawOffset = url.searchParams.get('offset');
    const rawLimit = url.searchParams.get('limit');
    const offset = rawOffset !== null && /^\d+$/.test(rawOffset) ? Number(rawOffset) : undefined;
    const limit = rawLimit !== null && /^\d+$/.test(rawLimit) ? Number(rawLimit) : undefined;
    try {
      return json(res, spaces.snapshot(spaceId, JSON.parse(listJson) as SessionSummary[], { offset, limit }));
    } catch (err) {
      if (err instanceof DriveError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  // Conversations Oskar may import, read only now that he's picking one.
  if (parts[1] === 'conversations' && parts.length === 2) {
    await attached;
    return json(res, await conversations.list((url.searchParams.get('q') ?? '').slice(0, 200), (id) => driver.has(id), importedCopies()));
  }
  if (parts[1] === 'events' && parts.length === 2) {
    const keepAlive = setInterval(() => send(res, 'ping', '{}'), 15_000);
    res.on('close', () => {
      clearInterval(keepAlive);
      listClients.delete(res);
    });
    sseHeaders(res);
    await refreshList();
    // The whole list first, then (from the same moment) only what changes.
    if (!res.closed) {
      send(res, 'sessions', listJson);
      listClients.add(res);
    }
    return;
  }
  if (parts[1] === 'swiftui' && parts[2] === 'simulators' && parts.length === 3) {
    const simulators = await listSimulators();
    return json(res, { simulators });
  }
  if (parts[1] === 'swiftui' && parts[2] === 'simulators' && parts[3] === 'grants' && parts.length === 4) {
    if (!matches(SECRET, req.headers['x-superspace-key'])) {
      return json(res, { error: 'This browser isn’t paired with Superspace yet' }, 401);
    }
    const sessionId = (url.searchParams.get('sessionId') ?? '').trim() || undefined;
    return json(res, { grants: simGrants.listActive(sessionId ? { sessionId } : undefined) });
  }
  if (parts[1] === 'desktop' && parts[2] === 'settings' && parts.length === 3) {
    if (!matches(SECRET, req.headers['x-superspace-key'])) {
      return json(res, { error: 'This browser isn’t paired with Superspace yet' }, 401);
    }
    return json(res, desktopGrants.getSettings());
  }
  if (parts[1] === 'desktop' && parts[2] === 'pointer-lease' && parts.length === 3) {
    if (!matches(SECRET, req.headers['x-superspace-key'])) {
      return json(res, { error: 'This browser isn’t paired with Superspace yet' }, 401);
    }
    const deviceId = (url.searchParams.get('deviceId') ?? '').trim();
    if (deviceId) {
      if (!DESKTOP_DEVICE_ID_RE.test(deviceId)) {
        return json(res, { error: 'Provide a valid deviceId query parameter.' }, 400);
      }
      return json(res, { deviceId, lease: desktopGrants.getPointerLease(deviceId) ?? null });
    }
    return json(res, { leases: desktopGrants.listPointerLeases() });
  }
  if (parts[1] === 'desktop' && parts[2] === 'fast-cu' && parts[3] === 'health' && parts.length === 4) {
    if (!matches(SECRET, req.headers['x-superspace-key'])) {
      return json(res, { error: 'This browser isn’t paired with Superspace yet' }, 401);
    }
    const validateLoopbackBase = (rawUrl: unknown, rawToken: unknown): { baseUrl: string; token: string } | null => {
      if (typeof rawUrl !== 'string' || typeof rawToken !== 'string') return null;
      const token = rawToken.trim();
      if (!token) return null;
      try {
        const u = new URL(rawUrl.trim());
        if (u.protocol !== 'http:') return null;
        if (u.hostname !== '127.0.0.1' && u.hostname !== 'localhost' && u.hostname !== '[::1]') return null;
        return { baseUrl: `${u.protocol}//${u.host}`, token };
      } catch {
        return null;
      }
    };
    let fastCfg = validateLoopbackBase(process.env.SUPERSPACE_FASTCU_URL, process.env.SUPERSPACE_FASTCU_TOKEN);
    if (!fastCfg) {
      const discoveryFile = join(STATE_DIR, 'fastcu-service.json');
      try {
        const st = statSync(discoveryFile);
        if (st.isFile() && (st.mode & 0o077) === 0) {
          const parsed = JSON.parse(await readFile(discoveryFile, 'utf8'));
          fastCfg = validateLoopbackBase(parsed?.url, parsed?.token);
        }
      } catch {}
    }
    if (!fastCfg) {
      return json(res, { ok: false, error: 'fastcu_service_not_running' }, 503);
    }
    try {
      const upstream = await fetch(`${fastCfg.baseUrl}/health`, {
        method: 'GET',
        redirect: 'error',
        signal: AbortSignal.timeout(2000),
      });
      if (!upstream.ok) {
        return json(res, { ok: false, error: `fastcu_upstream_http_${upstream.status}` }, 503);
      }
      const data = (await upstream.json()) as Record<string, unknown>;
      return json(res, { ok: true, fastcuReady: data.status === 'ok', ...data });
    } catch {
      return json(res, { ok: false, error: 'fastcu_service_unreachable' }, 503);
    }
  }
  if (parts[1] === 'desktop' && parts[2] === 'status' && parts.length === 3) {
    if (!matches(SECRET, req.headers['x-superspace-key'])) {
      return json(res, { error: 'This browser isn’t paired with Superspace yet' }, 401);
    }
    const sessionId = (url.searchParams.get('sessionId') ?? '').trim() || undefined;
    const clients = desktopBridge.connectedClients();
    return json(res, {
      connected: clients.length > 0,
      clients,
      grants: desktopGrants.list(sessionId),
    });
  }
  if (parts[1] === 'desktop' && parts[2] === 'approvals' && parts[4] === 'crop' && parts.length === 5) {
    if (!matches(SECRET, req.headers['x-superspace-key'])) {
      return json(res, { error: 'This browser isn’t paired with Superspace yet' }, 401);
    }
    let requestId = '';
    try {
      requestId = decodeURIComponent(parts[3] ?? '');
    } catch {
      return json(res, { error: 'Invalid requestId' }, 400);
    }
    const crop = desktopApprovalCrops.get(requestId);
    if (!crop) {
      res.setHeader('Cache-Control', 'no-store');
      res.setHeader('X-Content-Type-Options', 'nosniff');
      return json(res, { error: 'Approval crop preview is not available or has expired.' }, 404);
    }
    res.writeHead(200, {
      'Content-Type': crop.mimeType,
      'Content-Length': String(crop.data.byteLength),
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
    });
    res.end(crop.data);
    return;
  }
  if (parts[1] === 'desktop' && parts[2] === 'peek' && parts.length === 4) {
    if (!matches(SECRET, req.headers['x-superspace-key'])) {
      return json(res, { error: 'This browser isn’t paired with Superspace yet' }, 401);
    }
    let grantId = '';
    try {
      grantId = decodeURIComponent(parts[3] ?? '');
    } catch {
      return json(res, { error: 'Invalid grantId' }, 400);
    }
    try {
      const snapshot = await desktopAgent.peek(grantId);
      res.writeHead(200, {
        'Content-Type': snapshot.mimeType,
        'Content-Length': String(snapshot.data.byteLength),
        'Cache-Control': 'no-store',
        'X-Content-Type-Options': 'nosniff',
        'X-Desktop-Frame-Id': snapshot.frameId,
      });
      res.end(snapshot.data);
      return;
    } catch (err) {
      if (err instanceof DesktopControlError) {
        res.setHeader('Cache-Control', 'no-store');
        res.setHeader('X-Content-Type-Options', 'nosniff');
        return json(res, { error: err.message, ...(err.code ? { code: err.code } : {}) }, err.status);
      }
      throw err;
    }
  }
  if (parts[1] === 'desktop' && parts[2] === 'storyboard' && parts.length === 3) {
    if (!matches(SECRET, req.headers['x-superspace-key'])) {
      return json(res, { error: 'This browser isn’t paired with Superspace yet' }, 401);
    }
    const sessionId = (url.searchParams.get('sessionId') ?? '').trim();
    if (!sessionId || !SESSION_ID.test(sessionId)) {
      return json(res, { error: 'Provide a valid sessionId query parameter.' }, 400);
    }
    return json(res, {
      sessionId,
      entries: desktopAgent.storyboard.list(sessionId),
    });
  }
  if (parts[1] === 'swiftui' && parts[2] === 'simulators' && parts[3] === 'stream' && parts.length === 6 && parts[5] === 'events') {
    const runId = parts[4] ?? '';
    if (!runId || !simStreams.attachEvents(runId, res)) {
      return json(res, { error: 'Simulator stream not found or ended.' }, 404);
    }
    return;
  }
  const id = parts[2];
  if (parts[1] !== 'sessions' || !id || !SESSION_ID.test(id)) return notFound(res);

  if (parts[3] === 'stream' && parts.length === 4) return openStream(id, req, res);
  if (parts[3] === 'live' && parts.length === 4 && driver.has(id)) return json(res, liveOf(id));
  if (parts[3] === 'briefs' && parts.length === 4 && driver.has(id)) return json(res, { briefs: briefs.listForSession(id) });
  if (parts[3] === 'goal' && parts.length === 4 && driver.has(id)) {
    return json(res, { goal: goals.latestGoalForSession(id) ?? null });
  }
  if (parts[3] === 'orchestration' && parts.length === 4 && driver.has(id)) {
    await refreshList();
    let sessions: SessionSummary[] = [];
    try {
      sessions = JSON.parse(listJson) as SessionSummary[];
    } catch {
      sessions = [];
    }
    const rootId = resolveOrchestrationRoot(id);
    const snap = buildOrchestrationSnapshot({
      sessionId: id,
      sessions,
      cohorts: missions.snapshot(DEFAULT_SPACE_ID).cohorts,
      goal: goals.latestGoalForSession(rootId) ?? null,
      recordedEvents: orchestration.listEvents(rootId),
      sessionDetails: (sid) => {
        const m = driver.meta(sid);
        const l = driver.live(sid);
        return { model: l?.settings?.model ?? m?.settings?.model, createdAt: m?.createdAt };
      },
    });
    return json(res, snap);
  }
  if (parts[3] === 'swiftui' && parts[4] === 'previews' && parts.length === 5 && driver.has(id)) {
    const cwd = driver.meta(id)?.cwd ?? '';
    const previews = cwd ? await scanSwiftUIPreviews(cwd) : [];
    return json(res, { previews, cwd });
  }
  if (parts[3] === 'swiftui' && parts[4] === 'preview-source' && parts.length === 5 && driver.has(id)) {
    const cwd = driver.meta(id)?.cwd ?? '';
    const relPath = (url.searchParams.get('path') ?? '').trim();
    const result = cwd && relPath ? await readSwiftUIPreviewSource(cwd, relPath) : null;
    if (!result) return json(res, { error: 'SwiftUI preview file not found or outside workspace.' }, 404);
    return json(res, result);
  }
  if (parts[3] === 'swiftui' && parts[4] === 'host-preview' && parts.length === 7 && parts[6] === 'events' && driver.has(id)) {
    const runId = parts[5] ?? '';
    if (!runId || !swiftuiHostPreviews.attachEvents(id, runId, res)) {
      return json(res, { error: 'Host SwiftUI preview run not found or ended.' }, 404);
    }
    return;
  }
  if (parts[3] === 'mentions' && parts.length === 4) {
    const routed = await dispatchMentionsHttp({
      coordinator: mentions,
      hasSession: (sid) => driver.has(sid),
      method: 'GET',
      parts,
      searchParams: url.searchParams,
      actor: 'human',
    });
    if (routed) return json(res, routed.body, routed.status);
  }
  if (parts[3] === 'review-info' && parts.length === 4 && driver.has(id)) {
    const meta = driver.meta(id);
    if (!meta?.reviewOf) return notFound(res);
    const { reply } = driver.lastTurn(id);
    const trimmed = reply?.trim() ?? '';
    const targetId = meta.reviewOf;
    const targetMeta = driver.meta(targetId);
    const targetLive = targetMeta ? driver.live(targetId) : undefined;
    const auditorLive = driver.live(id);
    const staleness = await reviews.checkReviewStaleness(id, { includeCouncil: true }).catch(() => undefined);
    const councilReviewIds = reviews.getCouncilSiblingReviewIds(id);
    const findings = await reviews.getReviewFindings(id, { includeCouncil: true }).catch(() => []);
    const disagreementCount = countFindingDisagreements(findings);
    return json(res, {
      reviewOf: targetId,
      replyDigest: trimmed ? digestReviewReply(trimmed) : undefined,
      replyPreview: trimmed ? (trimmed.length > 600 ? `${trimmed.slice(0, 599)}…` : trimmed) : undefined,
      replyChars: trimmed.length,
      auditorPhase: auditorLive?.phase ?? 'exited',
      targetExists: Boolean(targetMeta),
      targetArchived: archive.has(targetId),
      targetTitle: targetMeta?.title || targetMeta?.firstPrompt || 'Original session',
      targetPhase: targetLive?.phase ?? 'exited',
      targetPendingCount: targetLive?.pending.length ?? 0,
      findings,
      disagreementCount,
      ...(councilReviewIds.length > 1 ? { councilReviewIds } : {}),
      ...(staleness
        ? {
            stale: staleness.stale,
            ...(staleness.staleReason ? { staleReason: staleness.staleReason } : {}),
            ...(staleness.reviewedHeadOid ? { reviewedHeadOid: staleness.reviewedHeadOid } : {}),
            ...(staleness.currentHeadOid ? { currentHeadOid: staleness.currentHeadOid } : {}),
            ...(staleness.reviewedDiffDigest ? { reviewedDiffDigest: staleness.reviewedDiffDigest } : {}),
            ...(staleness.currentDiffDigest ? { currentDiffDigest: staleness.currentDiffDigest } : {}),
            ...(staleness.postReviewHeadOid ? { postReviewHeadOid: staleness.postReviewHeadOid } : {}),
            ...(staleness.postReviewDiffDigest ? { postReviewDiffDigest: staleness.postReviewDiffDigest } : {}),
          }
        : {}),
    });
  }
  // For the composer of a session Superspace drives: its commands (merged with local skills/commands) and folder files.
  if (parts[3] === 'commands' && parts.length === 4 && driver.has(id)) {
    const localCommands = await discoverLocalCommands(driver.meta(id)?.cwd).catch(() => []);
    return json(res, mergeCommands(driver.commands(id), localCommands));
  }
  if (parts[3] === 'files' && parts.length === 4 && driver.has(id)) return json(res, await findFiles(driver.meta(id)!.cwd, url.searchParams.get('q') ?? ''));

  if (parts[3] === 'earlier' && parts.length === 4) {
    const stream = streams.get(url.searchParams.get('stream') ?? '');
    const cursor = url.searchParams.get('cursor');
    if (!stream || !cursor || stream.sessionId !== id) return notFound(res);
    return json(res, await stream.transcript.earlier(cursor));
  }

  // Workspace file preview (hardened O_NOFOLLOW_ANY handle-bound reads; HTML/SVG/Mermaid/code only via ?meta=1 JSON).
  if (parts[3] === 'file' && parts.length === 4 && driver.has(id)) {
    const cwd = driver.meta(id)?.cwd;
    if (!cwd || !existsSync(cwd)) return notFound(res);
    const relPath = url.searchParams.get('path') ?? '';
    const fileGuarded = [...GUARDED, ...GUARDED_FILES, ...listProfiles().map((p) => p.dir)];
    try {
      if (url.searchParams.get('meta') === '1') {
        if (req.method !== 'GET') return json(res, { error: 'Method not allowed' }, 405);
        return json(res, await readFilePreviewMeta(cwd, relPath, fileGuarded, { expectedCanonicalRoot: cwd }));
      }
      res.setHeader('Permissions-Policy', SANDBOX_PERMISSIONS_POLICY);
      await streamFilePreview(req, res, cwd, relPath, fileGuarded, { expectedCanonicalRoot: cwd });
      return;
    } catch (err) {
      if (err instanceof FilePreviewError) {
        if (req.method === 'HEAD') {
          res.writeHead(err.status).end();
          return;
        }
        return json(res, { error: err.message }, err.status);
      }
      throw err;
    }
  }
  // An image from the session's transcript (an image Oskar sent, or a tool's screenshot).
  if (parts[3] === 'images' && parts.length === 5 && IMAGE_KEY.test(parts[4])) {
    const path = await transcriptOf(id);
    const image = path && existsSync(path) ? await imageFrom(path, parts[4]).catch(() => undefined) : undefined;
    if (!image) return notFound(res);
    // Immutable: a record's image never changes. The CSP keeps an image from ever running as a page.
    res.writeHead(200, {
      'content-type': image.type,
      'cache-control': 'private, max-age=31536000, immutable',
      'content-security-policy': "default-src 'none'; frame-ancestors 'none'",
      'permissions-policy': SANDBOX_PERMISSIONS_POLICY,
      'x-content-type-options': 'nosniff',
    });
    return void res.end(image.data);
  }
  // Uncommitted changes in the session's folder (read-only git, with optional ?file= on-demand load).
  if (parts[3] === 'changes' && parts.length === 4) {
    const cwd = driver.meta(id)?.cwd;
    if (!cwd || !existsSync(cwd)) return notFound(res);
    const file = url.searchParams.get('file') ?? undefined;
    return json(res, await changesIn(cwd, file ? { file } : undefined));
  }
  // Worktree cumulative branch diff (`mergeBase..HEAD`) against local base branch.
  if (parts[3] === 'branch' && parts.length === 4) {
    const meta = driver.meta(id);
    const cwd = meta?.cwd;
    if (!cwd || !existsSync(cwd)) return notFound(res);
    const baseBranch = url.searchParams.get('base') ?? undefined;
    const file = url.searchParams.get('file') ?? undefined;
    return json(
      res,
      await branchDiffIn(cwd, {
        ...(baseBranch ? { baseBranch } : {}),
        ...(meta?.baseBranch ? { storedBaseBranch: meta.baseBranch } : {}),
        ...(file ? { file } : {}),
      }),
    );
  }
  // Read-only dry-run preview for fast-forward landing a worktree branch into its local base branch.
  if (parts[3] === 'finish' && parts.length === 5 && parts[4] === 'preview') {
    const meta = driver.meta(id);
    const cwd = meta?.cwd;
    if (!cwd || !existsSync(cwd)) return notFound(res);
    const baseBranch = url.searchParams.get('base') ?? undefined;
    return json(
      res,
      await finishPreviewIn(cwd, {
        ...(baseBranch ? { baseBranch } : {}),
        ...(meta?.baseBranch ? { storedBaseBranch: meta.baseBranch } : {}),
        findBusyCheckout: (mainRoot, sourceRoot) => findBusyFinishCheckout(id, mainRoot, sourceRoot),
      }),
    );
  }
  // Per-turn hidden-ref git checkpoints and incremental turn diffs.
  if (parts[3] === 'checkpoints' && parts.length === 4) {
    const cwd = driver.meta(id)?.cwd;
    if (!cwd || !existsSync(cwd)) return notFound(res);
    await driver.flushCheckpoints(id);
    try {
      return json(res, await listCheckpoints(cwd, id));
    } catch (err) {
      if (err instanceof CheckpointError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (parts[3] === 'checkpoints' && parts.length === 6 && parts[5] === 'diff') {
    const cwd = driver.meta(id)?.cwd;
    if (!cwd || !existsSync(cwd)) return notFound(res);
    const rawTurn = parts[4] ?? '';
    if (!/^[1-9]\d{0,6}$/.test(rawTurn)) return json(res, { error: 'Invalid checkpoint turn' }, 400);
    const file = url.searchParams.get('file') ?? undefined;
    try {
      return json(res, await checkpointDiff(cwd, id, Number(rawTurn), file ? { file } : undefined));
    } catch (err) {
      if (err instanceof CheckpointError) return json(res, { error: err.message }, err.status);
      throw err;
    }
  }
  if (parts[3] === 'subagents' && parts.length === 5 && SESSION_ID.test(parts[4])) {
    const path = await transcriptOf(id);
    const file = path && (await subagentFile(path, parts[4], url.searchParams.get('agent')));
    if (!file) return notFound(res);
    try {
      return json(res, await new Transcript(file, { pageSize: 5000, sidechain: true }).load());
    } catch {
      return notFound(res);
    }
  }
  return notFound(res);
}

let vite: import('vite').ViteDevServer | undefined;

function parentFrameSrcFor(req: IncomingMessage): string {
  const ctx = contexts.get(req);
  if (!ctx || !previewProxy) return "'none'";
  if (ctx.via === 'local') {
    const port = previewProxy.localPort ?? PREVIEW_LOCAL_PORT;
    return port ? `http://*.localhost:${port}` : "'none'";
  }
  const dnsHost = ctx.origin.replace(/^https:\/\//, '').split(':')[0];
  const servePort = previewProxy.serveProxyPort ?? PREVIEW_SERVE_PORT;
  return dnsHost && servePort ? `https://${dnsHost}:${PREVIEW_PUBLIC_PORT}` : "'none'";
}

function handle(req: IncomingMessage, res: ServerResponse): void {
  // Admission is by network identity, not a cookie: never let another page frame this one,
  // and pin `frame-src` strictly to Superspace's separate-origin preview proxy so interactive
  // `srcdoc` artifacts can never exfiltrate data via `location.replace("https://...")`.
  res.setHeader('X-Frame-Options', 'DENY');
  res.setHeader('Content-Security-Policy', `frame-ancestors 'none'; frame-src ${parentFrameSrcFor(req)}`);
  const url = new URL(req.url ?? '/', 'http://superspace');
  if (url.pathname.startsWith('/api/')) {
    handleApi(req, res, url).catch(() => {
      if (!res.headersSent) json(res, { error: 'internal error' }, 500);
      else res.end();
    });
    return;
  }
  if (vite) vite.middlewares(req, res);
  else void serveStatic(url.pathname, res);
}

function refuse(res: ServerResponse, status: number, message: string): void {
  res.writeHead(status, { 'content-type': 'text/plain; charset=utf-8' }).end(message);
}

// Local use on this Mac: http://localhost:PORT. Never counts as one of Oskar's remote devices.
const server = createServer((req, res) => {
  // Reject other origins' pages reaching us through DNS rebinding.
  if (!ALLOWED_HOSTS.has(req.headers.host ?? '')) return refuse(res, 403, 'Forbidden');
  contexts.set(req, { via: 'local', origin: `http://${req.headers.host}`, by: 'this Mac (local)' });
  handle(req, res);
});

// Remote use: Tailscale Serve → this socket. Only Oskar's own devices get through.
const serveServer = createServer((req, res) => {
  // Every refusal is written to the host log (who and why, never what was asked for).
  let ip: string | undefined;
  const turnAway = (status: number, message: string, why = message) => {
    oplogThrottled('remote-refused', `${why}|${ip}`, { status, reason: why, peer: ip });
    refuse(res, status, message);
  };
  void (async () => {
    const self = await tailnet.self();
    if (!self) return turnAway(503, 'Tailscale is not running on the host.');
    const expectedHost = SERVE_PUBLIC_PORT ? `${self.dnsName}:${SERVE_PUBLIC_PORT}` : self.dnsName;
    if (req.headers.host !== expectedHost) return turnAway(403, 'Forbidden', 'unexpected host name');
    // Serve names the tailnet user it saw; it must be the owner (defense in depth).
    if (req.headers['tailscale-user-login'] !== self.owner) return turnAway(403, 'Only the host owner’s devices can connect.', 'not the owner’s login');
    ip = forwardedClient(req.headers['x-forwarded-for']);
    if (!ip) return turnAway(403, 'Forbidden', 'no client address');
    const answer = await tailnet.lookup(ip);
    if ('unavailable' in answer) return turnAway(503, 'Could not check this device with Tailscale. Try again.');
    if ('refused' in answer) return turnAway(403, answer.refused);
    const device = answer.device;
    contexts.set(req, { via: 'tailnet', device, origin: `https://${expectedHost}`, by: `${device.name} (${device.id})` });
    handle(req, res);
  })().catch((err) => {
    oplog('remote-error', { error: errorCode(err) });
    refuse(res, 500, 'Internal error');
  });
});

/** True if another process is serving on the socket path. */
function socketInUse(path: string): Promise<boolean> {
  return new Promise((resolve) => {
    const s = connect(path);
    s.once('connect', () => {
      s.destroy();
      resolve(true);
    });
    s.once('error', () => resolve(false));
  });
}

async function listenServeSocket(): Promise<void> {
  if (SERVE_SOCKET === 'off') return;
  // macOS Tailscale.app runs inside a sandboxed System Extension that cannot dial unix: sockets,
  // so SUPERSPACE_SERVE_SOCKET=tcp:<port> binds serveServer strictly to 127.0.0.1:<port>.
  const tcp = /^tcp:(\d+)$/.exec(SERVE_SOCKET);
  if (tcp) {
    const servePort = Number(tcp[1]);
    if (!Number.isInteger(servePort) || servePort < 1024 || servePort > 65535 || servePort === PORT) {
      throw new Error(`Invalid Tailscale Serve loopback port: ${SERVE_SOCKET}`);
    }
    await new Promise<void>((resolve, reject) => {
      serveServer.once('error', reject);
      serveServer.listen(servePort, HOST, () => resolve());
    });
    return;
  }
  await mkdir(dirname(SERVE_SOCKET), { recursive: true, mode: 0o700 });
  await chmod(dirname(SERVE_SOCKET), 0o700);
  // Never take over a socket another host is serving on.
  if (await socketInUse(SERVE_SOCKET)) throw new Error(`another Superspace host is already serving on ${SERVE_SOCKET}`);
  await rm(SERVE_SOCKET, { force: true });
  await new Promise<void>((resolve, reject) => {
    serveServer.once('error', reject);
    serveServer.listen(SERVE_SOCKET, () => resolve());
  });
  // Owner only: Tailscale (root) and this user can connect, nobody else.
  await chmod(SERVE_SOCKET, 0o600);
}

if (DEV) {
  vite = await (await import('vite')).createServer({ configFile: join(ROOT, 'vite.config.ts'), server: { middlewareMode: true, hmr: { server } }, appType: 'spa' });
}

// As a service, keep this Mac from idle-sleeping while the host runs. The assertion ends
// with this process; the Mac's sleep settings are not changed.
if (process.env.SUPERSPACE_KEEP_AWAKE === '1' && process.platform === 'darwin') {
  spawn('/usr/bin/caffeinate', ['-i', '-s', '-w', String(process.pid)], { stdio: 'ignore' }).unref();
}

// ---- Health -------------------------------------------------------------------------------

const STARTED_AT = Date.now();
let claudeVersionNow: string | undefined;
let versionChecked = false;
let versionCheck: Promise<void> | undefined;
let versionCheckedAt = 0;

/**
 * Asks `claude --version`; the first answer, and any change (Claude Code updated itself), go
 * to the host log. One at a time: callers meanwhile share the check in progress.
 */
function checkClaudeVersion(): Promise<void> {
  versionCheck ??= (async () => {
    const version = await claudeVersion(CLAUDE_BIN);
    if (!versionChecked || version !== claudeVersionNow) oplog(versionChecked ? 'claude-version-changed' : 'claude-version', { version: version ?? 'unavailable', was: claudeVersionNow });
    versionChecked = true;
    versionCheckedAt = Date.now();
    claudeVersionNow = version;
  })().finally(() => (versionCheck = undefined));
  return versionCheck;
}
setInterval(() => void checkClaudeVersion(), 10 * 60_000).unref();

/**
 * What Oskar (or a monitor) needs to tell whether the host can do its job: the `claude` it
 * runs, which profiles are logged in, remote access, disk space and its own sessions. Nothing
 * from any session. `problems` says in plain words what's wrong, if anything.
 */
async function health() {
  // claude couldn't be run when last asked: ask again now (at most every 10 s) rather than in 10 minutes.
  if (!claudeVersionNow && (versionCheck || Date.now() - versionCheckedAt > 10_000)) await checkClaudeVersion();
  const [profiles, disk, codexVer, codexAuth, agyVer, agyAuth] = await Promise.all([
    profileAuth.options(),
    diskSpace(STATE_DIR),
    codexVersion(CODEX_BIN),
    codexAuthStatus(),
    agyVersion(AGY_BIN),
    agyAuthStatus(),
  ]);
  const problems: string[] = [];
  if (db.recoveredFromCorruption) {
    problems.push(
      `Superspace recovered from a corrupted database (${db.recoveredFromCorruption.reason}); previous file preserved at ${db.recoveredFromCorruption.backupPath}`,
    );
  }
  if (!claudeVersionNow) problems.push('claude can’t be run');
  if (sessionsLoadFailed) problems.push('Superspace couldn’t load its own sessions at start, so some may be missing (host.log has the error)');
  if (messaging.persistError()) problems.push(`Superspace couldn’t save agent mailbox state (${messaging.persistError()})`);
  for (const p of profiles) if (!p.ready) problems.push(loginProblem(p));
  const serve = SERVE_SOCKET === 'off' ? 'off' : serveServer.listening ? 'listening' : 'not listening';
  if (serve === 'not listening') problems.push('The Tailscale Serve socket isn’t open, so other devices can’t reach this host');
  if (disk && disk.freeBytes < LOW_DISK_BYTES) problems.push(`Low disk space: ${Math.round(disk.freeBytes / 1024 ** 2)} MB free`);
  const ids = driver.ids();
  return {
    ok: problems.length === 0,
    problems,
    commit: COMMIT,
    protocol: RUNNER_PROTOCOL,
    startedAt: STARTED_AT,
    ready,
    claude: { version: claudeVersionNow },
    codex: { version: codexVer, loggedIn: codexAuth.ok, ...(codexAuth.ok ? {} : { reason: codexAuth.reason }) },
    antigravity: { version: agyVer, loggedIn: agyAuth.ok, ...(agyAuth.ok ? {} : { reason: agyAuth.reason }) },
    profiles: profiles.map((p) => ({ name: p.name, loggedIn: p.ready, ...(p.ready ? {} : { reason: p.reason }) })),
    serve,
    disk,
    sessions: { driven: ids.length, running: ids.filter((id) => driver.live(id)?.phase !== 'exited').length },
    // Isolated worktrees managed by Superspace: GET /api/worktrees lists them with retention reasons.
    worktrees: driver.worktrees().filter((w) => w.exists).length,
  };
}

// Re-attach to sessions from earlier runs without holding up the server.
// Until Superspace's own sessions are attached again (after a restart), changes are answered
// "starting, try again" rather than "not found", so nothing sent in that window is refused.
let ready = false;
let sessionsLoadFailed = false;
const initDelay = Number(process.env.SUPERSPACE_TEST_INIT_DELAY_MS) || 0; // Tests only: widen the window.
attached = new Promise((r) => setTimeout(r, initDelay))
  // The mailbox first, so tool calls replayed from runner logs are heard.
  .then(() => messaging.load())
  .then(() => driver.init())
  .catch((err) => {
    sessionsLoadFailed = true;
    oplog('sessions-load-failed', { error: errorCode(err) });
  })
  .finally(() => {
    ready = true;
    // Only now, with every session loaded, are agents' calls answered and turn ends noticed. If
    // they didn't load, never: the mailbox would take every session for gone.
    if (!sessionsLoadFailed) {
      messaging.start();
      hostStartupReady = true;
      for (const sid of driver.ids()) liveChanged(sid);
      missions.work.archiveStaleTerminalItems(DEFAULT_WORK_AUTO_ARCHIVE_MS);
      const workArchiveTimer = setInterval(() => {
        const archived = missions.work.archiveStaleTerminalItems(DEFAULT_WORK_AUTO_ARCHIVE_MS);
        if (archived.length > 0) scheduleMissionBroadcast();
      }, 15 * 60_000);
      workArchiveTimer.unref();
      void backfillWorkProjectKeys(db, (sid) => driver.meta(sid)?.cwd).catch(() => {});
      mentions.reconcileStaleRunning();
      routines.start();
    }
  });
// Until then the list waits (the page says "Loading…"), rather than showing none of them.

server.listen(PORT, HOST, () => {
  console.log(`Superspace: http://localhost:${PORT}${DEV ? ' (dev)' : ''}`);
  // Run by hand, the host shows how to pair this Mac's browser; as a service it never logs the key.
  if (!SERVICE) console.log(`Pair this browser: http://localhost:${PORT}/#pair=${SECRET}`);
  console.log(`Claude profiles: ${listProfiles().map((p) => p.dir).join(', ')}; Superspace sessions in ${STATE_DIR}`);
  oplog('host-started', { commit: COMMIT?.slice(0, 12), protocol: RUNNER_PROTOCOL, port: PORT, service: SERVICE });
  void checkClaudeVersion();
});
listenServeSocket().then(
  () => SERVE_SOCKET !== 'off' && console.log(`Tailscale Serve socket: ${SERVE_SOCKET}`),
  (err) => {
    console.error(`Could not open the Tailscale Serve socket: ${err.message}`);
    // As a service, remote access is the point: fail so launchd restarts and the log shows why.
    if (SERVICE) process.exit(1);
  },
);
desktopBridge.start().catch((err) => {
  oplog('desktop-bridge-failed', { error: errorCode(err) });
  console.error(`Could not start desktop execution socket: ${(err as Error).message}`);
});
sandboxHost.startProxy().then(
  (addr) => {
    oplog('sandbox-proxy-started', { host: addr.host, port: addr.port });
  },
  (err) => {
    oplog('sandbox-proxy-failed', { error: errorCode(err) });
    console.error(`Could not start sandbox egress proxy: ${(err as Error).message}`);
  },
);
if (previewProxy) {
  previewProxy.start().then(
    () => {
      previewReady = true;
      console.log(
        `Preview proxy (separate origin): http://127.0.0.1:${previewProxy.localPort}${
          previewProxy.serveProxyPort ? ` (Tailscale Serve :${PREVIEW_PUBLIC_PORT} -> 127.0.0.1:${previewProxy.serveProxyPort})` : ''
        }`,
      );
    },
    (err) => {
      oplog('preview-proxy-failed', { error: errorCode(err) });
      console.error(`Could not start separate-origin preview proxy: ${(err as Error).message}`);
    },
  );
  process.on('exit', () => {
    mentions.dispose();
    routines.stop();
    tts.shutdown();
    terminals.closeAll();
    void previewProxy.close();
  });
} else {
  process.on('exit', () => {
    mentions.dispose();
    routines.stop();
    tts.shutdown();
    terminals.closeAll();
  });
}
