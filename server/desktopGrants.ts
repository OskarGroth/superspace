// Host-enforced desktop grants, permanent non-interference denylist,
// exclusive PhysicalPointerLease mutex, depth-1 App-capped delegation, and
// Permission Mode × Posture safety gate for Superspace Embodied Desktop (Phase 1–4).
//
// Security invariants:
// - Grants are time-bounded and fail-closed (`grantedBy: 'human'` via explicit approval, or
//   `'super_session'` strictly when a root session's effective permission mode is `'super'`).
// - `allowDesktopMode` defaults to `true`; explicit opt-out (`allowDesktopMode: false`)
//   rejects `'desktop'` posture and immediately revokes active `'desktop'` grants & pointer leases.
// - Permanently denied apps/services (Superspace, Claude Desktop, password managers,
//   Keychain, System Settings, Powerbox) are rejected unconditionally — even in `'super'` mode.
// - `permissionMode === 'plan'` ALWAYS caps posture at `'guide'`.
// - `permissionMode === 'super'` NEVER bypasses `Always-Confirm` or `Hard-Deny`.
// - `delegatable` sub-grants are strictly depth = 1, `App`/`Guide` posture ONLY (NEVER `Desktop`),
//   capped at `minPermissionMode(child, parent)`, with zero stale copies outliving the parent grant.

import { randomUUID } from 'node:crypto';
import { validateLoopbackPointerURL } from './desktopPointer.ts';
import {
  DESKTOP_ALLOWED_KEYS,
  DESKTOP_CALLOUT_KINDS,
  DESKTOP_KEY_MODIFIERS,
  DESKTOP_MOUSE_BUTTONS,
  DESKTOP_SCRIPTING_OPS,
  MAX_DESKTOP_COORD_PT,
  MAX_DESKTOP_CROP_DIM_PT,
  MAX_DESKTOP_DISPLAY_ID,
  MIN_DESKTOP_COORD_PT,
  MIN_DESKTOP_CROP_DIM_PT,
  permissionModeRank,
  type DesktopActionSpec,
  type DesktopAllowedKey,
  type DesktopCalloutKind,
  type DesktopControlSettings,
  type DesktopGrantRecord,
  type DesktopKeyModifier,
  type DesktopMouseButton,
  type DesktopPosture,
  type DesktopRect,
  type DesktopScriptingOp,
  type PermissionMode,
  type PhysicalPointerLeaseRecord,
} from '../shared/types.ts';

export {
  MAX_DESKTOP_COORD_PT,
  MAX_DESKTOP_CROP_DIM_PT,
  MAX_DESKTOP_DISPLAY_ID,
  MIN_DESKTOP_COORD_PT,
  MIN_DESKTOP_CROP_DIM_PT,
};

export const DESKTOP_SCRIPTING_BUNDLE_MAP: Readonly<Record<DesktopScriptingOp, string>> = {
  finder_selection: 'com.apple.finder',
  safari_current_tab: 'com.apple.Safari',
  notes_list: 'com.apple.Notes',
  calendar_today: 'com.apple.iCal',
};

export const DEFAULT_DESKTOP_GRANT_TTL_MS = 15 * 60_000;
export const MIN_DESKTOP_GRANT_TTL_MS = 60_000;
export const MAX_DESKTOP_GRANT_TTL_MS = 60 * 60_000;

export const DEFAULT_POINTER_LEASE_TTL_MS = 30_000;
export const MIN_POINTER_LEASE_TTL_MS = 20;
export const MAX_POINTER_LEASE_TTL_MS = 5 * 60_000;

export const MAX_ACTIONS_PER_BATCH = 10;
export const MAX_DESKTOP_ACTIONS_PER_CALL = MAX_ACTIONS_PER_BATCH;
export const MAX_DESKTOP_TYPE_CHARS = 500;
export const MAX_DESKTOP_ACTION_SUMMARY_CHARS = 120;
export const MAX_DESKTOP_CALLOUT_LABEL_CHARS = 120;
export const MAX_DESKTOP_CONFIRM_PROMPT_CHARS = 400;
export const MAX_DESKTOP_WAIT_MS = 10_000;
export const MAX_DESKTOP_DRAG_DURATION_MS = 5_000;
export const MIN_DESKTOP_DRAG_DURATION_MS = 50;
export const MAX_DESKTOP_ASSERT_TEXT_CHARS = 240;
export const MAX_DESKTOP_SCROLL_DELTA = 5_000;

const ALLOWED_KEY_SET = new Set<string>(DESKTOP_ALLOWED_KEYS);
const ALLOWED_MODIFIER_SET = new Set<string>(DESKTOP_KEY_MODIFIERS);
const ALLOWED_MOUSE_BUTTON_SET = new Set<string>(DESKTOP_MOUSE_BUTTONS);

/** Returns the more restrictive of two permission modes by centralized privilege ceiling rank. */
export function minPermissionMode(a: PermissionMode, b: PermissionMode): PermissionMode {
  return permissionModeRank(a) <= permissionModeRank(b) ? a : b;
}

export interface DesktopSessionLineage {
  parentSessionId?: string;
  permissionMode: PermissionMode;
}

export type DesktopSessionLineageResolver = (sessionId: string) => DesktopSessionLineage | null;

export type DesktopPointerLeaseReleasedHandler = (
  lease: PhysicalPointerLeaseRecord,
  reason: string,
) => void;

export interface DesktopGrantStoreOptions {
  allowDesktopMode?: boolean;
  mlxPointerEnabled?: boolean;
  mlxPointerURL?: string;
  resolveSessionLineage?: DesktopSessionLineageResolver;
  onPointerLeaseReleased?: DesktopPointerLeaseReleasedHandler;
}

export const DESKTOP_DEVICE_ID_RE = /^[\w-]{1,80}$/;

export const PERMANENT_DESKTOP_DENYLIST_BUNDLES = [
  'sh.superspace.app',
  'com.anthropic.claudefordesktop',
  'com.1password.1password',
  'com.1password.safari',
  'com.1password.browser-helper',
  'com.apple.Passwords',
  'com.apple.keychainaccess',
  'com.bitwarden.desktop',
  'org.keepassxc.keepassxc',
  'com.apple.systempreferences',
  'com.apple.appkit.xpc.openAndSavePanelService',
] as const;

const DENYLIST_BUNDLES_LOWER = new Set<string>(
  PERMANENT_DESKTOP_DENYLIST_BUNDLES.map((b) => b.toLowerCase()),
);

const DENYLIST_BUNDLE_PREFIXES = [
  'sh.superspace.',
  'com.1password.',
  'com.apple.security.',
] as const;

const DENYLIST_APP_NAMES = new Map<string, string>([
  ['superspace', 'Superspace itself is permanently excluded from desktop control.'],
  ['claude', 'Claude Desktop is permanently excluded under the non-interference invariant.'],
  ['claude desktop', 'Claude Desktop is permanently excluded under the non-interference invariant.'],
  ['1password', '1Password is permanently excluded from desktop control.'],
  ['1password 7', '1Password is permanently excluded from desktop control.'],
  ['1password 8', '1Password is permanently excluded from desktop control.'],
  ['1password for safari', '1Password is permanently excluded from desktop control.'],
  ['passwords', 'Apple Passwords is permanently excluded from desktop control.'],
  ['keychain access', 'Keychain Access is permanently excluded from desktop control.'],
  ['bitwarden', 'Bitwarden is permanently excluded from desktop control.'],
  ['keepassxc', 'KeePassXC is permanently excluded from desktop control.'],
  ['system settings', 'System Settings is permanently excluded from desktop control.'],
  ['system preferences', 'System Preferences is permanently excluded from desktop control.'],
  ['open and save panel service', 'macOS Powerbox (Open/Save panel) is permanently excluded from desktop control.'],
  ['powerbox', 'macOS Powerbox (Open/Save panel) is permanently excluded from desktop control.'],
  ['securityagent', 'macOS SecurityAgent is permanently excluded from desktop control.'],
]);

export class DesktopControlError extends Error {
  status: number;
  code?: string;

  constructor(status: number, message: string, code?: string) {
    super(message);
    this.name = 'DesktopControlError';
    this.status = status;
    if (code) this.code = code;
  }
}

function stripControlChars(raw: string): string {
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const c = raw.charCodeAt(i);
    if (c >= 0x20 && c !== 0x7f) out += raw[i];
  }
  return out.trim();
}

function normalizeAppNameForDenylist(raw: string): string {
  return stripControlChars(raw)
    .toLowerCase()
    .replace(/\.app$/i, '')
    .replace(/\s+/g, ' ')
    .trim();
}

/**
 * Fail-closed check against permanently excluded apps and system services.
 * Returns a human-readable denial reason when blocked, or `null` when permitted.
 */
export function isDeniedDesktopTarget(bundleId?: string, appName?: string): string | null {
  if (typeof bundleId === 'string' && bundleId.trim()) {
    const normBundle = stripControlChars(bundleId).toLowerCase();
    if (DENYLIST_BUNDLES_LOWER.has(normBundle)) {
      return `Desktop target "${bundleId.trim()}" is permanently excluded from desktop control.`;
    }
    for (const prefix of DENYLIST_BUNDLE_PREFIXES) {
      if (normBundle.startsWith(prefix)) {
        return `Desktop target "${bundleId.trim()}" is permanently excluded from desktop control.`;
      }
    }
  }

  if (typeof appName === 'string' && appName.trim()) {
    const normName = normalizeAppNameForDenylist(appName);
    const exactReason = DENYLIST_APP_NAMES.get(normName);
    if (exactReason) return exactReason;
    if (normName.startsWith('1password ') || normName.includes('openandsavepanel')) {
      return `Desktop target "${appName.trim()}" is permanently excluded from desktop control.`;
    }
  }

  return null;
}

