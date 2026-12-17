// Host-owned SandboxProxy + SeatbeltMonitor coordinator with SQLite-persisted domain rules,
// live pending approval projection (`sandbox:<id>`), and Goal verification sandbox wiring.

import { PERMISSION_MODES, type Answer, type PendingRequest, type PermissionMode } from '../shared/types.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { oplog } from './oplog.ts';
import {
  getHarnessSandboxCapabilityMatrix,
  probeMacOsSeatbelt,
  type HarnessSandboxCapability,
  type SeatbeltProbeResult,
} from './sandboxPolicy.ts';
import {
  canonicalizeHost,
  SandboxProxy,
  type DnsLookupFn,
  type HeldDecisionScope,
  type HeldDomainRequest,
  type ProxyAddress,
} from './sandboxProxy.ts';
import { SeatbeltMonitor, type SeatbeltViolation } from './seatbeltMonitor.ts';
import { resolveProjectKey } from './work.ts';

export const SANDBOX_REQUEST_PREFIX = 'sandbox:';

export const VALID_HELD_DECISIONS: readonly HeldDecisionScope[] = [
  'allow_once',
  'allow_session',
  'allow_project',
  'allow_global',
  'deny',
  'deny_always',
];

const MAX_RECENT_VIOLATIONS = 50;
const MONITOR_IDLE_STOP_MS = 15_000;

export function isHeldDecisionScope(raw: unknown): raw is HeldDecisionScope {
  return typeof raw === 'string' && VALID_HELD_DECISIONS.includes(raw as HeldDecisionScope);
}

/** Extracts the underlying held request id from a `sandbox:<id>` request id, or returns undefined. */
export function parseSandboxRequestId(requestId: string): string | undefined {
  if (!requestId.startsWith(SANDBOX_REQUEST_PREFIX)) return undefined;
  const id = requestId.slice(SANDBOX_REQUEST_PREFIX.length).trim();
  return id || undefined;
}

export function heldRequestRevision(req: HeldDomainRequest): string {
  return `${SANDBOX_REQUEST_PREFIX}${req.id}:${req.createdAt}`;
}

/**
 * Projects a live `SandboxProxy` held-domain connection into a standard Superspace `PendingRequest`
 * so Web, Pure-Metal Mac, and iPhone immediately render a calm `Decide` approval card.
 */
export function heldRequestToPendingRequest(req: HeldDomainRequest): PendingRequest {
  const scopeDesc = req.projectKey ? ` (project ${req.projectKey})` : '';
  return {
    requestId: `${SANDBOX_REQUEST_PREFIX}${req.id}`,
    kind: 'permission',
    toolName: 'SandboxNetwork',
    title: `Allow network: ${req.host}:${req.port}`,
    description: `Sandboxed command (${req.protocol}) requested outbound access to ${req.host}:${req.port}${scopeDesc}.`,
    networkContext: { host: req.host, protocol: req.protocol },
    input: {
      heldId: req.id,
      host: req.host,
      port: req.port,
      protocol: req.protocol,
      ...(req.projectKey ? { projectKey: req.projectKey } : {}),
      ...(req.cmdId ? { cmdId: req.cmdId } : {}),
    },
    session: `Allow ${req.host} for this session`,
    always: req.projectKey ? `Always allow ${req.host} for this project` : `Always allow ${req.host} globally`,
    revision: heldRequestRevision(req),
    since: req.createdAt,
  };
}

function isAllowHeldDecision(decision: HeldDecisionScope): boolean {
  return (
    decision === 'allow_once' ||
    decision === 'allow_session' ||
    decision === 'allow_project' ||
    decision === 'allow_global'
  );
}

function isDenyHeldDecision(decision: HeldDecisionScope): boolean {
  return decision === 'deny' || decision === 'deny_always';
}

/**
 * Strictly validates an approval request payload (fail-closed):
 * - Requires an explicit valid `behavior` (`'allow' | 'deny'`, or `'answer'` when enabled) OR an
 *   explicit valid `decision` (`allow_once | allow_session | allow_project | allow_global | deny | deny_always`).
 * - Rejects missing, unknown, or contradictory (`behavior: 'deny'` + `allow_*`, or `behavior: 'allow'` + `deny*`)
 *   combinations with HTTP 400 (`DriveError`).
 */
