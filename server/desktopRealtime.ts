// Optional, provider-agnostic, strictly opt-in Live Realtime Lane adapter & router
// for Superspace Embodied Desktop (Phase 4).
//
// Security & BYOS invariants:
// - Strictly opt-in (`enabled` defaults to `false`). Never auto-connects on construction and
//   requires ZERO mandatory API keys.
// - Routes every realtime tool call (`desktop_targets`, `desktop_observe`, `desktop_point`,
//   `desktop_act`) exclusively through `DesktopAgentController`, inheriting 100% of
//   `DesktopGrantStore`, `DesktopSafetyGate`, `PhysicalPointerLease`, `Always-Confirm`,
//   `Hard-Deny`, `Plan` cap, and `allowDesktopMode` fail-closed invariants.
// - Zero bypass possible: cannot create/extend grants, cannot change host settings, and
//   refuses any non-allowlisted tool name.

import { PERMISSION_MODES, type PermissionMode } from '../shared/types.ts';
import {
  TOOL_SPECS,
  stripToolAnswerImagesForStorage,
  type ToolAnswer,
  type ToolSpec,
} from './agentTools.ts';
import type { DesktopAgentController } from './desktopBridge.ts';
import { DesktopControlError } from './desktopGrants.ts';

export type DesktopRealtimeProvider = 'gemini-live' | 'openai-realtime' | 'custom';

export interface DesktopRealtimeSessionContext {
  enabled: boolean;
  sessionId: string;
  permissionMode: PermissionMode;
  provider?: DesktopRealtimeProvider;
}

export interface DesktopRealtimeToolCallEnvelope {
  callId: string;
  name: string;
  arguments: Record<string, unknown>;
}

export interface DesktopRealtimeToolResponseEnvelope {
  callId: string;
  name: string;
  ok: boolean;
  code?: string;
  status?: number;
  result: ToolAnswer;
}

export interface DesktopRealtimeRouterOptions {
  controller: DesktopAgentController;
  /** Optional live permission mode resolver; when present, caps `ctx.permissionMode` fail-closed. */
  resolvePermissionMode?: (sessionId: string) => PermissionMode | undefined;
}

// Strictly excludes `desktop_request_grant` so the live realtime lane can never request or bypass human approval.
const REALTIME_DESKTOP_TOOLS = ['desktop_targets', 'desktop_observe', 'desktop_act', 'desktop_point'] as const;
type RealtimeDesktopToolName = (typeof REALTIME_DESKTOP_TOOLS)[number];
const ALLOWED_REALTIME_TOOLS = new Set<string>(REALTIME_DESKTOP_TOOLS);

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

/**
 * Normalizes a Gemini Live `toolCall.functionCalls[i]` item into a provider-agnostic
 * `DesktopRealtimeToolCallEnvelope`.
 */
export function normalizeGeminiLiveToolCall(raw: unknown): DesktopRealtimeToolCallEnvelope {
  if (!isPlainObject(raw)) {
    throw new DesktopControlError(400, 'Gemini Live tool call must be an object.', 'invalid_realtime_envelope');
  }
  const callId = typeof raw.id === 'string' && raw.id.trim() ? raw.id.trim().slice(0, 128) : '';
  const name = typeof raw.name === 'string' && raw.name.trim() ? raw.name.trim() : '';
  const args = isPlainObject(raw.args) ? raw.args : {};
  if (!callId || !name) {
    throw new DesktopControlError(
      400,
      'Gemini Live tool call requires non-empty id and name.',
      'invalid_realtime_envelope',
    );
  }
  return { callId, name, arguments: args };
}

/**
 * Normalizes an OpenAI Realtime `response.function_call_arguments.done` item into a
 * provider-agnostic `DesktopRealtimeToolCallEnvelope`.
 */
export function normalizeOpenAIRealtimeToolCall(raw: unknown): DesktopRealtimeToolCallEnvelope {
  if (!isPlainObject(raw)) {
    throw new DesktopControlError(400, 'OpenAI Realtime tool call must be an object.', 'invalid_realtime_envelope');
  }
  const callId = typeof raw.call_id === 'string' && raw.call_id.trim() ? raw.call_id.trim().slice(0, 128) : '';
  const name = typeof raw.name === 'string' && raw.name.trim() ? raw.name.trim() : '';
  let args: Record<string, unknown> = {};
  if (typeof raw.arguments === 'string' && raw.arguments.trim()) {
    try {
      const parsed: unknown = JSON.parse(raw.arguments);
      if (!isPlainObject(parsed)) {
        throw new DesktopControlError(
          400,
          'OpenAI Realtime tool call arguments must decode to a JSON object.',
          'invalid_realtime_envelope',
        );
      }
      args = parsed;
    } catch (err) {
      if (err instanceof DesktopControlError) throw err;
      throw new DesktopControlError(
        400,
        'OpenAI Realtime tool call arguments contained invalid JSON.',
        'invalid_realtime_envelope',
      );
    }
  } else if (isPlainObject(raw.arguments)) {
    args = raw.arguments;
  }
  if (!callId || !name) {
    throw new DesktopControlError(
      400,
      'OpenAI Realtime tool call requires non-empty call_id and name.',
      'invalid_realtime_envelope',
    );
  }
  return { callId, name, arguments: args };
}

