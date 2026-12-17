// Strict macOS Seatbelt (`sandbox-exec`) SBPL profile generator and truthful
// cross-harness sandbox capability matrix.
//
// Adapts verified Apache-2.0 `@anthropic-ai/sandbox-runtime` & macOS SBPL patterns:
// - `(deny default (with message "<tag>"))` kernel-enforced deny-by-default baseline.
// - Write confinement strictly to `allowedWriteRoots` + `tempRoots`, with mandatory
//   write-deny + move-blocking (`file-write-unlink`, `file-write-create`, `file-write-data`)
//   on sensitive repo/agent/credential paths (`.git/hooks`, `.git/config`, `.claude`, `.codex`,
//   `.superspace`, `~/.ssh`, `~/.aws`, `~/.gnupg`).
// - Strict kernel network lock when `proxyPort` is configured: ONLY outbound TCP to
//   `localhost:<proxyPort>` (ZERO direct external TCP/UDP/DNS egress).
// - Truthful Cross-Harness Capability Matrix documenting actual verified vs. unverified
//   guarantees across `claude`, `codex`, `acp`, and `goal_check` (including macOS nested
//   `sandbox-exec` exit code 71 constraints).

import { execFile } from 'node:child_process';
import { existsSync, realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';

export const SEATBELT_LOG_PREFIX = 'SUPERSPACE_SBX_';
export const SEATBELT_LOG_SUFFIX = '_SUPERSPACE_SBX';

/** Repo-relative paths that must NEVER be modified or moved inside a sandboxed workspace. */
export const MANDATORY_REPO_PROTECTED_SUBPATHS: readonly string[] = [
  '.git/hooks',
  '.git/config',
  '.git/config.worktree',
  '.git/worktrees',
  '.git/modules',
  '.claude',
  '.codex',
  '.superspace',
];

/** Home-relative credential/agent config paths that must NEVER be modified or moved. */
export const MANDATORY_HOME_PROTECTED_SUBPATHS: readonly string[] = [
  '.ssh',
  '.aws',
  '.gnupg',
  '.claude',
  '.codex',
  '.superspace',
];

export interface StrictSeatbeltOptions {
  /** Session identifier embedded in the Seatbelt denial log tag. */
  sessionId: string;
  /** Optional command identifier embedded in the Seatbelt denial log tag. */
  cmdId?: string;
  /** Directories where writes are permitted (e.g. session workspace / git worktree). */
  allowedWriteRoots: string[];
  /** Temporary/cache directories where writes are permitted (defaults to /tmp, /private/tmp, os.tmpdir()). */
  tempRoots?: string[];
  /** Directories where BOTH reads and writes are kernel-denied (e.g. Superspace state/socket dir). */
  deniedReadWriteRoots?: string[];
  /** Additional protected directories/paths where writes & moves/unlinks are denied. */
  protectedPaths?: string[];
  /** Additional protected files where writes & moves/unlinks are denied (e.g. LaunchAgent plist). */
  protectedFiles?: string[];
  /**
   * When set (1..65535), kernel-locks outbound network strictly to `localhost:<proxyPort>`.
   * When omitted (and `allowLocalhostOutbound` is false), all outbound networking is denied.
   */
  proxyPort?: number;
  /** Allow binding/listening on localhost for local dev servers (dual-stack `*:*` fix). */
  allowLocalhostBind?: boolean;
  /** Allow outbound connections to any localhost port (in addition to `proxyPort`). */
  allowLocalhostOutbound?: boolean;
  /** Explicit Unix socket paths permitted for outbound connections (e.g. SSH_AUTH_SOCK). */
  allowedUnixSockets?: string[];
  /** Override home directory for deterministic testing (defaults to `os.homedir()`). */
  homeDir?: string;
  /** Optional explicit workspace root (also automatically derives repo protected paths from all `allowedWriteRoots`). */
  workspaceRoot?: string;
}

/**
 * Sanitizes an identifier to `[A-Za-z0-9-]` (preserving hyphens so UUID session IDs
 * round-trip losslessly and `sess-1` never collides with `sess1`) while keeping `_`
 * reserved as the unambiguous Seatbelt tag field delimiter.
 */
export function sanitizeSeatbeltTagSegment(raw: string, fallback = '0'): string {
  const cleaned = raw.replace(/[^A-Za-z0-9-]/g, '').slice(0, 64);
  return cleaned && /[A-Za-z0-9]/.test(cleaned) ? cleaned : fallback;
}

/**
 * Formats a sanitized alphanumeric Seatbelt `(with message "<tag>")` tag:
 * `SUPERSPACE_SBX_<session>_<cmd>_SUPERSPACE_SBX` (or `SUPERSPACE_SBX_<session>_SUPERSPACE_SBX`).
 * Ends with `_SUPERSPACE_SBX` so macOS `log stream --predicate` matches it deterministically.
 */
export function formatSeatbeltTag(sessionId: string, cmdId?: string): string {
  const s = sanitizeSeatbeltTagSegment(sessionId, 'session');
  if (cmdId !== undefined && cmdId.trim() !== '') {
    const c = sanitizeSeatbeltTagSegment(cmdId, 'cmd');
    return `${SEATBELT_LOG_PREFIX}${s}_${c}${SEATBELT_LOG_SUFFIX}`;
  }
  return `${SEATBELT_LOG_PREFIX}${s}${SEATBELT_LOG_SUFFIX}`;
}

function escapeSbpl(value: string): string {
  return value.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function stripTrailingSlash(p: string): string {
  return p.length > 1 && p.endsWith('/') ? p.replace(/\/+$/, '') || '/' : p;
}

/**
 * Expands a path list with both resolved and `realpathSync` variants (including existing
 * ancestor realpath expansion for non-existent leaf paths like `<tmp>/.git/hooks`) so macOS
 * `/var` -> `/private/var` and `/tmp` -> `/private/tmp` symlinks cannot bypass Seatbelt rules.
 */
function expandPathVariants(paths: readonly string[]): string[] {
  const out = new Set<string>();
  for (const raw of paths) {
    if (!raw || typeof raw !== 'string') continue;
    const norm = stripTrailingSlash(resolve(raw));
    out.add(norm);
    // Walk up until an existing ancestor is found, then realpath that ancestor and re-append tail.
    let cur = norm;
    const tail: string[] = [];
    while (cur && cur !== dirname(cur)) {
      if (existsSync(cur)) {
        try {
          const real = stripTrailingSlash(realpathSync(cur));
          const combined = tail.length ? join(real, ...tail.reverse()) : real;
          out.add(stripTrailingSlash(combined));
        } catch {
          // Keep resolved path when inaccessible.
        }
        break;
      }
      tail.push(cur.slice(dirname(cur).length).replace(/^\/+/, ''));
      cur = dirname(cur);
    }
  }
  return [...out];
}

function ancestorsOf(paths: readonly string[]): string[] {
  const out = new Set<string>();
  for (const p of paths) {
    let cur = dirname(p);
    while (cur && cur !== '/' && cur !== dirname(cur)) {
      out.add(cur);
      cur = dirname(cur);
    }
  }
  return [...out];
}

/**
 * Builds a strict macOS Seatbelt (`sandbox-exec -p`) SBPL profile with:
 * - `(version 1)` and `(deny default (with message "<tag>"))`
 * - Essential process/exec/mach-lookup/sysctl/IPC rules (including `com.apple.trustd.agent`)
 * - Strict write confinement to `allowedWriteRoots` + `tempRoots`
 * - Mandatory write-deny & move-blocking on protected repo/home paths (`.git/hooks`,
 *   `.git/config`, `.claude`, `.codex`, `.superspace`, `~/.ssh`, `~/.aws`, `~/.gnupg`)
 * - Strict kernel network lock to `localhost:<proxyPort>` (zero direct external egress)
 */
export function buildStrictSeatbeltProfile(opts: StrictSeatbeltOptions): string {
  const tag = formatSeatbeltTag(opts.sessionId, opts.cmdId);
  const escapedTag = escapeSbpl(tag);

  if (opts.proxyPort !== undefined) {
    if (!Number.isInteger(opts.proxyPort) || opts.proxyPort < 1 || opts.proxyPort > 65535) {
      throw new Error(`Invalid proxyPort: ${String(opts.proxyPort)}`);
    }
  }

  const home = opts.homeDir ?? homedir();
  const defaultTempRoots = ['/tmp', '/private/tmp', tmpdir()];
  const writeRoots = expandPathVariants(opts.allowedWriteRoots);
  const tempRoots = expandPathVariants(opts.tempRoots ?? defaultTempRoots);
  const deniedRwRoots = expandPathVariants(opts.deniedReadWriteRoots ?? []);

  // Derive mandatory protected paths under workspaceRoot, every allowedWriteRoot, and homeDir.
  const repoRoots = new Set<string>();
  if (opts.workspaceRoot) repoRoots.add(opts.workspaceRoot);
  for (const r of opts.allowedWriteRoots) repoRoots.add(r);

  const protectedRaw: string[] = [...(opts.protectedPaths ?? [])];
  for (const root of repoRoots) {
    for (const rel of MANDATORY_REPO_PROTECTED_SUBPATHS) {
      protectedRaw.push(join(root, rel));
    }
  }
  if (home) {
    for (const rel of MANDATORY_HOME_PROTECTED_SUBPATHS) {
      protectedRaw.push(join(home, rel));
    }
  }

  const protectedDirs = expandPathVariants(protectedRaw);
  const protectedFiles = expandPathVariants(opts.protectedFiles ?? []);
  const moveBlockedAncestors = ancestorsOf([...protectedDirs, ...protectedFiles, ...deniedRwRoots]);

  const rules: string[] = [
    '(version 1)',
    `(deny default (with message "${escapedTag}"))`,
    '; Essential process, mach, IPC, and sysctl permissions for macOS CLI execution',
    '(allow process-exec)',
    '(allow process-fork)',
    '(allow process-info* (target same-sandbox))',
    '(allow signal (target same-sandbox))',
    '(allow mach-priv-task-port (target same-sandbox))',
    '(allow user-preference-read)',
    '(allow file-ioctl)',
    '(allow pseudo-tty)',
    '(allow file-read*)',
    '(allow mach-lookup',
    '  (global-name "com.apple.audio.systemsoundserver")',
    '  (global-name "com.apple.distributed_notifications@Uv3")',
    '  (global-name "com.apple.FontObjectsServer")',
    '  (global-name "com.apple.fonts")',
    '  (global-name "com.apple.logd")',
    '  (global-name "com.apple.lsd.mapdb")',
    '  (global-name "com.apple.PowerManagement.control")',
    '  (global-name "com.apple.system.logger")',
    '  (global-name "com.apple.system.notification_center")',
    '  (global-name "com.apple.system.opendirectoryd.libinfo")',
    '  (global-name "com.apple.system.opendirectoryd.membership")',
    '  (global-name "com.apple.bsd.dirhelper")',
    '  (global-name "com.apple.securityd.xpc")',
    '  (global-name "com.apple.SecurityServer")',
    '  (global-name "com.apple.coreservices.launchservicesd")',
    '  (global-name "com.apple.trustd.agent"))',
    '(allow ipc-posix-shm)',
    '(allow ipc-posix-sem)',
    '(allow sysctl-read)',
    '(allow sysctl-write (sysctl-name "kern.tcsm_enable"))',
    '(allow system-socket (socket-domain AF_UNIX))',
    '(allow system-socket (require-all (socket-domain AF_SYSTEM) (socket-protocol 2)))',
    '(allow iokit-open (iokit-user-client-class "RootDomainUserClient"))',
    '(allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/dtracehelper"))',
  ];

  // Allowed write roots (workspace + temp directories)
  rules.push('; Allowed write roots');
  for (const dir of new Set([...writeRoots, ...tempRoots])) {
    rules.push(`(allow file-write* (subpath "${escapeSbpl(dir)}"))`);
  }

  // Mandatory denies placed AFTER allows so SBPL last-rule-wins enforces them over workspace writes.
  if (deniedRwRoots.length > 0) {
    rules.push('; Denied read/write roots (host state & sockets)');
    for (const dir of deniedRwRoots) {
      rules.push(`(deny file-read* file-write* (subpath "${escapeSbpl(dir)}") (with message "${escapedTag}"))`);
    }
  }

  if (protectedDirs.length > 0) {
    rules.push('; Protected paths (write-deny + move-blocking)');
    for (const dir of protectedDirs) {
      const esc = escapeSbpl(dir);
      rules.push(`(deny file-write* (subpath "${esc}") (with message "${escapedTag}"))`);
      rules.push(`(deny file-write-create (subpath "${esc}") (with message "${escapedTag}"))`);
      rules.push(`(deny file-write-unlink (subpath "${esc}") (with message "${escapedTag}"))`);
      rules.push(`(deny file-write-data (subpath "${esc}") (with message "${escapedTag}"))`);
    }
  }

  if (protectedFiles.length > 0) {
    rules.push('; Protected files');
    for (const file of protectedFiles) {
      const esc = escapeSbpl(file);
      rules.push(`(deny file-write* (literal "${esc}") (with message "${escapedTag}"))`);
      rules.push(`(deny file-write-create (literal "${esc}") (with message "${escapedTag}"))`);
      rules.push(`(deny file-write-unlink (literal "${esc}") (with message "${escapedTag}"))`);
      rules.push(`(deny file-write-data (literal "${esc}") (with message "${escapedTag}"))`);
    }
  }

  if (moveBlockedAncestors.length > 0) {
    rules.push('; Move-blocking on ancestors of protected paths');
    for (const anc of moveBlockedAncestors) {
      rules.push(`(deny file-write-unlink (literal "${escapeSbpl(anc)}") (with message "${escapedTag}"))`);
    }
  }

  // Network confinement: zero direct external egress!
  rules.push('; Network policy (strict loopback proxy lock)');
  if (opts.proxyPort !== undefined) {
    rules.push(`(allow network-outbound (remote ip "localhost:${opts.proxyPort}"))`);
  }
  if (opts.allowLocalhostOutbound) {
    rules.push('(allow network-outbound (remote ip "localhost:*"))');
  }
  if (opts.allowLocalhostBind) {
    // Dual-stack `*:*` avoids macOS IPv4-mapped IPv6 bind failures for local dev servers.
    rules.push('(allow network-bind (local ip "*:*"))');
    rules.push('(allow network-inbound (local ip "*:*"))');
  }
  if (opts.allowedUnixSockets?.length) {
    for (const sock of expandPathVariants(opts.allowedUnixSockets)) {
      rules.push(`(allow network-outbound (remote unix-socket (literal "${escapeSbpl(sock)}")))`);
    }
  }

  return rules.join('\n');
}

export type SandboxHarnessId = 'claude' | 'codex' | 'acp' | 'goal_check';

export type FilesystemConfinementLevel =
  | 'strict_seatbelt_ready'
  | 'outer_seatbelt_guarded'
  | 'cli_native_seatbelt';

export type NetworkEgressConfinementLevel =
  | 'proxy_enforced_ready'
  | 'prototype_required'
  | 'cli_native_or_proxy_unverified';

export type NestedSeatbeltRisk = 'none' | 'verify_inner_sandbox' | 'high_exit_71';

export type ApprovalOwnershipModel = 'host_explicit' | 'host_bridged';

export interface HarnessSandboxCapability {
  harness: SandboxHarnessId;
  label: string;
  runnerModule: string;
  filesystemConfinement: FilesystemConfinementLevel;
  filesystemSummary: string;
  networkEgressConfinement: NetworkEgressConfinementLevel;
  networkSummary: string;
  nestedSeatbeltRisk: NestedSeatbeltRisk;
  nestedSeatbeltNote: string;
  approvalOwnership: ApprovalOwnershipModel;
  approvalSummary: string;
  providerApiExclusions: readonly string[];
  currentlyEnforcedStrictSeatbelt: boolean;
  currentlyWiredToEgressProxy: boolean;
}

/**
 * Truthful, empirically verified capability matrix describing live wired enforcement
 * across all Superspace execution harnesses without overclaiming.
 * When a live `macOsSeatbeltProbe` result is provided, reflects actual runtime Seatbelt
 * enforcement honestly (marking `currentlyEnforcedStrictSeatbelt: false` if nested exit 71
 * or unsupported on the current host).
 */
export function getHarnessSandboxCapabilityMatrix(opts?: {
  macOsSeatbeltProbe?: SeatbeltProbeResult;
}): readonly HarnessSandboxCapability[] {
  const probe = opts?.macOsSeatbeltProbe;
  const goalCheckStrictEnforced = Boolean(probe?.supported);
  const goalCheckFsSummary =
    probe && probe.supported
      ? 'Live wired & verified on macOS: host Goal verification checks execute inside buildStrictSeatbeltProfile (deny-default, workspace/temp write confinement, mandatory .git/hooks/.git/config/credential write-deny & move-blocking). Fails closed on unexpected macOS Seatbelt errors; degrades cleanly (`strictSandboxEnforced: false`) only when already inside an outer Seatbelt sandbox (exit 71).'
      : probe && probe.nestedConflict
        ? 'Degraded (nested-Seatbelt exit 71 detected on current host): host Goal verification checks cannot nest sandbox-exec and fall back to non-nested execution (`strictSandboxEnforced: false`) while still routing through SandboxProxy.'
        : probe && !probe.supported
          ? `Unavailable on current host (${probe.error ?? 'Seatbelt probe failed'}): macOS Goal verification checks fail closed rather than running unguarded.`
          : 'Wired for macOS strict Seatbelt (not yet probed on this host): host Goal verification checks execute inside buildStrictSeatbeltProfile when probeMacOsSeatbelt() succeeds, fail closed on unexpected macOS Seatbelt errors, and degrade cleanly (`strictSandboxEnforced: false`) only on nested-Seatbelt exit 71.';

  return [
    {
      harness: 'goal_check',
      label: 'Host Goal Verification Checks',
      runnerModule: 'server/goals.ts',
      filesystemConfinement: 'strict_seatbelt_ready',
      filesystemSummary: goalCheckFsSummary,
      networkEgressConfinement: 'proxy_enforced_ready',
      networkSummary:
        'Live wired: pure host-owned verification commands run with kernel-enforced strict loopback lock to host SandboxProxy on macOS (zero direct external TCP/UDP/DNS egress) and ephemeral per-check credentials; in nested exit-71 environments, proxy env routing still applies without nested kernel lock.',
      nestedSeatbeltRisk: 'none',
      nestedSeatbeltNote:
        'No inner CLI sandbox-exec; empirically verified on live macOS. If the Superspace host itself runs inside an outer Seatbelt sandbox (exit 71), checks explicitly report degraded non-strict execution (`strictSandboxEnforced: false`); non-nested macOS Seatbelt failures fail closed.',
      approvalOwnership: 'host_explicit',
      approvalSummary:
        'Live wired: only human-authored verification commands execute; unlisted outbound domains are held by SandboxProxy and surfaced as host Decide approval cards (sandbox:<id>) across Web, Mac, and iPhone.',
      providerApiExclusions: [],
      currentlyEnforcedStrictSeatbelt: goalCheckStrictEnforced,
      currentlyWiredToEgressProxy: true,
    },
    {
      harness: 'acp',
      label: 'Antigravity CLI (agy acp --stdio --sandbox)',
      runnerModule: 'server/acpAgent.ts',
      filesystemConfinement: 'outer_seatbelt_guarded',
      filesystemSummary:
        'Currently wired: wrapped in outer acpSeatbeltProfile (denying Superspace state/socket dirs and guarded files) alongside agy --sandbox and isGuardedPermission defense-in-depth.',
      networkEgressConfinement: 'prototype_required',
      networkSummary:
        'Currently wired: no egress proxy enforced. Empirical dry check (`agy --version`) exits 0 inside strict Seatbelt, but live `agy acp --stdio --sandbox` turns still require verifying Google OAuth/API endpoints and inner sandbox behavior before enabling strict outer network lock.',
      nestedSeatbeltRisk: 'verify_inner_sandbox',
      nestedSeatbeltNote:
        'macOS refuses nested sandbox-exec with exit code 71. Existing outer acpSeatbeltProfile runs cleanly around agy --sandbox and `agy --version` exits 0 inside strict Seatbelt, but live interactive turns require full endpoint & inner-sandbox verification before enabling by default.',
      approvalOwnership: 'host_bridged',
      approvalSummary:
        'Currently wired: session/request_permission RPCs are classified via AcpToolTracker/classifyAcpPermission; guarded-path requests are automatically denied, safe host tool tiers (and explicit super-mode one-time allow_once executable calls, excluding guarded paths and questions) auto-resolve, and remaining escalating or external calls wait for human approval.',
      providerApiExclusions: ['googleapis.com', '*.googleapis.com', 'accounts.google.com', 'oauth2.googleapis.com'],
      currentlyEnforcedStrictSeatbelt: false,
      currentlyWiredToEgressProxy: false,
    },
    {
      harness: 'claude',
      label: 'Claude Code CLI (@anthropic-ai/claude-agent-sdk)',
      runnerModule: 'server/claudeAgent.ts',
      filesystemConfinement: 'outer_seatbelt_guarded',
      filesystemSummary:
        'Currently wired: wrapped in outer acpSeatbeltProfile via claudeSpawnSpec plus PreToolUse checkGuardedToolCall defense-in-depth.',
      networkEgressConfinement: 'prototype_required',
      networkSummary:
        'Currently wired: no egress proxy enforced. Empirical dry check (`claude --version`) exits 0 inside strict Seatbelt, but live turns require allowlisting Anthropic API/OAuth hosts and disabling Claude Code inner bash Seatbelt so child shells do not hit exit 71.',
      nestedSeatbeltRisk: 'high_exit_71',
      nestedSeatbeltNote:
        'Claude Code uses @anthropic-ai/sandbox-runtime internally when its bash sandbox is active; nesting inside an outer macOS sandbox-exec fails with exit code 71 unless inner Seatbelt is disabled.',
      approvalOwnership: 'host_bridged',
      approvalSummary:
        'Currently wired: SDK canUseTool enforces permission modes inside the detached runner; safe/mode-permitted tool tiers auto-resolve (with guarded paths blocked by checkGuardedToolCall) while explicit approval classes wait for human approval.',
      providerApiExclusions: ['api.anthropic.com', 'claude.ai', 'console.anthropic.com'],
      currentlyEnforcedStrictSeatbelt: false,
      currentlyWiredToEgressProxy: false,
    },
    {
      harness: 'codex',
      label: 'Codex CLI (codex app-server --stdio)',
      runnerModule: 'server/codexAgent.ts',
      filesystemConfinement: 'cli_native_seatbelt',
      filesystemSummary:
        'Currently wired: enforced natively by Codex Seatbelt via codexGuardConfigArgs (-c default_permissions / permissions.<profile>.filesystem) blocking Superspace state/sockets ("none") and guarded files ("read"). Superspace deliberately does NOT wrap codex in an outer sandbox-exec.',
      networkEgressConfinement: 'cli_native_or_proxy_unverified',
      networkSummary:
        'Currently wired: Codex disables network in plan/standard profiles and enables network.enabled=true only in explicit super mode (no Superspace egress proxy wired). Empirical dry check (`codex --version`) warns on blocked PATH alias writes under strict outer Seatbelt, and outer sandbox-exec breaks Codex inner per-turn Seatbelt (exit 71).',
      nestedSeatbeltRisk: 'high_exit_71',
      nestedSeatbeltNote:
        'Codex launches its own per-turn macOS sandbox-exec; wrapping codex app-server in an outer sandbox-exec causes macOS exit code 71.',
      approvalOwnership: 'host_bridged',
      approvalSummary:
        'Currently wired: JSON-RPC item/*/requestApproval routes escalated commands/writes to Superspace UI under untrusted/on-request modes while in-sandbox actions follow Codex policy; approvalPolicy="never" is strictly gated to explicit non-review super mode.',
      providerApiExclusions: ['chatgpt.com', 'api.openai.com', 'auth.openai.com'],
      currentlyEnforcedStrictSeatbelt: false,
      currentlyWiredToEgressProxy: false,
    },
  ];
}

export interface SeatbeltProbeResult {
  supported: boolean;
  nestedConflict: boolean;
  exitCode?: number | null;
  error?: string;
}

/**
 * Empirically probes whether `/usr/bin/sandbox-exec` can execute in the current process
 * context (detecting macOS exit code 71 when already inside an outer Seatbelt sandbox).
 */
export function probeMacOsSeatbelt(): Promise<SeatbeltProbeResult> {
  if (process.platform !== 'darwin') {
    return Promise.resolve({ supported: false, nestedConflict: false, error: 'not macOS' });
  }
  return new Promise((resolve) => {
    execFile(
      '/usr/bin/sandbox-exec',
      ['-p', '(version 1)(allow default)', '/usr/bin/true'],
      { timeout: 5_000 },
      (err) => {
        if (!err) {
          resolve({ supported: true, nestedConflict: false, exitCode: 0 });
          return;
        }
        const code = typeof (err as NodeJS.ErrnoException & { code?: number | string }).code === 'number'
          ? ((err as unknown as { code: number }).code)
          : null;
        resolve({
          supported: false,
          nestedConflict: code === 71,
          exitCode: code,
          error: err.message,
        });
      },
    );
  });
}