export function parseApprovalPayload(
  rawBody: unknown,
  opts?: { allowAnswerBehavior?: boolean },
): { answer: Answer; explicitDecision?: HeldDecisionScope } {
  const body = rawBody && typeof rawBody === 'object' ? (rawBody as Record<string, unknown>) : {};
  let explicitDecision: HeldDecisionScope | undefined;
  if (body.decision !== undefined) {
    if (!isHeldDecisionScope(body.decision)) {
      throw new DriveError(
        400,
        'decision must be one of allow_once, allow_session, allow_project, allow_global, deny, deny_always',
      );
    }
    explicitDecision = body.decision;
  }
  if (body.sandboxDecision !== undefined) {
    if (!isHeldDecisionScope(body.sandboxDecision)) {
      throw new DriveError(
        400,
        'decision must be one of allow_once, allow_session, allow_project, allow_global, deny, deny_always',
      );
    }
    if (explicitDecision !== undefined && explicitDecision !== body.sandboxDecision) {
      throw new DriveError(400, 'Contradictory approval payload: decision and sandboxDecision disagree');
    }
    explicitDecision = body.sandboxDecision;
  }

  const rawAnswerObj =
    body.answer && typeof body.answer === 'object' ? (body.answer as Record<string, unknown>) : undefined;
  const nestedBehavior = rawAnswerObj?.behavior;
  const topBehavior = body.behavior;
  if (nestedBehavior !== undefined && topBehavior !== undefined && nestedBehavior !== topBehavior) {
    throw new DriveError(400, 'Contradictory approval payload: top-level behavior and answer.behavior disagree');
  }
  const rawBehavior = nestedBehavior ?? topBehavior;

  if (rawBehavior === undefined && !explicitDecision) {
    throw new DriveError(400, 'Approval payload requires an explicit behavior ("allow" or "deny") or decision');
  }

  let answer: Answer;
  if (rawBehavior !== undefined) {
    if (rawBehavior === 'allow') {
      if (explicitDecision && isDenyHeldDecision(explicitDecision)) {
        throw new DriveError(400, 'Contradictory approval payload: allow behavior cannot specify a deny decision');
      }
      const rawMode = rawAnswerObj?.mode;
      if (rawMode !== undefined && (typeof rawMode !== 'string' || !PERMISSION_MODES.includes(rawMode as PermissionMode))) {
        throw new DriveError(400, 'Unknown permission mode');
      }
      const rawRemember = rawAnswerObj?.remember;
      if (rawRemember !== undefined && rawRemember !== 'session' && rawRemember !== 'always') {
        throw new DriveError(400, 'Invalid answer');
      }
      answer = {
        behavior: 'allow',
        ...(rawRemember ? { remember: rawRemember } : {}),
        ...(rawMode ? { mode: rawMode as PermissionMode } : {}),
      };
    } else if (rawBehavior === 'deny') {
      if (explicitDecision && isAllowHeldDecision(explicitDecision)) {
        throw new DriveError(400, 'Contradictory approval payload: deny behavior cannot specify an allow decision');
      }
      const msgSource = rawAnswerObj?.message ?? body.reason;
      answer = {
        behavior: 'deny',
        ...(typeof msgSource === 'string' ? { message: msgSource.slice(0, 2000) } : {}),
        ...(rawAnswerObj?.cancel === true ? { cancel: true } : {}),
      };
    } else if (
      opts?.allowAnswerBehavior &&
      rawBehavior === 'answer' &&
      rawAnswerObj?.answers &&
      typeof rawAnswerObj.answers === 'object'
    ) {
      if (explicitDecision) {
        throw new DriveError(400, 'Contradictory approval payload: answer behavior cannot specify a sandbox decision');
      }
      const answers: Record<string, string> = {};
      for (const [q, v] of Object.entries(rawAnswerObj.answers as Record<string, unknown>)) {
        if (typeof v === 'string') answers[q] = v.slice(0, 4000);
      }
      answer = { behavior: 'answer', answers };
    } else {
      throw new DriveError(400, 'Invalid approval behavior');
    }
  } else if (explicitDecision && isDenyHeldDecision(explicitDecision)) {
    answer = {
      behavior: 'deny',
      ...(typeof body.reason === 'string' ? { message: body.reason.slice(0, 2000) } : {}),
    };
  } else {
    answer = {
      behavior: 'allow',
      ...(explicitDecision === 'allow_session'
        ? { remember: 'session' }
        : explicitDecision === 'allow_project' || explicitDecision === 'allow_global'
          ? { remember: 'always' }
          : {}),
    };
  }

  return { answer, ...(explicitDecision ? { explicitDecision } : {}) };
}