export interface DesktopGrantInput {
  sessionId: string;
  deviceId: string;
  posture: DesktopPosture;
  appName?: string;
  bundleId?: string;
  pid?: number;
  windowId?: number;
  allowFocusEscalation?: boolean;
  delegatable?: boolean;
  grantedBy?: 'human' | 'super_session';
  ttlMs?: number;
  now?: number;
}

function validatePositiveInt(value: unknown, fieldName: string): number | undefined {
  if (value === undefined || value === null) return undefined;
  if (typeof value !== 'number' || !Number.isInteger(value) || value <= 0) {
    throw new DesktopControlError(400, `${fieldName} must be a positive integer.`);
  }
  return value;
}

/**
 * Explicit host-owned store for time-bounded human grants binding
 * `(sessionId, deviceId, posture, appName, pid/windowId)` plus the exclusive
 * per-device `PhysicalPointerLease` mutex and depth-1 `App`-capped delegation resolver.
 * CRITICAL SECURITY INVARIANT: Only authenticated human HTTP endpoints may create,
 * modify, or revoke grants (`grantedBy: 'human'`) or toggle `allowDesktopMode`.
 * Agent tools may NEVER create, extend, or bypass grants.
 */
export class DesktopGrantStore {
  private readonly grants = new Map<string, DesktopGrantRecord>();
  private readonly pointerLeases = new Map<string, PhysicalPointerLeaseRecord>();
  private readonly pointerLeaseTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly pointerLeaseTokens = new Map<string, number>();
  private nextLeaseToken = 1;
  private allowDesktopMode: boolean;
  private mlxPointerEnabled: boolean;
  private mlxPointerURL?: string;
  private resolveSessionLineage?: DesktopSessionLineageResolver;
  private onPointerLeaseReleased?: DesktopPointerLeaseReleasedHandler;

  constructor(opts?: DesktopGrantStoreOptions) {
    // Desktop Mode is enabled by default unless the user explicitly disables it in host settings;
    // local MLX pointer remains opt-in.
    this.allowDesktopMode = opts?.allowDesktopMode !== false;
    this.mlxPointerEnabled = opts?.mlxPointerEnabled === true;
    if (typeof opts?.mlxPointerURL === 'string' && opts.mlxPointerURL.trim()) {
      this.mlxPointerURL = validateLoopbackPointerURL(opts.mlxPointerURL);
    }
    this.resolveSessionLineage = opts?.resolveSessionLineage;
    this.onPointerLeaseReleased = opts?.onPointerLeaseReleased;
  }

  setSessionLineageResolver(resolver?: DesktopSessionLineageResolver): void {
    this.resolveSessionLineage = resolver;
  }

  setOnPointerLeaseReleased(handler?: DesktopPointerLeaseReleasedHandler): void {
    this.onPointerLeaseReleased = handler;
  }

  isDesktopModeAllowed(): boolean {
    return this.allowDesktopMode;
  }

  getSettings(): DesktopControlSettings {
    return {
      allowDesktopMode: this.allowDesktopMode,
      mlxPointerEnabled: this.mlxPointerEnabled,
      ...(this.mlxPointerURL !== undefined ? { mlxPointerURL: this.mlxPointerURL } : {}),
    };
  }

  /**
   * Human-only update for host-wide desktop control settings:
   * - `allowDesktopMode`: disabling immediately revokes active `'desktop'` grants & pointer leases.
   * - `mlxPointerEnabled`: toggles optional local loopback MLX pointer lane.
   * - `mlxPointerURL`: strictly validated as loopback `http://` (`400 / loopback_required` otherwise);
   *   passing `null` or `""` clears the URL.
   */
  updateSettings(
    patch: { allowDesktopMode?: boolean; mlxPointerEnabled?: boolean; mlxPointerURL?: string | null },
    now = Date.now(),
  ): DesktopControlSettings {
    let nextUrl = this.mlxPointerURL;
    if (patch.mlxPointerURL !== undefined) {
      if (patch.mlxPointerURL === null || (typeof patch.mlxPointerURL === 'string' && patch.mlxPointerURL.trim() === '')) {
        nextUrl = undefined;
      } else {
        nextUrl = validateLoopbackPointerURL(patch.mlxPointerURL);
      }
    }
    if (patch.allowDesktopMode !== undefined) {
      this.setAllowDesktopMode(patch.allowDesktopMode, now);
    }
    if (patch.mlxPointerEnabled !== undefined) {
      this.mlxPointerEnabled = Boolean(patch.mlxPointerEnabled);
    }
    this.mlxPointerURL = nextUrl;
    return this.getSettings();
  }

  /**
   * Human-only toggle for host-wide `allowDesktopMode`.
   * Disabling `allowDesktopMode` immediately revokes all active `'desktop'` posture grants
   * and releases every held `PhysicalPointerLease` (fail closed).
   */
  setAllowDesktopMode(allow: boolean, now = Date.now()): DesktopControlSettings {
    this.allowDesktopMode = Boolean(allow);
    if (!this.allowDesktopMode) {
      for (const g of this.grants.values()) {
        if (g.posture === 'desktop' && g.revokedAt === undefined) {
          g.revokedAt = now;
        }
      }
      this.clearAllPointerLeases('desktop_mode_disabled');
    }
    return this.getSettings();
  }

  grant(input: DesktopGrantInput): DesktopGrantRecord {
    const sessionId = typeof input.sessionId === 'string' ? input.sessionId.trim() : '';
    if (!sessionId) {
      throw new DesktopControlError(400, 'Provide a valid sessionId for the desktop grant.');
    }

    const deviceId = typeof input.deviceId === 'string' ? input.deviceId.trim() : '';
    if (!DESKTOP_DEVICE_ID_RE.test(deviceId)) {
      throw new DesktopControlError(400, 'Provide a valid deviceId for the desktop grant.');
    }

    if (input.posture !== 'guide' && input.posture !== 'app' && input.posture !== 'desktop') {
      throw new DesktopControlError(400, 'Desktop grant posture must be "guide", "app", or "desktop".');
    }

    if (input.delegatable !== undefined && typeof input.delegatable !== 'boolean') {
      throw new DesktopControlError(400, 'delegatable must be a boolean.');
    }

    if (input.posture === 'desktop' && input.delegatable === true) {
      throw new DesktopControlError(
        400,
        'Desktop posture grants cannot be delegated to child worker sessions ("app" or "guide" posture only).',
        'desktop_not_delegatable',
      );
    }

    if (input.posture === 'desktop' && !this.allowDesktopMode) {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is disabled. Enable Allow Desktop Mode in Superspace Settings first.',
        'desktop_mode_disabled',
      );
    }

    const rawAppName = typeof input.appName === 'string' ? stripControlChars(input.appName).slice(0, 120) : '';
    const appName = rawAppName || (input.posture === 'desktop' ? 'Desktop' : '');
    if (!appName) {
      throw new DesktopControlError(400, 'Provide a valid appName for the desktop grant.');
    }

    const bundleId =
      typeof input.bundleId === 'string' && stripControlChars(input.bundleId)
        ? stripControlChars(input.bundleId).slice(0, 160)
        : undefined;

    const deniedReason = isDeniedDesktopTarget(bundleId, appName);
    if (deniedReason) {
      throw new DesktopControlError(403, deniedReason, 'denied_target');
    }

    const pid = validatePositiveInt(input.pid, 'pid');
    const windowId = validatePositiveInt(input.windowId, 'windowId');
    if (input.posture !== 'desktop' && pid === undefined && windowId === undefined) {
      throw new DesktopControlError(
        400,
        'Desktop grant requires an exact process or window binding (pid or windowId).',
      );
    }

    const now = typeof input.now === 'number' && Number.isFinite(input.now) ? input.now : Date.now();
    const rawTtl =
      typeof input.ttlMs === 'number' && Number.isFinite(input.ttlMs)
        ? Math.round(input.ttlMs)
        : DEFAULT_DESKTOP_GRANT_TTL_MS;
    const ttlMs = Math.max(MIN_DESKTOP_GRANT_TTL_MS, Math.min(MAX_DESKTOP_GRANT_TTL_MS, rawTtl));

    // Supersede any existing active grant for the exact same (sessionId, deviceId, pid, windowId) binding.
    for (const g of this.grants.values()) {
      if (g.revokedAt !== undefined) continue;
      if (g.sessionId === sessionId && g.deviceId === deviceId && g.pid === pid && g.windowId === windowId) {
        g.revokedAt = now;
        this.releasePointerLeaseByGrantId(g.id, 'grant_superseded');
      }
    }