/**
 * Routes structured realtime tool calls (`desktop_targets`, `desktop_observe`, `desktop_point`,
 * `desktop_act`) exclusively through `DesktopAgentController`, strictly enforcing opt-in status
 * and every `DesktopSafetyGate` / `DesktopGrantStore` / `PhysicalPointerLease` invariant.
 */
export class DesktopRealtimeRouter {
  private readonly controller: DesktopAgentController;
  private readonly resolvePermissionMode?: (sessionId: string) => PermissionMode | undefined;

  constructor(opts: DesktopRealtimeRouterOptions) {
    this.controller = opts.controller;
    this.resolvePermissionMode = opts.resolvePermissionMode;
  }

  /** Returns the 4 Embodied Desktop `ToolSpec` declarations for opt-in realtime sessions. */
  getToolDeclarations(): ToolSpec[] {
    return TOOL_SPECS.filter((t) => ALLOWED_REALTIME_TOOLS.has(t.name));
  }

  async routeToolCall(
    ctx: DesktopRealtimeSessionContext,
    envelope: DesktopRealtimeToolCallEnvelope,
    opts?: { isCancelled?: () => boolean; stripImages?: boolean },
  ): Promise<DesktopRealtimeToolResponseEnvelope> {
    const callId = typeof envelope?.callId === 'string' ? envelope.callId.trim() : '';
    const name = typeof envelope?.name === 'string' ? envelope.name.trim() : '';

    if (ctx.enabled !== true) {
      const msg = 'Live Realtime desktop lane is disabled (strictly opt-in).';
      return {
        callId,
        name,
        ok: false,
        status: 403,
        code: 'realtime_disabled',
        result: { text: msg, error: true },
      };
    }

    const sessionId = typeof ctx.sessionId === 'string' ? ctx.sessionId.trim() : '';
    if (!sessionId) {
      return {
        callId,
        name,
        ok: false,
        status: 400,
        code: 'invalid_session',
        result: { text: 'Realtime context requires a valid sessionId.', error: true },
      };
    }

    const resolvedMode = this.resolvePermissionMode?.(sessionId);
    const permissionMode: PermissionMode =
      resolvedMode && (PERMISSION_MODES as readonly string[]).includes(resolvedMode)
        ? resolvedMode
        : (PERMISSION_MODES as readonly string[]).includes(ctx.permissionMode)
          ? ctx.permissionMode
          : 'plan';

    if (!ALLOWED_REALTIME_TOOLS.has(name)) {
      return {
        callId,
        name,
        ok: false,
        status: 403,
        code: 'tool_not_allowed',
        result: {
          text: `Realtime desktop router refused unsupported or privileged tool "${name}".`,
          error: true,
        },
      };
    }

    const args = isPlainObject(envelope.arguments) ? envelope.arguments : {};
    const toolName = name as RealtimeDesktopToolName;

    try {
      let answer: ToolAnswer;
      switch (toolName) {
        case 'desktop_targets': {
          const deviceId =
            typeof args.deviceId === 'string' && args.deviceId.trim() ? args.deviceId.trim() : undefined;
          const result = await this.controller.targets(sessionId, deviceId ? { deviceId } : undefined);
          answer = { text: JSON.stringify(result, null, 2) };
          break;
        }
        case 'desktop_observe': {
          const grantId = typeof args.grantId === 'string' ? args.grantId.trim() : '';
          if (!grantId) {
            throw new DesktopControlError(400, 'Provide a valid human-issued desktop grantId.', 'grant_missing');
          }
          answer = await this.controller.observe(sessionId, {
            grantId,
            includeScreenshot: typeof args.includeScreenshot === 'boolean' ? args.includeScreenshot : undefined,
            includeElements: typeof args.includeElements === 'boolean' ? args.includeElements : undefined,
            isCancelled: opts?.isCancelled,
          });
          break;
        }
        case 'desktop_point': {
          const grantId = typeof args.grantId === 'string' ? args.grantId.trim() : '';
          if (!grantId) {
            throw new DesktopControlError(400, 'Provide a valid human-issued desktop grantId.', 'grant_missing');
          }
          const instruction = typeof args.instruction === 'string' ? args.instruction : '';
          const frameId = typeof args.frameId === 'string' && args.frameId.trim() ? args.frameId.trim() : undefined;
          answer = await this.controller.point(sessionId, {
            grantId,
            instruction,
            frameId,
            isCancelled: opts?.isCancelled,
          });
          break;
        }
        case 'desktop_act': {
          const grantId = typeof args.grantId === 'string' ? args.grantId.trim() : '';
          if (!grantId) {
            throw new DesktopControlError(400, 'Provide a valid human-issued desktop grantId.', 'grant_missing');
          }
          const frameId = typeof args.frameId === 'string' && args.frameId.trim() ? args.frameId.trim() : undefined;
          answer = await this.controller.act(sessionId, permissionMode, {
            grantId,
            frameId,
            actions: args.actions,
            isCancelled: opts?.isCancelled,
          });
          break;
        }
      }

      const finalAnswer = opts?.stripImages ? stripToolAnswerImagesForStorage(answer) : answer;
      return {
        callId,
        name: toolName,
        ok: finalAnswer.error !== true,
        result: finalAnswer,
      };
    } catch (err) {
      const status = err instanceof DesktopControlError ? err.status : 500;
      const code = err instanceof DesktopControlError ? err.code : 'realtime_tool_error';
      const message = err instanceof Error ? err.message : String(err);
      return {
        callId,
        name: toolName,
        ok: false,
        status,
        ...(code ? { code } : {}),
        result: { text: message, error: true },
      };
    }
  }
}