/** Maps a standard session `Answer` (plus optional explicit scope decision) to a `HeldDecisionScope` (fail-closed on contradictions). */
export function mapAnswerToHeldDecision(
  answer: Answer,
  req: HeldDomainRequest,
  explicitDecision?: HeldDecisionScope,
): HeldDecisionScope {
  if (explicitDecision !== undefined) {
    if (!isHeldDecisionScope(explicitDecision)) {
      throw new DriveError(400, `Invalid sandbox decision: ${String(explicitDecision)}`);
    }
    if (answer.behavior === 'deny' && isAllowHeldDecision(explicitDecision)) {
      throw new DriveError(400, 'Contradictory approval payload: deny behavior cannot specify an allow decision');
    }
    if (answer.behavior === 'allow' && isDenyHeldDecision(explicitDecision)) {
      throw new DriveError(400, 'Contradictory approval payload: allow behavior cannot specify a deny decision');
    }
    if (answer.behavior === 'answer') {
      throw new DriveError(400, 'Sandbox network approvals require allow or deny behavior');
    }
    return explicitDecision;
  }
  if (answer.behavior === 'allow') {
    if (answer.remember === 'always') {
      return req.projectKey ? 'allow_project' : 'allow_global';
    }
    if (answer.remember === 'session') {
      return 'allow_session';
    }
    return 'allow_once';
  }
  if (answer.behavior === 'deny') {
    return 'deny';
  }
  throw new DriveError(400, 'Sandbox network approvals require allow or deny behavior');
}

export interface SandboxStatusResponse {
  proxyRunning: boolean;
  proxyPort?: number;
  monitorRunning: boolean;
  heldRequests: HeldDomainRequest[];
  recentViolations: SeatbeltViolation[];
  capabilities: readonly HarnessSandboxCapability[];
}

export interface SandboxHostOptions {
  db: Db;
  /** Optional custom DNS lookup for deterministic tests. */
  lookup?: DnsLookupFn;
  /** Called whenever held requests change for a session so live/list/Flow clients update immediately. */
  onHeldChanged?: (sessionId: string) => void;
  /** Called when a deduplicated Seatbelt violation is observed for a session. */
  onViolation?: (violation: SeatbeltViolation) => void;
  /** Enable lazy macOS SeatbeltMonitor during strict sandbox runs (default true on darwin unless SUPERSPACE_SEATBELT_MONITOR=0). */
  enableSeatbeltMonitor?: boolean;
  /** Idle grace window before stopping SeatbeltMonitor after active sandbox runs end (default 15s). */
  monitorIdleStopMs?: number;
  /** Optional probe override for deterministic tests. */
  probeSeatbelt?: () => Promise<SeatbeltProbeResult>;
  now?: () => number;
}

interface StoredDomainRuleRow {
  scope: string;
  scope_key: string;
  action: string;
  pattern: string;
}

export class SandboxHost {
  readonly proxy: SandboxProxy;
  private readonly db: Db;
  private readonly onHeldChanged?: (sessionId: string) => void;
  private readonly onViolationCb?: (violation: SeatbeltViolation) => void;
  private readonly enableMonitor: boolean;
  private readonly monitorIdleStopMs: number;
  private readonly probeSeatbeltFn: () => Promise<SeatbeltProbeResult>;
  private readonly now: () => number;

  private readonly recentViolations: SeatbeltViolation[] = [];
  private readonly sessionAllowedDomains = new Map<string, Set<string>>();
  private monitor: SeatbeltMonitor | undefined;
  private monitorStartPromise: Promise<void> | undefined;
  private monitorIdleTimer: NodeJS.Timeout | undefined;
  private activeStrictRuns = 0;
  private cachedProbe: Promise<SeatbeltProbeResult> | undefined;
  private lastProbeResult: SeatbeltProbeResult | undefined;
  private started = false;
  private closed = false;