    const record: DesktopGrantRecord = {
      id: `dgrant-${randomUUID().slice(0, 12)}`,
      sessionId,
      deviceId,
      posture: input.posture,
      appName,
      ...(bundleId !== undefined ? { bundleId } : {}),
      ...(pid !== undefined ? { pid } : {}),
      ...(windowId !== undefined ? { windowId } : {}),
      ...(typeof input.allowFocusEscalation === 'boolean'
        ? { allowFocusEscalation: input.allowFocusEscalation }
        : {}),
      ...(typeof input.delegatable === 'boolean' ? { delegatable: input.delegatable } : {}),
      grantedBy: input.grantedBy === 'super_session' ? 'super_session' : 'human',
      createdAt: now,
      expiresAt: now + ttlMs,
    };
    this.grants.set(record.id, record);
    return { ...record };
  }

  /**
   * Lists active grants.
   * - Without `sessionId`: lists all active human-issued grants across sessions.
   * - With `sessionId`: lists active direct grants owned by `sessionId` PLUS active depth-1
   *   `delegatable` `app`/`guide` grants inherited from `sessionId`'s direct parent (marked
   *   with `delegatedFromSessionId`, NEVER creating a separate mutable copy and NEVER traversing depth >= 2).
   */
  list(sessionId?: string, now = Date.now()): DesktopGrantRecord[] {
    const filter = typeof sessionId === 'string' ? sessionId.trim() : '';
    const out: DesktopGrantRecord[] = [];
    let directParentId: string | undefined;

    if (filter && this.resolveSessionLineage) {
      const childLineage = this.resolveSessionLineage(filter);
      const candidateParent = childLineage?.parentSessionId?.trim();
      if (candidateParent && candidateParent !== filter) {
        const parentLineage = this.resolveSessionLineage(candidateParent);
        if (parentLineage !== null) {
          directParentId = candidateParent;
        }
      }
    }

    for (const g of this.grants.values()) {
      if (g.revokedAt !== undefined) continue;
      if (now >= g.expiresAt) continue;
      if (g.posture === 'desktop' && !this.allowDesktopMode) continue;
      if (!filter) {
        out.push({ ...g });
        continue;
      }
      if (g.sessionId === filter) {
        out.push({ ...g });
        continue;
      }
      if (
        directParentId &&
        g.sessionId === directParentId &&
        g.delegatable === true &&
        (g.posture === 'app' || g.posture === 'guide')
      ) {
        out.push({ ...g, delegatedFromSessionId: g.sessionId });
      }
    }
    out.sort((a, b) => b.createdAt - a.createdAt);
    return out;
  }

  getById(grantId: string, now = Date.now()): DesktopGrantRecord | undefined {
    const cleanId = typeof grantId === 'string' ? grantId.trim() : '';
    if (!cleanId) return undefined;
    const g = this.grants.get(cleanId);
    if (!g || g.revokedAt !== undefined || now >= g.expiresAt) return undefined;
    if (g.posture === 'desktop' && !this.allowDesktopMode) return undefined;
    return { ...g };
  }

  /**
   * Human-only upgrade/downgrade of explicit focus escalation approval on an active grant.
   * Returns the updated grant record, or `undefined` if missing, expired, or revoked.
   */
  setFocusEscalation(grantId: string, allow: boolean, now = Date.now()): DesktopGrantRecord | undefined {
    const cleanId = typeof grantId === 'string' ? grantId.trim() : '';
    if (!cleanId) return undefined;
    const g = this.grants.get(cleanId);
    if (!g || g.revokedAt !== undefined || now >= g.expiresAt) return undefined;
    g.allowFocusEscalation = Boolean(allow);
    return { ...g };
  }

  /**
   * Human-only toggle for depth-1 worker delegation on an active `app`/`guide` grant.
   * Rejects `delegatable: true` on `desktop` posture with `400 / desktop_not_delegatable`.
   */
  setDelegatable(grantId: string, delegatable: boolean, now = Date.now()): DesktopGrantRecord | undefined {
    const cleanId = typeof grantId === 'string' ? grantId.trim() : '';
    if (!cleanId) return undefined;
    const g = this.grants.get(cleanId);
    if (!g || g.revokedAt !== undefined || now >= g.expiresAt) return undefined;
    if (delegatable && g.posture === 'desktop') {
      throw new DesktopControlError(
        400,
        'Desktop posture grants cannot be delegated to child worker sessions ("app" or "guide" posture only).',
        'desktop_not_delegatable',
      );
    }
    g.delegatable = Boolean(delegatable);
    return { ...g };
  }

  revoke(grantId: string, now = Date.now()): boolean {
    const cleanId = typeof grantId === 'string' ? grantId.trim() : '';
    if (!cleanId) return false;
    const g = this.grants.get(cleanId);
    if (!g || g.revokedAt !== undefined) return false;
    g.revokedAt = now;
    this.releasePointerLeaseByGrantId(cleanId, 'grant_revoked');
    return true;
  }

  revokeSession(sessionId: string, now = Date.now()): number {
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!cleanSession) return 0;
    let count = 0;
    for (const g of this.grants.values()) {
      if (g.sessionId === cleanSession && g.revokedAt === undefined) {
        g.revokedAt = now;
        count += 1;
      }
    }
    this.releasePointerLeasesForSession(cleanSession, 'session_revoked');
    return count;
  }

  revokeAll(now = Date.now()): number {
    let count = 0;
    for (const g of this.grants.values()) {
      if (g.revokedAt === undefined && now < g.expiresAt) {
        g.revokedAt = now;
        count += 1;
      }
    }
    this.clearAllPointerLeases('emergency_stop');
    return count;
  }

  /**
   * Fail-closed per-step revalidation of a specific grant ID bound to `sessionId` (either
   * directly owned by `sessionId`, or inherited at depth = 1 from a direct parent's active
   * `delegatable` `app`/`guide` grant).
   * Blocks TOCTOU races after mid-call revocation, expiry, grandchild escalation, or cross-session theft.
   */
  assertGrantById(grantId: string, sessionId: string, now = Date.now()): DesktopGrantRecord {
    const cleanId = typeof grantId === 'string' ? grantId.trim() : '';
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!cleanId || !cleanSession) {
      throw new DesktopControlError(
        403,
        'Desktop access denied: provide an active human-issued grantId for this session.',
        'grant_missing',
      );
    }
    const g = this.grants.get(cleanId);
    if (!g || g.revokedAt !== undefined || now >= g.expiresAt) {
      throw new DesktopControlError(
        403,
        'Desktop grant is missing, expired, revoked, or belongs to a different session. Ask the user to grant access in Superspace.',
        'grant_invalid',
      );
    }
    if (g.posture === 'desktop' && !this.allowDesktopMode) {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is disabled. Enable Allow Desktop Mode in Superspace Settings first.',
        'desktop_mode_disabled',
      );
    }
    const deniedReason = isDeniedDesktopTarget(g.bundleId, g.appName);
    if (deniedReason) {
      throw new DesktopControlError(403, deniedReason, 'denied_target');
    }

    if (g.sessionId === cleanSession) {
      return { ...g };
    }

    // Depth-1 ONLY delegation check: direct child session inheriting parent's delegatable App/Guide grant.
    if (
      g.delegatable === true &&
      (g.posture === 'app' || g.posture === 'guide') &&
      this.resolveSessionLineage
    ) {
      const childLineage = this.resolveSessionLineage(cleanSession);
      if (childLineage && childLineage.parentSessionId === g.sessionId) {
        const parentLineage = this.resolveSessionLineage(g.sessionId);
        if (parentLineage !== null) {
          return { ...g, delegatedFromSessionId: g.sessionId };
        }
      }
    }

    throw new DesktopControlError(
      403,
      'Desktop grant is missing, expired, revoked, or belongs to a different session. Ask the user to grant access in Superspace.',
      'grant_invalid',
    );
  }

  /** Non-throwing access check supporting both direct ownership and depth-1 delegated access. */
  hasGrantAccess(grantId: string, sessionId: string, now = Date.now()): boolean {
    try {
      this.assertGrantById(grantId, sessionId, now);
      return true;
    } catch {
      return false;
    }
  }

  /** Returns the resolved lineage record for `sessionId`, or `null` if unavailable/inactive. */
  getSessionLineage(sessionId: string): DesktopSessionLineage | null {
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!cleanSession || !this.resolveSessionLineage) return null;
    return this.resolveSessionLineage(cleanSession);
  }

  /**
   * Computes the effective permission mode for `sessionId` across its full ancestor lineage,
   * capping at the most restrictive mode among `sessionMode`, the session's live/persisted mode,
   * and every ancestor's mode. Fails closed below `'super'` if lineage is missing or cyclic.
   */
  resolveSessionEffectivePermissionMode(
    sessionId: string,
    sessionMode: PermissionMode,
  ): PermissionMode {
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!this.resolveSessionLineage || !cleanSession) return sessionMode;
    const own = this.resolveSessionLineage(cleanSession);
    if (!own) return minPermissionMode(sessionMode, 'default');
    let effective = minPermissionMode(sessionMode, own.permissionMode);
    const visited = new Set<string>([cleanSession]);
    let parentId = own.parentSessionId?.trim();
    let depth = 0;
    while (parentId && depth < 16) {
      if (visited.has(parentId)) {
        return minPermissionMode(effective, 'default');
      }
      visited.add(parentId);
      const parentLineage = this.resolveSessionLineage(parentId);
      if (!parentLineage) {
        return minPermissionMode(effective, 'default');
      }
      effective = minPermissionMode(effective, parentLineage.permissionMode);
      parentId = parentLineage.parentSessionId?.trim();
      depth += 1;
    }
    return effective;
  }

  /**
   * Computes the effective permission mode for `sessionId` operating under `grant`.
   * For depth-1 delegated grants, strictly caps permission mode at
   * `minPermissionMode(child.permissionMode, parent.permissionMode)` so a child worker
   * can NEVER escalate beyond its parent's permission mode.
   */
  resolveEffectivePermissionMode(
    sessionId: string,
    sessionMode: PermissionMode,
    grant: DesktopGrantRecord,
  ): PermissionMode {
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    const delegatedFrom =
      grant.delegatedFromSessionId ?? (grant.sessionId !== cleanSession ? grant.sessionId : undefined);
    if (delegatedFrom) {
      if (!this.resolveSessionLineage) {
        throw new DesktopControlError(403, 'Delegated desktop grant requires active session lineage.', 'grant_invalid');
      }
      const childLineage = this.resolveSessionLineage(cleanSession);
      const parentLineage = this.resolveSessionLineage(delegatedFrom);
      if (!childLineage || childLineage.parentSessionId !== delegatedFrom || !parentLineage) {
        throw new DesktopControlError(
          403,
          'Delegated desktop grant lineage is invalid or inactive.',
          'grant_invalid',
        );
      }
      const childMode = minPermissionMode(sessionMode, childLineage.permissionMode);
      return minPermissionMode(childMode, parentLineage.permissionMode);
    }

    return this.resolveSessionEffectivePermissionMode(cleanSession, sessionMode);
  }

  // ---- Exclusive Per-Device PhysicalPointerLease Mutex ----------------------------------

  private clearPointerLeaseTimer(deviceId: string): void {
    const timer = this.pointerLeaseTimers.get(deviceId);
    if (timer !== undefined) {
      clearTimeout(timer);
      this.pointerLeaseTimers.delete(deviceId);
    }
    this.pointerLeaseTokens.delete(deviceId);
  }

  private schedulePointerLeaseExpiry(deviceId: string, token: number, delayMs: number): void {
    this.clearPointerLeaseTimer(deviceId);
    this.pointerLeaseTokens.set(deviceId, token);
    const timer = setTimeout(() => {
      if (this.pointerLeaseTokens.get(deviceId) !== token) return;
      this.pointerLeaseTimers.delete(deviceId);
      this.pointerLeaseTokens.delete(deviceId);
      this.deletePointerLease(deviceId, 'lease_expired');
    }, Math.max(1, delayMs));
    timer.unref?.();
    this.pointerLeaseTimers.set(deviceId, timer);
  }

  private deletePointerLease(deviceId: string, reason: string): PhysicalPointerLeaseRecord | undefined {
    this.clearPointerLeaseTimer(deviceId);
    const lease = this.pointerLeases.get(deviceId);
    if (!lease) return undefined;
    this.pointerLeases.delete(deviceId);
    try {
      this.onPointerLeaseReleased?.({ ...lease }, reason);
    } catch {
      // Never allow a notification hook error to leave a lease stuck or break revocation.
    }
    return lease;
  }

  private clearAllPointerLeases(reason: string): number {
    const deviceIds = [...this.pointerLeases.keys()];
    let count = 0;
    for (const deviceId of deviceIds) {
      if (this.deletePointerLease(deviceId, reason)) count += 1;
    }
    return count;
  }

  private releasePointerLeaseByGrantId(grantId: string, reason: string): void {
    for (const [deviceId, lease] of [...this.pointerLeases.entries()]) {
      if (lease.grantId === grantId) {
        this.deletePointerLease(deviceId, reason);
      }
    }
  }

  private releasePointerLeasesForSession(sessionId: string, reason: string): void {
    for (const [deviceId, lease] of [...this.pointerLeases.entries()]) {
      if (lease.sessionId === sessionId) {
        this.deletePointerLease(deviceId, reason);
      }
    }
  }

  /**
   * Returns the active exclusive `PhysicalPointerLease` for `deviceId`, or `undefined` if none.
   * Automatically purges expired leases or leases whose underlying grant is no longer active.
   */
  getPointerLease(deviceId: string, now = Date.now()): PhysicalPointerLeaseRecord | undefined {
    const cleanDevice = typeof deviceId === 'string' ? deviceId.trim() : '';
    if (!cleanDevice) return undefined;
    const lease = this.pointerLeases.get(cleanDevice);
    if (!lease) return undefined;
    if (!this.allowDesktopMode) {
      this.deletePointerLease(cleanDevice, 'desktop_mode_disabled');
      return undefined;
    }
    if (now >= lease.expiresAt) {
      this.deletePointerLease(cleanDevice, 'lease_expired');
      return undefined;
    }
    const grant = this.grants.get(lease.grantId);
    if (!grant || grant.revokedAt !== undefined) {
      this.deletePointerLease(cleanDevice, 'grant_revoked');
      return undefined;
    }
    if (now >= grant.expiresAt) {
      this.deletePointerLease(cleanDevice, 'grant_expired');
      return undefined;
    }
    if (grant.posture !== 'desktop' || grant.sessionId !== lease.sessionId || grant.deviceId !== cleanDevice) {
      this.deletePointerLease(cleanDevice, 'grant_invalid');
      return undefined;
    }
    return { ...lease };
  }

  listPointerLeases(now = Date.now()): PhysicalPointerLeaseRecord[] {
    const out: PhysicalPointerLeaseRecord[] = [];
    for (const deviceId of [...this.pointerLeases.keys()]) {
      const active = this.getPointerLease(deviceId, now);
      if (active) out.push(active);
    }
    out.sort((a, b) => a.acquiredAt - b.acquiredAt);
    return out;
  }

  /**
   * Acquires (or refreshes for the same owner `(sessionId, grantId)`) the exclusive per-device
   * `PhysicalPointerLease` mutex. Fails closed with `409 / pointer_lease_busy` when another
   * active session holds the pointer lease on `deviceId`.
   */
  acquirePointerLease(
    deviceId: string,
    sessionId: string,
    grantId: string,
    ttlMs?: number,
    now = Date.now(),
  ): PhysicalPointerLeaseRecord {
    const cleanDevice = typeof deviceId === 'string' ? deviceId.trim() : '';
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    const cleanGrantId = typeof grantId === 'string' ? grantId.trim() : '';
    if (!DESKTOP_DEVICE_ID_RE.test(cleanDevice)) {
      throw new DesktopControlError(400, 'Provide a valid deviceId for pointer lease acquisition.');
    }
    if (!this.allowDesktopMode) {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is disabled. Enable Allow Desktop Mode in Superspace Settings first.',
        'desktop_mode_disabled',
      );
    }

    const grant = this.assertGrantById(cleanGrantId, cleanSession, now);
    if (grant.delegatedFromSessionId !== undefined || grant.sessionId !== cleanSession) {
      throw new DesktopControlError(
        403,
        'Delegated worker sessions cannot acquire an exclusive physical pointer lease.',
        'desktop_not_delegatable',
      );
    }
    if (grant.posture !== 'desktop') {
      throw new DesktopControlError(
        403,
        'Physical pointer lease requires an active "desktop" posture grant.',
        'desktop_posture_required',
      );
    }
    if (grant.deviceId !== cleanDevice) {
      throw new DesktopControlError(
        403,
        'Desktop grant deviceId does not match requested pointer lease deviceId.',
        'device_mismatch',
      );
    }

    const existing = this.getPointerLease(cleanDevice, now);
    if (existing && (existing.sessionId !== cleanSession || existing.grantId !== cleanGrantId)) {
      throw new DesktopControlError(
        409,
        `Physical pointer lease for device "${cleanDevice}" is currently held by another active session.`,
        'pointer_lease_busy',
      );
    }

    const rawTtl =
      typeof ttlMs === 'number' && Number.isFinite(ttlMs) ? Math.round(ttlMs) : DEFAULT_POINTER_LEASE_TTL_MS;
    const clampedTtl = Math.max(MIN_POINTER_LEASE_TTL_MS, Math.min(MAX_POINTER_LEASE_TTL_MS, rawTtl));
    const expiresAt = Math.min(grant.expiresAt, now + clampedTtl);

    const record: PhysicalPointerLeaseRecord = {
      deviceId: cleanDevice,
      sessionId: cleanSession,
      grantId: cleanGrantId,
      acquiredAt: existing ? existing.acquiredAt : now,
      expiresAt,
    };
    this.pointerLeases.set(cleanDevice, record);
    this.schedulePointerLeaseExpiry(cleanDevice, this.nextLeaseToken++, Math.max(1, expiresAt - now));
    return { ...record };
  }

  /**
   * Releases the pointer lease for `deviceId` (optionally scoped to exact `sessionId` and/or `grantId`).
   */
  releasePointerLease(
    deviceId: string,
    sessionId?: string,
    grantId?: string,
    reason = 'explicit_release',
  ): boolean {
    const cleanDevice = typeof deviceId === 'string' ? deviceId.trim() : '';
    if (!cleanDevice) return false;
    const lease = this.pointerLeases.get(cleanDevice);
    if (!lease) return false;
    if (sessionId !== undefined && lease.sessionId !== sessionId.trim()) return false;
    if (grantId !== undefined && lease.grantId !== grantId.trim()) return false;
    this.deletePointerLease(cleanDevice, reason);
    return true;
  }

  releaseAllPointerLeases(reason = 'explicit_release'): number {
    return this.clearAllPointerLeases(reason);
  }

  /**
   * Per-step verification that `(sessionId, grantId)` currently holds the active exclusive
   * `PhysicalPointerLease` for `deviceId`.
   */
  assertPointerLease(
    deviceId: string,
    sessionId: string,
    grantId: string,
    now = Date.now(),
  ): PhysicalPointerLeaseRecord {
    const cleanDevice = typeof deviceId === 'string' ? deviceId.trim() : '';
    const cleanSession = typeof sessionId === 'string' ? sessionId.trim() : '';
    const cleanGrantId = typeof grantId === 'string' ? grantId.trim() : '';
    const lease = this.getPointerLease(cleanDevice, now);
    if (!lease) {
      throw new DesktopControlError(
        409,
        `Physical pointer lease for device "${cleanDevice}" is missing, expired, or was released.`,
        'pointer_lease_missing',
      );
    }
    if (lease.sessionId !== cleanSession || lease.grantId !== cleanGrantId) {
      throw new DesktopControlError(
        409,
        `Physical pointer lease for device "${cleanDevice}" is currently held by another active session.`,
        'pointer_lease_busy',
      );
    }
    return lease;
  }
}