export interface DesktopRealtimeTransport {
  connect(): Promise<void>;
  disconnect(): Promise<void>;
}

export interface DesktopRealtimeAdapterOptions {
  /** Strictly opt-in: defaults to `false`. Zero automatic connections, zero mandatory API keys. */
  enabled?: boolean;
  provider?: DesktopRealtimeProvider;
  sessionId: string;
  permissionMode: PermissionMode;
  router: DesktopRealtimeRouter;
  /** Optional pluggable transport (e.g. local/user-owned Gemini Live or OpenAI Realtime bridge). */
  transport?: DesktopRealtimeTransport;
}

/**
 * Provider-agnostic, strictly opt-in Live Realtime Lane adapter.
 * Never opens network connections on construction and requires zero API keys.
 */
export class DesktopRealtimeAdapter {
  readonly provider: DesktopRealtimeProvider;
  readonly sessionId: string;
  private enabled: boolean;
  private permissionMode: PermissionMode;
  private readonly router: DesktopRealtimeRouter;
  private readonly transport?: DesktopRealtimeTransport;
  private connected = false;

  constructor(opts: DesktopRealtimeAdapterOptions) {
    this.enabled = opts.enabled === true;
    this.provider = opts.provider ?? 'custom';
    this.sessionId = opts.sessionId;
    this.permissionMode = opts.permissionMode;
    this.router = opts.router;
    this.transport = opts.transport;
  }

  isEnabled(): boolean {
    return this.enabled;
  }

  isConnected(): boolean {
    return this.connected;
  }

  setEnabled(enabled: boolean): void {
    this.enabled = Boolean(enabled);
    if (!this.enabled && this.connected) {
      void this.disconnect();
    }
  }

  setPermissionMode(mode: PermissionMode): void {
    this.permissionMode = mode;
  }

  getToolDeclarations(): ToolSpec[] {
    return this.router.getToolDeclarations();
  }

  async connect(): Promise<void> {
    if (!this.enabled) {
      throw new DesktopControlError(
        403,
        'Live Realtime desktop lane is disabled by default; opt in explicitly before connecting.',
        'realtime_disabled',
      );
    }
    if (this.connected) return;
    if (this.transport) {
      await this.transport.connect();
    }
    this.connected = true;
  }

  async disconnect(): Promise<void> {
    if (!this.connected) return;
    this.connected = false;
    if (this.transport) {
      await this.transport.disconnect();
    }
  }

  async handleToolCall(
    envelope: DesktopRealtimeToolCallEnvelope,
    opts?: { isCancelled?: () => boolean; stripImages?: boolean },
  ): Promise<DesktopRealtimeToolResponseEnvelope> {
    if (!this.enabled) {
      return {
        callId: envelope.callId,
        name: envelope.name,
        ok: false,
        status: 403,
        code: 'realtime_disabled',
        result: { text: 'Live Realtime desktop lane is disabled (strictly opt-in).', error: true },
      };
    }
    if (!this.connected) {
      return {
        callId: envelope.callId,
        name: envelope.name,
        ok: false,
        status: 409,
        code: 'realtime_not_connected',
        result: { text: 'Live Realtime desktop adapter is not connected.', error: true },
      };
    }
    return this.router.routeToolCall(
      {
        enabled: this.enabled,
        provider: this.provider,
        sessionId: this.sessionId,
        permissionMode: this.permissionMode,
      },
      envelope,
      opts,
    );
  }
}

export function createDesktopRealtimeAdapter(opts: DesktopRealtimeAdapterOptions): DesktopRealtimeAdapter {
  return new DesktopRealtimeAdapter(opts);
}