  constructor(options: SandboxHostOptions) {
    this.db = options.db;
    this.onHeldChanged = options.onHeldChanged;
    this.onViolationCb = options.onViolation;
    this.enableMonitor =
      options.enableSeatbeltMonitor ??
      (process.platform === 'darwin' && process.env.SUPERSPACE_SEATBELT_MONITOR !== '0');
    this.monitorIdleStopMs = options.monitorIdleStopMs ?? MONITOR_IDLE_STOP_MS;
    this.probeSeatbeltFn = options.probeSeatbelt ?? probeMacOsSeatbelt;
    this.now = options.now ?? (() => Date.now());

    const loaded = this.loadPersistedRules();
    this.proxy = new SandboxProxy({
      host: '127.0.0.1',
      port: 0,
      globalAllowedDomains: loaded.globalAllowedDomains,
      globalDeniedDomains: loaded.globalDeniedDomains,
      projectPolicies: loaded.projectPolicies,
      lookup: options.lookup,
      onHeldRequest: (req) => {
        oplog('sandbox-held-request', {
          id: req.id,
          sessionId: req.sessionId,
          host: req.host,
          port: req.port,
          protocol: req.protocol,
          ...(req.projectKey ? { projectKey: req.projectKey } : {}),
        });
        this.onHeldChanged?.(req.sessionId);
      },
      onHeldResolved: (ev) => {
        oplog('sandbox-held-resolved', {
          id: ev.id,
          sessionId: ev.sessionId,
          host: ev.host,
          port: ev.port,
          decision: ev.decision,
        });
        this.onHeldChanged?.(ev.sessionId);
      },
      onBlocked: (ev) => {
        oplog('sandbox-blocked', {
          ...(ev.sessionId ? { sessionId: ev.sessionId } : {}),
          host: ev.host,
          port: ev.port,
          protocol: ev.protocol,
          code: ev.code,
        });
      },
    });
  }

  private loadPersistedRules(): {
    globalAllowedDomains: string[];
    globalDeniedDomains: string[];
    projectPolicies: Record<string, { allowedDomains: string[]; deniedDomains: string[] }>;
  } {
    const globalAllowedDomains: string[] = [];
    const globalDeniedDomains: string[] = [];
    const projectPolicies: Record<string, { allowedDomains: string[]; deniedDomains: string[] }> = {};
    try {
      const rows = this.db.sql
        .prepare('SELECT scope, scope_key, action, pattern FROM sandbox_domain_rules')
        .all() as unknown as StoredDomainRuleRow[];
      for (const row of rows) {
        const pattern = typeof row.pattern === 'string' ? row.pattern.trim().toLowerCase() : '';
        if (!pattern) continue;
        if (row.scope === 'global') {
          if (row.action === 'allow' && !globalAllowedDomains.includes(pattern)) {
            globalAllowedDomains.push(pattern);
          } else if (row.action === 'deny' && !globalDeniedDomains.includes(pattern)) {
            globalDeniedDomains.push(pattern);
          }
        } else if (row.scope === 'project' && row.scope_key) {
          const entry = (projectPolicies[row.scope_key] ??= { allowedDomains: [], deniedDomains: [] });
          if (row.action === 'allow' && !entry.allowedDomains.includes(pattern)) {
            entry.allowedDomains.push(pattern);
          } else if (row.action === 'deny' && !entry.deniedDomains.includes(pattern)) {
            entry.deniedDomains.push(pattern);
          }
        }
      }
    } catch {
      // Table may not exist on non-migrated in-memory test DBs; start empty safely.
    }
    return { globalAllowedDomains, globalDeniedDomains, projectPolicies };
  }

  private persistDomainRule(
    scope: 'global' | 'project',
    scopeKey: string,
    action: 'allow' | 'deny',
    host: string,
    by: string,
  ): void {
    const canon = canonicalizeHost(host);
    if (!canon.ok) {
      throw new DriveError(400, `Cannot persist invalid sandbox host: ${canon.reason}`);
    }
    const normalizedKey = scope === 'project' ? scopeKey.trim() : '';
    if (scope === 'project' && !normalizedKey) {
      throw new DriveError(400, 'Cannot persist project sandbox rule without a project key');
    }
    try {
      this.db.sql
        .prepare(
          `INSERT OR REPLACE INTO sandbox_domain_rules (scope, scope_key, action, pattern, created_by, created_at)
           VALUES (?, ?, ?, ?, ?, ?)`,
        )
        .run(scope, normalizedKey, action, canon.host, by || 'human', this.now());
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      throw new DriveError(500, `Could not persist sandbox domain rule: ${msg}`);
    }
  }

  private rememberSessionAllowedDomain(sessionId: string, host: string): void {
    const canon = canonicalizeHost(host);
    if (!canon.ok) return;
    let set = this.sessionAllowedDomains.get(sessionId);
    if (!set) {
      set = new Set<string>();
      this.sessionAllowedDomains.set(sessionId, set);
    }
    set.add(canon.host);
  }