// ---- Safety Gate: Permission Mode × Posture & Always-Confirm / Hard-Deny ---------------

export interface DesktopElementContext {
  role?: string;
  name?: string;
}

export interface DesktopActionClassification {
  decision: 'allow' | 'confirm' | 'deny';
  reason?: string;
}

const SECURE_ROLE_RE = /AXSecureTextField|secure.*text/i;
const HARD_DENY_TEXT_RE =
  /\b(?:password|passcode|passphrase|keychain|1password|bitwarden|keepassxc|seed\s*phrase|recovery\s*phrase|private\s*key|one[- ]time\s*code|2fa\s*code|otp\s*code|sudo\s+password|admin\s+password|system\s+settings|system\s+preferences|grant\s+accessibility|allow\s+screen\s+recording|allow\s+input\s+monitoring|tcc\s+permission)\b/i;

const ALWAYS_CONFIRM_PATTERNS: Array<{ re: RegExp; category: string }> = [
  {
    re: /\b(?:submit[- ]?payment|pay\s+now|pay\b|payment|purchase|buy\s+now|checkout|place\s+order|complete\s+order|confirm\s+purchase|confirm\s+order|wire\s+transfer|send\s+money|transfer\s+funds|charge\s+card|subscribe)\b/i,
    category: 'financial or payment action',
  },
  {
    re: /\b(?:permanently\s+delete|delete|erase|wipe|destroy|empty\s+trash|uninstall|format\s+disk|reset\s+all|drop\s+table|revoke\s+all|remove\s+account)\b/i,
    category: 'destructive action',
  },
  {
    re: /\b(?:send\s+message|send\s+email|send\s+now|reply\s+all|publish|post\s+publicly|tweet|submit\s+form|confirm\s+send|\bsend\b)\b/i,
    category: 'outbound send or publish action',
  },
  {
    re: /\b(?:force\s+quit|quit\b|shut\s+down|restart\s+mac|log\s+out|sign\s+out)\b/i,
    category: 'app quit or session sign-out action',
  },
  {
    re: /\b(?:confirm\b|confirm\s+action|approve\s+request|authorize\b)\b/i,
    category: 'high-consequence confirmation action',
  },
];

