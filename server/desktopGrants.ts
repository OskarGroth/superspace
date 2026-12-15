// Host-enforced human-only grants, permanent non-interference denylist, and
// Permission Mode × Posture safety gate for Superspace Embodied Desktop (Phase 1).
//
// Security invariants:
// - Grants are strictly human-issued (`grantedBy: 'human'`), time-bounded, and fail-closed.
// - Agent tools may NEVER create, extend, or bypass desktop grants.
// - Permanently denied apps/services (Superspace, Claude Desktop, password managers,
//   Keychain, System Settings, Powerbox) are rejected unconditionally.
// - `permissionMode === 'plan'` ALWAYS caps posture at `'guide'`.
// - `permissionMode === 'super'` NEVER bypasses `Always-Confirm` or `Hard-Deny`.

import { randomUUID } from 'node:crypto';
import {
  DESKTOP_CALLOUT_KINDS,
  DESKTOP_SCRIPTING_OPS,
  type DesktopActionSpec,
  type DesktopCalloutKind,
  type DesktopGrantRecord,
  type DesktopPosture,
  type DesktopScriptingOp,
  type PermissionMode,
} from '../shared/types.ts';

export const DESKTOP_SCRIPTING_BUNDLE_MAP: Readonly<Record<DesktopScriptingOp, string>> = {
  finder_selection: 'com.apple.finder',
  safari_current_tab: 'com.apple.Safari',
  notes_list: 'com.apple.Notes',
  calendar_today: 'com.apple.iCal',
};

export const DEFAULT_DESKTOP_GRANT_TTL_MS = 15 * 60_000;
export const MIN_DESKTOP_GRANT_TTL_MS = 60_000;
export const MAX_DESKTOP_GRANT_TTL_MS = 60 * 60_000;

export const MAX_DESKTOP_ACTIONS_PER_CALL = 5;
export const MAX_DESKTOP_TYPE_CHARS = 500;
export const MAX_DESKTOP_ACTION_SUMMARY_CHARS = 120;
export const MAX_DESKTOP_CALLOUT_LABEL_CHARS = 120;
export const MAX_DESKTOP_WAIT_MS = 10_000;
export const MAX_DESKTOP_ASSERT_TEXT_CHARS = 240;
export const MAX_DESKTOP_SCROLL_DELTA = 5_000;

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
  appName: string;
  bundleId?: string;
  pid?: number;
  windowId?: number;
  allowFocusEscalation?: boolean;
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
 * `(sessionId, deviceId, posture, appName, pid/windowId)`.
 * CRITICAL SECURITY INVARIANT: Only authenticated human HTTP endpoints may create or
 * revoke grants (`grantedBy: 'human'`). Agent tools may NEVER create, extend, or bypass grants.
 */
export class DesktopGrantStore {
  private readonly grants = new Map<string, DesktopGrantRecord>();

  grant(input: DesktopGrantInput): DesktopGrantRecord {
    const sessionId = typeof input.sessionId === 'string' ? input.sessionId.trim() : '';
    if (!sessionId) {
      throw new DesktopControlError(400, 'Provide a valid sessionId for the desktop grant.');
    }

    const deviceId = typeof input.deviceId === 'string' ? input.deviceId.trim() : '';
    if (!DESKTOP_DEVICE_ID_RE.test(deviceId)) {
      throw new DesktopControlError(400, 'Provide a valid deviceId for the desktop grant.');
    }

    if (input.posture === 'desktop') {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is not enabled in Phase 1; grant "guide" or "app" posture for a specific app/window instead.',
        'desktop_posture_disabled',
      );
    }
    if (input.posture !== 'guide' && input.posture !== 'app') {
      throw new DesktopControlError(400, 'Desktop grant posture must be "guide" or "app".');
    }