  /** Clears remembered `allow_session` domains when a session ends or is archived/deleted. */
  clearSession(sessionId: string): void {
    this.sessionAllowedDomains.delete(sessionId);
  }

  async startProxy(): Promise<ProxyAddress> {
    this.closed = false;
    const addr = await this.proxy.start();
    this.started = true;
    return addr;
  }

  address(): ProxyAddress | undefined {
    return this.proxy.address();
  }

  probeSeatbelt(): Promise<SeatbeltProbeResult> {
    if (!this.cachedProbe) {
      this.cachedProbe = this.probeSeatbeltFn().then((res) => {
        this.lastProbeResult = res;
        return res;
      });
    }
    return this.cachedProbe;
  }

  /** Lazily ensures macOS SeatbeltMonitor is running while a strict sandboxed command executes. */
  async beginStrictSandboxRun(): Promise<void> {
    if (this.closed) return;
    this.activeStrictRuns += 1;
    if (this.monitorIdleTimer) {
      clearTimeout(this.monitorIdleTimer);
      this.monitorIdleTimer = undefined;
    }
    if (!this.enableMonitor || process.platform !== 'darwin') return;
    if (this.monitor?.isRunning()) return;
    if (this.monitorStartPromise) {
      await this.monitorStartPromise;
      return;
    }
    const monitor = new SeatbeltMonitor({
      onViolation: (v) => this.recordViolation(v),
      onError: (err) => oplog('seatbelt-monitor-error', { error: err.message }),
    });
    this.monitor = monitor;
    this.monitorStartPromise = monitor
      .start()
      .then((res) => {
        if (!res.started && this.monitor === monitor) {
          this.monitor = undefined;
        }
      })
      .catch(() => {
        if (this.monitor === monitor) this.monitor = undefined;
      })
      .finally(() => {
        this.monitorStartPromise = undefined;
      });
    await this.monitorStartPromise;
  }

  endStrictSandboxRun(): void {
    this.activeStrictRuns = Math.max(0, this.activeStrictRuns - 1);
    if (this.activeStrictRuns > 0 || !this.monitor) return;
    if (this.monitorIdleTimer) clearTimeout(this.monitorIdleTimer);
    this.monitorIdleTimer = setTimeout(() => {
      this.monitorIdleTimer = undefined;
      if (this.activeStrictRuns === 0 && this.monitor) {
        const m = this.monitor;
        this.monitor = undefined;
        void m.stop().catch(() => {});
      }
    }, this.monitorIdleStopMs);
    this.monitorIdleTimer.unref();
  }

  recordViolation(violation: SeatbeltViolation): void {
    this.recentViolations.unshift(violation);
    if (this.recentViolations.length > MAX_RECENT_VIOLATIONS) {
      this.recentViolations.length = MAX_RECENT_VIOLATIONS;
    }
    oplog('seatbelt-violation', {
      sessionId: violation.sessionId,
      ...(violation.cmdId ? { cmdId: violation.cmdId } : {}),
      operation: violation.operation,
      target: violation.targetPathOrEndpoint,
      process: violation.processName,
      pid: violation.pid,
    });
    this.onViolationCb?.(violation);
  }

  /** Lists active held requests projected as standard `PendingRequest`s for a session. */
  pendingRequestsForSession(sessionId: string): PendingRequest[] {
    return this.proxy.listHeldRequests(sessionId).map(heldRequestToPendingRequest);
  }

  /** Resolves a held-domain request by id and persists project/global/deny_always rules to SQLite (fail-closed on DB errors). */
  resolveHeld(id: string, decision: HeldDecisionScope, by: string, reason?: string): boolean {
    if (!isHeldDecisionScope(decision)) {
      throw new DriveError(400, `Invalid sandbox decision: ${String(decision)}`);
    }
    const existing = this.proxy.getHeldRequest(id);
    if (!existing) return false;

    // Persist durable rules to SQLite BEFORE resolving/mutating in-memory proxy state so read-only
    // or failed DB writes never return { ok: true } or silently diverge from persisted policy.
    if (decision === 'allow_project' && existing.projectKey) {
      this.persistDomainRule('project', existing.projectKey, 'allow', existing.host, by);
    } else if (decision === 'allow_global') {
      this.persistDomainRule('global', '', 'allow', existing.host, by);
    } else if (decision === 'deny_always') {
      this.persistDomainRule('global', '', 'deny', existing.host, by);
    }

    const resolved = this.proxy.resolveHeldRequest(id, reason ? { decision, reason } : decision);
    if (!resolved) return false;

    if (decision === 'allow_session' || (decision === 'allow_project' && !existing.projectKey)) {
      this.rememberSessionAllowedDomain(existing.sessionId, existing.host);
    } else if (decision === 'deny_always') {
      // Also reject all other sessions' outstanding held requests for this domain immediately
      // and purge any prior session-scoped allow for it.
      for (const set of this.sessionAllowedDomains.values()) {
        set.delete(existing.host);
      }
      this.proxy.addGlobalDeniedDomain(existing.host);
    }
    return true;
  }