const DANGEROUS_RETURN_CONTEXT_RE =
  /\b(?:submit|send|confirm|delete|erase|pay|purchase|checkout|order|publish|post|quit|dialog|alert|modal|warning|overwrite|replace|install|uninstall|reset|grant|allow|authorize|approve|terminal|shell|sudo|rm\b|deploy|merge|push)\b/i;

function formatKeyCombo(key: string, modifiers?: readonly string[]): string {
  const mods = modifiers && modifiers.length > 0 ? `${modifiers.join('+')}+` : '';
  return `${mods}${key}`;
}

function classifyDesktopKeyCombo(
  key: string,
  modifiers: readonly string[] | undefined,
  summary: string,
  elName: string,
): DesktopActionClassification | null {
  const normKey = key.toLowerCase();
  const modSet = new Set((modifiers ?? []).map((m) => m.toLowerCase()));
  const combo = formatKeyCombo(normKey, [...modSet].sort());

  // Hard-Deny system lock / session log-out shortcuts.
  if (modSet.has('cmd') && modSet.has('ctrl') && normKey === 'q') {
    return {
      decision: 'deny',
      reason: `Hard-denied: shortcut "${combo}" locks the macOS screen.`,
    };
  }
  if (modSet.has('cmd') && modSet.has('shift') && normKey === 'q') {
    return {
      decision: 'deny',
      reason: `Hard-denied: shortcut "${combo}" logs out the macOS user session.`,
    };
  }

  // Always-Confirm destructive / outbound / quit shortcuts (NEVER bypassed under 'super').
  if (modSet.has('cmd') && normKey === 'q') {
    return {
      decision: 'confirm',
      reason: `Always-Confirm required (app quit shortcut "${combo}"): "${summary}". Ask the user directly before quitting an application.`,
    };
  }
  if (modSet.has('cmd') && modSet.has('opt') && normKey === 'escape') {
    return {
      decision: 'confirm',
      reason: `Always-Confirm required (force quit shortcut "${combo}"): "${summary}". Ask the user directly.`,
    };
  }
  if (
    modSet.has('cmd') &&
    (normKey === 'backspace' || normKey === 'delete' || normKey === 'forwarddelete')
  ) {
    return {
      decision: 'confirm',
      reason: `Always-Confirm required (destructive delete shortcut "${combo}"): "${summary}". Ask the user directly before deleting items.`,
    };
  }
  if (modSet.has('cmd') && (normKey === 'enter' || normKey === 'return')) {
    return {
      decision: 'confirm',
      reason: `Always-Confirm required (outbound send/submit shortcut "${combo}"): "${summary}". Ask the user directly before sending or submitting.`,
    };
  }
  if (normKey === 'return' || normKey === 'enter') {
    const combined = `${summary} ${elName}`.trim();
    if (DANGEROUS_RETURN_CONTEXT_RE.test(combined)) {
      return {
        decision: 'confirm',
        reason: `Always-Confirm required (high-consequence "${combo}" in dangerous context): "${summary}". Ask the user directly before confirming or submitting.`,
      };
    }
  }
  return null;
}

/**
 * Deterministic high-consequence classifier for desktop actions.
 * Honors `AGENTS.md`: `Super` mode NEVER bypasses `Always-Confirm` or `Hard-Deny`.
 */
export function classifyAlwaysConfirmAction(
  action: DesktopActionSpec,
  elementContext?: DesktopElementContext,
): DesktopActionClassification {
  // Pure non-mutating visual guides, waits, and read-only Tier-0 scripting queries do not perform OS input.
  if (
    action.type === 'callout' ||
    action.type === 'wait' ||
    action.type === 'wait_for_change' ||
    action.type === 'assert_text' ||
    action.type === 'scripting'
  ) {
    return { decision: 'allow' };
  }

  const role = typeof elementContext?.role === 'string' ? elementContext.role : '';
  const elName = typeof elementContext?.name === 'string' ? elementContext.name : '';
  const summary = action.summary;

  // Hard-Deny: password / credential / OS security targets are never permitted.
  if (SECURE_ROLE_RE.test(role)) {
    return {
      decision: 'deny',
      reason: `Hard-denied: target element has secure role "${role}". Agents may never interact with password or credential fields.`,
    };
  }
  const extraPrompt = action.type === 'confirm' ? action.prompt : '';
  const combinedTarget = `${summary} ${elName} ${extraPrompt}`.trim();
  if (HARD_DENY_TEXT_RE.test(combinedTarget)) {
    return {
      decision: 'deny',
      reason: 'Hard-denied: action targets credentials, passwords, or macOS security/privacy settings.',
    };
  }

  // Explicit human confirmation gate ALWAYS requires human approval (never bypassed under 'super').
  if (action.type === 'confirm') {
    return {
      decision: 'confirm',
      reason: `Always-Confirm required (explicit human confirmation gate): "${action.prompt}". Wait for the user to approve this step.`,
    };
  }

  // Keyboard shortcut classification for `press` and `hold`.
  if (action.type === 'press') {
    const keyVerdict = classifyDesktopKeyCombo(action.key, action.modifiers, summary, elName);
    if (keyVerdict) return keyVerdict;
  }
  if (action.type === 'hold' && action.key) {
    const keyVerdict = classifyDesktopKeyCombo(action.key, undefined, summary, elName);
    if (keyVerdict) return keyVerdict;
  }

  // Always-Confirm for mutating input actions across App and Desktop postures.
  if (
    action.type === 'el_press' ||
    action.type === 'el_type' ||
    action.type === 'el_focus' ||
    action.type === 'request_focus_escalation' ||
    action.type === 'click' ||
    action.type === 'double' ||
    action.type === 'drag' ||
    action.type === 'type' ||
    action.type === 'press' ||
    action.type === 'hold'
  ) {
    for (const { re, category } of ALWAYS_CONFIRM_PATTERNS) {
      if (re.test(summary) || (elName && re.test(elName))) {
        return {
          decision: 'confirm',
          reason: `Always-Confirm required (${category}): "${summary}". Ask the user directly to perform or confirm this step rather than executing it silently.`,
        };
      }
    }
  }

  return { decision: 'allow' };
}