    const appName = typeof input.appName === 'string' ? stripControlChars(input.appName).slice(0, 120) : '';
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
    if (pid === undefined && windowId === undefined) {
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
      grantedBy: 'human',
      createdAt: now,
      expiresAt: now + ttlMs,
    };
    this.grants.set(record.id, record);
    return { ...record };
  }

  list(sessionId?: string, now = Date.now()): DesktopGrantRecord[] {
    const filter = typeof sessionId === 'string' ? sessionId.trim() : '';
    const out: DesktopGrantRecord[] = [];
    for (const g of this.grants.values()) {
      if (g.revokedAt !== undefined) continue;
      if (now >= g.expiresAt) continue;
      if (filter && g.sessionId !== filter) continue;
      out.push({ ...g });
    }
    out.sort((a, b) => b.createdAt - a.createdAt);
    return out;
  }

  getById(grantId: string, now = Date.now()): DesktopGrantRecord | undefined {
    const cleanId = typeof grantId === 'string' ? grantId.trim() : '';
    if (!cleanId) return undefined;
    const g = this.grants.get(cleanId);
    if (!g || g.revokedAt !== undefined || now >= g.expiresAt) return undefined;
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

  revoke(grantId: string, now = Date.now()): boolean {
    const cleanId = typeof grantId === 'string' ? grantId.trim() : '';
    if (!cleanId) return false;
    const g = this.grants.get(cleanId);
    if (!g || g.revokedAt !== undefined) return false;
    g.revokedAt = now;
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
    return count;
  }

  /**
   * Fail-closed per-step revalidation of a specific grant ID bound to `sessionId`.
   * Blocks TOCTOU races after mid-call revocation, expiry, or cross-session theft.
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
    if (!g || g.revokedAt !== undefined || now >= g.expiresAt || g.sessionId !== cleanSession) {
      throw new DesktopControlError(
        403,
        'Desktop grant is missing, expired, revoked, or belongs to a different session. Ask the user to grant access in Superspace.',
        'grant_invalid',
      );
    }
    if (g.posture === 'desktop') {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is not enabled in Phase 1.',
        'desktop_posture_disabled',
      );
    }
    const deniedReason = isDeniedDesktopTarget(g.bundleId, g.appName);
    if (deniedReason) {
      throw new DesktopControlError(403, deniedReason, 'denied_target');
    }
    return { ...g };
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
  /\b(?:password|passcode|passphrase|keychain|1password|bitwarden|seed\s*phrase|recovery\s*phrase|private\s*key|one[- ]time\s*code|2fa\s*code|otp\s*code|sudo\s+password|admin\s+password|system\s+settings|system\s+preferences|grant\s+accessibility|allow\s+screen\s+recording|allow\s+input\s+monitoring|tcc\s+permission)\b/i;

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
  const combinedTarget = `${summary} ${elName}`.trim();
  if (HARD_DENY_TEXT_RE.test(combinedTarget)) {
    return {
      decision: 'deny',
      reason: 'Hard-denied: action targets credentials, passwords, or macOS security/privacy settings.',
    };
  }

  // Always-Confirm for mutating input actions (el_press, el_type, el_focus, request_focus_escalation).
  if (
    action.type === 'el_press' ||
    action.type === 'el_type' ||
    action.type === 'el_focus' ||
    action.type === 'request_focus_escalation'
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

function isGuideActionType(kind: string): boolean {
  return kind === 'callout' || kind === 'wait';
}

export class DesktopSafetyGate {
  /**
   * Computes effective posture under `Permission Mode × Posture`:
   * - `'desktop'` posture is rejected in Phase 1.
   * - `permissionMode === 'plan'` ALWAYS caps posture at `'guide'`.
   */
  resolveEffectivePosture(permissionMode: PermissionMode, grantPosture: DesktopPosture): 'guide' | 'app' {
    if (grantPosture === 'desktop') {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is not enabled in Phase 1.',
        'desktop_posture_disabled',
      );
    }
    if (permissionMode === 'plan') {
      return 'guide';
    }
    return grantPosture;
  }

  validateAndGateActions(opts: {
    actions: unknown;
    permissionMode: PermissionMode;
    grantPosture: DesktopPosture;
    grantBundleId?: string;
    allowFocusEscalation?: boolean;
    resolveElement?: (ref: number) => DesktopElementContext | undefined;
  }): { effectivePosture: 'guide' | 'app'; actions: DesktopActionSpec[] } {
    const effectivePosture = this.resolveEffectivePosture(opts.permissionMode, opts.grantPosture);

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

      if (effectivePosture === 'guide' && !isGuideActionType(kind)) {
        if (opts.permissionMode === 'plan' && opts.grantPosture === 'app') {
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
          const x = validateFiniteNumber(obj.x, 'x', i, { min: 0 });
          const y = validateFiniteNumber(obj.y, 'y', i, { min: 0 });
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
          const x = obj.x !== undefined ? validateFiniteNumber(obj.x, 'x', i, { min: 0 }) : undefined;
          const y = obj.y !== undefined ? validateFiniteNumber(obj.y, 'y', i, { min: 0 }) : undefined;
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
            x = validateFiniteNumber(obj.x, 'x', i, { min: 0 });
            y = validateFiniteNumber(obj.y, 'y', i, { min: 0 });
          }
          if (ref === undefined && (x === undefined || y === undefined)) {
            throw new DesktopControlError(
              400,
              `Action #${i + 1}: request_focus_escalation requires either a valid ref or finite non-negative x and y coordinates.`,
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
        throw new DesktopControlError(
          403,
          verdict.reason ??
            `Action #${i + 1} requires explicit user confirmation; ask the user directly rather than executing it silently.`,
          'always_confirm',
        );
      }

      // Focus escalation contract: Ask (default / acceptEdits) requires explicit allowFocusEscalation on the grant;
      // Auto and Super permit benign focus escalation on an active 'app' grant (Always-Confirm / Hard-Deny already enforced above).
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

    return { effectivePosture, actions: validated };
  }
}