  /**
   * Resolves a `sandbox:<id>` pending approval arriving via standard session or Flow approval endpoints
   * (`POST /api/sessions/:id/requests/:requestId`, `POST /api/sessions/:id/approve`, `POST /api/flow/approve`).
   */
  resolveFromSessionAnswer(
    sessionId: string | undefined,
    requestId: string,
    answer: Answer,
    by: string,
    opts?: { expectedRevision?: string; explicitDecision?: HeldDecisionScope },
  ): { ok: true; heldId: string; decision: HeldDecisionScope } {
    const heldId = parseSandboxRequestId(requestId);
    if (!heldId) {
      throw new DriveError(400, 'Invalid sandbox request id');
    }
    const req = this.proxy.getHeldRequest(heldId);
    if (!req || (sessionId && req.sessionId !== sessionId)) {
      throw new DriveError(404, 'Sandbox approval request not found or already resolved');
    }
    if (opts?.expectedRevision && opts.expectedRevision !== heldRequestRevision(req)) {
      throw new DriveError(409, 'Sandbox approval request changed concurrently; refresh and try again.');
    }
    const decision = mapAnswerToHeldDecision(answer, req, opts?.explicitDecision);
    const reason = answer.behavior === 'deny' ? answer.message : undefined;
    const ok = this.resolveHeld(heldId, decision, by, reason);
    if (!ok) {
      throw new DriveError(404, 'Sandbox approval request not found or already resolved');
    }
    return { ok: true, heldId, decision };
  }

  status(): SandboxStatusResponse {
    const addr = this.proxy.address();
    return {
      proxyRunning: Boolean(this.started && addr && !this.closed),
      ...(addr ? { proxyPort: addr.port } : {}),
      monitorRunning: Boolean(this.monitor?.isRunning()),
      heldRequests: this.proxy.listHeldRequests(),
      recentViolations: [...this.recentViolations],
      capabilities: getHarnessSandboxCapabilityMatrix(
        this.lastProbeResult ? { macOsSeatbeltProbe: this.lastProbeResult } : undefined,
      ),
    };
  }

  /** Builds per-check sandbox options for `runHostGoalCheckCommand`, preserving `allow_session` domains across checks in the same session. */
  goalCheckSandboxOptions(
    sessionId: string,
    cwd: string,
    extra?: { allowPrivateAddresses?: boolean; holdTimeoutMs?: number },
  ) {
    const allowedDomains = [...(this.sessionAllowedDomains.get(sessionId) ?? [])];
    return {
      proxy: this.proxy,
      sessionId,
      projectKey: resolveProjectKey(cwd),
      allowedDomains,
      probeSeatbelt: () => this.probeSeatbelt(),
      onStrictSandboxStart: () => this.beginStrictSandboxRun(),
      onStrictSandboxEnd: () => this.endStrictSandboxRun(),
      ...(extra?.allowPrivateAddresses ? { allowPrivateAddresses: true } : {}),
      ...(extra?.holdTimeoutMs ? { holdTimeoutMs: extra.holdTimeoutMs } : {}),
    };
  }

  async stop(): Promise<void> {
    this.closed = true;
    this.started = false;
    if (this.monitorIdleTimer) {
      clearTimeout(this.monitorIdleTimer);
      this.monitorIdleTimer = undefined;
    }
    const m = this.monitor;
    this.monitor = undefined;
    if (m) {
      await m.stop().catch(() => {});
    }
    await this.proxy.close().catch(() => {});
  }

  stopSync(): void {
    this.closed = true;
    this.started = false;
    if (this.monitorIdleTimer) {
      clearTimeout(this.monitorIdleTimer);
      this.monitorIdleTimer = undefined;
    }
    const m = this.monitor;
    this.monitor = undefined;
    m?.stopSync();
    this.proxy.closeSync();
  }
}