function validateActionSummary(raw: unknown, index: number): string {
  if (typeof raw !== 'string') {
    throw new DesktopControlError(
      400,
      `Action #${index + 1} must include a non-empty 1-line summary (<= ${MAX_DESKTOP_ACTION_SUMMARY_CHARS} chars).`,
    );
  }
  if (/[\r\n]/.test(raw)) {
    throw new DesktopControlError(400, `Action #${index + 1} summary must be a single line (no newlines).`);
  }
  const trimmed = stripControlChars(raw);
  if (!trimmed) {
    throw new DesktopControlError(400, `Action #${index + 1} summary cannot be empty.`);
  }
  if (trimmed.length > MAX_DESKTOP_ACTION_SUMMARY_CHARS) {
    throw new DesktopControlError(
      400,
      `Action #${index + 1} summary exceeds ${MAX_DESKTOP_ACTION_SUMMARY_CHARS} characters.`,
    );
  }
  return trimmed;
}

function validateFiniteNumber(value: unknown, field: string, index: number, opts?: { min?: number; max?: number; integer?: boolean }): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) {
    throw new DesktopControlError(400, `Action #${index + 1}: ${field} must be a finite number.`);
  }
  if (opts?.integer && !Number.isInteger(value)) {
    throw new DesktopControlError(400, `Action #${index + 1}: ${field} must be an integer.`);
  }
  if (opts?.min !== undefined && value < opts.min) {
    throw new DesktopControlError(400, `Action #${index + 1}: ${field} must be >= ${opts.min}.`);
  }
  if (opts?.max !== undefined && value > opts.max) {
    throw new DesktopControlError(400, `Action #${index + 1}: ${field} must be <= ${opts.max}.`);
  }
  return value;
}

function validateOptionalBoolean(value: unknown, field: string, index: number): boolean | undefined {
  if (value === undefined) return undefined;
  if (typeof value !== 'boolean') {
    throw new DesktopControlError(400, `Action #${index + 1}: ${field} must be a boolean.`);
  }
  return value;
}

function validateOptionalMouseButton(value: unknown, index: number): DesktopMouseButton | undefined {
  if (value === undefined) return undefined;
  if (typeof value !== 'string' || !ALLOWED_MOUSE_BUTTON_SET.has(value.trim())) {
    throw new DesktopControlError(
      400,
      `Action #${index + 1}: button must be one of ${DESKTOP_MOUSE_BUTTONS.join(', ')}.`,
    );
  }
  return value.trim() as DesktopMouseButton;
}

function validateOptionalModifiers(value: unknown, index: number): DesktopKeyModifier[] | undefined {
  if (value === undefined) return undefined;
  if (!Array.isArray(value)) {
    throw new DesktopControlError(400, `Action #${index + 1}: modifiers must be an array of key modifiers.`);
  }
  if (value.length > DESKTOP_KEY_MODIFIERS.length) {
    throw new DesktopControlError(
      400,
      `Action #${index + 1}: modifiers cannot exceed ${DESKTOP_KEY_MODIFIERS.length} entries.`,
    );
  }
  const seen = new Set<DesktopKeyModifier>();
  const out: DesktopKeyModifier[] = [];
  for (const item of value) {
    if (typeof item !== 'string') {
      throw new DesktopControlError(
        400,
        `Action #${index + 1}: each modifier must be one of ${DESKTOP_KEY_MODIFIERS.join(', ')}.`,
      );
    }
    const norm = item.trim().toLowerCase();
    if (!ALLOWED_MODIFIER_SET.has(norm)) {
      throw new DesktopControlError(
        400,
        `Action #${index + 1}: unsupported modifier "${item}"; allowed modifiers are ${DESKTOP_KEY_MODIFIERS.join(', ')}.`,
      );
    }
    const typed = norm as DesktopKeyModifier;
    if (!seen.has(typed)) {
      seen.add(typed);
      out.push(typed);
    }
  }
  return out.length > 0 ? out : undefined;
}

function validateAllowedKey(value: unknown, index: number): DesktopAllowedKey {
  if (typeof value !== 'string') {
    throw new DesktopControlError(400, `Action #${index + 1}: key must be an allowlisted key name.`);
  }
  const norm = value.trim().toLowerCase();
  if (!norm || !ALLOWED_KEY_SET.has(norm)) {
    throw new DesktopControlError(
      400,
      `Action #${index + 1}: unsupported key "${value}"; key is not in the safe key allowlist.`,
      'unsupported_key',
    );
  }
  return norm as DesktopAllowedKey;
}

function isGuideActionType(kind: string): boolean {
  return kind === 'callout' || kind === 'wait';
}

const DESKTOP_RAW_ACTION_TYPE_SET = new Set<string>([
  'move',
  'click',
  'double',
  'drag',
  'type',
  'press',
  'hold',
  'release',
  'confirm',
]);

export function isDesktopRawActionType(kind: string): boolean {
  return DESKTOP_RAW_ACTION_TYPE_SET.has(kind);
}

export interface ValidateAndClassifyDesktopActionsOptions {
  actions: unknown;
  permissionMode: PermissionMode;
  grantPosture: DesktopPosture;
  allowDesktopMode?: boolean;
  grantBundleId?: string;
  allowFocusEscalation?: boolean;
  /**
   * When true (host approval queue is wired), `confirm` and `Always-Confirm` steps are returned
   * in `confirmReasons` instead of throwing `403 always_confirm` so the host controller can pause
   * on a real Touch ID / Approval Card. Hard-denied targets (`hard_deny`) ALWAYS throw `403`.
   */
  allowConfirmGate?: boolean;
  resolveElement?: (ref: number) => DesktopElementContext | undefined;
}

export interface ValidatedDesktopActionsResult {
  effectivePosture: DesktopPosture;
  actions: DesktopActionSpec[];
  /** Map from 0-based action index to its human-readable Always-Confirm reason. */
  confirmReasons: Map<number, string>;
}

/**
 * Validates an optional `cropRect` (`{ x, y, width, height }` in global Quartz points) for
 * 1:1 Retina zoom captures in `desktop_observe`. Allows negative secondary-display origins in
 * `[-32768, 32768]` and requires `width`/`height` in `[16, 4096]`.
 */
export function validateDesktopCropRect(raw: unknown): DesktopRect {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new DesktopControlError(
      400,
      'cropRect must be an object with finite x, y, width, and height.',
      'invalid_crop_rect',
    );
  }
  const obj = raw as Record<string, unknown>;
  for (const k of Object.keys(obj)) {
    if (k !== 'x' && k !== 'y' && k !== 'width' && k !== 'height') {
      throw new DesktopControlError(400, `Unexpected field in cropRect: ${k}.`, 'invalid_crop_rect');
    }
  }
  const x = obj.x;
  const y = obj.y;
  const width = obj.width;
  const height = obj.height;
  if (
    typeof x !== 'number' ||
    !Number.isFinite(x) ||
    x < MIN_DESKTOP_COORD_PT ||
    x > MAX_DESKTOP_COORD_PT ||
    typeof y !== 'number' ||
    !Number.isFinite(y) ||
    y < MIN_DESKTOP_COORD_PT ||
    y > MAX_DESKTOP_COORD_PT
  ) {
    throw new DesktopControlError(
      400,
      `cropRect x and y must be finite numbers in [${MIN_DESKTOP_COORD_PT}, ${MAX_DESKTOP_COORD_PT}].`,
      'invalid_crop_rect',
    );
  }
  if (
    typeof width !== 'number' ||
    !Number.isFinite(width) ||
    width < MIN_DESKTOP_CROP_DIM_PT ||
    width > MAX_DESKTOP_CROP_DIM_PT ||
    typeof height !== 'number' ||
    !Number.isFinite(height) ||
    height < MIN_DESKTOP_CROP_DIM_PT ||
    height > MAX_DESKTOP_CROP_DIM_PT
  ) {
    throw new DesktopControlError(
      400,
      `cropRect width and height must be finite numbers in [${MIN_DESKTOP_CROP_DIM_PT}, ${MAX_DESKTOP_CROP_DIM_PT}].`,
      'invalid_crop_rect',
    );
  }
  return { x, y, width, height };
}

/**
 * Validates an optional macOS `CGDirectDisplayID` (`displayId`) for Desktop-posture captures.
 */
export function validateDesktopDisplayId(raw: unknown): number {
  if (typeof raw !== 'number' || !Number.isInteger(raw) || raw < 1 || raw > MAX_DESKTOP_DISPLAY_ID) {
    throw new DesktopControlError(
      400,
      `displayId must be a positive integer (1..${MAX_DESKTOP_DISPLAY_ID}).`,
      'invalid_display_id',
    );
  }
  return raw;
}

export class DesktopSafetyGate {
  /**
   * Computes effective posture under `Permission Mode × Posture`:
   * - `'desktop'` posture requires explicit host opt-in `allowDesktopMode === true` (fail closed).
   * - `permissionMode === 'plan'` ALWAYS caps posture at `'guide'` (even for `'desktop'` grants).
   */
  resolveEffectivePosture(
    permissionMode: PermissionMode,
    grantPosture: DesktopPosture,
    opts?: { allowDesktopMode?: boolean },
  ): DesktopPosture {
    if (grantPosture === 'desktop' && opts?.allowDesktopMode !== true) {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is disabled. Enable Allow Desktop Mode in Superspace Settings first.',
        'desktop_mode_disabled',
      );
    }
    if (permissionMode === 'plan') {
      return 'guide';
    }
    return grantPosture;
  }

  validateAndGateActions(
    opts: ValidateAndClassifyDesktopActionsOptions,
  ): ValidatedDesktopActionsResult {
    const effectivePosture = this.resolveEffectivePosture(opts.permissionMode, opts.grantPosture, {
      allowDesktopMode: opts.allowDesktopMode,
    });

    if (!Array.isArray(opts.actions) || opts.actions.length === 0) {
      throw new DesktopControlError(400, `Provide between 1 and ${MAX_DESKTOP_ACTIONS_PER_CALL} desktop actions.`);
    }
    if (opts.actions.length > MAX_DESKTOP_ACTIONS_PER_CALL) {
      throw new DesktopControlError(
        400,
        `Too many desktop actions: maximum ${MAX_DESKTOP_ACTIONS_PER_CALL} actions per desktop_act call.`,
      );
    }

    const validated: DesktopActionSpec[] = [];
    const confirmReasons = new Map<number, string>();

    for (let i = 0; i < opts.actions.length; i++) {
      const raw = opts.actions[i];
      if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
        throw new DesktopControlError(400, `Action #${i + 1} must be an object.`);
      }
      const obj = raw as Record<string, unknown>;
      const summary = validateActionSummary(obj.summary, i);
      const kind = typeof obj.type === 'string' ? obj.type.trim() : '';

      if (/paste|clipboard|pbcopy|pbpaste/i.test(kind)) {
        throw new DesktopControlError(400, 'Pasteboard and clipboard actions are strictly forbidden.');
      }

      // Raw HID Desktop actions require effective posture === 'desktop' (reject under 'guide' or 'app').
      if (isDesktopRawActionType(kind) && effectivePosture !== 'desktop') {
        if (opts.permissionMode === 'plan' && opts.grantPosture === 'desktop') {
          throw new DesktopControlError(
            403,
            `Action #${i + 1} ("${kind}") rejected: Plan permission mode caps desktop posture at "guide" (desktop posture is required for raw HID actions).`,
            'desktop_posture_required',
          );
        }
        throw new DesktopControlError(
          403,
          `Action #${i + 1} ("${kind}") rejected: desktop posture is required for raw HID actions (effective posture is "${effectivePosture}").`,
          'desktop_posture_required',
        );
      }

      if (effectivePosture === 'guide' && !isGuideActionType(kind)) {
        if (opts.permissionMode === 'plan' && opts.grantPosture !== 'guide') {
          throw new DesktopControlError(
            403,
            `Action #${i + 1} ("${kind}") rejected: Plan permission mode caps desktop posture at "guide" (only "callout" and "wait" are allowed).`,
            'plan_caps_guide',
          );
        }
        throw new DesktopControlError(
          403,
          `Action #${i + 1} ("${kind}") rejected: grant posture "guide" only permits "callout" and "wait" actions.`,
          'guide_only',
        );
      }

      let spec: DesktopActionSpec;
      switch (kind) {
        case 'callout': {
          const calloutKind = typeof obj.kind === 'string' ? obj.kind.trim() : '';
          if (!(DESKTOP_CALLOUT_KINDS as readonly string[]).includes(calloutKind)) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: callout kind must be one of ${DESKTOP_CALLOUT_KINDS.join(', ')}.`,
            );
          }
          const x = validateFiniteNumber(obj.x, 'x', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const y = validateFiniteNumber(obj.y, 'y', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const w = obj.w !== undefined ? validateFiniteNumber(obj.w, 'w', i, { min: 1 }) : undefined;
          const h = obj.h !== undefined ? validateFiniteNumber(obj.h, 'h', i, { min: 1 }) : undefined;
          let label: string | undefined;
          if (obj.label !== undefined) {
            if (typeof obj.label !== 'string') {
              throw new DesktopControlError(400, `Action #${i + 1}: callout label must be a string.`);
            }
            const cleanLabel = stripControlChars(obj.label);
            if (cleanLabel.length > MAX_DESKTOP_CALLOUT_LABEL_CHARS) {
              throw new DesktopControlError(
                400,
                `Action #${i + 1}: callout label exceeds ${MAX_DESKTOP_CALLOUT_LABEL_CHARS} characters.`,
              );
            }
            if (cleanLabel) label = cleanLabel;
          }
          spec = {
            type: 'callout',
            kind: calloutKind as DesktopCalloutKind,
            x,
            y,
            ...(w !== undefined ? { w } : {}),
            ...(h !== undefined ? { h } : {}),
            ...(label !== undefined ? { label } : {}),
            summary,
          };
          break;
        }
        case 'wait': {
          const ms = validateFiniteNumber(obj.ms, 'ms', i, { integer: true, min: 1, max: MAX_DESKTOP_WAIT_MS });
          spec = { type: 'wait', ms, summary };
          break;
        }
        case 'el_press': {
          const ref = validateFiniteNumber(obj.ref, 'ref', i, { integer: true, min: 1 });
          spec = { type: 'el_press', ref, summary };
          break;
        }
        case 'el_type': {
          const ref = validateFiniteNumber(obj.ref, 'ref', i, { integer: true, min: 1 });
          if (typeof obj.text !== 'string' || obj.text.length === 0) {
            throw new DesktopControlError(400, `Action #${i + 1}: el_type requires a non-empty text string.`);
          }
          if (obj.text.length > MAX_DESKTOP_TYPE_CHARS) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: el_type text exceeds ${MAX_DESKTOP_TYPE_CHARS} characters.`,
            );
          }
          spec = { type: 'el_type', ref, text: obj.text, summary };
          break;
        }
        case 'el_focus': {
          const ref = validateFiniteNumber(obj.ref, 'ref', i, { integer: true, min: 1 });
          spec = { type: 'el_focus', ref, summary };
          break;
        }
        case 'scroll': {
          const dx = validateFiniteNumber(obj.dx, 'dx', i, {
            min: -MAX_DESKTOP_SCROLL_DELTA,
            max: MAX_DESKTOP_SCROLL_DELTA,
          });
          const dy = validateFiniteNumber(obj.dy, 'dy', i, {
            min: -MAX_DESKTOP_SCROLL_DELTA,
            max: MAX_DESKTOP_SCROLL_DELTA,
          });
          const x = obj.x !== undefined ? validateFiniteNumber(obj.x, 'x', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT }) : undefined;
          const y = obj.y !== undefined ? validateFiniteNumber(obj.y, 'y', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT }) : undefined;
          spec = {
            type: 'scroll',
            dx,
            dy,
            ...(x !== undefined ? { x } : {}),
            ...(y !== undefined ? { y } : {}),
            summary,
          };
          break;
        }
        case 'wait_for_change': {
          const timeoutMs =
            obj.timeoutMs !== undefined
              ? validateFiniteNumber(obj.timeoutMs, 'timeoutMs', i, { integer: true, min: 100, max: MAX_DESKTOP_WAIT_MS })
              : undefined;
          spec = {
            type: 'wait_for_change',
            ...(timeoutMs !== undefined ? { timeoutMs } : {}),
            summary,
          };
          break;
        }
        case 'assert_text': {
          const ref =
            obj.ref !== undefined
              ? validateFiniteNumber(obj.ref, 'ref', i, { integer: true, min: 1 })
              : undefined;
          if (typeof obj.contains !== 'string' || !obj.contains.trim()) {
            throw new DesktopControlError(400, `Action #${i + 1}: assert_text requires a non-empty contains string.`);
          }
          if (obj.contains.length > MAX_DESKTOP_ASSERT_TEXT_CHARS) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: assert_text contains exceeds ${MAX_DESKTOP_ASSERT_TEXT_CHARS} characters.`,
            );
          }
          spec = {
            type: 'assert_text',
            ...(ref !== undefined ? { ref } : {}),
            contains: obj.contains,
            summary,
          };
          break;
        }
        case 'scripting': {
          if (
            obj.script !== undefined ||
            obj.code !== undefined ||
            obj.source !== undefined ||
            obj.appleScript !== undefined ||
            obj.jxa !== undefined
          ) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: arbitrary scripting code is forbidden; use only allowlisted scripting ops (${DESKTOP_SCRIPTING_OPS.join(', ')}).`,
              'unsupported_scripting_op',
            );
          }
          const op = typeof obj.op === 'string' ? obj.op.trim() : '';
          if (!(DESKTOP_SCRIPTING_OPS as readonly string[]).includes(op)) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: scripting op must be one of ${DESKTOP_SCRIPTING_OPS.join(', ')}.`,
              'unsupported_scripting_op',
            );
          }
          const typedOp = op as DesktopScriptingOp;
          const requiredBundle = DESKTOP_SCRIPTING_BUNDLE_MAP[typedOp];
          const actualBundle =
            typeof opts.grantBundleId === 'string' ? stripControlChars(opts.grantBundleId).toLowerCase() : '';
          if (!actualBundle || actualBundle !== requiredBundle.toLowerCase()) {
            throw new DesktopControlError(
              403,
              `Action #${i + 1}: scripting op "${typedOp}" requires an active grant for bundle "${requiredBundle}".`,
              'scripting_bundle_mismatch',
            );
          }
          spec = {
            type: 'scripting',
            op: typedOp,
            summary,
          };
          break;
        }
        case 'request_focus_escalation': {
          const escAction = typeof obj.action === 'string' ? obj.action.trim() : '';
          if (escAction !== 'click' && escAction !== 'type') {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: request_focus_escalation action must be "click" or "type".`,
            );
          }
          const ref =
            obj.ref !== undefined
              ? validateFiniteNumber(obj.ref, 'ref', i, { integer: true, min: 1 })
              : undefined;
          let x: number | undefined;
          let y: number | undefined;
          if (obj.x !== undefined || obj.y !== undefined) {
            x = validateFiniteNumber(obj.x, 'x', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
            y = validateFiniteNumber(obj.y, 'y', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          }
          if (ref === undefined && (x === undefined || y === undefined)) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: request_focus_escalation requires either a valid ref or finite x and y coordinates.`,
            );
          }
          let text: string | undefined;
          if (escAction === 'type') {
            if (typeof obj.text !== 'string' || obj.text.length === 0) {
              throw new DesktopControlError(
                400,
                `Action #${i + 1}: request_focus_escalation with action "type" requires a non-empty text string.`,
              );
            }
            if (obj.text.length > MAX_DESKTOP_TYPE_CHARS) {
              throw new DesktopControlError(
                400,
                `Action #${i + 1}: request_focus_escalation text exceeds ${MAX_DESKTOP_TYPE_CHARS} characters.`,
              );
            }
            text = obj.text;
          } else if (obj.text !== undefined) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: request_focus_escalation text is only permitted when action is "type".`,
            );
          }
          spec = {
            type: 'request_focus_escalation',
            action: escAction,
            ...(ref !== undefined ? { ref } : {}),
            ...(x !== undefined ? { x } : {}),
            ...(y !== undefined ? { y } : {}),
            ...(text !== undefined ? { text } : {}),
            summary,
          };
          break;
        }
        case 'move': {
          const x = validateFiniteNumber(obj.x, 'x', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const y = validateFiniteNumber(obj.y, 'y', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const paced = validateOptionalBoolean(obj.paced, 'paced', i);
          spec = {
            type: 'move',
            x,
            y,
            ...(paced !== undefined ? { paced } : {}),
            summary,
          };
          break;
        }
        case 'click': {
          const x = validateFiniteNumber(obj.x, 'x', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const y = validateFiniteNumber(obj.y, 'y', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const button = validateOptionalMouseButton(obj.button, i);
          const modifiers = validateOptionalModifiers(obj.modifiers, i);
          const paced = validateOptionalBoolean(obj.paced, 'paced', i);
          spec = {
            type: 'click',
            x,
            y,
            ...(button !== undefined ? { button } : {}),
            ...(modifiers !== undefined ? { modifiers } : {}),
            ...(paced !== undefined ? { paced } : {}),
            summary,
          };
          break;
        }
        case 'double': {
          const x = validateFiniteNumber(obj.x, 'x', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const y = validateFiniteNumber(obj.y, 'y', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const modifiers = validateOptionalModifiers(obj.modifiers, i);
          const paced = validateOptionalBoolean(obj.paced, 'paced', i);
          spec = {
            type: 'double',
            x,
            y,
            ...(modifiers !== undefined ? { modifiers } : {}),
            ...(paced !== undefined ? { paced } : {}),
            summary,
          };
          break;
        }
        case 'drag': {
          const fromX = validateFiniteNumber(obj.fromX, 'fromX', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const fromY = validateFiniteNumber(obj.fromY, 'fromY', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const toX = validateFiniteNumber(obj.toX, 'toX', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const toY = validateFiniteNumber(obj.toY, 'toY', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          const durationMs =
            obj.durationMs !== undefined
              ? validateFiniteNumber(obj.durationMs, 'durationMs', i, {
                  integer: true,
                  min: MIN_DESKTOP_DRAG_DURATION_MS,
                  max: MAX_DESKTOP_DRAG_DURATION_MS,
                })
              : undefined;
          spec = {
            type: 'drag',
            fromX,
            fromY,
            toX,
            toY,
            ...(durationMs !== undefined ? { durationMs } : {}),
            summary,
          };
          break;
        }
        case 'type': {
          if (typeof obj.text !== 'string' || obj.text.length === 0) {
            throw new DesktopControlError(400, `Action #${i + 1}: type requires a non-empty text string.`);
          }
          if (obj.text.length > MAX_DESKTOP_TYPE_CHARS) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: type text exceeds ${MAX_DESKTOP_TYPE_CHARS} characters.`,
            );
          }
          const paced = validateOptionalBoolean(obj.paced, 'paced', i);
          spec = {
            type: 'type',
            text: obj.text,
            ...(paced !== undefined ? { paced } : {}),
            summary,
          };
          break;
        }
        case 'press': {
          const key = validateAllowedKey(obj.key, i);
          const modifiers = validateOptionalModifiers(obj.modifiers, i);
          spec = {
            type: 'press',
            key,
            ...(modifiers !== undefined ? { modifiers } : {}),
            summary,
          };
          break;
        }
        case 'hold': {
          const key = obj.key !== undefined ? validateAllowedKey(obj.key, i) : undefined;
          const button = validateOptionalMouseButton(obj.button, i);
          let x: number | undefined;
          let y: number | undefined;
          if (obj.x !== undefined || obj.y !== undefined) {
            x = validateFiniteNumber(obj.x, 'x', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
            y = validateFiniteNumber(obj.y, 'y', i, { min: MIN_DESKTOP_COORD_PT, max: MAX_DESKTOP_COORD_PT });
          }
          if (key === undefined && button === undefined) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: hold requires at least one of key or button.`,
            );
          }
          spec = {
            type: 'hold',
            ...(key !== undefined ? { key } : {}),
            ...(button !== undefined ? { button } : {}),
            ...(x !== undefined ? { x } : {}),
            ...(y !== undefined ? { y } : {}),
            summary,
          };
          break;
        }
        case 'release': {
          const key = obj.key !== undefined ? validateAllowedKey(obj.key, i) : undefined;
          const button = validateOptionalMouseButton(obj.button, i);
          const releaseAll = validateOptionalBoolean(obj.releaseAll, 'releaseAll', i);
          if (key === undefined && button === undefined && releaseAll !== true) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: release requires key, button, or releaseAll: true.`,
            );
          }
          spec = {
            type: 'release',
            ...(key !== undefined ? { key } : {}),
            ...(button !== undefined ? { button } : {}),
            ...(releaseAll !== undefined ? { releaseAll } : {}),
            summary,
          };
          break;
        }
        case 'confirm': {
          if (typeof obj.prompt !== 'string') {
            throw new DesktopControlError(400, `Action #${i + 1}: confirm requires a non-empty prompt string.`);
          }
          const prompt = stripControlChars(obj.prompt);
          if (!prompt) {
            throw new DesktopControlError(400, `Action #${i + 1}: confirm prompt cannot be empty.`);
          }
          if (prompt.length > MAX_DESKTOP_CONFIRM_PROMPT_CHARS) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: confirm prompt exceeds ${MAX_DESKTOP_CONFIRM_PROMPT_CHARS} characters.`,
            );
          }
          spec = {
            type: 'confirm',
            prompt,
            summary,
          };
          break;
        }
        default:
          throw new DesktopControlError(
            400,
            `Action #${i + 1}: unsupported desktop action type "${kind}".`,
          );
      }

      // Always-Confirm & Hard-Deny checks apply across EVERY permission mode — including 'super'!
      const elRef =
        spec.type === 'el_press' ||
        spec.type === 'el_type' ||
        spec.type === 'el_focus' ||
        (spec.type === 'request_focus_escalation' && spec.ref !== undefined)
          ? spec.ref
          : undefined;
      const elCtx = elRef !== undefined ? opts.resolveElement?.(elRef) : undefined;
      const verdict = classifyAlwaysConfirmAction(spec, elCtx);
      if (verdict.decision === 'deny') {
        throw new DesktopControlError(
          403,
          verdict.reason ?? `Action #${i + 1} is hard-denied by desktop safety policy.`,
          'hard_deny',
        );
      }
      if (verdict.decision === 'confirm') {
        const confirmReason =
          verdict.reason ??
          `Action #${i + 1} requires explicit user confirmation; ask the user directly rather than executing it silently.`;
        if (opts.allowConfirmGate === true) {
          confirmReasons.set(i, confirmReason);
        } else {
          throw new DesktopControlError(403, confirmReason, 'always_confirm');
        }
      }

      // Focus escalation contract: Ask (default / acceptEdits) requires explicit allowFocusEscalation on the grant;
      // Auto and Super permit benign focus escalation on an active 'app'/'desktop' grant (Always-Confirm / Hard-Deny already enforced above).
      if (
        spec.type === 'request_focus_escalation' &&
        opts.permissionMode !== 'auto' &&
        opts.permissionMode !== 'super' &&
        opts.allowFocusEscalation !== true
      ) {
        throw new DesktopControlError(
          403,
          'Focus escalation requires explicit approval on this grant (enable allowFocusEscalation or switch to Auto mode).',
          'needs_focus_escalation_approval',
        );
      }

      validated.push(spec);
    }

    return { effectivePosture, actions: validated, confirmReasons };
  }
}

const DEFAULT_SAFETY_GATE = new DesktopSafetyGate();

/**
 * Validates and classifies an ordered batch of Embodied Desktop actions (1–10 steps)
 * against Permission Mode × Posture, Desktop opt-in, Hard-Deny, and Always-Confirm rules.
 */
export function validateAndClassifyDesktopActions(
  opts: ValidateAndClassifyDesktopActionsOptions,
): ValidatedDesktopActionsResult {
  return DEFAULT_SAFETY_GATE.validateAndGateActions(opts);
}
