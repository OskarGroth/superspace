// Dedicated token-authenticated local Unix domain socket execution bridge and
// host-owned Embodied Desktop agent controller (Phase 1).
//
// Security & isolation invariants:
// - Strictly separate from `clientDevices.ts` presentation broadcast (zero SSE `client_action` coupling).
// - Listens on an owner-only `0700`-directory / `0600`-mode Unix domain socket (`<stateDir>/desktop-exec.sock`,
//   falling back to a short `0700` tmpdir hash path when > 96 bytes).
// - Uses a dedicated 32-byte random hex token (`<stateDir>/desktop-exec.token`, `0600`), verified via
//   `timingSafeEqual`, never exposed to agent sessions or HTTP endpoints.
// - Strict exact `deviceId` binding (ZERO cross-device fallback).
// - Atomic `0600` temp image file handoff: validates regular owner-only file & size cap, reads into
//   ephemeral memory, and ALWAYS unlinks the temp file in `finally`.

import { createHash, randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import {
  chmodSync,
  linkSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { createServer, type Server, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, isAbsolute, join } from 'node:path';
import {
  MAX_DESKTOP_COORD_PT,
  MIN_DESKTOP_COORD_PT,
  type DesktopActionSpec,
  type DesktopBridgeCapabilities,
  type DesktopConnectedClientInfo,
  type DesktopDeicticContext,
  type DesktopElementRef,
  type DesktopFrameFence,
  type DesktopGrantRecord,
  type DesktopPointResult,
  type DesktopPointSource,
  type DesktopPosture,
  type DesktopRect,
  type DesktopRemoteRpcEnvelope,
  type DesktopReversibility,
  type DesktopScriptingOp,
  type DesktopScriptingOutput,
  type DesktopScriptingPrimitive,
  type DesktopScriptingRecord,
  type DesktopStoryboardClassification,
  type DesktopStoryboardEntry,
  type DesktopStoryboardKind,
  type DesktopTargetInfo,
  type PendingRequest,
  type PermissionMode,
} from '../shared/types.ts';
import { redactStructuredSecrets } from './acpState.ts';
import {
  MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS,
  sanitizeToolAnswerImages,
  type ToolAnswer,
  type ToolAnswerImage,
  type ToolAnswerImageMimeType,
} from './agentTools.ts';
import {
  DESKTOP_DEVICE_ID_RE,
  DesktopControlError,
  DesktopGrantStore,
  DesktopSafetyGate,
  isDeniedDesktopTarget,
  isDesktopRawActionType,
  minPermissionMode,
  validateDesktopCropRect,
  validateDesktopDisplayId,
} from './desktopGrants.ts';
import {
  DEFAULT_GROUNDING_TOLERANCE_PT,
  convertImageCoordsToPointSpace,
  queryLocalMlxPointer,
  sanitizePointInstruction,
  verifyGroundingWithinTolerance,
} from './desktopPointer.ts';
import { scrub } from './handoff.ts';
import type { HostDesktopReviewEvidence } from './review.ts';
import { redactLiveOutputText } from './streamState.ts';

const TOKEN_FORMAT_RE = /^[0-9a-f]{64}$/;
const MAX_SOCKET_PATH_BYTES = 96;
const MAX_BRIDGE_LINE_BYTES = 4 * 1024 * 1024;
const DEFAULT_HANDSHAKE_TIMEOUT_MS = 3_000;
const DEFAULT_RPC_TIMEOUT_MS = 10_000;
const DEFAULT_ACT_TIMEOUT_MS = 15_000;
const DEFAULT_REMOTE_IDLE_TIMEOUT_MS = 45_000;
const DEFAULT_REMOTE_POLL_TIMEOUT_MS = 20_000;
const MAX_REMOTE_POLL_TIMEOUT_MS = 25_000;
const MAX_REMOTE_QUEUE_ITEMS = 64;
export const DEFAULT_PEEK_MAX_BYTES = 262_144;
export const MAX_EPHEMERAL_APPROVAL_CROPS = 16;
export const EPHEMERAL_APPROVAL_CROP_TTL_MS = 5 * 60_000;
export const MAX_EPHEMERAL_CROP_BYTES = 262_144;
const MAX_DECODED_IMAGE_BYTES = Math.floor((MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS * 3) / 4);
const ALLOWED_IMAGE_MIMES = new Set<ToolAnswerImageMimeType>(['image/png', 'image/jpeg', 'image/webp']);
const SECURE_ROLE_RE = /AXSecureTextField|secure.*text/i;
const ELEMENT_CACHE_TTL_MS = 60_000;
const HOST_APPROVAL_PREFIX = 'host-approval-';
const APPROVAL_CROP_WIDTH_PT = 320;
const APPROVAL_CROP_HEIGHT_PT = 200;
const APPROVAL_CROP_TIMEOUT_MS = 2_500;

export function desktopExecTokenPath(stateDir: string): string {
  return join(stateDir, 'desktop-exec.token');
}

/**
 * Resolves the Unix domain socket path for the local desktop execution bridge.
 * Mirrors `runner.ts:socketPath` with a strict 96-byte cap so macOS `sun_path` never overflows.
 */
export function desktopExecSocketPath(stateDir: string): { path: string; isFallbackDir: boolean } {
  const direct = join(stateDir, 'desktop-exec.sock');
  if (Buffer.byteLength(direct) <= MAX_SOCKET_PATH_BYTES) {
    return { path: direct, isFallbackDir: false };
  }
  const hash = createHash('sha1').update(stateDir).digest('hex').slice(0, 12);
  const inTmpdir = join(tmpdir(), `ss-d-${hash}`, 'exec.sock');
  if (Buffer.byteLength(inTmpdir) <= MAX_SOCKET_PATH_BYTES) {
    return { path: inTmpdir, isFallbackDir: true };
  }
  return { path: join('/tmp', `ss-d-${hash}`, 'exec.sock'), isFallbackDir: true };
}

/** Creates or loads the dedicated 32-byte random hex token for `desktop-exec.sock` (`0600`). */
export function installDesktopExecToken(stateDir: string): string {
  mkdirSync(stateDir, { recursive: true, mode: 0o700 });
  const file = desktopExecTokenPath(stateDir);
  try {
    const existing = readFileSync(file, 'utf8').trim();
    if (TOKEN_FORMAT_RE.test(existing)) {
      chmodSync(file, 0o600);
      return existing;
    }
  } catch {
    // Not created yet.
  }

  const token = randomBytes(32).toString('hex');
  const tmp = `${file}.${process.pid}.${randomBytes(4).toString('hex')}`;
  writeFileSync(tmp, token + '\n', { mode: 0o600 });
  try {
    linkSync(tmp, file);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== 'EEXIST') throw err;
    const theirs = readFileSync(file, 'utf8').trim();
    if (TOKEN_FORMAT_RE.test(theirs)) {
      chmodSync(file, 0o600);
      return theirs;
    }
    renameSync(tmp, file);
    chmodSync(file, 0o600);
    return token;
  } finally {
    rmSync(tmp, { force: true });
  }
  chmodSync(file, 0o600);
  return token;
}

function tokenMatches(expected: string, given: unknown): boolean {
  if (typeof given !== 'string' || !TOKEN_FORMAT_RE.test(given)) return false;
  const a = Buffer.from(expected, 'utf8');
  const b = Buffer.from(given, 'utf8');
  return a.length === b.length && timingSafeEqual(a, b);
}

/**
 * Safely discards an owner-only `0600` regular ephemeral image file when a bridge response
 * fails validation so malformed acks never leave orphaned screenshots on disk.
 */
function discardEphemeralImageFile(rawPath: unknown): void {
  if (typeof rawPath !== 'string' || !rawPath || rawPath.includes('\0') || !isAbsolute(rawPath)) return;
  try {
    const st = lstatSync(rawPath);
    if (st.isSymbolicLink() || !st.isFile()) return;
    if ((st.mode & 0o077) !== 0) return;
    if (typeof process.getuid === 'function' && st.uid !== process.getuid()) return;
    rmSync(rawPath, { force: true });
  } catch {
    // Best-effort cleanup of orphaned ephemeral screenshot file.
  }
}

/**
 * Atomically reads an owner-only `0600` regular image file handed off by the local macOS client,
 * validates MIME & size bounds, and ALWAYS unlinks the file in `finally` so screenshots stay ephemeral.
 */
export function consumeEphemeralImageFile(
  imagePath: string,
  rawMimeType?: unknown,
  meta?: { frameId?: string; width?: number; height?: number },
): ToolAnswerImage {
  if (typeof imagePath !== 'string' || !imagePath || imagePath.includes('\0') || !isAbsolute(imagePath)) {
    throw new DesktopControlError(400, 'Invalid ephemeral desktop image path.');
  }

  const mimeType: ToolAnswerImageMimeType =
    typeof rawMimeType === 'string' && ALLOWED_IMAGE_MIMES.has(rawMimeType as ToolAnswerImageMimeType)
      ? (rawMimeType as ToolAnswerImageMimeType)
      : 'image/png';

  let st;
  try {
    st = lstatSync(imagePath);
  } catch {
    throw new DesktopControlError(502, 'Ephemeral desktop image file was not found.');
  }
  if (st.isSymbolicLink() || !st.isFile()) {
    throw new DesktopControlError(400, 'Ephemeral desktop image path must be a regular file.');
  }

  try {
    if ((st.mode & 0o077) !== 0) {
      throw new DesktopControlError(400, 'Ephemeral desktop image file must have owner-only 0600 permissions.');
    }
    if (typeof process.getuid === 'function' && st.uid !== process.getuid()) {
      throw new DesktopControlError(403, 'Ephemeral desktop image file is not owned by the current user.');
    }
    if (st.size <= 0 || st.size > MAX_DECODED_IMAGE_BYTES) {
      throw new DesktopControlError(
        413,
        `Ephemeral desktop image size (${st.size} bytes) is empty or exceeds ${MAX_DECODED_IMAGE_BYTES} bytes.`,
      );
    }

    const buf = readFileSync(imagePath);
    const b64 = buf.toString('base64');
    if (b64.length > MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS) {
      throw new DesktopControlError(413, 'Ephemeral desktop image exceeds base64 size cap.');
    }
    const sanitized = sanitizeToolAnswerImages([
      {
        mimeType,
        data: b64,
        ...(meta?.frameId !== undefined ? { frameId: meta.frameId } : {}),
        ...(meta?.width !== undefined ? { width: meta.width } : {}),
        ...(meta?.height !== undefined ? { height: meta.height } : {}),
      },
    ]);
    if (sanitized.length === 0) {
      throw new DesktopControlError(502, 'Ephemeral desktop image failed validation.');
    }
    return sanitized[0]!;
  } finally {
    try {
      rmSync(imagePath, { force: true });
    } catch {
      // Best-effort cleanup.
    }
  }
}

export type DesktopBridgeActionStep = DesktopActionSpec & {
  /** Host-only flag attached strictly AFTER explicit human Touch ID / Approval Card Allow. */
  approved?: boolean;
};

export type DesktopApprovalHandler = (
  req: Omit<PendingRequest, 'requestId' | 'revision' | 'ended'>,
  opts?: { timeoutMs?: number; requestId?: string },
) => Promise<{ behavior: 'allow' | 'deny'; by?: string; reason?: string }>;

export interface DesktopBridgeObserveParams {
  grantId: string;
  deviceId: string;
  posture: DesktopPosture;
  appName: string;
  bundleId?: string;
  pid?: number;
  windowId?: number;
  includeScreenshot?: boolean;
  includeElements?: boolean;
  cropRect?: DesktopRect;
  displayId?: number;
}

export interface DesktopBridgeObserveResult {
  fence: DesktopFrameFence;
  elements: DesktopElementRef[];
  image?: ToolAnswerImage;
  windowFrame?: DesktopRect;
  capturedWidth?: number;
  capturedHeight?: number;
  displayId?: number;
  observeStartMs?: number;
  frameCapturedMs?: number;
  axSnapshotMs?: number;
  omittedReason?: string;
  deicticContext?: DesktopDeicticContext;
  physicalYielded?: boolean;
  yieldCooldownMs?: number;
}

export interface DesktopBridgeActParams {
  grantId: string;
  deviceId: string;
  posture: DesktopPosture;
  appName: string;
  bundleId?: string;
  pid?: number;
  windowId?: number;
  frameId?: string;
  /** When false on intermediate steps of a multi-step batch, skips post-action capture so the batch's `frameId` stays valid. */
  includePostObserve?: boolean;
  /** Real 6-clock telemetry timestamps forwarded from the latest host observe + RPC dispatch. */
  observeStartMs?: number;
  frameCapturedMs?: number;
  axSnapshotMs?: number;
  rpcSentMs?: number;
  actions: DesktopBridgeActionStep[];
}

export interface DesktopConfirmationReceipt {
  confirmed: boolean;
  prompt: string;
  confirmedAtMs: number;
}

export interface DesktopBridgeActResult {
  ok?: boolean;
  executedCount: number;
  summaries: string[];
  error?: string;
  fence?: DesktopFrameFence;
  elements?: DesktopElementRef[];
  image?: ToolAnswerImage;
  changed?: boolean;
  assertionPassed?: boolean;
  /** Structured read-only output returned by Tier-0 `scripting` operations. */
  scriptingOutput?: DesktopScriptingOutput;
  /** Structured confirmation receipt returned by Swift `performDesktopConfirm`. */
  confirmation?: DesktopConfirmationReceipt;
  deicticContext?: DesktopDeicticContext;
  physicalYielded?: boolean;
  yieldCooldownMs?: number;
}

export interface DesktopBridgePointParams {
  grantId: string;
  deviceId: string;
  instruction: string;
  frameId?: string;
  windowId?: number;
  pid?: number;
  posture: DesktopPosture;
}

export interface DesktopBridgePointResult {
  ok: boolean;
  frameId: string;
  x: number;
  y: number;
  confidence: number;
  matchedText?: string;
  verifiedWithinPt?: boolean;
  source: 'vision_ocr' | 'ax_fallback';
}

export interface DesktopBridgePeekParams {
  grantId: string;
  deviceId: string;
  posture: DesktopPosture;
  windowId?: number;
  pid?: number;
  maxBytes?: number;
}

export interface DesktopBridgePeekResult {
  ok: boolean;
  frameId: string;
  mimeType: ToolAnswerImageMimeType;
  data: Buffer;
  bytes: number;
  width?: number;
  height?: number;
}

/** Injectable driver contract for `DesktopAgentController` (implemented by `DesktopBridgeServer` and unit-test mocks). */
export interface DesktopBridgeDriver {
  connectedClients(): DesktopConnectedClientInfo[];
  isConnected(deviceId: string): boolean;
  listTargets(deviceId?: string): Promise<DesktopTargetInfo[]>;
  observe(params: DesktopBridgeObserveParams): Promise<DesktopBridgeObserveResult>;
  act(params: DesktopBridgeActParams): Promise<DesktopBridgeActResult>;
  point?(params: DesktopBridgePointParams): Promise<DesktopBridgePointResult>;
  peek?(params: DesktopBridgePeekParams): Promise<DesktopBridgePeekResult>;
}

interface PendingRpc {
  resolve: (value: unknown) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

interface ConnectedDesktopClient {
  transport: 'unix';
  deviceId: string;
  label?: string;
  deviceName?: string;
  socket: Socket;
  connectedAt: number;
  capabilities: DesktopBridgeCapabilities;
  pending: Map<string, PendingRpc>;
  disconnectNotified?: boolean;
}

interface ConnectedRemoteClient {
  transport: 'remote';
  deviceId: string;
  label?: string;
  deviceName?: string;
  remoteToken: string;
  connectedAt: number;
  lastSeenAt: number;
  idleTimeoutMs: number;
  capabilities: DesktopBridgeCapabilities;
  pending: Map<string, PendingRpc>;
  queue: DesktopRemoteRpcEnvelope[];
  pollWaiter?: {
    resolve: (messages: DesktopRemoteRpcEnvelope[]) => void;
    timer: ReturnType<typeof setTimeout>;
  };
  idleTimer?: ReturnType<typeof setTimeout>;
  disconnectNotified?: boolean;
}

type AnyDesktopClient = ConnectedDesktopClient | ConnectedRemoteClient;

export interface RegisterRemoteDesktopClientInput {
  deviceId: string;
  label?: string;
  deviceName?: string;
  capabilities?: unknown;
  idleTimeoutMs?: number;
}

export interface RegisterRemoteDesktopClientResult {
  ok: true;
  deviceId: string;
  remoteToken: string;
  pollTimeoutMs: number;
  expiresAt: number;
}

export interface PollRemoteDesktopClientInput {
  deviceId: string;
  remoteToken: string;
  timeoutMs?: number;
  capabilities?: unknown;
}

export interface RespondRemoteDesktopClientInput {
  deviceId: string;
  remoteToken: string;
  reqId: string;
  ok: boolean;
  result?: unknown;
  error?: string;
  status?: number;
  code?: string;
}

function parseCapabilities(raw: unknown): DesktopBridgeCapabilities {
  const obj = raw && typeof raw === 'object' ? (raw as Record<string, unknown>) : {};
  return {
    screenRecording: obj.screenRecording === true,
    accessibility: obj.accessibility === true,
    inputMonitoring: obj.inputMonitoring === true,
  };
}

function parseElements(raw: unknown): DesktopElementRef[] {
  if (!Array.isArray(raw)) return [];
  const out: DesktopElementRef[] = [];
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue;
    const obj = item as Record<string, unknown>;
    const n = typeof obj.n === 'number' && Number.isInteger(obj.n) && obj.n >= 1 ? obj.n : out.length + 1;
    const role = typeof obj.role === 'string' && obj.role.trim() ? obj.role.trim().slice(0, 80) : 'AXUnknown';
    const isSecure = SECURE_ROLE_RE.test(role);
    const rawName = typeof obj.name === 'string' ? obj.name : '';
    const name = isSecure ? '[redacted]' : rawName.slice(0, 200);
    out.push({
      n,
      role,
      name,
      x: typeof obj.x === 'number' && Number.isFinite(obj.x) ? obj.x : 0,
      y: typeof obj.y === 'number' && Number.isFinite(obj.y) ? obj.y : 0,
      w: typeof obj.w === 'number' && Number.isFinite(obj.w) ? obj.w : 0,
      h: typeof obj.h === 'number' && Number.isFinite(obj.h) ? obj.h : 0,
      ...(typeof obj.enabled === 'boolean' ? { enabled: obj.enabled } : {}),
      ...(typeof obj.focused === 'boolean' ? { focused: obj.focused } : {}),
    });
  }
  return out;
}

function parseWindowFrame(raw: unknown): DesktopRect | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const obj = raw as Record<string, unknown>;
  const x = obj.x;
  const y = obj.y;
  const width = obj.width ?? obj.w;
  const height = obj.height ?? obj.h;
  if (
    typeof x !== 'number' ||
    !Number.isFinite(x) ||
    x < MIN_DESKTOP_COORD_PT ||
    x > MAX_DESKTOP_COORD_PT ||
    typeof y !== 'number' ||
    !Number.isFinite(y) ||
    y < MIN_DESKTOP_COORD_PT ||
    y > MAX_DESKTOP_COORD_PT ||
    typeof width !== 'number' ||
    !Number.isFinite(width) ||
    width <= 0 ||
    typeof height !== 'number' ||
    !Number.isFinite(height) ||
    height <= 0
  ) {
    return undefined;
  }
  return { x, y, width, height };
}

function parsePositiveDimension(raw: unknown): number | undefined {
  if (typeof raw !== 'number' || !Number.isFinite(raw) || raw <= 0) return undefined;
  return Math.round(raw);
}

function parseOptionalTimestamp(raw: unknown): number | undefined {
  if (typeof raw !== 'number' || !Number.isFinite(raw) || raw <= 0) return undefined;
  return raw;
}

function parseConfirmationReceipt(raw: unknown): DesktopConfirmationReceipt | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const obj = raw as Record<string, unknown>;
  if (typeof obj.confirmed !== 'boolean') return undefined;
  const prompt = typeof obj.prompt === 'string' ? scrubDesktopText(obj.prompt, 200) : '';
  const confirmedAtMs =
    typeof obj.confirmedAtMs === 'number' && Number.isFinite(obj.confirmedAtMs) && obj.confirmedAtMs > 0
      ? obj.confirmedAtMs
      : Date.now();
  return { confirmed: obj.confirmed, prompt, confirmedAtMs };
}

function parseFence(raw: unknown, fallbackDeviceId: string): DesktopFrameFence {
  const obj = raw && typeof raw === 'object' ? (raw as Record<string, unknown>) : {};
  const frameId = typeof obj.frameId === 'string' && obj.frameId.trim() ? obj.frameId.trim().slice(0, 120) : `frame-${randomUUID().slice(0, 10)}`;
  const deviceId = typeof obj.deviceId === 'string' && obj.deviceId.trim() ? obj.deviceId.trim() : fallbackDeviceId;
  const pid = typeof obj.pid === 'number' && Number.isInteger(obj.pid) && obj.pid > 0 ? obj.pid : 0;
  const windowId = typeof obj.windowId === 'number' && Number.isInteger(obj.windowId) && obj.windowId > 0 ? obj.windowId : undefined;
  const inkRevision =
    typeof obj.inkRevision === 'number' && Number.isInteger(obj.inkRevision) && obj.inkRevision >= 0
      ? obj.inkRevision
      : undefined;
  return {
    frameId,
    displayTimeMs: typeof obj.displayTimeMs === 'number' && Number.isFinite(obj.displayTimeMs) ? obj.displayTimeMs : Date.now(),
    deviceId,
    pid,
    ...(windowId !== undefined ? { windowId } : {}),
    axRevision: typeof obj.axRevision === 'number' && Number.isFinite(obj.axRevision) ? obj.axRevision : 0,
    ...(inkRevision !== undefined ? { inkRevision } : {}),
    scaleFactor: typeof obj.scaleFactor === 'number' && Number.isFinite(obj.scaleFactor) && obj.scaleFactor > 0 ? obj.scaleFactor : 1,
  };
}

const DATA_URI_RE = /data:[^;\s]+;base64,[A-Za-z0-9+/=]+/gi;
const MAX_DEICTIC_ELEMENT_SUMMARY_CHARS = 240;
const MAX_YIELD_COOLDOWN_MS = 60_000;

/**
 * Sanitizes optional deictic voice+ink+pointer context returned by the macOS bridge:
 * strips unknown/binary fields, redacts credentials/tokens/secrets, and bounds lengths.
 */
export function sanitizeDeicticContext(raw: unknown): DesktopDeicticContext | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const obj = raw as Record<string, unknown>;
  const out: DesktopDeicticContext = {};
  if (typeof obj.inkRevision === 'number' && Number.isInteger(obj.inkRevision) && obj.inkRevision >= 0) {
    out.inkRevision = obj.inkRevision;
  }
  if (typeof obj.pointerX === 'number' && Number.isFinite(obj.pointerX)) {
    out.pointerX = obj.pointerX;
  }
  if (typeof obj.pointerY === 'number' && Number.isFinite(obj.pointerY)) {
    out.pointerY = obj.pointerY;
  }
  if (typeof obj.elementSummary === 'string' && obj.elementSummary.trim()) {
    const withoutDataUri = obj.elementSummary.replace(DATA_URI_RE, '[image_omitted]');
    const safeSummary = scrubDesktopText(withoutDataUri, MAX_DEICTIC_ELEMENT_SUMMARY_CHARS);
    if (safeSummary) out.elementSummary = safeSummary;
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

function parsePhysicalYieldFields(obj: Record<string, unknown>): {
  physicalYielded?: boolean;
  yieldCooldownMs?: number;
} {
  const physicalYielded = typeof obj.physicalYielded === 'boolean' ? obj.physicalYielded : undefined;
  const yieldCooldownMs =
    typeof obj.yieldCooldownMs === 'number' && Number.isFinite(obj.yieldCooldownMs) && obj.yieldCooldownMs >= 0
      ? Math.min(MAX_YIELD_COOLDOWN_MS, Math.round(obj.yieldCooldownMs))
      : undefined;
  return {
    ...(physicalYielded !== undefined ? { physicalYielded } : {}),
    ...(yieldCooldownMs !== undefined ? { yieldCooldownMs } : {}),
  };
}

function parseTargetInfo(raw: unknown, deviceId: string): DesktopTargetInfo | null {
  if (!raw || typeof raw !== 'object') return null;
  const obj = raw as Record<string, unknown>;
  const appName = typeof obj.appName === 'string' ? obj.appName.trim().slice(0, 120) : '';
  const pid = typeof obj.pid === 'number' && Number.isInteger(obj.pid) && obj.pid > 0 ? obj.pid : 0;
  if (!appName || !pid) return null;
  const bundleId = typeof obj.bundleId === 'string' && obj.bundleId.trim() ? obj.bundleId.trim().slice(0, 160) : undefined;
  const windowId = typeof obj.windowId === 'number' && Number.isInteger(obj.windowId) && obj.windowId > 0 ? obj.windowId : undefined;
  const windowTitle = typeof obj.windowTitle === 'string' && obj.windowTitle.trim() ? obj.windowTitle.trim().slice(0, 200) : undefined;
  return {
    deviceId,
    appName,
    ...(bundleId !== undefined ? { bundleId } : {}),
    pid,
    ...(windowId !== undefined ? { windowId } : {}),
    ...(windowTitle !== undefined ? { windowTitle } : {}),
    ...(obj.isLiveRunnerChild === true ? { isLiveRunnerChild: true } : {}),
  };
}

function resolveResultImage(
  raw: Record<string, unknown>,
  fence?: DesktopFrameFence,
  opts?: { allowImagePath?: boolean },
): ToolAnswerImage | undefined {
  const allowImagePath = opts?.allowImagePath !== false;
  const width = typeof raw.imageWidth === 'number' && Number.isFinite(raw.imageWidth) && raw.imageWidth > 0 ? raw.imageWidth : undefined;
  const height = typeof raw.imageHeight === 'number' && Number.isFinite(raw.imageHeight) && raw.imageHeight > 0 ? raw.imageHeight : undefined;
  if (allowImagePath && typeof raw.imagePath === 'string' && raw.imagePath.length > 0) {
    return consumeEphemeralImageFile(raw.imagePath, raw.imageMimeType, {
      frameId: fence?.frameId,
      width,
      height,
    });
  }
  if (raw.image && typeof raw.image === 'object') {
    const imgs = sanitizeToolAnswerImages([raw.image]);
    return imgs[0];
  }
  if (typeof raw.imageBase64 === 'string' && raw.imageBase64.length > 0) {
    const mimeType: ToolAnswerImageMimeType =
      typeof raw.imageMimeType === 'string' && ALLOWED_IMAGE_MIMES.has(raw.imageMimeType as ToolAnswerImageMimeType)
        ? (raw.imageMimeType as ToolAnswerImageMimeType)
        : typeof raw.mimeType === 'string' && ALLOWED_IMAGE_MIMES.has(raw.mimeType as ToolAnswerImageMimeType)
          ? (raw.mimeType as ToolAnswerImageMimeType)
          : 'image/png';
    const imgs = sanitizeToolAnswerImages([
      {
        mimeType,
        data: raw.imageBase64,
        ...(fence?.frameId ? { frameId: fence.frameId } : {}),
        ...(width !== undefined ? { width } : {}),
        ...(height !== undefined ? { height } : {}),
      },
    ]);
    return imgs[0];
  }
  return undefined;
}

export interface DesktopBridgeServerOptions {
  stateDir: string;
  handshakeTimeoutMs?: number;
  rpcTimeoutMs?: number;
  actTimeoutMs?: number;
  remoteIdleTimeoutMs?: number;
  onDeviceDisconnect?: (deviceId: string) => void;
}

/**
 * Dedicated execution RPC server for macOS Embodied Desktop supporting BOTH:
 * - local token-authenticated `0700` Unix domain socket (`desktop-exec.sock`), and
 * - dedicated device-bound Tailscale authenticated remote RPC (`register`/`poll`/`respond`).
 * Completely independent from `ClientDeviceRegistry` SSE presentation broadcasts.
 */
export class DesktopBridgeServer implements DesktopBridgeDriver {
  readonly stateDir: string;
  readonly socketPath: string;
  readonly tokenPath: string;
  private readonly isFallbackDir: boolean;
  private readonly token: string;
  private readonly handshakeTimeoutMs: number;
  private readonly rpcTimeoutMs: number;
  private readonly actTimeoutMs: number;
  private readonly remoteIdleTimeoutMs: number;
  private readonly onDeviceDisconnect?: (deviceId: string) => void;
  private server?: Server;
  private readonly clients = new Map<string, ConnectedDesktopClient>();
  private readonly remoteClients = new Map<string, ConnectedRemoteClient>();
  private readonly activeSockets = new Set<Socket>();
  private closed = false;

  constructor(opts: DesktopBridgeServerOptions) {
    this.stateDir = opts.stateDir;
    const resolved = desktopExecSocketPath(opts.stateDir);
    this.socketPath = resolved.path;
    this.isFallbackDir = resolved.isFallbackDir;
    this.tokenPath = desktopExecTokenPath(opts.stateDir);
    this.token = installDesktopExecToken(opts.stateDir);
    this.handshakeTimeoutMs = opts.handshakeTimeoutMs ?? DEFAULT_HANDSHAKE_TIMEOUT_MS;
    this.rpcTimeoutMs = opts.rpcTimeoutMs ?? DEFAULT_RPC_TIMEOUT_MS;
    this.actTimeoutMs = opts.actTimeoutMs ?? DEFAULT_ACT_TIMEOUT_MS;
    this.remoteIdleTimeoutMs = opts.remoteIdleTimeoutMs ?? DEFAULT_REMOTE_IDLE_TIMEOUT_MS;
    this.onDeviceDisconnect = opts.onDeviceDisconnect;
  }

  get listening(): boolean {
    return Boolean(this.server?.listening);
  }

  async start(): Promise<void> {
    if (this.server?.listening) return;
    this.closed = false;

    const sockDir = dirname(this.socketPath);
    mkdirSync(sockDir, { recursive: true, mode: 0o700 });
    chmodSync(sockDir, 0o700);
    rmSync(this.socketPath, { force: true });

    const srv = createServer((socket) => this.handleConnection(socket));
    this.server = srv;

    await new Promise<void>((resolve, reject) => {
      const onError = (err: Error) => {
        srv.off('listening', onListening);
        reject(err);
      };
      const onListening = () => {
        srv.off('error', onError);
        try {
          chmodSync(this.socketPath, 0o600);
        } catch {
          // Best-effort permission lock.
        }
        resolve();
      };
      srv.once('error', onError);
      srv.once('listening', onListening);
      srv.listen(this.socketPath);
    });
  }

  async close(): Promise<void> {
    this.closed = true;
    for (const client of [...this.clients.values()]) {
      this.disconnectClient(client, new DesktopControlError(503, 'Desktop execution bridge closed.'));
    }
    this.clients.clear();
    for (const remote of [...this.remoteClients.values()]) {
      this.disconnectRemoteInternal(remote, new DesktopControlError(503, 'Desktop execution bridge closed.'));
    }
    this.remoteClients.clear();
    for (const sock of [...this.activeSockets]) {
      try {
        sock.destroy();
      } catch {
        // Ignore.
      }
    }
    this.activeSockets.clear();
    const srv = this.server;
    this.server = undefined;
    if (srv) {
      await new Promise<void>((resolve) => srv.close(() => resolve()));
    }
    this.cleanupSocketFiles();
  }

  closeSync(): void {
    this.closed = true;
    for (const client of [...this.clients.values()]) {
      this.disconnectClient(client, new DesktopControlError(503, 'Desktop execution bridge closed.'));
    }
    this.clients.clear();
    for (const remote of [...this.remoteClients.values()]) {
      this.disconnectRemoteInternal(remote, new DesktopControlError(503, 'Desktop execution bridge closed.'));
    }
    this.remoteClients.clear();
    for (const sock of [...this.activeSockets]) {
      try {
        sock.destroy();
      } catch {
        // Ignore.
      }
    }
    this.activeSockets.clear();
    try {
      this.server?.close();
    } catch {
      // Ignore.
    }
    this.server = undefined;
    this.cleanupSocketFiles();
  }

  private cleanupSocketFiles(): void {
    try {
      rmSync(this.socketPath, { force: true });
    } catch {
      // Ignore.
    }
    if (this.isFallbackDir) {
      try {
        rmSync(dirname(this.socketPath), { recursive: true, force: true });
      } catch {
        // Ignore.
      }
    }
  }

  connectedClients(): DesktopConnectedClientInfo[] {
    const out: DesktopConnectedClientInfo[] = [];
    for (const c of this.clients.values()) {
      if (c.socket.destroyed || c.socket.writableEnded) continue;
      out.push({
        deviceId: c.deviceId,
        ...(c.label ? { label: c.label } : {}),
        ...(c.deviceName ? { deviceName: c.deviceName } : {}),
        connectedAt: c.connectedAt,
        capabilities: { ...c.capabilities },
        transport: 'unix',
      });
    }
    for (const r of this.remoteClients.values()) {
      out.push({
        deviceId: r.deviceId,
        ...(r.label ? { label: r.label } : {}),
        ...(r.deviceName ? { deviceName: r.deviceName } : {}),
        connectedAt: r.connectedAt,
        capabilities: { ...r.capabilities },
        transport: 'remote',
      });
    }
    return out;
  }

  isConnected(deviceId: string): boolean {
    const clean = typeof deviceId === 'string' ? deviceId.trim() : '';
    if (!clean) return false;
    const c = this.clients.get(clean);
    if (c && !c.socket.destroyed && !c.socket.writableEnded) return true;
    return this.remoteClients.has(clean);
  }

  // ---- Dedicated Device-Bound Tailscale Remote Execution Transport ---------------------

  registerRemoteClient(input: RegisterRemoteDesktopClientInput): RegisterRemoteDesktopClientResult {
    if (this.closed) {
      throw new DesktopControlError(503, 'Desktop execution bridge is closed.');
    }
    const deviceId = typeof input.deviceId === 'string' ? input.deviceId.trim() : '';
    if (!DESKTOP_DEVICE_ID_RE.test(deviceId)) {
      throw new DesktopControlError(400, 'Provide a valid deviceId for remote desktop registration.');
    }

    const existingUnix = this.clients.get(deviceId);
    if (existingUnix) {
      this.disconnectClient(
        existingUnix,
        new DesktopControlError(409, `Desktop execution client "${deviceId}" was superseded by a remote registration.`),
      );
    }
    const existingRemote = this.remoteClients.get(deviceId);
    if (existingRemote) {
      this.disconnectRemoteInternal(
        existingRemote,
        new DesktopControlError(409, `Remote desktop execution client "${deviceId}" was superseded by a newer registration.`),
      );
    }

    const now = Date.now();
    const idleTimeoutMs =
      typeof input.idleTimeoutMs === 'number' && Number.isFinite(input.idleTimeoutMs)
        ? Math.max(50, Math.min(5 * 60_000, Math.round(input.idleTimeoutMs)))
        : this.remoteIdleTimeoutMs;
    const remoteToken = randomBytes(32).toString('hex');

    const label =
      typeof input.label === 'string' && stripGrantControlChars(input.label)
        ? stripGrantControlChars(input.label).slice(0, 80)
        : undefined;
    const deviceName =
      typeof input.deviceName === 'string' && stripGrantControlChars(input.deviceName)
        ? stripGrantControlChars(input.deviceName).slice(0, 80)
        : undefined;

    const remote: ConnectedRemoteClient = {
      transport: 'remote',
      deviceId,
      ...(label ? { label } : {}),
      ...(deviceName ? { deviceName } : {}),
      remoteToken,
      connectedAt: now,
      lastSeenAt: now,
      idleTimeoutMs,
      capabilities: parseCapabilities(input.capabilities),
      pending: new Map(),
      queue: [],
    };
    this.remoteClients.set(deviceId, remote);
    this.refreshRemoteIdleTimer(remote);

    return {
      ok: true,
      deviceId,
      remoteToken,
      pollTimeoutMs: DEFAULT_REMOTE_POLL_TIMEOUT_MS,
      expiresAt: now + idleTimeoutMs,
    };
  }

  async pollRemoteClient(
    input: PollRemoteDesktopClientInput,
  ): Promise<{ ok: true; messages: DesktopRemoteRpcEnvelope[] }> {
    const remote = this.requireAuthenticatedRemote(input.deviceId, input.remoteToken);
    remote.lastSeenAt = Date.now();
    if (input.capabilities !== undefined) {
      remote.capabilities = parseCapabilities(input.capabilities);
    }
    this.refreshRemoteIdleTimer(remote);

    if (remote.queue.length > 0) {
      const messages = remote.queue.splice(0, remote.queue.length);
      return { ok: true, messages };
    }

    const requestedTimeout =
      typeof input.timeoutMs === 'number' && Number.isFinite(input.timeoutMs)
        ? Math.round(input.timeoutMs)
        : DEFAULT_REMOTE_POLL_TIMEOUT_MS;
    const timeoutMs = Math.max(20, Math.min(MAX_REMOTE_POLL_TIMEOUT_MS, requestedTimeout));

    // If a previous poll is still parked for this device, release it cleanly.
    if (remote.pollWaiter) {
      clearTimeout(remote.pollWaiter.timer);
      const prev = remote.pollWaiter.resolve;
      remote.pollWaiter = undefined;
      prev([]);
    }

    const messages = await new Promise<DesktopRemoteRpcEnvelope[]>((resolve) => {
      const timer = setTimeout(() => {
        if (remote.pollWaiter?.timer === timer) {
          remote.pollWaiter = undefined;
        }
        resolve([]);
      }, timeoutMs);
      timer.unref?.();
      remote.pollWaiter = { resolve, timer };
    });

    if (this.remoteClients.get(remote.deviceId) === remote) {
      remote.lastSeenAt = Date.now();
      this.refreshRemoteIdleTimer(remote);
    }
    return { ok: true, messages };
  }

  respondRemoteClient(input: RespondRemoteDesktopClientInput): { ok: true } {
    const remote = this.requireAuthenticatedRemote(input.deviceId, input.remoteToken);
    remote.lastSeenAt = Date.now();
    this.refreshRemoteIdleTimer(remote);

    const reqId = typeof input.reqId === 'string' ? input.reqId.trim() : '';
    if (!reqId) {
      throw new DesktopControlError(400, 'Provide a valid reqId for remote desktop RPC response.');
    }

    const waiter = remote.pending.get(reqId);
    if (!waiter) {
      return { ok: true };
    }
    clearTimeout(waiter.timer);
    remote.pending.delete(reqId);

    if (input.ok === true) {
      waiter.resolve(input.result);
    } else {
      const errMsg =
        typeof input.error === 'string' && input.error.trim()
          ? input.error.trim().slice(0, 500)
          : 'Remote desktop client RPC failed.';
      const status =
        typeof input.status === 'number' &&
        Number.isInteger(input.status) &&
        input.status >= 400 &&
        input.status < 600
          ? input.status
          : 502;
      const code = typeof input.code === 'string' && input.code.trim() ? input.code.trim().slice(0, 80) : undefined;
      waiter.reject(new DesktopControlError(status, errMsg, code));
    }
    return { ok: true };
  }

  disconnectRemoteClient(deviceId: string, remoteToken?: string): boolean {
    const clean = typeof deviceId === 'string' ? deviceId.trim() : '';
    if (!clean) return false;
    const remote = this.remoteClients.get(clean);
    if (!remote) return false;
    if (remoteToken !== undefined && !tokenMatches(remote.remoteToken, remoteToken)) {
      throw new DesktopControlError(401, 'Invalid remote desktop execution token.', 'remote_auth_invalid');
    }
    this.disconnectRemoteInternal(
      remote,
      new DesktopControlError(503, `Remote desktop execution client "${clean}" disconnected.`, 'device_offline'),
    );
    return true;
  }

  private requireAuthenticatedRemote(deviceId: string, remoteToken: string): ConnectedRemoteClient {
    const clean = typeof deviceId === 'string' ? deviceId.trim() : '';
    if (!DESKTOP_DEVICE_ID_RE.test(clean)) {
      throw new DesktopControlError(400, 'Provide a valid deviceId.');
    }
    const remote = this.remoteClients.get(clean);
    if (!remote) {
      throw new DesktopControlError(
        404,
        `Remote desktop execution client "${clean}" is not registered.`,
        'device_offline',
      );
    }
    if (!tokenMatches(remote.remoteToken, remoteToken)) {
      throw new DesktopControlError(401, 'Invalid remote desktop execution token.', 'remote_auth_invalid');
    }
    return remote;
  }

  private refreshRemoteIdleTimer(remote: ConnectedRemoteClient): void {
    if (remote.idleTimer !== undefined) {
      clearTimeout(remote.idleTimer);
    }
    const timer = setTimeout(() => {
      if (this.remoteClients.get(remote.deviceId) !== remote) return;
      this.disconnectRemoteInternal(
        remote,
        new DesktopControlError(
          503,
          `Remote desktop execution client "${remote.deviceId}" timed out without polling.`,
          'device_offline',
        ),
      );
    }, remote.idleTimeoutMs);
    timer.unref?.();
    remote.idleTimer = timer;
  }

  private enqueueRemoteMessage(remote: ConnectedRemoteClient, envelope: DesktopRemoteRpcEnvelope): void {
    if (remote.pollWaiter) {
      clearTimeout(remote.pollWaiter.timer);
      const resolve = remote.pollWaiter.resolve;
      remote.pollWaiter = undefined;
      resolve([envelope]);
      return;
    }
    remote.queue.push(envelope);
    if (remote.queue.length > MAX_REMOTE_QUEUE_ITEMS) {
      remote.queue.splice(0, remote.queue.length - MAX_REMOTE_QUEUE_ITEMS);
    }
  }

  private disconnectRemoteInternal(remote: ConnectedRemoteClient, err: Error): void {
    if (remote.idleTimer !== undefined) {
      clearTimeout(remote.idleTimer);
      remote.idleTimer = undefined;
    }
    const current = this.remoteClients.get(remote.deviceId);
    if (current === remote) {
      this.remoteClients.delete(remote.deviceId);
    }
    if (remote.pollWaiter) {
      clearTimeout(remote.pollWaiter.timer);
      const resolve = remote.pollWaiter.resolve;
      remote.pollWaiter = undefined;
      resolve([]);
    }
    remote.queue.length = 0;
    if (!remote.disconnectNotified) {
      remote.disconnectNotified = true;
      this.onDeviceDisconnect?.(remote.deviceId);
    }
    this.rejectPending(remote, err);
  }

  /**
   * Sends a fire-and-forget `release_all` event to the connected macOS client for `deviceId`
   * (either local Unix socket OR dedicated remote Tailscale channel) so any held keyboard keys
   * or mouse buttons are guaranteed to be released when a pointer lease ends, expires, is revoked,
   * or `allowDesktopMode` is disabled.
   */
  notifyReleaseAll(deviceId: string, reason: string): boolean {
    const clean = typeof deviceId === 'string' ? deviceId.trim() : '';
    if (!clean) return false;
    const safeReason =
      typeof reason === 'string' && reason.trim() ? reason.trim().slice(0, 120) : 'lease_released';
    const unixClient = this.clients.get(clean);
    if (unixClient && !unixClient.socket.destroyed && !unixClient.socket.writableEnded) {
      try {
        unixClient.socket.write(JSON.stringify({ op: 'event', event: 'release_all', reason: safeReason }) + '\n');
        return true;
      } catch {
        return false;
      }
    }
    const remoteClient = this.remoteClients.get(clean);
    if (remoteClient) {
      this.enqueueRemoteMessage(remoteClient, { op: 'event', event: 'release_all', reason: safeReason });
      return true;
    }
    return false;
  }

  /**
   * Broadcasts `release_all` to ALL currently connected desktop execution clients (both local
   * Unix socket and remote Tailscale clients) on emergency stop.
   */
  notifyReleaseAllConnected(reason: string): number {
    let notified = 0;
    const deviceIds = new Set<string>([...this.clients.keys(), ...this.remoteClients.keys()]);
    for (const deviceId of deviceIds) {
      if (this.notifyReleaseAll(deviceId, reason)) notified += 1;
    }
    return notified;
  }

  async listTargets(deviceId?: string): Promise<DesktopTargetInfo[]> {
    if (deviceId !== undefined) {
      const cleanId = deviceId.trim();
      const client = this.requireClient(cleanId);
      const raw = await this.rpc(client, 'list_targets', {}, this.rpcTimeoutMs);
      return this.parseTargetsResponse(raw, client.deviceId);
    }

    const active: AnyDesktopClient[] = [...this.clients.values(), ...this.remoteClients.values()];
    if (active.length === 0) return [];
    const results = await Promise.all(
      active.map(async (client) => {
        const raw = await this.rpc(client, 'list_targets', {}, this.rpcTimeoutMs);
        return this.parseTargetsResponse(raw, client.deviceId);
      }),
    );
    return results.flat();
  }

  async observe(params: DesktopBridgeObserveParams): Promise<DesktopBridgeObserveResult> {
    const client = this.requireClient(params.deviceId);
    const allowImagePath = client.transport === 'unix';
    const raw = await this.rpc(client, 'observe', params, this.rpcTimeoutMs);
    const obj = raw && typeof raw === 'object' && !Array.isArray(raw) ? (raw as Record<string, unknown>) : {};
    try {
      const fence = parseFence(obj.fence, client.deviceId);
      const elements = parseElements(obj.elements);
      const image = resolveResultImage(obj, fence, { allowImagePath });
      const windowFrame = parseWindowFrame(obj.windowFrame);
      const capturedWidth = parsePositiveDimension(obj.capturedWidth ?? obj.imageWidth ?? image?.width);
      const capturedHeight = parsePositiveDimension(obj.capturedHeight ?? obj.imageHeight ?? image?.height);
      const displayId =
        typeof obj.displayId === 'number' && Number.isInteger(obj.displayId) && obj.displayId >= 1
          ? obj.displayId
          : undefined;
      const observeStartMs = parseOptionalTimestamp(obj.observeStartMs);
      const frameCapturedMs = parseOptionalTimestamp(obj.frameCapturedMs);
      const axSnapshotMs = parseOptionalTimestamp(obj.axSnapshotMs);
      const omittedReason = typeof obj.omittedReason === 'string' && obj.omittedReason.trim() ? obj.omittedReason.trim() : undefined;
      const deicticContext = sanitizeDeicticContext(obj.deicticContext);
      const yieldFields = parsePhysicalYieldFields(obj);
      return {
        fence,
        elements,
        ...(image ? { image } : {}),
        ...(windowFrame ? { windowFrame } : {}),
        ...(capturedWidth !== undefined ? { capturedWidth } : {}),
        ...(capturedHeight !== undefined ? { capturedHeight } : {}),
        ...(displayId !== undefined ? { displayId } : {}),
        ...(observeStartMs !== undefined ? { observeStartMs } : {}),
        ...(frameCapturedMs !== undefined ? { frameCapturedMs } : {}),
        ...(axSnapshotMs !== undefined ? { axSnapshotMs } : {}),
        ...(omittedReason ? { omittedReason } : {}),
        ...(deicticContext ? { deicticContext } : {}),
        ...yieldFields,
      };
    } catch (err) {
      if (allowImagePath) discardEphemeralImageFile(obj.imagePath);
      throw err;
    }
  }

  async act(params: DesktopBridgeActParams): Promise<DesktopBridgeActResult> {
    const client = this.requireClient(params.deviceId);
    const allowImagePath = client.transport === 'unix';
    const raw = await this.rpc(client, 'act', params, this.actTimeoutMs);
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      throw new DesktopControlError(502, 'Desktop client returned an invalid act response.', 'invalid_act_ack');
    }
    const obj = raw as Record<string, unknown>;
    const rawExecuted = obj.executedCount;
    if (typeof rawExecuted !== 'number' || !Number.isInteger(rawExecuted) || rawExecuted < 0) {
      if (allowImagePath) discardEphemeralImageFile(obj.imagePath);
      throw new DesktopControlError(
        502,
        'Desktop client act response omitted a valid non-negative integer executedCount acknowledgement.',
        'invalid_act_ack',
      );
    }
    try {
      const fence = obj.fence !== undefined ? parseFence(obj.fence, client.deviceId) : undefined;
      const elements = obj.elements !== undefined ? parseElements(obj.elements) : undefined;
      const image = resolveResultImage(obj, fence, { allowImagePath });
      const summaries = Array.isArray(obj.summaries)
        ? obj.summaries.filter((s): s is string => typeof s === 'string')
        : [];
      const error = typeof obj.error === 'string' && obj.error.trim() ? obj.error.trim() : undefined;
      const scriptingOutput =
        obj.scriptingOutput !== undefined ? sanitizeScriptingOutput(obj.scriptingOutput) : undefined;
      const confirmation = parseConfirmationReceipt(obj.confirmation);
      const deicticContext = sanitizeDeicticContext(obj.deicticContext);
      const yieldFields = parsePhysicalYieldFields(obj);
      return {
        ...(typeof obj.ok === 'boolean' ? { ok: obj.ok } : {}),
        executedCount: rawExecuted,
        summaries,
        ...(error ? { error } : {}),
        ...(fence ? { fence } : {}),
        ...(elements ? { elements } : {}),
        ...(image ? { image } : {}),
        ...(typeof obj.changed === 'boolean' ? { changed: obj.changed } : {}),
        ...(typeof obj.assertionPassed === 'boolean' ? { assertionPassed: obj.assertionPassed } : {}),
        ...(scriptingOutput !== undefined ? { scriptingOutput } : {}),
        ...(confirmation !== undefined ? { confirmation } : {}),
        ...(deicticContext ? { deicticContext } : {}),
        ...yieldFields,
      };
    } catch (err) {
      if (allowImagePath) discardEphemeralImageFile(obj.imagePath);
      throw err;
    }
  }

  async point(params: DesktopBridgePointParams): Promise<DesktopBridgePointResult> {
    const client = this.requireClient(params.deviceId);
    const wireParams = {
      grantId: params.grantId,
      instruction: params.instruction,
      ...(params.frameId !== undefined ? { frameId: params.frameId } : {}),
      ...(params.windowId !== undefined ? { windowId: params.windowId } : {}),
      ...(params.pid !== undefined ? { pid: params.pid } : {}),
      posture: params.posture,
    };
    const raw = await this.rpc(client, 'point', wireParams, this.rpcTimeoutMs);
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      throw new DesktopControlError(502, 'Desktop client returned an invalid point response.', 'invalid_point_response');
    }
    const obj = raw as Record<string, unknown>;
    const x =
      typeof obj.x === 'number' &&
      Number.isFinite(obj.x) &&
      obj.x >= MIN_DESKTOP_COORD_PT &&
      obj.x <= MAX_DESKTOP_COORD_PT
        ? obj.x
        : undefined;
    const y =
      typeof obj.y === 'number' &&
      Number.isFinite(obj.y) &&
      obj.y >= MIN_DESKTOP_COORD_PT &&
      obj.y <= MAX_DESKTOP_COORD_PT
        ? obj.y
        : undefined;
    if (x === undefined || y === undefined) {
      throw new DesktopControlError(
        502,
        'Desktop client point response omitted valid finite x and y coordinates.',
        'invalid_point_response',
      );
    }
    const frameId =
      typeof obj.frameId === 'string' && obj.frameId.trim()
        ? obj.frameId.trim().slice(0, 120)
        : params.frameId ?? `frame-${randomUUID().slice(0, 10)}`;
    const confidence =
      typeof obj.confidence === 'number' && Number.isFinite(obj.confidence)
        ? Math.max(0, Math.min(1, obj.confidence))
        : 0.5;
    const source: 'vision_ocr' | 'ax_fallback' = obj.source === 'ax_fallback' ? 'ax_fallback' : 'vision_ocr';
    const matchedText =
      typeof obj.matchedText === 'string' && obj.matchedText.trim()
        ? scrubDesktopText(obj.matchedText, 120)
        : undefined;
    return {
      ok: obj.ok !== false,
      frameId,
      x: Math.round(x * 100) / 100,
      y: Math.round(y * 100) / 100,
      confidence: Math.round(confidence * 1000) / 1000,
      ...(matchedText ? { matchedText } : {}),
      ...(typeof obj.verifiedWithinPt === 'boolean' ? { verifiedWithinPt: obj.verifiedWithinPt } : {}),
      source,
    };
  }

  async peek(params: DesktopBridgePeekParams): Promise<DesktopBridgePeekResult> {
    const client = this.requireClient(params.deviceId);
    const allowImagePath = client.transport === 'unix';
    const maxBytes =
      typeof params.maxBytes === 'number' && Number.isFinite(params.maxBytes)
        ? Math.max(1024, Math.min(DEFAULT_PEEK_MAX_BYTES, Math.round(params.maxBytes)))
        : DEFAULT_PEEK_MAX_BYTES;
    const wireParams = {
      grantId: params.grantId,
      posture: params.posture,
      ...(params.windowId !== undefined ? { windowId: params.windowId } : {}),
      ...(params.pid !== undefined ? { pid: params.pid } : {}),
      maxBytes,
    };
    const raw = await this.rpc(client, 'peek', wireParams, this.rpcTimeoutMs);
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      throw new DesktopControlError(502, 'Desktop client returned an invalid peek response.', 'invalid_peek_response');
    }
    const obj = raw as Record<string, unknown>;
    try {
      const frameId =
        typeof obj.frameId === 'string' && obj.frameId.trim()
          ? obj.frameId.trim().slice(0, 120)
          : `peek-${randomUUID().slice(0, 10)}`;
      const width =
        typeof obj.width === 'number' && Number.isFinite(obj.width) && obj.width > 0
          ? Math.round(obj.width)
          : undefined;
      const height =
        typeof obj.height === 'number' && Number.isFinite(obj.height) && obj.height > 0
          ? Math.round(obj.height)
          : undefined;
      const rawMime = obj.mimeType ?? obj.imageMimeType ?? 'image/jpeg';

      let img: ToolAnswerImage | undefined;
      if (allowImagePath && typeof obj.imagePath === 'string' && obj.imagePath.length > 0) {
        img = consumeEphemeralImageFile(obj.imagePath, rawMime, { frameId, width, height });
      } else if (typeof obj.imageBase64 === 'string' && obj.imageBase64.length > 0) {
        const mimeType: ToolAnswerImageMimeType =
          typeof rawMime === 'string' && ALLOWED_IMAGE_MIMES.has(rawMime as ToolAnswerImageMimeType)
            ? (rawMime as ToolAnswerImageMimeType)
            : 'image/jpeg';
        img = sanitizeToolAnswerImages([{ mimeType, data: obj.imageBase64, frameId, width, height }])[0];
      }
      if (!img) {
        throw new DesktopControlError(502, 'Desktop client peek response omitted image data.', 'invalid_peek_response');
      }
      const data = Buffer.from(img.data, 'base64');
      if (data.byteLength <= 0 || data.byteLength > maxBytes) {
        throw new DesktopControlError(
          413,
          `Desktop peek snapshot (${data.byteLength} bytes) exceeds maxBytes (${maxBytes}).`,
          'peek_too_large',
        );
      }
      return {
        ok: obj.ok !== false,
        frameId,
        mimeType: img.mimeType,
        data,
        bytes: data.byteLength,
        ...(width !== undefined ? { width } : {}),
        ...(height !== undefined ? { height } : {}),
      };
    } catch (err) {
      if (allowImagePath) discardEphemeralImageFile(obj.imagePath);
      throw err;
    }
  }

  private parseTargetsResponse(raw: unknown, deviceId: string): DesktopTargetInfo[] {
    const list =
      Array.isArray(raw)
        ? raw
        : raw && typeof raw === 'object' && Array.isArray((raw as Record<string, unknown>).targets)
          ? ((raw as Record<string, unknown>).targets as unknown[])
          : [];
    const out: DesktopTargetInfo[] = [];
    for (const item of list) {
      const parsed = parseTargetInfo(item, deviceId);
      if (parsed) out.push(parsed);
    }
    return out;
  }

  private requireClient(deviceId: string): AnyDesktopClient {
    const clean = typeof deviceId === 'string' ? deviceId.trim() : '';
    if (!clean || !DESKTOP_DEVICE_ID_RE.test(clean)) {
      throw new DesktopControlError(400, 'Invalid target deviceId.');
    }
    const unixClient = this.clients.get(clean);
    if (unixClient && !unixClient.socket.destroyed && !unixClient.socket.writableEnded) {
      return unixClient;
    }
    const remoteClient = this.remoteClients.get(clean);
    if (remoteClient) {
      return remoteClient;
    }
    throw new DesktopControlError(
      503,
      `Desktop execution client for device "${clean}" is not connected.`,
      'device_offline',
    );
  }

  private rpc(
    client: AnyDesktopClient,
    method: 'list_targets' | 'observe' | 'act' | 'point' | 'peek',
    params: unknown,
    timeoutMs: number,
  ): Promise<unknown> {
    if (client.transport === 'unix' && (client.socket.destroyed || client.socket.writableEnded)) {
      return Promise.reject(
        new DesktopControlError(503, `Desktop execution client "${client.deviceId}" disconnected.`, 'device_offline'),
      );
    }
    const reqId = `dreq-${randomUUID().slice(0, 12)}`;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        client.pending.delete(reqId);
        reject(new DesktopControlError(504, `Desktop execution RPC "${method}" timed out after ${timeoutMs}ms.`, 'rpc_timeout'));
      }, timeoutMs);
      timer.unref?.();
      client.pending.set(reqId, { resolve, reject, timer });
      try {
        if (client.transport === 'unix') {
          client.socket.write(JSON.stringify({ op: 'req', reqId, method, params }) + '\n');
        } else {
          this.enqueueRemoteMessage(client, { op: 'req', reqId, method, params });
        }
      } catch (err) {
        clearTimeout(timer);
        client.pending.delete(reqId);
        reject(
          new DesktopControlError(
            502,
            err instanceof Error ? err.message : `Failed to send desktop RPC "${method}".`,
          ),
        );
      }
    });
  }

  private handleConnection(socket: Socket): void {
    if (this.closed) {
      socket.destroy();
      return;
    }
    this.activeSockets.add(socket);
    socket.setEncoding('utf8');

    let authenticatedClient: ConnectedDesktopClient | null = null;
    let buf = '';
    const authTimer = setTimeout(() => {
      if (!authenticatedClient) {
        socket.destroy();
      }
    }, this.handshakeTimeoutMs);
    authTimer.unref?.();

    const cleanup = () => {
      clearTimeout(authTimer);
      this.activeSockets.delete(socket);
      if (authenticatedClient) {
        const client = authenticatedClient;
        authenticatedClient = null;
        const current = this.clients.get(client.deviceId);
        if (current === client) {
          this.clients.delete(client.deviceId);
        }
        if (!client.disconnectNotified) {
          client.disconnectNotified = true;
          this.onDeviceDisconnect?.(client.deviceId);
        }
        this.rejectPending(
          client,
          new DesktopControlError(503, `Desktop execution client "${client.deviceId}" disconnected.`, 'device_offline'),
        );
      }
    };

    socket.on('close', cleanup);
    socket.on('error', () => {
      socket.destroy();
    });

    socket.on('data', (chunk: string) => {
      buf += chunk;
      if (Buffer.byteLength(buf, 'utf8') > MAX_BRIDGE_LINE_BYTES) {
        socket.destroy();
        return;
      }

      let nl = buf.indexOf('\n');
      while (nl !== -1) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        nl = buf.indexOf('\n');
        if (!line) continue;

        let msg: Record<string, unknown>;
        try {
          const parsed = JSON.parse(line);
          if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
            socket.destroy();
            return;
          }
          msg = parsed as Record<string, unknown>;
        } catch {
          socket.destroy();
          return;
        }

        if (!authenticatedClient) {
          clearTimeout(authTimer);
          const deviceId = typeof msg.deviceId === 'string' ? msg.deviceId.trim() : '';
          if (msg.op !== 'hello' || !tokenMatches(this.token, msg.token) || !DESKTOP_DEVICE_ID_RE.test(deviceId)) {
            socket.destroy();
            return;
          }
          const existing = this.clients.get(deviceId);
          if (existing) {
            this.disconnectClient(
              existing,
              new DesktopControlError(409, `Desktop execution client "${deviceId}" was superseded by a newer connection.`),
            );
          }
          const existingRemote = this.remoteClients.get(deviceId);
          if (existingRemote) {
            this.disconnectRemoteInternal(
              existingRemote,
              new DesktopControlError(409, `Remote desktop execution client "${deviceId}" was superseded by a local socket connection.`),
            );
          }
          const unixLabel =
            typeof msg.label === 'string' && stripGrantControlChars(msg.label)
              ? stripGrantControlChars(msg.label).slice(0, 80)
              : undefined;
          const unixDeviceName =
            typeof msg.deviceName === 'string' && stripGrantControlChars(msg.deviceName)
              ? stripGrantControlChars(msg.deviceName).slice(0, 80)
              : undefined;
          authenticatedClient = {
            transport: 'unix',
            deviceId,
            ...(unixLabel ? { label: unixLabel } : {}),
            ...(unixDeviceName ? { deviceName: unixDeviceName } : {}),
            socket,
            connectedAt: Date.now(),
            capabilities: parseCapabilities(msg.capabilities),
            pending: new Map(),
          };
          this.clients.set(deviceId, authenticatedClient);
          try {
            socket.write(JSON.stringify({ op: 'hello_ack', ok: true, deviceId }) + '\n');
          } catch {
            socket.destroy();
            return;
          }
          continue;
        }

        if (msg.op === 'capabilities') {
          authenticatedClient.capabilities = parseCapabilities(msg.capabilities);
          continue;
        }

        if (msg.op === 'res' && typeof msg.reqId === 'string') {
          const discardResponseImages = () => {
            discardEphemeralImageFile(msg.imagePath);
            if (msg.result && typeof msg.result === 'object' && !Array.isArray(msg.result)) {
              discardEphemeralImageFile((msg.result as Record<string, unknown>).imagePath);
            }
          };
          const waiter = authenticatedClient.pending.get(msg.reqId);
          if (!waiter) {
            discardResponseImages();
            continue;
          }
          clearTimeout(waiter.timer);
          authenticatedClient.pending.delete(msg.reqId);
          if (msg.ok === true) {
            waiter.resolve(msg.result);
          } else {
            discardResponseImages();
            const errMsg = typeof msg.error === 'string' && msg.error.trim() ? msg.error.trim() : 'Desktop client RPC failed.';
            const status = typeof msg.status === 'number' && Number.isInteger(msg.status) && msg.status >= 400 && msg.status < 600
              ? msg.status
              : 502;
            const code = typeof msg.code === 'string' ? msg.code : undefined;
            waiter.reject(new DesktopControlError(status, errMsg, code));
          }
        }
      }
    });
  }

  private rejectPending(client: AnyDesktopClient, err: Error): void {
    for (const waiter of client.pending.values()) {
      clearTimeout(waiter.timer);
      waiter.reject(err);
    }
    client.pending.clear();
  }

  private disconnectClient(client: ConnectedDesktopClient, err: Error): void {
    const current = this.clients.get(client.deviceId);
    if (current === client) {
      this.clients.delete(client.deviceId);
    }
    if (!client.disconnectNotified) {
      client.disconnectNotified = true;
      this.onDeviceDisconnect?.(client.deviceId);
    }
    this.rejectPending(client, err);
    try {
      client.socket.destroy();
    } catch {
      // Ignore.
    }
  }
}

// ---- Tier-0 Scripting Output Sanitizer & Recursive Secret Redaction --------------------

export const MAX_SCRIPTING_OUTPUT_BYTES = 32 * 1024;
export const MAX_SCRIPTING_STRING_CHARS = 4_096;
export const MAX_SCRIPTING_ARRAY_ITEMS = 100;
export const MAX_SCRIPTING_OBJECT_KEYS = 32;

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  if (typeof value !== 'object' || value === null || Array.isArray(value)) return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

function sanitizeScriptingString(raw: string): string {
  let cleaned = '';
  for (let i = 0; i < raw.length; i++) {
    const c = raw.charCodeAt(i);
    if ((c >= 0x20 && c !== 0x7f) || c === 0x09 || c === 0x0a) cleaned += raw[i];
  }
  const redacted = redactLiveOutputText(cleaned);
  return redacted.length > MAX_SCRIPTING_STRING_CHARS
    ? `${redacted.slice(0, MAX_SCRIPTING_STRING_CHARS - 1)}…`
    : redacted;
}

function sanitizeScriptingPrimitive(value: unknown): DesktopScriptingPrimitive {
  if (typeof value === 'string') return sanitizeScriptingString(value);
  if (typeof value === 'number') {
    if (!Number.isFinite(value)) {
      throw new DesktopControlError(
        502,
        'Desktop scriptingOutput contained a non-finite number.',
        'invalid_scripting_output',
      );
    }
    return value;
  }
  if (typeof value === 'boolean' || value === null) return value;
  throw new DesktopControlError(
    502,
    'Desktop scriptingOutput contained an unsupported nested or non-JSON value.',
    'invalid_scripting_output',
  );
}

function sanitizeScriptingRecord(raw: unknown): DesktopScriptingRecord {
  if (!isPlainRecord(raw)) {
    throw new DesktopControlError(
      502,
      'Desktop scriptingOutput record must be a plain object.',
      'invalid_scripting_output',
    );
  }
  const keys = Object.keys(raw);
  if (keys.length > MAX_SCRIPTING_OBJECT_KEYS) {
    throw new DesktopControlError(
      502,
      `Desktop scriptingOutput record exceeds ${MAX_SCRIPTING_OBJECT_KEYS} keys.`,
      'invalid_scripting_output',
    );
  }
  const keyRedacted = redactStructuredSecrets(raw, { scrubJsonStrings: true, inOutput: true });
  if (!isPlainRecord(keyRedacted)) {
    throw new DesktopControlError(502, 'Desktop scriptingOutput failed redaction.', 'invalid_scripting_output');
  }
  const out: DesktopScriptingRecord = {};
  for (const [k, v] of Object.entries(keyRedacted)) {
    const safeKey = sanitizeScriptingString(k).slice(0, 80);
    if (!safeKey) continue;
    out[safeKey] = sanitizeScriptingPrimitive(v);
  }
  return out;
}

function sanitizeScriptingArray(raw: unknown[]): DesktopScriptingPrimitive[] | DesktopScriptingRecord[] {
  if (raw.length > MAX_SCRIPTING_ARRAY_ITEMS) {
    throw new DesktopControlError(
      502,
      `Desktop scriptingOutput array exceeds ${MAX_SCRIPTING_ARRAY_ITEMS} items.`,
      'invalid_scripting_output',
    );
  }
  if (raw.length === 0) return [];
  const firstIsRecord = isPlainRecord(raw[0]);
  if (firstIsRecord) {
    return raw.map((item) => sanitizeScriptingRecord(item));
  }
  return raw.map((item) => sanitizeScriptingPrimitive(item));
}

/**
 * Validates and recursively redacts Tier-0 `scriptingOutput` payloads against a tight JSON-safe
 * contract (string, array of primitives/shallow records, or shallow object of primitives/arrays)
 * with strict size, item, key, and depth bounds.
 */
export function sanitizeScriptingOutput(raw: unknown): DesktopScriptingOutput {
  let sanitized: DesktopScriptingOutput;
  if (typeof raw === 'string') {
    sanitized = sanitizeScriptingString(raw);
  } else if (Array.isArray(raw)) {
    sanitized = sanitizeScriptingArray(raw);
  } else if (isPlainRecord(raw)) {
    const keys = Object.keys(raw);
    if (keys.length > MAX_SCRIPTING_OBJECT_KEYS) {
      throw new DesktopControlError(
        502,
        `Desktop scriptingOutput object exceeds ${MAX_SCRIPTING_OBJECT_KEYS} keys.`,
        'invalid_scripting_output',
      );
    }
    const keyRedacted = redactStructuredSecrets(raw, { scrubJsonStrings: true, inOutput: true });
    if (!isPlainRecord(keyRedacted)) {
      throw new DesktopControlError(502, 'Desktop scriptingOutput failed redaction.', 'invalid_scripting_output');
    }
    const out: Record<string, DesktopScriptingPrimitive | DesktopScriptingPrimitive[] | DesktopScriptingRecord[]> = {};
    for (const [k, v] of Object.entries(keyRedacted)) {
      const safeKey = sanitizeScriptingString(k).slice(0, 80);
      if (!safeKey) continue;
      if (Array.isArray(v)) {
        out[safeKey] = sanitizeScriptingArray(v);
      } else {
        out[safeKey] = sanitizeScriptingPrimitive(v);
      }
    }
    sanitized = out;
  } else {
    throw new DesktopControlError(
      502,
      'Desktop scriptingOutput must be a string, array of primitives/records, or shallow object.',
      'invalid_scripting_output',
    );
  }

  const encodedBytes = Buffer.byteLength(JSON.stringify(sanitized), 'utf8');
  if (encodedBytes > MAX_SCRIPTING_OUTPUT_BYTES) {
    throw new DesktopControlError(
      502,
      `Desktop scriptingOutput exceeds ${MAX_SCRIPTING_OUTPUT_BYTES} bytes.`,
      'invalid_scripting_output',
    );
  }
  return sanitized;
}

// ---- Honest Desktop Storyboard Store & AX Diff Summaries -------------------------------

export const MAX_STORYBOARD_ENTRIES_PER_SESSION = 50;
const STORYBOARD_SCRUB_BOUNDARY = 'SUPERSPACE_DESKTOP_STORYBOARD_BOUNDARY';
const MAX_AX_DIFF_SUMMARY_CHARS = 240;
const MAX_AX_DIFF_LABELS = 5;
const MAX_TRACKED_ELEMENT_GRANTS = 256;

function scrubDesktopText(raw: string, maxChars: number): string {
  const cleaned = redactLiveOutputText(scrub(raw, STORYBOARD_SCRUB_BOUNDARY))
    .replace(/\s+/g, ' ')
    .trim();
  return cleaned.length > maxChars ? `${cleaned.slice(0, maxChars - 1)}…` : cleaned;
}

function elementDiffKey(el: DesktopElementRef): string {
  const safeName = SECURE_ROLE_RE.test(el.role) ? '[redacted]' : el.name;
  return `${el.role}\u0000${safeName}`;
}

function elementDiffLabel(el: DesktopElementRef): string {
  const raw = SECURE_ROLE_RE.test(el.role)
    ? `${el.role}:[redacted]`
    : el.name.trim()
      ? el.name.trim()
      : el.role;
  return scrubDesktopText(raw, 40);
}

/**
 * Computes a compact, secret-scrubbed AX element diff summary between two consecutive
 * observations for a grant (`+N added, -M removed` with up to 5 element labels, <= 240 chars).
 */
export function computeAxDiffSummary(
  prev: DesktopElementRef[] | undefined,
  next: DesktopElementRef[],
): string | undefined {
  if (prev === undefined) return undefined;

  const prevCounts = new Map<string, { count: number; label: string }>();
  for (const el of prev) {
    const key = elementDiffKey(el);
    const existing = prevCounts.get(key);
    if (existing) existing.count += 1;
    else prevCounts.set(key, { count: 1, label: elementDiffLabel(el) });
  }

  const nextCounts = new Map<string, { count: number; label: string }>();
  for (const el of next) {
    const key = elementDiffKey(el);
    const existing = nextCounts.get(key);
    if (existing) existing.count += 1;
    else nextCounts.set(key, { count: 1, label: elementDiffLabel(el) });
  }

  let added = 0;
  let removed = 0;
  const labels: string[] = [];

  for (const [key, { count, label }] of nextCounts) {
    const before = prevCounts.get(key)?.count ?? 0;
    if (count > before) {
      added += count - before;
      if (labels.length < MAX_AX_DIFF_LABELS && label) {
        labels.push(`+${label}`);
      }
    }
  }
  for (const [key, { count, label }] of prevCounts) {
    const after = nextCounts.get(key)?.count ?? 0;
    if (count > after) {
      removed += count - after;
      if (labels.length < MAX_AX_DIFF_LABELS && label) {
        labels.push(`-${label}`);
      }
    }
  }

  const base = `+${added} added, -${removed} removed`;
  const raw = labels.length > 0 ? `${base} (${labels.join(', ')})` : base;
  return scrubDesktopText(raw, MAX_AX_DIFF_SUMMARY_CHARS);
}

/**
 * Distinguishes a genuine AX element list (including a genuinely empty window with `axRevision >= 1`)
 * from an unavailable/failed/skipped AX observation (`axRevision <= 0` or `ax_*` omittedReason).
 */
export function isDesktopAxObservationAvailable(opts: {
  includeElements?: boolean;
  fence?: DesktopFrameFence;
  elements?: readonly DesktopElementRef[];
  omittedReason?: string;
}): boolean {
  if (opts.includeElements === false) return false;
  if (!opts.elements) return false;
  if (opts.elements.length > 0) return true;
  if (opts.fence && opts.fence.axRevision <= 0) return false;
  if (opts.omittedReason && /\bax_(?:unavailable|observe_failed|failed|denied|timeout|error)\b/i.test(opts.omittedReason)) {
    return false;
  }
  return true;
}

/**
 * Builds a concise 1-line `now` state summary for model tool results (Jarhead-style),
 * eliminating redundant follow-up verification turns without losing element detail.
 */
export function buildDesktopNowSummary(
  appName: string,
  elements: readonly DesktopElementRef[] | undefined,
  axDiffSummary?: string,
  opts?: { axUnavailable?: boolean },
): string {
  const safeApp = scrubDesktopText(appName || 'Desktop', 64) || 'Desktop';
  if (!elements) {
    const base = opts?.axUnavailable ? `${safeApp} (AX unavailable)` : safeApp;
    return axDiffSummary ? `${base} | ${axDiffSummary}` : base;
  }
  const focused = elements.find((e) => e.focused === true);
  const focusedPart = focused
    ? `, focused: #${focused.n} ${scrubDesktopText(focused.name || focused.role, 40)}`
    : '';
  const base = `${safeApp} (${elements.length} controls${focusedPart})`;
  return axDiffSummary ? `${base} | ${axDiffSummary}` : base;
}

/**
 * Formats an AX element list as compact single-line records (`<n> <Role> "<name>" at <cx>,<cy>`),
 * useful for low-latency local models and compact observation budgets.
 */
export function formatCompactElementLines(
  elements: readonly DesktopElementRef[],
  maxItems = 150,
): string[] {
  const cap = Math.max(0, Math.min(elements.length, maxItems));
  const out: string[] = [];
  for (let i = 0; i < cap; i++) {
    const el = elements[i]!;
    const role = el.role.startsWith('AX') ? el.role.slice(2) : el.role;
    const name = scrubDesktopText(el.name || '', 60).replace(/"/g, "'");
    const cx = Math.round(el.x + el.w * 0.5);
    const cy = Math.round(el.y + el.h * 0.5);
    const flags = `${el.focused === true ? ' [focused]' : ''}${el.enabled === false ? ' [disabled]' : ''}`;
    out.push(`${el.n} ${role} "${name}" at ${cx},${cy}${flags}`);
  }
  return out;
}

export type DesktopStoryboardRecordInput = Omit<DesktopStoryboardEntry, 'id'> & { id?: string };

/**
 * In-memory bounded ring store (max 50 entries per session) for honest Embodied Desktop
 * observations and external actions. Stores ZERO binary screenshot bytes.
 */
export class DesktopStoryboardStore {
  private readonly bySession = new Map<string, DesktopStoryboardEntry[]>();

  record(entry: DesktopStoryboardRecordInput): DesktopStoryboardEntry {
    const sessionId = typeof entry.sessionId === 'string' ? entry.sessionId.trim() : '';
    const grantId = typeof entry.grantId === 'string' ? entry.grantId.trim() : '';
    const id =
      typeof entry.id === 'string' && entry.id.trim()
        ? scrubDesktopText(entry.id, 64)
        : `dstory-${randomUUID().slice(0, 12)}`;
    const appName = scrubDesktopText(String(entry.appName ?? ''), 120) || 'App';
    const bundleId =
      typeof entry.bundleId === 'string' && entry.bundleId.trim()
        ? scrubDesktopText(entry.bundleId, 160)
        : undefined;
    const summary = scrubDesktopText(String(entry.summary ?? ''), 240);
    const frameId =
      typeof entry.frameId === 'string' && entry.frameId.trim()
        ? scrubDesktopText(entry.frameId, 120)
        : undefined;
    const axDiffSummary =
      typeof entry.axDiffSummary === 'string' && entry.axDiffSummary.trim()
        ? scrubDesktopText(entry.axDiffSummary, MAX_AX_DIFF_SUMMARY_CHARS)
        : undefined;
    const actionType =
      typeof entry.actionType === 'string' && entry.actionType.trim()
        ? scrubDesktopText(entry.actionType, 40)
        : undefined;
    const operation =
      typeof entry.operation === 'string' && entry.operation.trim()
        ? scrubDesktopText(entry.operation, 40)
        : undefined;

    const stored: DesktopStoryboardEntry = {
      id,
      sessionId,
      grantId,
      at: typeof entry.at === 'number' && Number.isFinite(entry.at) ? entry.at : Date.now(),
      kind: entry.kind,
      reversibility: entry.reversibility,
      ...(entry.classification !== undefined ? { classification: entry.classification } : {}),
      appName,
      ...(bundleId !== undefined ? { bundleId } : {}),
      ...(entry.posture !== undefined ? { posture: entry.posture } : {}),
      ...(actionType !== undefined ? { actionType } : {}),
      ...(operation !== undefined ? { operation } : {}),
      ...(typeof entry.executedCount === 'number' && Number.isInteger(entry.executedCount) && entry.executedCount >= 0
        ? { executedCount: entry.executedCount }
        : {}),
      ...(typeof entry.elementCount === 'number' && Number.isInteger(entry.elementCount) && entry.elementCount >= 0
        ? { elementCount: entry.elementCount }
        : {}),
      ...(typeof entry.hasScreenshot === 'boolean' ? { hasScreenshot: entry.hasScreenshot } : {}),
      ...(typeof entry.imageBytes === 'number' && Number.isInteger(entry.imageBytes) && entry.imageBytes >= 0
        ? { imageBytes: entry.imageBytes }
        : {}),
      summary,
      ...(frameId !== undefined ? { frameId } : {}),
      ...(axDiffSummary !== undefined ? { axDiffSummary } : {}),
      ...(typeof entry.checkpointTurn === 'number' && Number.isInteger(entry.checkpointTurn)
        ? { checkpointTurn: entry.checkpointTurn }
        : {}),
      ok: Boolean(entry.ok),
    };

    if (sessionId) {
      let ring = this.bySession.get(sessionId);
      if (!ring) {
        ring = [];
        this.bySession.set(sessionId, ring);
      }
      ring.push(stored);
      if (ring.length > MAX_STORYBOARD_ENTRIES_PER_SESSION) {
        ring.splice(0, ring.length - MAX_STORYBOARD_ENTRIES_PER_SESSION);
      }
    }

    return { ...stored };
  }

  list(sessionId: string): DesktopStoryboardEntry[] {
    const clean = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!clean) return [];
    const ring = this.bySession.get(clean);
    return ring ? ring.map((e) => ({ ...e })) : [];
  }

  /**
   * Builds strictly host-owned desktop verification evidence for blind cross-model review.
   * NEVER copies agent-authored prose (`entry.summary`, `action.text`, callout `label`) into the
   * evidence packet, and enforces an optional `maxTimestampMs` upper bound for checkpoint audits.
   */
  buildEvidenceForBlindReview(
    sessionId: string,
    opts?: { maxTimestampMs?: number },
  ): HostDesktopReviewEvidence {
    const maxTs =
      typeof opts?.maxTimestampMs === 'number' && Number.isFinite(opts.maxTimestampMs)
        ? opts.maxTimestampMs
        : undefined;
    const entries = this.list(sessionId)
      .filter((e) => (maxTs !== undefined ? e.at <= maxTs : true))
      .map((e) => {
        const classification: DesktopStoryboardClassification =
          e.classification ??
          (e.reversibility === 'irreversible_external' ? 'irreversible_external' : 'observation');
        const axDiff = e.axDiffSummary ? scrubDesktopText(e.axDiffSummary, MAX_AX_DIFF_SUMMARY_CHARS) : undefined;
        return {
          at: e.at,
          kind: e.kind,
          reversibility: e.reversibility,
          classification,
          appName: scrubDesktopText(e.appName, 120) || 'App',
          ...(e.bundleId ? { bundleId: scrubDesktopText(e.bundleId, 160) } : {}),
          ...(e.posture ? { posture: e.posture } : {}),
          actionType: e.actionType ? scrubDesktopText(e.actionType, 40) : e.kind === 'observation' ? 'observe' : 'act',
          ...(e.operation ? { operation: scrubDesktopText(e.operation, 40) } : {}),
          executedCount: e.executedCount ?? (e.kind === 'observation' ? 0 : e.ok ? 1 : 0),
          ...(e.elementCount !== undefined ? { elementCount: e.elementCount } : {}),
          ...(e.frameId ? { frameId: scrubDesktopText(e.frameId, 120) } : {}),
          ...(e.hasScreenshot !== undefined ? { hasScreenshot: e.hasScreenshot } : {}),
          ...(e.imageBytes !== undefined ? { imageBytes: e.imageBytes } : {}),
          ...(axDiff ? { axDiffSummary: axDiff } : {}),
          outcome: (e.ok ? 'ok' : 'failed') as 'ok' | 'failed',
          ok: e.ok,
        };
      });
    return { entries };
  }

  clear(sessionId: string): void {
    const clean = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!clean) return;
    this.bySession.delete(clean);
  }
}

// ---- Host-Owned Embodied Desktop Agent Controller --------------------------------------

export interface DesktopTargetListEntry extends DesktopTargetInfo {
  granted: boolean;
  grantId?: string;
  posture?: DesktopPosture;
  grantExpiresAt?: number;
  delegatable?: boolean;
  delegatedFromSessionId?: string;
}

interface CachedObserveElements {
  sessionId: string;
  frameId: string;
  capturedAt: number;
  byN: Map<number, DesktopElementRef>;
  windowFrame?: DesktopRect;
}

interface TrackedGrantElements {
  sessionId: string;
  elements: DesktopElementRef[];
}

// ---- In-Memory Ephemeral Approval Crop Cache (ZERO Disk/JSONL/SQLite Persistence) ------

export interface EphemeralApprovalCrop {
  requestId: string;
  sessionId?: string;
  grantId?: string;
  mimeType: ToolAnswerImageMimeType;
  data: Buffer;
  width?: number;
  height?: number;
  createdAt: number;
  expiresAt: number;
}

export interface SetEphemeralApprovalCropInput {
  requestId: string;
  sessionId?: string;
  grantId?: string;
  mimeType: ToolAnswerImageMimeType;
  data: Buffer;
  width?: number;
  height?: number;
  ttlMs?: number;
  now?: number;
}

/**
 * Strictly in-memory bounded cache for cropped mobile/web approval target previews
 * (max 16 entries, 5-minute TTL, max 256 KiB per crop).
 * Cleared immediately on approval resolve, grant revoke, session delete, or emergency stop.
 * NEVER persisted to disk, JSONL, or SQLite.
 */
export class DesktopApprovalCropCache {
  private readonly entries = new Map<string, EphemeralApprovalCrop>();
  private readonly maxEntries: number;
  private readonly defaultTtlMs: number;
  private readonly nowFn: () => number;

  constructor(opts?: { maxEntries?: number; ttlMs?: number; nowFn?: () => number }) {
    this.maxEntries = opts?.maxEntries ?? MAX_EPHEMERAL_APPROVAL_CROPS;
    this.defaultTtlMs = opts?.ttlMs ?? EPHEMERAL_APPROVAL_CROP_TTL_MS;
    this.nowFn = opts?.nowFn ?? (() => Date.now());
  }

  private purgeExpired(now: number): void {
    for (const [id, entry] of this.entries) {
      if (now >= entry.expiresAt) {
        this.entries.delete(id);
      }
    }
  }

  set(input: SetEphemeralApprovalCropInput): EphemeralApprovalCrop {
    const requestId = typeof input.requestId === 'string' ? input.requestId.trim() : '';
    if (!requestId || requestId.length > 128) {
      throw new DesktopControlError(400, 'Provide a valid requestId for the ephemeral approval crop.');
    }
    if (!ALLOWED_IMAGE_MIMES.has(input.mimeType)) {
      throw new DesktopControlError(400, 'Approval crop mimeType must be image/jpeg, image/png, or image/webp.');
    }
    if (!Buffer.isBuffer(input.data) || input.data.byteLength <= 0 || input.data.byteLength > MAX_EPHEMERAL_CROP_BYTES) {
      throw new DesktopControlError(
        413,
        `Approval crop must be between 1 and ${MAX_EPHEMERAL_CROP_BYTES} bytes.`,
      );
    }

    const now = typeof input.now === 'number' && Number.isFinite(input.now) ? input.now : this.nowFn();
    this.purgeExpired(now);

    const ttlMs =
      typeof input.ttlMs === 'number' && Number.isFinite(input.ttlMs)
        ? Math.max(1_000, Math.min(this.defaultTtlMs, Math.round(input.ttlMs)))
        : this.defaultTtlMs;

    this.entries.delete(requestId);
    while (this.entries.size >= this.maxEntries) {
      const oldest = this.entries.keys().next().value;
      if (oldest === undefined) break;
      this.entries.delete(oldest);
    }

    const record: EphemeralApprovalCrop = {
      requestId,
      ...(input.sessionId ? { sessionId: input.sessionId.trim() } : {}),
      ...(input.grantId ? { grantId: input.grantId.trim() } : {}),
      mimeType: input.mimeType,
      data: Buffer.from(input.data),
      ...(typeof input.width === 'number' && Number.isFinite(input.width) && input.width > 0
        ? { width: Math.round(input.width) }
        : {}),
      ...(typeof input.height === 'number' && Number.isFinite(input.height) && input.height > 0
        ? { height: Math.round(input.height) }
        : {}),
      createdAt: now,
      expiresAt: now + ttlMs,
    };
    this.entries.set(requestId, record);
    return record;
  }

  get(requestId: string, now?: number): EphemeralApprovalCrop | undefined {
    const clean = typeof requestId === 'string' ? requestId.trim() : '';
    if (!clean) return undefined;
    const entry = this.entries.get(clean);
    if (!entry) return undefined;
    const ts = typeof now === 'number' && Number.isFinite(now) ? now : this.nowFn();
    if (ts >= entry.expiresAt) {
      this.entries.delete(clean);
      return undefined;
    }
    return entry;
  }

  delete(requestId: string): boolean {
    const clean = typeof requestId === 'string' ? requestId.trim() : '';
    if (!clean) return false;
    return this.entries.delete(clean);
  }

  clearSession(sessionId: string): number {
    const clean = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!clean) return 0;
    let removed = 0;
    for (const [id, entry] of this.entries) {
      if (entry.sessionId === clean) {
        this.entries.delete(id);
        removed += 1;
      }
    }
    return removed;
  }

  clearGrant(grantId: string): number {
    const clean = typeof grantId === 'string' ? grantId.trim() : '';
    if (!clean) return 0;
    let removed = 0;
    for (const [id, entry] of this.entries) {
      if (entry.grantId === clean) {
        this.entries.delete(id);
        removed += 1;
      }
    }
    return removed;
  }

  clearAll(): number {
    const count = this.entries.size;
    this.entries.clear();
    return count;
  }

  size(now?: number): number {
    const ts = typeof now === 'number' && Number.isFinite(now) ? now : this.nowFn();
    this.purgeExpired(ts);
    return this.entries.size;
  }
}

interface TrackedGrantClocks {
  sessionId: string;
  frameId: string;
  recordedAt: number;
  observeStartMs: number;
  frameCapturedMs: number;
  axSnapshotMs: number;
}

export interface DesktopAgentControllerOptions {
  grants: DesktopGrantStore;
  bridge: DesktopBridgeDriver;
  safetyGate?: DesktopSafetyGate;
  storyboard?: DesktopStoryboardStore;
  approvalCrops?: DesktopApprovalCropCache;
  nowFn?: () => number;
  fetchImpl?: typeof fetch;
  /** Optional resolver returning a friendly human-readable device name (e.g. "oskars-mbp-2") for `deviceId`. */
  resolveDeviceLabel?: (deviceId: string) => string | undefined;
  /** Optional resolver returning the preferred connected deviceId for `sessionId`. */
  resolvePreferredDeviceId?: (sessionId: string) => string | undefined;
}

interface DesktopObserveScope {
  id: string;
  deviceId: string;
  posture: DesktopPosture;
  appName: string;
  bundleId?: string;
  pid?: number;
  windowId?: number;
  delegatedFromSessionId?: string;
  /** True when backed by an ephemeral read-only screen observation scope (never grants mutation capability). */
  readOnly: boolean;
  /** True when the scope was auto-resolved/minted for a root `super` session without an explicit grantId. */
  checkFenceDenylist?: boolean;
  verifiedTargets?: DesktopTargetInfo[];
}

export interface DesktopGrantRequestInput {
  posture?: unknown;
  reason?: unknown;
  deviceId?: unknown;
  appName?: unknown;
  bundleId?: unknown;
  pid?: unknown;
  windowId?: unknown;
  ttlMinutes?: unknown;
  delegatable?: unknown;
}

export interface DesktopGrantRequestContext {
  sessionId: string;
  permissionMode: PermissionMode;
  agentLabel?: string;
  parentSessionId?: string;
  isReviewSession?: boolean;
  toolUseId?: string;
  isSessionActive: () => boolean;
  isCancelled?: () => boolean;
  resolvePermissionMode?: () => PermissionMode;
  requestApproval: DesktopApprovalHandler;
  onGrantMinted?: (grant: DesktopGrantRecord, by?: string) => void;
}

const POSTURE_RANK: Record<DesktopPosture, number> = {
  guide: 0,
  app: 1,
  desktop: 2,
};

const MAX_GRANT_REASON_CHARS = 200;
const MIN_GRANT_TTL_MINUTES = 1;
const MAX_GRANT_TTL_MINUTES = 60;
const DEFAULT_GRANT_TTL_MINUTES = 60;

const SYSTEM_DENY_REASONS = new Set([
  'cancelled',
  'denied_by_user',
  'timed_out',
  'emergency_stop',
  'session_exited',
  'session_deleted',
  'session_archived',
  'session_stopped',
  'host_closed',
  'interrupted',
  'tool_call_ended',
  'desktop_mode_disabled',
  'plan_mode_guide_only',
  'device_offline',
  'denied_target',
  'session_inactive',
]);

const USER_REPLIED_PREFIX_RE = /^user\s+replied\s+instead\s+of\s+approving\s*:\s*/i;

function formatGrantDuration(ttlMinutes: number): string {
  if (ttlMinutes === 60) return '1 hr';
  if (ttlMinutes > 60 && ttlMinutes % 60 === 0) return `${ttlMinutes / 60} hr`;
  return `${ttlMinutes} min`;
}

function extractUserDenyMessage(rawReason?: string): string | undefined {
  if (typeof rawReason !== 'string') return undefined;
  const cleaned = stripGrantControlChars(rawReason);
  if (!cleaned) return undefined;
  if (SYSTEM_DENY_REASONS.has(cleaned.toLowerCase())) return undefined;
  const stripped = cleaned.replace(USER_REPLIED_PREFIX_RE, '').trim();
  return stripped || cleaned;
}

function readOnlyObserveScopeId(sessionId: string, deviceId: string): string {
  return `obs-ro-${sessionId}-${deviceId}`;
}

function isAutoGrantId(grantId?: string): boolean {
  if (typeof grantId !== 'string') return true;
  const trimmed = grantId.trim();
  return !trimmed || trimmed.toLowerCase() === 'auto';
}

function stripGrantControlChars(raw: string): string {
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const c = raw.charCodeAt(i);
    if (c >= 0x20 && c !== 0x7f) out += raw[i];
  }
  return out.replace(/\s+/g, ' ').trim();
}

function normalizeTargetAppName(raw: string): string {
  return stripGrantControlChars(raw)
    .toLowerCase()
    .replace(/\.app$/i, '')
    .trim();
}

function truncateLabel(raw: string, maxChars: number): string {
  const clean = stripGrantControlChars(raw);
  return clean.length > maxChars ? `${clean.slice(0, maxChars - 1)}…` : clean;
}

function hasElementRefAction(actions: DesktopActionSpec[]): boolean {
  return actions.some(
    (a) =>
      a.type === 'el_press' ||
      a.type === 'el_type' ||
      a.type === 'el_focus' ||
      (a.type === 'assert_text' && a.ref !== undefined) ||
      (a.type === 'request_focus_escalation' && a.ref !== undefined),
  );
}

function storyboardMetaForAction(action: DesktopActionSpec): {
  kind: DesktopStoryboardKind;
  reversibility: DesktopReversibility;
  classification: DesktopStoryboardClassification;
  operation?: string;
} {
  switch (action.type) {
    case 'el_press':
    case 'el_type':
    case 'el_focus':
    case 'scroll':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
      };
    case 'request_focus_escalation':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
        operation: action.action,
      };
    case 'move':
      return {
        kind: 'external_action',
        reversibility: 'none',
        classification: 'non_destructive',
        operation: action.paced ? 'paced_move' : 'move',
      };
    case 'click':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
        operation: action.button ?? 'left',
      };
    case 'double':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
        operation: 'double',
      };
    case 'drag':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
        operation: 'drag',
      };
    case 'type':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
        operation: 'type',
      };
    case 'press':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
        operation: action.key,
      };
    case 'hold':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
        operation: action.key ?? action.button ?? 'hold',
      };
    case 'release':
      return {
        kind: 'external_action',
        reversibility: 'none',
        classification: 'non_destructive',
        operation: action.releaseAll ? 'release_all' : (action.key ?? action.button ?? 'release'),
      };
    case 'confirm':
      return {
        kind: 'external_action',
        reversibility: 'irreversible_external',
        classification: 'irreversible_external',
        operation: 'confirm',
      };
    case 'callout':
      return {
        kind: 'observation',
        reversibility: 'none',
        classification: 'non_destructive',
        operation: action.kind,
      };
    case 'wait':
      return {
        kind: 'observation',
        reversibility: 'none',
        classification: 'non_destructive',
      };
    case 'scripting':
      return {
        kind: 'observation',
        reversibility: 'none',
        classification: 'observation',
        operation: action.op,
      };
    case 'assert_text':
    case 'wait_for_change':
      return {
        kind: 'observation',
        reversibility: 'none',
        classification: 'observation',
      };
  }
}

function approxImageBytes(image?: ToolAnswerImage): number {
  if (!image?.data) return 0;
  return Math.floor((image.data.length * 3) / 4);
}

function storyboardSummaryForAction(action: DesktopActionSpec): string {
  if (action.type === 'scripting') {
    return `[scripting:${action.op}] ${action.summary}`;
  }
  if (action.type === 'request_focus_escalation') {
    return `[focus_escalation:${action.action}] ${action.summary}`;
  }
  return `[${action.type}] ${action.summary}`;
}

function resolveStepTargetCenter(
  step: DesktopActionSpec,
  obs?: CachedObserveElements,
): { x: number; y: number } | undefined {
  switch (step.type) {
    case 'click':
    case 'double':
    case 'move':
    case 'callout':
      return { x: step.x, y: step.y };
    case 'drag':
      return { x: step.toX, y: step.toY };
    case 'hold':
    case 'scroll':
      if (step.x !== undefined && step.y !== undefined) {
        return { x: step.x, y: step.y };
      }
      return undefined;
    case 'request_focus_escalation': {
      if (step.ref !== undefined) {
        const el = obs?.byN.get(step.ref);
        if (el) return { x: el.x + el.w / 2, y: el.y + el.h / 2 };
      }
      if (step.x !== undefined && step.y !== undefined) {
        return { x: step.x, y: step.y };
      }
      return undefined;
    }
    case 'el_press':
    case 'el_type':
    case 'el_focus': {
      const el = obs?.byN.get(step.ref);
      return el ? { x: el.x + el.w / 2, y: el.y + el.h / 2 } : undefined;
    }
    case 'assert_text': {
      if (step.ref === undefined) return undefined;
      const el = obs?.byN.get(step.ref);
      return el ? { x: el.x + el.w / 2, y: el.y + el.h / 2 } : undefined;
    }
    default:
      return undefined;
  }
}

function buildApprovalCropRect(center: { x: number; y: number }, windowFrame?: DesktopRect): DesktopRect {
  let width = APPROVAL_CROP_WIDTH_PT;
  let height = APPROVAL_CROP_HEIGHT_PT;
  let x = Math.round(center.x - width / 2);
  let y = Math.round(center.y - height / 2);

  if (windowFrame && windowFrame.width > 0 && windowFrame.height > 0) {
    // Clamp the approval preview inside the known window bounds so buttons near edges
    // never produce an out-of-window crop origin that Swift would reject or misinterpret.
    width = Math.max(16, Math.min(APPROVAL_CROP_WIDTH_PT, Math.floor(windowFrame.width)));
    height = Math.max(16, Math.min(APPROVAL_CROP_HEIGHT_PT, Math.floor(windowFrame.height)));
    const minX = Math.ceil(windowFrame.x);
    const maxX = Math.floor(windowFrame.x + windowFrame.width - width);
    const minY = Math.ceil(windowFrame.y);
    const maxY = Math.floor(windowFrame.y + windowFrame.height - height);
    x = Math.round(center.x - width / 2);
    y = Math.round(center.y - height / 2);
    if (maxX >= minX) x = Math.max(minX, Math.min(maxX, x));
    else x = Math.round(windowFrame.x);
    if (maxY >= minY) y = Math.max(minY, Math.min(maxY, y));
    else y = Math.round(windowFrame.y);
  }

  x = Math.max(MIN_DESKTOP_COORD_PT, Math.min(MAX_DESKTOP_COORD_PT, x));
  y = Math.max(MIN_DESKTOP_COORD_PT, Math.min(MAX_DESKTOP_COORD_PT, y));
  return { x, y, width, height };
}

/**
 * Host-owned controller backing `desktop_targets`, `desktop_observe`, and `desktop_act`.
 * Enforces fail-closed human grants, permanent non-interference denylist, Permission Mode × Posture
 * safety gating, per-step TOCTOU revalidation, zero cross-device fallback, and native multimodal images.
 */
export class DesktopAgentController {
  readonly grants: DesktopGrantStore;
  readonly bridge: DesktopBridgeDriver;
  readonly safetyGate: DesktopSafetyGate;
  readonly storyboard: DesktopStoryboardStore;
  readonly approvalCrops?: DesktopApprovalCropCache;
  private readonly nowFn: () => number;
  private readonly fetchImpl?: typeof fetch;
  private readonly resolveDeviceLabel?: (deviceId: string) => string | undefined;
  private readonly resolvePreferredDeviceId?: (sessionId: string) => string | undefined;
  private readonly observedElements = new Map<string, CachedObserveElements>();
  private readonly previousElementsByGrant = new Map<string, TrackedGrantElements>();
  private readonly observeClocksByGrant = new Map<string, TrackedGrantClocks>();
  private readonly grantRequestQueue = new Map<string, Promise<unknown>>();

  constructor(opts: DesktopAgentControllerOptions) {
    this.grants = opts.grants;
    this.bridge = opts.bridge;
    this.safetyGate = opts.safetyGate ?? new DesktopSafetyGate();
    this.storyboard = opts.storyboard ?? new DesktopStoryboardStore();
    this.approvalCrops = opts.approvalCrops;
    this.nowFn = opts.nowFn ?? (() => Date.now());
    this.fetchImpl = opts.fetchImpl;
    this.resolveDeviceLabel = opts.resolveDeviceLabel;
    this.resolvePreferredDeviceId = opts.resolvePreferredDeviceId;
  }

  private friendlyDeviceName(deviceId: string): string {
    const clean = typeof deviceId === 'string' ? deviceId.trim() : '';
    const client = this.bridge.connectedClients().find((c) => c.deviceId === clean);
    const fromClient =
      (client?.label && stripGrantControlChars(client.label)) ||
      (client?.deviceName && stripGrantControlChars(client.deviceName));
    if (fromClient) return fromClient;
    const fromResolver = this.resolveDeviceLabel?.(clean);
    if (fromResolver) {
      const cleaned = stripGrantControlChars(fromResolver);
      if (cleaned) return cleaned;
    }
    if (clean === 'local') return 'this Mac';
    return clean || 'this Mac';
  }

  private formatConnectedDeviceList(connected: DesktopConnectedClientInfo[]): string {
    return connected
      .map((c) => {
        const label = this.friendlyDeviceName(c.deviceId);
        return label !== c.deviceId ? `${label} (${c.deviceId})` : c.deviceId;
      })
      .join(', ');
  }

  private resolveTargetDevice(
    requestedDeviceId: string | undefined,
    sessionId: string,
  ): DesktopConnectedClientInfo {
    const connected = this.bridge.connectedClients();
    if (requestedDeviceId) {
      const cleanReq = requestedDeviceId.trim();
      if (!DESKTOP_DEVICE_ID_RE.test(cleanReq)) {
        throw new DesktopControlError(400, 'Provide a valid deviceId.', 'invalid_device');
      }
      const exact = connected.find((c) => c.deviceId === cleanReq);
      if (!exact || !this.bridge.isConnected(cleanReq)) {
        const suffix =
          connected.length > 0
            ? ` Connected devices: ${this.formatConnectedDeviceList(connected)}.`
            : ' No desktop clients are connected.';
        throw new DesktopControlError(
          503,
          `Desktop execution client "${cleanReq}" is not connected.${suffix}`,
          'device_offline',
        );
      }
      return exact;
    }

    if (connected.length === 0) {
      throw new DesktopControlError(
        503,
        'No Superspace desktop client is connected to the execution bridge. Open the Superspace Mac app first.',
        'device_offline',
      );
    }
    if (connected.length === 1) {
      return connected[0]!;
    }

    const preferredId = this.resolvePreferredDeviceId?.(sessionId)?.trim();
    if (preferredId) {
      const preferred = connected.find((c) => c.deviceId === preferredId);
      if (preferred) return preferred;
    }

    throw new DesktopControlError(
      400,
      `Multiple desktop clients are connected (${this.formatConnectedDeviceList(connected)}). Specify deviceId explicitly.`,
      'ambiguous_device',
    );
  }

  private async resolveExplicitTargetOnDevice(
    deviceId: string,
    opts: {
      appName?: string;
      bundleId?: string;
      pid?: number;
      windowId?: number;
    },
  ): Promise<{
    appName: string;
    bundleId?: string;
    pid?: number;
    windowId?: number;
    windowTitle?: string;
    rawTargets: DesktopTargetInfo[];
  }> {
    const preDenied = isDeniedDesktopTarget(opts.bundleId, opts.appName);
    if (preDenied) {
      throw new DesktopControlError(403, preDenied, 'denied_target');
    }

    const rawTargets = await this.bridge.listTargets(deviceId);
    const normReqApp = opts.appName ? normalizeTargetAppName(opts.appName) : undefined;
    const normReqBundle = opts.bundleId ? opts.bundleId.toLowerCase() : undefined;

    const matches = rawTargets.filter((t) => {
      if (t.deviceId !== deviceId) return false;
      if (opts.windowId !== undefined) {
        return t.windowId === opts.windowId && (opts.pid === undefined || t.pid === opts.pid);
      }
      if (opts.pid !== undefined) {
        return t.pid === opts.pid;
      }
      if (normReqBundle && t.bundleId?.toLowerCase() !== normReqBundle) return false;
      if (normReqApp && normalizeTargetAppName(t.appName) !== normReqApp) return false;
      return Boolean(normReqBundle || normReqApp);
    });

    for (const m of matches) {
      const denied = isDeniedDesktopTarget(m.bundleId, m.appName);
      if (denied) {
        throw new DesktopControlError(403, denied, 'denied_target');
      }
    }

    let resolvedAppName = opts.appName ?? '';
    let resolvedBundleId = opts.bundleId;
    let resolvedPid = opts.pid;
    let resolvedWindowId = opts.windowId;
    let resolvedWindowTitle: string | undefined;

    if (matches.length > 0) {
      const primary = matches[0]!;
      resolvedAppName = primary.appName;
      resolvedBundleId = primary.bundleId ?? opts.bundleId;
      resolvedPid = primary.pid;
      resolvedWindowId =
        opts.windowId !== undefined
          ? primary.windowId
          : matches.length === 1
            ? primary.windowId
            : undefined;
      resolvedWindowTitle =
        opts.windowId !== undefined || matches.length === 1 ? primary.windowTitle : undefined;
    } else if (opts.pid === undefined && opts.windowId === undefined) {
      throw new DesktopControlError(
        404,
        `Target "${opts.appName ?? opts.bundleId}" was not found among open windows on device "${deviceId}". Call desktop_targets first to inspect available targets.`,
        'target_not_found',
      );
    } else if (rawTargets.length > 0) {
      throw new DesktopControlError(
        404,
        `Requested target (${opts.windowId !== undefined ? `windowId=${opts.windowId}` : `pid=${opts.pid}`}) was not found on device "${deviceId}". Call desktop_targets to refresh targets.`,
        'target_not_found',
      );
    } else if (!resolvedAppName) {
      throw new DesktopControlError(
        404,
        `No open targets were found on device "${deviceId}" and appName was not provided.`,
        'target_not_found',
      );
    }

    const postDenied = isDeniedDesktopTarget(resolvedBundleId, resolvedAppName);
    if (postDenied) {
      throw new DesktopControlError(403, postDenied, 'denied_target');
    }

    return {
      appName: resolvedAppName,
      bundleId: resolvedBundleId,
      pid: resolvedPid,
      windowId: resolvedWindowId,
      windowTitle: resolvedWindowTitle,
      rawTargets,
    };
  }

  private async resolveObserveScope(
    sessionId: string,
    input: {
      grantId?: string;
      permissionMode?: PermissionMode;
      deviceId?: string;
      appName?: string;
      pid?: number;
      windowId?: number;
    },
  ): Promise<DesktopObserveScope> {
    if (!isAutoGrantId(input.grantId)) {
      const grant = this.grants.assertGrantById(input.grantId!, sessionId, this.nowFn());
      return {
        id: grant.id,
        deviceId: grant.deviceId,
        posture: grant.posture,
        appName: grant.appName,
        bundleId: grant.bundleId,
        pid: grant.pid,
        windowId: grant.windowId,
        delegatedFromSessionId: grant.delegatedFromSessionId,
        readOnly: false,
      };
    }

    const cleanAppName =
      typeof input.appName === 'string' && stripGrantControlChars(input.appName)
        ? stripGrantControlChars(input.appName).slice(0, 120)
        : undefined;
    if (cleanAppName) {
      const preDenied = isDeniedDesktopTarget(undefined, cleanAppName);
      if (preDenied) {
        throw new DesktopControlError(403, preDenied, 'denied_target');
      }
    }

    let pid: number | undefined;
    if (input.pid !== undefined) {
      if (typeof input.pid !== 'number' || !Number.isInteger(input.pid) || input.pid <= 0) {
        throw new DesktopControlError(400, 'pid must be a positive integer.', 'invalid_pid');
      }
      pid = input.pid;
    }

    let windowId: number | undefined;
    if (input.windowId !== undefined) {
      if (typeof input.windowId !== 'number' || !Number.isInteger(input.windowId) || input.windowId <= 0) {
        throw new DesktopControlError(400, 'windowId must be a positive integer.', 'invalid_window_id');
      }
      windowId = input.windowId;
    }

    const client = this.resolveTargetDevice(input.deviceId, sessionId);
    if (!client.capabilities.screenRecording) {
      const deviceLabel = this.friendlyDeviceName(client.deviceId);
      throw new DesktopControlError(
        403,
        `Screen Recording permission is required on ${deviceLabel} before observing the screen. Grant Screen Recording in Superspace on ${deviceLabel} first.`,
        'screen_recording_required',
      );
    }

    const now = this.nowFn();
    const activeGrants = this.grants.list(sessionId, now);
    const ownLineage = this.grants.getSessionLineage(sessionId);
    const isChildSession = Boolean(ownLineage?.parentSessionId?.trim());
    const baseMode: PermissionMode = input.permissionMode ?? ownLineage?.permissionMode ?? 'default';
    const effectiveMode = this.grants.resolveSessionEffectivePermissionMode(sessionId, baseMode);
    const isRootSuper = effectiveMode === 'super' && !isChildSession;

    const findActiveDesktopGrant = () =>
      activeGrants.find(
        (g) =>
          g.sessionId === sessionId &&
          !g.delegatedFromSessionId &&
          g.deviceId === client.deviceId &&
          g.posture === 'desktop' &&
          g.pid === undefined &&
          g.windowId === undefined,
      );

    const hasExplicitTarget = Boolean(cleanAppName || pid !== undefined || windowId !== undefined);
    if (hasExplicitTarget) {
      const resolved = await this.resolveExplicitTargetOnDevice(client.deviceId, {
        appName: cleanAppName,
        pid,
        windowId,
      });

      // 1. Reuse an existing active direct grant covering this explicit target (app > guide).
      const matchingAppOrGuide = activeGrants
        .filter(
          (g) =>
            g.sessionId === sessionId &&
            !g.delegatedFromSessionId &&
            g.deviceId === client.deviceId &&
            (g.posture === 'app' || g.posture === 'guide') &&
            (g.windowId !== undefined
              ? resolved.windowId !== undefined &&
                g.windowId === resolved.windowId &&
                (g.pid === undefined || resolved.pid === undefined || g.pid === resolved.pid)
              : g.pid !== undefined && resolved.pid !== undefined && g.pid === resolved.pid),
        )
        .sort((a, b) => POSTURE_RANK[b.posture] - POSTURE_RANK[a.posture])[0];
      if (matchingAppOrGuide) {
        return {
          id: matchingAppOrGuide.id,
          deviceId: matchingAppOrGuide.deviceId,
          posture: matchingAppOrGuide.posture,
          appName: matchingAppOrGuide.appName,
          bundleId: matchingAppOrGuide.bundleId,
          pid: matchingAppOrGuide.pid,
          windowId: matchingAppOrGuide.windowId,
          readOnly: false,
          verifiedTargets: resolved.rawTargets,
        };
      }

      // 2. For root `super` sessions, auto-mint an app-scoped `super_session` grant so
      //    `desktop_observe` -> `desktop_point` -> `desktop_act` share the exact same grantId
      //    and `DesktopAXInspector` `(grantId, frameId)` element refs never go stale.
      if (isRootSuper) {
        const superAppGrant = this.grants.grant({
          sessionId,
          deviceId: client.deviceId,
          posture: 'app',
          appName: resolved.appName,
          bundleId: resolved.bundleId,
          pid: resolved.pid,
          windowId: resolved.windowId,
          grantedBy: 'super_session',
          ttlMs: DEFAULT_GRANT_TTL_MINUTES * 60_000,
          now,
        });
        return {
          id: superAppGrant.id,
          deviceId: superAppGrant.deviceId,
          posture: superAppGrant.posture,
          appName: superAppGrant.appName,
          bundleId: superAppGrant.bundleId,
          pid: superAppGrant.pid,
          windowId: superAppGrant.windowId,
          readOnly: false,
          checkFenceDenylist: true,
          verifiedTargets: resolved.rawTargets,
        };
      }

      // 3. Otherwise, if the session already holds a whole-desktop grant on this device, reuse its grantId
      //    while keeping the explicit target window/app scope.
      const existingDesktopGrant = findActiveDesktopGrant();
      if (existingDesktopGrant) {
        return {
          id: existingDesktopGrant.id,
          deviceId: existingDesktopGrant.deviceId,
          posture: existingDesktopGrant.posture,
          appName: resolved.appName,
          bundleId: resolved.bundleId,
          pid: resolved.pid,
          windowId: resolved.windowId,
          readOnly: false,
          verifiedTargets: resolved.rawTargets,
        };
      }

      // 4. Non-super session with no matching grant: ephemeral read-only observation scope.
      return {
        id: readOnlyObserveScopeId(sessionId, client.deviceId),
        deviceId: client.deviceId,
        posture: 'guide',
        appName: resolved.appName,
        bundleId: resolved.bundleId,
        pid: resolved.pid,
        windowId: resolved.windowId,
        readOnly: true,
        checkFenceDenylist: true,
        verifiedTargets: resolved.rawTargets,
      };
    }

    // No explicit target (whole-screen observation):
    // 1. Reuse existing active direct whole-desktop grant if present.
    const existingDesktopGrant = findActiveDesktopGrant();
    if (existingDesktopGrant) {
      return {
        id: existingDesktopGrant.id,
        deviceId: existingDesktopGrant.deviceId,
        posture: existingDesktopGrant.posture,
        appName: existingDesktopGrant.appName,
        bundleId: existingDesktopGrant.bundleId,
        pid: existingDesktopGrant.pid,
        windowId: existingDesktopGrant.windowId,
        readOnly: false,
      };
    }

    // 2. For root `super` sessions when Desktop Mode is enabled, auto-mint the session's
    //    60m `super_session` desktop grant immediately so `observe` -> `point` -> `act`
    //    all share the exact same `grantId` and `(grantId, frameId)` ref table!
    if (isRootSuper && this.grants.isDesktopModeAllowed()) {
      const superDesktopGrant = this.grants.grant({
        sessionId,
        deviceId: client.deviceId,
        posture: 'desktop',
        appName: 'Desktop',
        grantedBy: 'super_session',
        ttlMs: DEFAULT_GRANT_TTL_MINUTES * 60_000,
        now,
      });
      return {
        id: superDesktopGrant.id,
        deviceId: superDesktopGrant.deviceId,
        posture: superDesktopGrant.posture,
        appName: superDesktopGrant.appName,
        readOnly: false,
        checkFenceDenylist: true,
      };
    }

    // 3. Non-super sessions (or `allowDesktopMode === false` without explicit app): ephemeral read-only scope.
    return {
      id: readOnlyObserveScopeId(sessionId, client.deviceId),
      deviceId: client.deviceId,
      posture: 'guide',
      appName: 'Screen',
      readOnly: true,
      checkFenceDenylist: true,
    };
  }

  private async assertReadOnlyFenceNotDenied(
    scope: DesktopObserveScope,
    fence: DesktopFrameFence,
  ): Promise<void> {
    if (!scope.readOnly && !scope.checkFenceDenylist) return;
    if (fence.pid <= 0 && fence.windowId === undefined) return;
    const targets = scope.verifiedTargets ?? (await this.bridge.listTargets(scope.deviceId));
    for (const t of targets) {
      if (t.deviceId !== scope.deviceId) continue;
      const matchesWindow = fence.windowId !== undefined && t.windowId === fence.windowId;
      const matchesPid = fence.pid > 0 && t.pid === fence.pid;
      if (matchesWindow || matchesPid) {
        const denied = isDeniedDesktopTarget(t.bundleId, t.appName);
        if (denied) {
          throw new DesktopControlError(403, denied, 'denied_target');
        }
      }
    }
  }

  private async resolveGrantForAct(
    sessionId: string,
    permissionMode: PermissionMode,
    input: {
      grantId?: string;
      deviceId?: string;
      appName?: string;
      pid?: number;
      windowId?: number;
      frameId?: string;
      actions: unknown;
    },
  ): Promise<DesktopGrantRecord> {
    if (!isAutoGrantId(input.grantId)) {
      return this.grants.assertGrantById(input.grantId!, sessionId, this.nowFn());
    }

    const effectiveMode = this.grants.resolveSessionEffectivePermissionMode(sessionId, permissionMode);
    const ownLineage = this.grants.getSessionLineage(sessionId);
    const isChildSession = Boolean(ownLineage?.parentSessionId?.trim());

    if (effectiveMode === 'plan') {
      throw new DesktopControlError(
        403,
        'Session is in Plan mode: desktop_act cannot mutate the desktop (Plan mode caps posture at "guide").',
        'plan_caps_guide',
      );
    }

    if (effectiveMode !== 'super' || isChildSession) {
      throw new DesktopControlError(
        403,
        'Desktop access denied: call desktop_request_grant first to get user approval before acting on the desktop.',
        'grant_missing',
      );
    }

    const cleanAppName =
      typeof input.appName === 'string' && stripGrantControlChars(input.appName)
        ? stripGrantControlChars(input.appName).slice(0, 120)
        : undefined;
    if (cleanAppName) {
      const preDenied = isDeniedDesktopTarget(undefined, cleanAppName);
      if (preDenied) {
        throw new DesktopControlError(403, preDenied, 'denied_target');
      }
    }

    let pid: number | undefined;
    if (input.pid !== undefined) {
      if (typeof input.pid !== 'number' || !Number.isInteger(input.pid) || input.pid <= 0) {
        throw new DesktopControlError(400, 'pid must be a positive integer.', 'invalid_pid');
      }
      pid = input.pid;
    }

    let windowId: number | undefined;
    if (input.windowId !== undefined) {
      if (typeof input.windowId !== 'number' || !Number.isInteger(input.windowId) || input.windowId <= 0) {
        throw new DesktopControlError(400, 'windowId must be a positive integer.', 'invalid_window_id');
      }
      windowId = input.windowId;
    }

    const client = this.resolveTargetDevice(input.deviceId, sessionId);
    const hasExplicitTarget = Boolean(cleanAppName || pid !== undefined || windowId !== undefined);
    let resolvedTarget:
      | {
          appName: string;
          bundleId?: string;
          pid?: number;
          windowId?: number;
        }
      | undefined;

    if (hasExplicitTarget) {
      resolvedTarget = await this.resolveExplicitTargetOnDevice(client.deviceId, {
        appName: cleanAppName,
        pid,
        windowId,
      });
    }

    const hasRawAction =
      Array.isArray(input.actions) &&
      input.actions.some(
        (a) =>
          a &&
          typeof a === 'object' &&
          !Array.isArray(a) &&
          typeof (a as Record<string, unknown>).type === 'string' &&
          isDesktopRawActionType(((a as Record<string, unknown>).type as string).trim()),
      );

    const allowDesktopMode = this.grants.isDesktopModeAllowed();
    if (!allowDesktopMode && hasRawAction) {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is disabled. Enable Allow Desktop Mode in Superspace Settings first.',
        'desktop_mode_disabled',
      );
    }

    const now = this.nowFn();
    const activeGrants = this.grants.list(sessionId, now);

    // If caller passed a specific frameId without grantId/appName, prefer the active direct grant
    // whose cached observation owns that exact frameId (when its posture supports the requested actions).
    const requestedFrameId =
      typeof input.frameId === 'string' && input.frameId.trim() ? input.frameId.trim() : undefined;
    if (requestedFrameId && !hasExplicitTarget) {
      const frameOwnerGrant = activeGrants.find(
        (g) =>
          g.sessionId === sessionId &&
          !g.delegatedFromSessionId &&
          g.deviceId === client.deviceId &&
          (!hasRawAction || g.posture === 'desktop') &&
          this.getCachedObservation(sessionId, g.id)?.frameId === requestedFrameId,
      );
      if (frameOwnerGrant) return frameOwnerGrant;
    }

    if (allowDesktopMode && (!hasExplicitTarget || hasRawAction)) {
      const existingDesktop = activeGrants.find(
        (g) =>
          g.sessionId === sessionId &&
          !g.delegatedFromSessionId &&
          g.deviceId === client.deviceId &&
          g.posture === 'desktop' &&
          g.pid === undefined &&
          g.windowId === undefined,
      );
      if (existingDesktop) return existingDesktop;
      return this.grants.grant({
        sessionId,
        deviceId: client.deviceId,
        posture: 'desktop',
        appName: 'Desktop',
        grantedBy: 'super_session',
        ttlMs: DEFAULT_GRANT_TTL_MINUTES * 60_000,
        now,
      });
    }

    // App-scoped super session grant (when allowDesktopMode === false, or explicit app target with non-raw actions).
    if (!resolvedTarget) {
      const existingApp = activeGrants.find(
        (g) =>
          g.sessionId === sessionId &&
          !g.delegatedFromSessionId &&
          g.deviceId === client.deviceId &&
          g.posture === 'app',
      );
      if (existingApp) return existingApp;
      throw new DesktopControlError(
        400,
        'Desktop-wide mode is disabled on this host. Specify appName, windowId, or pid to target an app.',
        'target_required',
      );
    }

    const existingMatching = activeGrants.find(
      (g) =>
        g.sessionId === sessionId &&
        !g.delegatedFromSessionId &&
        g.deviceId === client.deviceId &&
        g.posture === 'app' &&
        (g.windowId !== undefined
          ? resolvedTarget.windowId !== undefined &&
            g.windowId === resolvedTarget.windowId &&
            (g.pid === undefined || resolvedTarget.pid === undefined || g.pid === resolvedTarget.pid)
          : g.pid !== undefined && resolvedTarget.pid !== undefined && g.pid === resolvedTarget.pid),
    );
    if (existingMatching) return existingMatching;

    return this.grants.grant({
      sessionId,
      deviceId: client.deviceId,
      posture: 'app',
      appName: resolvedTarget.appName,
      bundleId: resolvedTarget.bundleId,
      pid: resolvedTarget.pid,
      windowId: resolvedTarget.windowId,
      grantedBy: 'super_session',
      ttlMs: DEFAULT_GRANT_TTL_MINUTES * 60_000,
      now,
    });
  }

  /**
   * Returns strictly host-recorded desktop verification evidence for blind cross-model audits.
   * Contains ZERO builder prose and ZERO binary screenshot bytes; supports optional `maxTimestampMs`
   * upper bound for checkpoint-scoped reviews.
   */
  getReviewEvidence(
    sessionId: string,
    opts?: { maxTimestampMs?: number },
  ): HostDesktopReviewEvidence {
    return this.storyboard.buildEvidenceForBlindReview(sessionId, opts);
  }

  /** Clears storyboard records and cached AX element snapshots for a deleted session. */
  clearSession(sessionId: string): void {
    const clean = typeof sessionId === 'string' ? sessionId.trim() : '';
    if (!clean) return;
    this.storyboard.clear(clean);
    this.approvalCrops?.clearSession(clean);
    for (const [grantId, entry] of this.observedElements) {
      if (entry.sessionId === clean) this.observedElements.delete(grantId);
    }
    for (const [grantId, entry] of this.previousElementsByGrant) {
      if (entry.sessionId === clean) this.previousElementsByGrant.delete(grantId);
    }
    for (const [grantId, entry] of this.observeClocksByGrant) {
      if (entry.sessionId === clean) this.observeClocksByGrant.delete(grantId);
    }
  }

  async targets(
    sessionId: string,
    opts?: { deviceId?: string },
  ): Promise<{
    devices: DesktopConnectedClientInfo[];
    targets: DesktopTargetListEntry[];
    grants: ReturnType<DesktopGrantStore['list']>;
  }> {
    const now = this.nowFn();
    const rawTargets = await this.bridge.listTargets(opts?.deviceId);
    const activeGrants = this.grants.list(sessionId, now);

    const targets: DesktopTargetListEntry[] = [];
    for (const t of rawTargets) {
      // Never disclose or allow targeting of permanently denied apps/services.
      if (isDeniedDesktopTarget(t.bundleId, t.appName) !== null) continue;
      const matchingGrant = activeGrants.find(
        (g) =>
          g.deviceId === t.deviceId &&
          ((g.posture === 'desktop' && g.pid === undefined && g.windowId === undefined) ||
            (g.windowId !== undefined
              ? t.windowId === g.windowId && (g.pid === undefined || t.pid === g.pid)
              : g.pid === t.pid)),
      );
      targets.push({
        ...t,
        granted: Boolean(matchingGrant),
        ...(matchingGrant
          ? {
              grantId: matchingGrant.id,
              posture: matchingGrant.posture,
              grantExpiresAt: matchingGrant.expiresAt,
              ...(matchingGrant.delegatable !== undefined ? { delegatable: matchingGrant.delegatable } : {}),
              ...(matchingGrant.delegatedFromSessionId !== undefined
                ? { delegatedFromSessionId: matchingGrant.delegatedFromSessionId }
                : {}),
            }
          : {}),
      });
    }

    return {
      devices: this.bridge.connectedClients(),
      targets,
      grants: activeGrants,
    };
  }

  async observe(
    sessionId: string,
    input: {
      grantId?: string;
      permissionMode?: PermissionMode;
      deviceId?: string;
      appName?: string;
      pid?: number;
      windowId?: number;
      includeScreenshot?: boolean;
      includeElements?: boolean;
      cropRect?: unknown;
      displayId?: unknown;
      isCancelled?: () => boolean;
    },
  ): Promise<ToolAnswer> {
    const scope = await this.resolveObserveScope(sessionId, input);
    const cropRect = input.cropRect !== undefined ? validateDesktopCropRect(input.cropRect) : undefined;
    const displayId = input.displayId !== undefined ? validateDesktopDisplayId(input.displayId) : undefined;
    if (input.isCancelled?.()) {
      return {
        text: JSON.stringify(
          {
            ok: false,
            cancelled: true,
            ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true }),
            deviceId: scope.deviceId,
            reason: 'Desktop observe cancelled because the turn or tool call is no longer active.',
          },
          null,
          2,
        ),
        error: true,
      };
    }
    if (!this.bridge.isConnected(scope.deviceId)) {
      throw new DesktopControlError(
        503,
        `Desktop execution client for device "${scope.deviceId}" is not connected.`,
        'device_offline',
      );
    }

    const hostObserveStartMs = this.nowFn();
    const res = await this.bridge.observe({
      grantId: scope.id,
      deviceId: scope.deviceId,
      posture: scope.posture,
      appName: scope.appName,
      bundleId: scope.bundleId,
      pid: scope.pid,
      windowId: scope.windowId,
      includeScreenshot: input.includeScreenshot !== false,
      includeElements: input.includeElements !== false,
      ...(cropRect ? { cropRect } : {}),
      ...(displayId !== undefined ? { displayId } : {}),
    });
    const hostObserveEndMs = this.nowFn();

    if (input.isCancelled?.()) {
      return {
        text: JSON.stringify(
          {
            ok: false,
            cancelled: true,
            ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true }),
            deviceId: scope.deviceId,
            reason: 'Desktop observe cancelled before returning captured frame.',
          },
          null,
          2,
        ),
        error: true,
      };
    }

    // Fail-closed per-step revalidation RIGHT BEFORE returning screenshots or AX tree!
    if (!scope.readOnly) {
      this.grants.assertGrantById(scope.id, sessionId, this.nowFn());
    } else if (!this.bridge.isConnected(scope.deviceId)) {
      throw new DesktopControlError(
        503,
        `Desktop execution client for device "${scope.deviceId}" disconnected while observing.`,
        'device_offline',
      );
    }
    this.assertFenceMatchesGrant(res.fence, scope);
    await this.assertReadOnlyFenceNotDenied(scope, res.fence);

    const deicticContext = sanitizeDeicticContext(res.deicticContext);
    const yieldFields = parsePhysicalYieldFields(res as unknown as Record<string, unknown>);
    if (!scope.readOnly && yieldFields.physicalYielded === true && scope.posture === 'desktop') {
      this.grants.releasePointerLease(scope.deviceId, sessionId, scope.id, 'physical_yield');
    }

    const elements = parseElements(res.elements);
    const includeElements = input.includeElements !== false;
    const axAvailable = isDesktopAxObservationAvailable({
      includeElements,
      fence: res.fence,
      elements,
      omittedReason: res.omittedReason,
    });
    const prevElements = axAvailable ? this.previousElementsByGrant.get(this.cacheKey(sessionId, scope.id))?.elements : undefined;
    const axDiffSummary = axAvailable ? computeAxDiffSummary(prevElements, elements) : undefined;
    if (axAvailable) {
      this.rememberElementsForDiff(sessionId, scope.id, elements);
    }
    const windowFrame = parseWindowFrame(res.windowFrame);
    this.cacheObservedElements(sessionId, scope.id, res.fence.frameId, elements, windowFrame);
    this.recordObserveClocks(sessionId, scope.id, res.fence.frameId, {
      observeStartMs: parseOptionalTimestamp(res.observeStartMs) ?? hostObserveStartMs,
      frameCapturedMs: parseOptionalTimestamp(res.frameCapturedMs) ?? res.fence.displayTimeMs,
      axSnapshotMs: parseOptionalTimestamp(res.axSnapshotMs) ?? hostObserveEndMs,
    });

    const images = res.image ? sanitizeToolAnswerImages([res.image]) : [];
    const imageBytes = approxImageBytes(images[0]);
    const capturedWidth = parsePositiveDimension(res.capturedWidth ?? images[0]?.width);
    const capturedHeight = parsePositiveDimension(res.capturedHeight ?? images[0]?.height);
    // Only report displayId when the desktop client explicitly confirms which display was captured.
    const resolvedDisplayId =
      typeof res.displayId === 'number' && Number.isInteger(res.displayId) && res.displayId >= 1
        ? res.displayId
        : undefined;

    this.storyboard.record({
      sessionId,
      grantId: scope.id,
      at: this.nowFn(),
      kind: 'observation',
      reversibility: 'none',
      classification: 'observation',
      appName: scope.appName,
      ...(scope.bundleId ? { bundleId: scope.bundleId } : {}),
      posture: scope.posture,
      actionType: 'observe',
      executedCount: 0,
      ...(axAvailable ? { elementCount: elements.length } : {}),
      hasScreenshot: images.length > 0,
      imageBytes,
      summary: axAvailable
        ? `Observed ${scope.appName} (${elements.length} elements)`
        : includeElements
          ? `Observed ${scope.appName} (AX unavailable)`
          : `Observed ${scope.appName} (screenshot only)`,
      frameId: res.fence.frameId,
      ...(axDiffSummary ? { axDiffSummary } : {}),
      ok: true,
    });
    const nowSummary = buildDesktopNowSummary(
      scope.appName,
      axAvailable ? elements : undefined,
      axDiffSummary,
      { axUnavailable: includeElements && !axAvailable },
    );
    const payload: Record<string, unknown> = {
      ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true }),
      deviceId: scope.deviceId,
      posture: scope.posture,
      appName: scope.appName,
      ...(scope.delegatedFromSessionId ? { delegatedFromSessionId: scope.delegatedFromSessionId } : {}),
      now: nowSummary,
      ...(axDiffSummary ? { axDiffSummary } : {}),
      fence: res.fence,
      ...(windowFrame ? { windowFrame } : {}),
      ...(capturedWidth !== undefined ? { capturedWidth } : {}),
      ...(capturedHeight !== undefined ? { capturedHeight } : {}),
      ...(resolvedDisplayId !== undefined ? { displayId: resolvedDisplayId } : {}),
      elements,
      ...(res.omittedReason ? { omittedReason: res.omittedReason } : {}),
      ...(deicticContext ? { deicticContext } : {}),
      ...yieldFields,
    };
    return {
      text: JSON.stringify(payload),
      ...(images.length > 0 ? { images } : {}),
    };
  }

  async act(
    sessionId: string,
    permissionMode: PermissionMode,
    input: {
      grantId?: string;
      deviceId?: string;
      appName?: string;
      pid?: number;
      windowId?: number;
      frameId?: string;
      actions: unknown;
      toolUseId?: string;
      requestApproval?: DesktopApprovalHandler;
      isCancelled?: () => boolean;
    },
  ): Promise<ToolAnswer> {
    const grant = await this.resolveGrantForAct(sessionId, permissionMode, input);
    const effectivePermissionMode = this.grants.resolveEffectivePermissionMode(sessionId, permissionMode, grant);
    const requestedFrameId =
      typeof input.frameId === 'string' && input.frameId.trim() ? input.frameId.trim() : undefined;
    // Strictly match cached observations to THIS exact grant.id so DesktopAXInspector `(grantId, frameId)`
    // element ref tables never diverge from the host cache.
    const cachedObservation = this.getCachedObservation(sessionId, grant.id);
    const matchedObservation =
      cachedObservation && (!requestedFrameId || cachedObservation.frameId === requestedFrameId)
        ? cachedObservation
        : undefined;

    const { effectivePosture, actions, confirmReasons } = this.safetyGate.validateAndGateActions({
      actions: input.actions,
      permissionMode: effectivePermissionMode,
      grantPosture: grant.posture,
      allowDesktopMode: this.grants.isDesktopModeAllowed(),
      grantBundleId: grant.bundleId,
      allowFocusEscalation: grant.allowFocusEscalation,
      allowConfirmGate: typeof input.requestApproval === 'function',
      resolveElement: (ref) => {
        const el = matchedObservation?.byN.get(ref);
        return el ? { role: el.role, name: el.name } : undefined;
      },
    });

    const needsElementFrame = hasElementRefAction(actions);
    if (requestedFrameId !== undefined) {
      if (!cachedObservation || cachedObservation.frameId !== requestedFrameId) {
        throw new DesktopControlError(
          409,
          'Stale or unknown frameId: call desktop_observe again before acting on this window.',
          'stale_target',
        );
      }
    } else if (needsElementFrame && !cachedObservation) {
      throw new DesktopControlError(
        409,
        'Observe the window with desktop_observe first before acting on element references.',
        'stale_target',
      );
    }

    const effectiveFrameId = requestedFrameId ?? cachedObservation?.frameId;

    if (!this.bridge.isConnected(grant.deviceId)) {
      throw new DesktopControlError(
        503,
        `Desktop execution client for device "${grant.deviceId}" is not connected.`,
        'device_offline',
      );
    }

    // Exclusive per-device PhysicalPointerLease mutex for Desktop posture.
    if (effectivePosture === 'desktop') {
      this.grants.acquirePointerLease(grant.deviceId, sessionId, grant.id, undefined, this.nowFn());
    }

    let lastResult: DesktopBridgeActResult | undefined;
    let lastDeicticContext: DesktopDeicticContext | undefined;
    let lastYieldFields: { physicalYielded?: boolean; yieldCooldownMs?: number } = {};
    const completedSummaries: string[] = [];
    const scriptingOutputs: Array<{ op: DesktopScriptingOp; output: DesktopScriptingOutput }> = [];

    const buildCancelledAnswer = (reason: string): ToolAnswer => {
      if (effectivePosture === 'desktop') {
        this.grants.releasePointerLease(grant.deviceId, sessionId, grant.id, 'cancelled');
      }
      return {
        text: JSON.stringify(
          {
            ok: false,
            cancelled: true,
            grantId: grant.id,
            deviceId: grant.deviceId,
            posture: effectivePosture,
            appName: grant.appName,
            ...(grant.delegatedFromSessionId ? { delegatedFromSessionId: grant.delegatedFromSessionId } : {}),
            executedCount: completedSummaries.length,
            completedSummaries,
            summaries: completedSummaries,
            reason,
          },
          null,
          2,
        ),
        error: true,
      };
    };

    let lastStepAxDiff: string | undefined;
    // Execute step-by-step with strict per-step cancellation + grant + pointer-lease + acknowledgement checks!
    for (let i = 0; i < actions.length; i++) {
      const step = actions[i]!;
      if (input.isCancelled?.()) {
        return buildCancelledAnswer(
          `Desktop action batch cancelled before step #${i + 1} because the turn or tool call is no longer active.`,
        );
      }
      const now = this.nowFn();
      const freshGrant = this.grants.assertGrantById(grant.id, sessionId, now);
      const freshMode = this.grants.resolveEffectivePermissionMode(sessionId, permissionMode, freshGrant);
      const freshPosture = this.safetyGate.resolveEffectivePosture(freshMode, freshGrant.posture, {
        allowDesktopMode: this.grants.isDesktopModeAllowed(),
      });
      if (freshPosture !== effectivePosture) {
        if (effectivePosture === 'desktop') {
          this.grants.releasePointerLease(grant.deviceId, sessionId, grant.id, 'posture_changed');
        }
        throw new DesktopControlError(
          403,
          `Desktop effective posture changed from "${effectivePosture}" to "${freshPosture}" mid-batch; aborting remaining steps.`,
          'posture_changed',
        );
      }
      if (effectivePosture === 'desktop') {
        this.grants.assertPointerLease(grant.deviceId, sessionId, grant.id, now);
      }
      if (
        step.type === 'request_focus_escalation' &&
        freshMode !== 'auto' &&
        freshMode !== 'super' &&
        freshGrant.allowFocusEscalation !== true
      ) {
        throw new DesktopControlError(
          403,
          'Focus escalation requires explicit approval on this grant (enable allowFocusEscalation or switch to Auto mode).',
          'needs_focus_escalation_approval',
        );
      }
      const stepMeta = storyboardMetaForAction(step);
      let stepApproved = false;

      // Host-owned Touch ID / Approval Card gate for `confirm` and `Always-Confirm` steps
      // (NEVER auto-approved regardless of permissionMode; hard-denied targets already threw 403 above).
      const confirmReason = confirmReasons.get(i);
      if (confirmReason !== undefined) {
        if (typeof input.requestApproval !== 'function') {
          throw new DesktopControlError(403, confirmReason, 'always_confirm');
        }
        const approvalRequestId = `${HOST_APPROVAL_PREFIX}${randomUUID()}`;
        const targetCenter = resolveStepTargetCenter(step, matchedObservation);
        const targetCropRect = targetCenter
          ? buildApprovalCropRect(targetCenter, matchedObservation?.windowFrame ?? cachedObservation?.windowFrame)
          : undefined;

        let decision: { behavior: 'allow' | 'deny'; by?: string; reason?: string };
        try {
          if (targetCropRect && this.approvalCrops) {
            await this.captureApprovalTargetCrop({
              requestId: approvalRequestId,
              sessionId,
              grant: freshGrant,
              cropRect: targetCropRect,
            });
          }
          if (input.isCancelled?.()) {
            return buildCancelledAnswer(
              `Desktop action batch cancelled before approval for step #${i + 1} because the turn or tool call is no longer active.`,
            );
          }
          const deviceLabel = this.friendlyDeviceName(grant.deviceId);
          const approvalTitle =
            step.type === 'confirm' || freshGrant.posture === 'desktop'
              ? `Confirm action on ${deviceLabel}?`
              : `Confirm action in ${freshGrant.appName}?`;
          const approvalDescription =
            step.type === 'confirm'
              ? step.prompt
              : step.summary;
          const approvalDecisionReason =
            freshGrant.posture === 'desktop'
              ? `${deviceLabel} · Requires confirmation`
              : `${deviceLabel} · ${freshGrant.appName} · Requires confirmation`;
          decision = await input.requestApproval(
            {
              kind: 'permission',
              toolName: 'desktop_act',
              ...(input.toolUseId ? { toolUseId: input.toolUseId } : {}),
              title: approvalTitle,
              description: approvalDescription,
              decisionReason: approvalDecisionReason,
              requiresBiometric: true,
              defaultToNo: true,
              suppressAlwaysAllowRule: true,
              input: {
                action: step.type === 'confirm' ? step.prompt : step.summary,
                target: freshGrant.posture === 'desktop' ? deviceLabel : freshGrant.appName,
                device: deviceLabel,
              },
              since: this.nowFn(),
            },
            { requestId: approvalRequestId },
          );
        } finally {
          this.approvalCrops?.delete(approvalRequestId);
        }

        if (decision.behavior !== 'allow' || input.isCancelled?.()) {
          const denyReason =
            decision.reason ??
            (input.isCancelled?.() ? 'cancelled' : 'denied_by_user');
          const userMessage = extractUserDenyMessage(decision.reason);
          if (effectivePosture === 'desktop') {
            this.grants.releasePointerLease(grant.deviceId, sessionId, grant.id, denyReason);
          }
          this.storyboard.record({
            sessionId,
            grantId: grant.id,
            at: this.nowFn(),
            kind: stepMeta.kind,
            reversibility: stepMeta.reversibility,
            classification: stepMeta.classification,
            appName: grant.appName,
            ...(grant.bundleId ? { bundleId: grant.bundleId } : {}),
            posture: effectivePosture,
            actionType: step.type,
            ...(stepMeta.operation ? { operation: stepMeta.operation } : {}),
            executedCount: 0,
            hasScreenshot: false,
            imageBytes: 0,
            summary: storyboardSummaryForAction(step),
            ok: false,
          });
          return {
            text: JSON.stringify(
              {
                ok: false,
                denied: true,
                ...(input.isCancelled?.() ? { cancelled: true } : {}),
                grantId: grant.id,
                deviceId: grant.deviceId,
                posture: effectivePosture,
                appName: grant.appName,
                ...(grant.delegatedFromSessionId ? { delegatedFromSessionId: grant.delegatedFromSessionId } : {}),
                executedCount: completedSummaries.length,
                completedSummaries,
                summaries: completedSummaries,
                deniedStep: i,
                reason: denyReason,
                ...(userMessage ? { userMessage } : {}),
              },
              null,
              2,
            ),
            error: true,
          };
        }

        // Strict TOCTOU revalidation AFTER human approval before dispatching the action!
        const postApprovalNow = this.nowFn();
        const postGrant = this.grants.assertGrantById(grant.id, sessionId, postApprovalNow);
        const postMode = this.grants.resolveEffectivePermissionMode(sessionId, permissionMode, postGrant);
        const postPosture = this.safetyGate.resolveEffectivePosture(postMode, postGrant.posture, {
          allowDesktopMode: this.grants.isDesktopModeAllowed(),
        });
        if (postPosture !== effectivePosture) {
          if (effectivePosture === 'desktop') {
            this.grants.releasePointerLease(grant.deviceId, sessionId, grant.id, 'posture_changed');
          }
          throw new DesktopControlError(
            403,
            `Desktop effective posture changed from "${effectivePosture}" to "${postPosture}" while awaiting approval; aborting remaining steps.`,
            'posture_changed',
          );
        }
        if (!this.bridge.isConnected(grant.deviceId)) {
          throw new DesktopControlError(
            503,
            `Desktop execution client for device "${grant.deviceId}" disconnected while awaiting approval.`,
            'device_offline',
          );
        }
        if (effectivePosture === 'desktop') {
          this.grants.acquirePointerLease(grant.deviceId, sessionId, grant.id, undefined, postApprovalNow);
        }
        stepApproved = true;
      }

      const wireStep: DesktopBridgeActionStep = stepApproved ? { ...step, approved: true } : step;
      const observeClocks = this.getObserveClocks(sessionId, grant.id, effectiveFrameId);
      const rpcSentMs = this.nowFn();
      const isLastStep = i === actions.length - 1;
      let stepResult: DesktopBridgeActResult;
      try {
        stepResult = await this.bridge.act({
          grantId: grant.id,
          deviceId: grant.deviceId,
          posture: effectivePosture,
          appName: grant.appName,
          bundleId: grant.bundleId,
          pid: grant.pid,
          windowId: grant.windowId,
          ...(effectiveFrameId !== undefined ? { frameId: effectiveFrameId } : {}),
          includePostObserve: isLastStep,
          ...(observeClocks
            ? {
                observeStartMs: observeClocks.observeStartMs,
                frameCapturedMs: observeClocks.frameCapturedMs,
                axSnapshotMs: observeClocks.axSnapshotMs,
              }
            : {}),
          rpcSentMs,
          actions: [wireStep],
        });
      } catch (err) {
        if (input.isCancelled?.()) {
          return buildCancelledAnswer(
            `Desktop action batch cancelled during step #${i + 1} because the turn or tool call is no longer active.`,
          );
        }
        const errCode = err instanceof DesktopControlError ? err.code : undefined;
        if (
          effectivePosture === 'desktop' &&
          (errCode === 'physical_interrupt' ||
            errCode === 'physical_yield' ||
            errCode === 'emergency_stop' ||
            errCode === 'emergency_stopped')
        ) {
          this.grants.releasePointerLease(grant.deviceId, sessionId, grant.id, errCode);
        }
        // Surface grant revocation/expiry immediately if the grant became invalid while the step was in flight.
        this.grants.assertGrantById(grant.id, sessionId, this.nowFn());
        const reason = err instanceof Error ? err.message : String(err);
        this.storyboard.record({
          sessionId,
          grantId: grant.id,
          at: this.nowFn(),
          kind: stepMeta.kind,
          reversibility: stepMeta.reversibility,
          classification: stepMeta.classification,
          appName: grant.appName,
          ...(grant.bundleId ? { bundleId: grant.bundleId } : {}),
          posture: effectivePosture,
          actionType: step.type,
          ...(stepMeta.operation ? { operation: stepMeta.operation } : {}),
          executedCount: 0,
          hasScreenshot: false,
          imageBytes: 0,
          summary: storyboardSummaryForAction(step),
          ok: false,
        });
        return {
          text: JSON.stringify(
            {
              ok: false,
              grantId: grant.id,
              deviceId: grant.deviceId,
              posture: effectivePosture,
              appName: grant.appName,
              ...(grant.delegatedFromSessionId ? { delegatedFromSessionId: grant.delegatedFromSessionId } : {}),
              executedCount: completedSummaries.length,
              completedSummaries,
              summaries: completedSummaries,
              failedStep: i,
              reason,
            },
            null,
            2,
          ),
          error: true,
        };
      }
      lastResult = stepResult;

      const stepDeictic = sanitizeDeicticContext(stepResult?.deicticContext);
      if (stepDeictic) lastDeicticContext = stepDeictic;
      const stepYield = parsePhysicalYieldFields((stepResult ?? {}) as unknown as Record<string, unknown>);
      if (stepYield.physicalYielded !== undefined || stepYield.yieldCooldownMs !== undefined) {
        lastYieldFields = stepYield;
      }
      if (stepYield.physicalYielded === true && effectivePosture === 'desktop') {
        this.grants.releasePointerLease(grant.deviceId, sessionId, grant.id, 'physical_yield');
      }

      const rawExecuted = stepResult?.executedCount;
      const validSingleStepAck =
        typeof rawExecuted === 'number' && Number.isInteger(rawExecuted) && rawExecuted === 1;
      const assertionFailed =
        step.type === 'assert_text' && stepResult?.assertionPassed !== true;
      const stepFailed = stepResult?.ok === false || !validSingleStepAck || assertionFailed;

      if (stepFailed) {
        let reason: string;
        if (assertionFailed) {
          reason =
            stepResult?.error ??
            `Assertion failed at step #${i + 1} ("${step.summary}"): expected text containing "${step.contains}".`;
        } else if (typeof rawExecuted !== 'number' || !Number.isInteger(rawExecuted) || rawExecuted < 0) {
          reason = `Desktop client omitted a valid executedCount acknowledgement for step #${i + 1}.`;
        } else if (rawExecuted !== 1) {
          reason =
            stepResult?.error ??
            `Desktop client reported executedCount=${rawExecuted} (expected 1) for step #${i + 1} ("${step.summary}").`;
        } else {
          reason = stepResult?.error ?? `Desktop client reported failure at step #${i + 1} ("${step.summary}").`;
        }

        let failureFence: DesktopFrameFence | undefined;
        let failureElements: DesktopElementRef[] | undefined;
        let failureAxDiff: string | undefined;
        let failureImages: ToolAnswer['images'] | undefined;
        if (!input.isCancelled?.() && this.grants.hasGrantAccess(grant.id, sessionId, this.nowFn())) {
          if (stepResult?.fence) {
            this.assertFenceMatchesGrant(stepResult.fence, grant);
            failureFence = stepResult.fence;
          }
          failureElements = stepResult?.elements ? parseElements(stepResult.elements) : undefined;
          const failureAxAvailable = isDesktopAxObservationAvailable({
            includeElements: failureElements !== undefined,
            fence: failureFence,
            elements: failureElements,
          });
          if (failureElements && failureAxAvailable) {
            failureAxDiff = computeAxDiffSummary(
              this.previousElementsByGrant.get(this.cacheKey(sessionId, grant.id))?.elements,
              failureElements,
            );
            this.rememberElementsForDiff(sessionId, grant.id, failureElements);
          }
          if (failureFence) {
            this.cacheObservedElements(sessionId, grant.id, failureFence.frameId, failureElements ?? []);
          }
          const imgs = stepResult?.image ? sanitizeToolAnswerImages([stepResult.image]) : [];
          if (imgs.length > 0) failureImages = imgs;
        }

        const failureAxAvailableForStoryboard = isDesktopAxObservationAvailable({
          includeElements: failureElements !== undefined,
          fence: failureFence,
          elements: failureElements,
        });
        this.storyboard.record({
          sessionId,
          grantId: grant.id,
          at: this.nowFn(),
          kind: stepMeta.kind,
          reversibility: stepMeta.reversibility,
          classification: stepMeta.classification,
          appName: grant.appName,
          ...(grant.bundleId ? { bundleId: grant.bundleId } : {}),
          posture: effectivePosture,
          actionType: step.type,
          ...(stepMeta.operation ? { operation: stepMeta.operation } : {}),
          executedCount: 0,
          ...(failureElements && failureAxAvailableForStoryboard ? { elementCount: failureElements.length } : {}),
          hasScreenshot: Boolean(failureImages && failureImages.length > 0),
          imageBytes: approxImageBytes(failureImages?.[0]),
          summary: storyboardSummaryForAction(step),
          ...(failureFence?.frameId ? { frameId: failureFence.frameId } : {}),
          ...(failureAxDiff ? { axDiffSummary: failureAxDiff } : {}),
          ok: false,
        });

        const failurePayload: Record<string, unknown> = {
          ok: false,
          grantId: grant.id,
          deviceId: grant.deviceId,
          posture: effectivePosture,
          appName: grant.appName,
          ...(grant.delegatedFromSessionId ? { delegatedFromSessionId: grant.delegatedFromSessionId } : {}),
          executedCount: completedSummaries.length,
          completedSummaries,
          summaries: completedSummaries,
          failedStep: i,
          reason,
          ...(assertionFailed ? { assertionPassed: false } : {}),
          ...(failureFence ? { fence: failureFence } : {}),
          ...(failureElements ? { elements: failureElements } : {}),
          ...(lastDeicticContext ? { deicticContext: lastDeicticContext } : {}),
          ...lastYieldFields,
        };
        return {
          text: JSON.stringify(failurePayload, null, 2),
          error: true,
          ...(failureImages ? { images: failureImages } : {}),
        };
      }

      let stepAxDiff: string | undefined;
      let stepFrameId: string | undefined;
      let stepElementCount: number | undefined;
      let stepImageBytes = 0;
      let stepHasScreenshot = false;
      if (
        !input.isCancelled?.() &&
        this.grants.hasGrantAccess(grant.id, sessionId, this.nowFn())
      ) {
        if (stepResult.fence) {
          this.assertFenceMatchesGrant(stepResult.fence, grant);
          stepFrameId = stepResult.fence.frameId;
        }
        if (stepResult.elements) {
          const parsedStepElements = parseElements(stepResult.elements);
          const stepAxAvailable = isDesktopAxObservationAvailable({
            includeElements: true,
            fence: stepResult.fence,
            elements: parsedStepElements,
          });
          if (stepAxAvailable) {
            stepElementCount = parsedStepElements.length;
            stepAxDiff = computeAxDiffSummary(
              this.previousElementsByGrant.get(this.cacheKey(sessionId, grant.id))?.elements,
              parsedStepElements,
            );
            if (stepAxDiff) lastStepAxDiff = stepAxDiff;
            this.rememberElementsForDiff(sessionId, grant.id, parsedStepElements);
          }
        }
        if (stepResult.image) {
          const imgs = sanitizeToolAnswerImages([stepResult.image]);
          if (imgs.length > 0) {
            stepHasScreenshot = true;
            stepImageBytes = approxImageBytes(imgs[0]);
          }
        }
      }

      if (step.type === 'scripting' && stepResult.scriptingOutput !== undefined) {
        const safeOutput = sanitizeScriptingOutput(stepResult.scriptingOutput);
        scriptingOutputs.push({ op: step.op, output: safeOutput });
      }

      this.storyboard.record({
        sessionId,
        grantId: grant.id,
        at: this.nowFn(),
        kind: stepMeta.kind,
        reversibility: stepMeta.reversibility,
        classification: stepMeta.classification,
        appName: grant.appName,
        ...(grant.bundleId ? { bundleId: grant.bundleId } : {}),
        posture: effectivePosture,
        actionType: step.type,
        ...(stepMeta.operation ? { operation: stepMeta.operation } : {}),
        executedCount: 1,
        ...(stepElementCount !== undefined ? { elementCount: stepElementCount } : {}),
        hasScreenshot: stepHasScreenshot,
        imageBytes: stepImageBytes,
        summary: storyboardSummaryForAction(step),
        ...(stepFrameId ? { frameId: stepFrameId } : {}),
        ...(stepAxDiff ? { axDiffSummary: stepAxDiff } : {}),
        ok: true,
      });

      completedSummaries.push(step.summary);

      // Human physically outranks agent: stop any remaining batch steps immediately on physical yield.
      if (stepYield.physicalYielded === true) {
        break;
      }
    }

    if (input.isCancelled?.()) {
      return buildCancelledAnswer(
        'Desktop action batch cancelled before returning post-action frame.',
      );
    }

    // Revalidate grant RIGHT BEFORE returning post-action screenshots / AX state!
    this.grants.assertGrantById(grant.id, sessionId, this.nowFn());
    if (lastResult?.fence) {
      this.assertFenceMatchesGrant(lastResult.fence, grant);
    }

    const elements = lastResult?.elements ? parseElements(lastResult.elements) : undefined;
    // Always advance the current valid frame cache when a fresh post-action fence arrives (including
    // screenshot-only fallback frames where `elements` was omitted), keeping the historical AX diff
    // baseline (`previousElementsByGrant`) strictly separate from current frame validity!
    if (lastResult?.fence) {
      this.cacheObservedElements(sessionId, grant.id, lastResult.fence.frameId, elements ?? []);
    }
    if (lastResult?.fence) {
      const postNow = this.nowFn();
      this.recordObserveClocks(sessionId, grant.id, lastResult.fence.frameId, {
        observeStartMs: lastResult.fence.displayTimeMs,
        frameCapturedMs: lastResult.fence.displayTimeMs,
        axSnapshotMs: postNow,
      });
    }

    const images = lastResult?.image ? sanitizeToolAnswerImages([lastResult.image]) : [];
    const stoppedEarlyByYield =
      lastYieldFields.physicalYielded === true && completedSummaries.length < actions.length;
    const postAxAvailable = isDesktopAxObservationAvailable({
      includeElements: elements !== undefined,
      fence: lastResult?.fence,
      elements,
    });
    // Native screenshot-only fallback (`DesktopActionExecutor`) emits a fence with `axRevision: 0`
    // and omits `elements` (or supplies `elements: []`). Surface `(AX unavailable)` consistently
    // for BOTH native fallback shapes, while keeping genuine empty AX (`axRevision >= 1, elements: []`)
    // as `(0 controls)`.
    const postAxUnavailable =
      !postAxAvailable &&
      (elements !== undefined || (lastResult?.fence !== undefined && lastResult.fence.axRevision <= 0));
    const postNowSummary = buildDesktopNowSummary(
      grant.appName,
      postAxAvailable ? elements : undefined,
      postAxAvailable ? lastStepAxDiff : undefined,
      { axUnavailable: postAxUnavailable },
    );
    const payload: Record<string, unknown> = {
      ok: !stoppedEarlyByYield,
      grantId: grant.id,
      deviceId: grant.deviceId,
      posture: effectivePosture,
      appName: grant.appName,
      ...(grant.delegatedFromSessionId ? { delegatedFromSessionId: grant.delegatedFromSessionId } : {}),
      now: postNowSummary,
      ...(lastStepAxDiff ? { axDiffSummary: lastStepAxDiff } : {}),
      executedCount: completedSummaries.length,
      completedSummaries,
      summaries: completedSummaries,
      ...(stoppedEarlyByYield
        ? { reason: 'Stopped remaining desktop actions immediately due to physical user yield.' }
        : {}),
      ...(lastResult?.fence ? { fence: lastResult.fence } : {}),
      ...(elements ? { elements } : {}),
      ...(lastResult?.changed !== undefined ? { changed: lastResult.changed } : {}),
      ...(lastResult?.assertionPassed !== undefined ? { assertionPassed: lastResult.assertionPassed } : {}),
      ...(lastResult?.confirmation !== undefined ? { confirmation: lastResult.confirmation } : {}),
      ...(scriptingOutputs.length > 0
        ? {
            scriptingOutput: scriptingOutputs[scriptingOutputs.length - 1]!.output,
            scriptingOutputs,
          }
        : {}),
      ...(lastDeicticContext ? { deicticContext: lastDeicticContext } : {}),
      ...lastYieldFields,
    };
    return {
      text: JSON.stringify(payload),
      ...(stoppedEarlyByYield ? { error: true } : {}),
      ...(images.length > 0 ? { images } : {}),
    };
  }

  /**
   * Read-only UI coordinate grounding (`desktop_point`), permitted in `guide`, `app`, and `desktop`
   * postures (NEVER injects clicks!).
   * - If `mlxPointerEnabled && mlxPointerURL` is configured, captures a fresh masked frame via
   *   `bridge.observe`, queries `queryLocalMlxPointer`, and verifies grounding within 16pt of live AX elements.
   * - If MLX is not configured or unavailable, seamlessly falls back to native macOS `bridge.point(...)`
   *   (Apple Vision OCR / AX fallback).
   * - Strips ALL binary images — returns compact grounding JSON only (zero images in storyboard/JSONL/SQLite).
   */
  async point(
    sessionId: string,
    input: {
      grantId?: string;
      permissionMode?: PermissionMode;
      deviceId?: string;
      appName?: string;
      pid?: number;
      windowId?: number;
      instruction: string;
      frameId?: string;
      isCancelled?: () => boolean;
    },
  ): Promise<ToolAnswer> {
    const instruction = sanitizePointInstruction(input.instruction);
    const scope = await this.resolveObserveScope(sessionId, input);

    if (input.isCancelled?.()) {
      return {
        text: JSON.stringify(
          {
            ok: false,
            cancelled: true,
            ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true, deviceId: scope.deviceId }),
            reason: 'Desktop point cancelled because the turn or tool call is no longer active.',
          },
          null,
          2,
        ),
        error: true,
      };
    }

    if (!this.bridge.isConnected(scope.deviceId)) {
      throw new DesktopControlError(
        503,
        `Desktop execution client for device "${scope.deviceId}" is not connected.`,
        'device_offline',
      );
    }

    const settings = this.grants.getSettings();
    let observedFrameId: string | undefined =
      typeof input.frameId === 'string' && input.frameId.trim() ? input.frameId.trim() : undefined;
    let observedElements: DesktopElementRef[] | undefined;

    if (settings.mlxPointerEnabled && settings.mlxPointerURL) {
      try {
        const hostObserveStartMs = this.nowFn();
        const obs = await this.bridge.observe({
          grantId: scope.id,
          deviceId: scope.deviceId,
          posture: scope.posture,
          appName: scope.appName,
          bundleId: scope.bundleId,
          pid: scope.pid,
          windowId: scope.windowId,
          includeScreenshot: true,
          includeElements: true,
        });
        const hostObserveEndMs = this.nowFn();

        if (input.isCancelled?.()) {
          return {
            text: JSON.stringify(
              {
                ok: false,
                cancelled: true,
                ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true, deviceId: scope.deviceId }),
                reason: 'Desktop point cancelled before querying local MLX pointer.',
              },
              null,
              2,
            ),
            error: true,
          };
        }

        if (!scope.readOnly) {
          this.grants.assertGrantById(scope.id, sessionId, this.nowFn());
        } else if (!this.bridge.isConnected(scope.deviceId)) {
          throw new DesktopControlError(
            503,
            `Desktop execution client for device "${scope.deviceId}" disconnected while grounding.`,
            'device_offline',
          );
        }
        this.assertFenceMatchesGrant(obs.fence, scope);
        await this.assertReadOnlyFenceNotDenied(scope, obs.fence);
        observedFrameId = obs.fence.frameId;
        observedElements = parseElements(obs.elements);
        const obsWindowFrame = parseWindowFrame(obs.windowFrame);
        this.cacheObservedElements(sessionId, scope.id, obs.fence.frameId, observedElements, obsWindowFrame);
        this.recordObserveClocks(sessionId, scope.id, obs.fence.frameId, {
          observeStartMs: parseOptionalTimestamp(obs.observeStartMs) ?? hostObserveStartMs,
          frameCapturedMs: parseOptionalTimestamp(obs.frameCapturedMs) ?? obs.fence.displayTimeMs,
          axSnapshotMs: parseOptionalTimestamp(obs.axSnapshotMs) ?? hostObserveEndMs,
        });

        const images = obs.image ? sanitizeToolAnswerImages([obs.image]) : [];
        const frameImg = images[0];
        if (frameImg) {
          const capturedWidth = parsePositiveDimension(obs.capturedWidth ?? frameImg.width);
          const capturedHeight = parsePositiveDimension(obs.capturedHeight ?? frameImg.height);
          const windowFrame = parseWindowFrame(obs.windowFrame);
          const predicted = await queryLocalMlxPointer({
            endpointUrl: settings.mlxPointerURL,
            imageBase64: frameImg.data,
            mimeType: frameImg.mimeType,
            width: capturedWidth,
            height: capturedHeight,
            instruction,
            fetchImpl: this.fetchImpl,
          });

          if (input.isCancelled?.()) {
            return {
              text: JSON.stringify(
                {
                  ok: false,
                  cancelled: true,
                  ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true, deviceId: scope.deviceId }),
                  reason: 'Desktop point cancelled before returning grounding result.',
                },
                null,
                2,
              ),
              error: true,
            };
          }

          if (!scope.readOnly) {
            this.grants.assertGrantById(scope.id, sessionId, this.nowFn());
          }
          // Map MLX image pixel coordinates into canonical global Quartz points using actual
          // captured image dimensions + windowFrame (falling back to scaleFactor only when absent).
          const pointCoords = convertImageCoordsToPointSpace(predicted, {
            scaleFactor: obs.fence.scaleFactor,
            capturedWidth,
            capturedHeight,
            windowFrame,
          });
          const verification = verifyGroundingWithinTolerance(
            pointCoords,
            observedElements,
            DEFAULT_GROUNDING_TOLERANCE_PT,
          );

          const result: DesktopPointResult = {
            ok: true,
            ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true, deviceId: scope.deviceId }),
            frameId: obs.fence.frameId,
            x: pointCoords.x,
            y: pointCoords.y,
            confidence: predicted.confidence,
            source: 'mlx_pointer',
            ...(predicted.label ? { label: predicted.label } : {}),
            verifiedWithinPt: verification.verifiedWithinPt,
            ...(verification.matchedElementRef !== undefined ? { matchedRef: verification.matchedElementRef } : {}),
            ...(verification.distancePt !== undefined ? { distancePt: verification.distancePt } : {}),
          };

          this.storyboard.record({
            sessionId,
            grantId: scope.id,
            at: this.nowFn(),
            kind: 'observation',
            reversibility: 'none',
            classification: 'observation',
            appName: scope.appName,
            ...(scope.bundleId ? { bundleId: scope.bundleId } : {}),
            posture: scope.posture,
            actionType: 'point',
            operation: 'mlx_pointer',
            executedCount: 0,
            hasScreenshot: false,
            imageBytes: 0,
            summary: `Grounded point in ${scope.appName} via mlx_pointer`,
            frameId: result.frameId,
            ok: true,
          });

          return { text: JSON.stringify(result, null, 2) };
        }
      } catch (err) {
        // Re-throw authorization / cancellation errors immediately; fall back to native Vision OCR on MLX failure.
        if (
          err instanceof DesktopControlError &&
          (err.code === 'grant_invalid' ||
            err.code === 'grant_missing' ||
            err.code === 'desktop_mode_disabled' ||
            err.code === 'denied_target' ||
            err.code === 'device_mismatch' ||
            err.code === 'pid_mismatch' ||
            err.code === 'window_mismatch' ||
            err.code === 'device_offline')
        ) {
          throw err;
        }
        // Seamless fallback to native macOS `bridge.point(...)` below.
      }
    }

    if (typeof this.bridge.point !== 'function') {
      throw new DesktopControlError(
        501,
        'Desktop point grounding is unavailable: local MLX pointer failed or is disabled, and the connected bridge does not support native point grounding.',
        'point_unavailable',
      );
    }

    const nativeRes = await this.bridge.point({
      grantId: scope.id,
      deviceId: scope.deviceId,
      instruction,
      ...(observedFrameId ? { frameId: observedFrameId } : {}),
      ...(scope.windowId !== undefined ? { windowId: scope.windowId } : {}),
      ...(scope.pid !== undefined ? { pid: scope.pid } : {}),
      posture: scope.posture,
    });

    if (input.isCancelled?.()) {
      return {
        text: JSON.stringify(
          {
            ok: false,
            cancelled: true,
            ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true, deviceId: scope.deviceId }),
            reason: 'Desktop point cancelled before returning native grounding result.',
          },
          null,
          2,
        ),
        error: true,
      };
    }

    if (!scope.readOnly) {
      this.grants.assertGrantById(scope.id, sessionId, this.nowFn());
    } else if (!this.bridge.isConnected(scope.deviceId)) {
      throw new DesktopControlError(
        503,
        `Desktop execution client for device "${scope.deviceId}" disconnected while grounding.`,
        'device_offline',
      );
    }

    // Strictly match cached AX elements to the exact frameId returned by native point grounding!
    const matchedFrameElements = (() => {
      if (observedElements && observedFrameId === nativeRes.frameId) {
        return observedElements;
      }
      const cached = this.getCachedObservation(sessionId, scope.id);
      if (cached && cached.frameId === nativeRes.frameId) {
        return [...cached.byN.values()];
      }
      return [];
    })();
    const verification =
      matchedFrameElements.length > 0
        ? verifyGroundingWithinTolerance(
            { x: nativeRes.x, y: nativeRes.y },
            matchedFrameElements,
            DEFAULT_GROUNDING_TOLERANCE_PT,
          )
        : undefined;

    const source: DesktopPointSource = nativeRes.source === 'ax_fallback' ? 'ax_fallback' : 'vision_ocr';
    const verifiedWithinPt =
      nativeRes.verifiedWithinPt !== undefined ? nativeRes.verifiedWithinPt : verification?.verifiedWithinPt;

    const result: DesktopPointResult = {
      ok: nativeRes.ok,
      ...(!scope.readOnly ? { grantId: scope.id } : { readOnly: true, deviceId: scope.deviceId }),
      frameId: nativeRes.frameId,
      x: nativeRes.x,
      y: nativeRes.y,
      confidence: nativeRes.confidence,
      source,
      ...(nativeRes.matchedText ? { matchedText: nativeRes.matchedText } : {}),
      ...(verifiedWithinPt !== undefined ? { verifiedWithinPt } : {}),
      ...(verification?.matchedElementRef !== undefined ? { matchedRef: verification.matchedElementRef } : {}),
      ...(verification?.distancePt !== undefined ? { distancePt: verification.distancePt } : {}),
    };

    this.storyboard.record({
      sessionId,
      grantId: scope.id,
      at: this.nowFn(),
      kind: 'observation',
      reversibility: 'none',
      classification: 'observation',
      appName: scope.appName,
      ...(scope.bundleId ? { bundleId: scope.bundleId } : {}),
      posture: scope.posture,
      actionType: 'point',
      operation: source,
      executedCount: 0,
      hasScreenshot: false,
      imageBytes: 0,
      summary: `Grounded point in ${scope.appName} via ${source}`,
      frameId: result.frameId,
      ok: result.ok,
    });

    return { text: JSON.stringify(result, null, 2) };
  }

  /**
   * Human-only single-frame `"Peek Live"` snapshot for an active desktop grant.
   * Ephemeral in-memory only — NEVER persisted to disk, storyboard, JSONL, or SQLite.
   */
  async peek(
    grantId: string,
    opts?: { maxBytes?: number },
  ): Promise<DesktopBridgePeekResult> {
    const grant = this.grants.getById(grantId, this.nowFn());
    if (!grant) {
      throw new DesktopControlError(404, 'Desktop grant is missing, expired, or revoked.', 'grant_invalid');
    }
    if (!this.bridge.isConnected(grant.deviceId)) {
      throw new DesktopControlError(
        503,
        `Desktop execution client for device "${grant.deviceId}" is not connected.`,
        'device_offline',
      );
    }
    if (typeof this.bridge.peek !== 'function') {
      throw new DesktopControlError(501, 'Desktop peek is not supported by the connected bridge.', 'peek_unavailable');
    }
    const maxBytes =
      typeof opts?.maxBytes === 'number' && Number.isFinite(opts.maxBytes)
        ? Math.max(1024, Math.min(DEFAULT_PEEK_MAX_BYTES, Math.round(opts.maxBytes)))
        : DEFAULT_PEEK_MAX_BYTES;
    const res = await this.bridge.peek({
      grantId: grant.id,
      deviceId: grant.deviceId,
      posture: grant.posture,
      windowId: grant.windowId,
      pid: grant.pid,
      maxBytes,
    });
    // Fail-closed recheck right before returning frame bytes to the human viewer.
    if (!this.grants.getById(grant.id, this.nowFn())) {
      throw new DesktopControlError(404, 'Desktop grant was revoked while capturing peek snapshot.', 'grant_invalid');
    }
    return res;
  }

  /**
   * Host-enforced Embodied Desktop grant request flow backing `desktop_request_grant`.
   * Serialized per `sessionId` so concurrent identical requests never double-prompt or
   * supersede each other's newly minted grants. Performs strict fail-closed validation BEFORE
   * prompting the human via `ctx.requestApproval`, never auto-approves regardless of session
   * permissionMode, and re-verifies invariants right before prompting and right before minting.
   */
  requestGrant(
    ctx: DesktopGrantRequestContext,
    rawInput: DesktopGrantRequestInput,
  ): Promise<ToolAnswer> {
    const queueKey = typeof ctx.sessionId === 'string' && ctx.sessionId.trim() ? ctx.sessionId.trim() : '__invalid__';
    const prev = this.grantRequestQueue.get(queueKey) ?? Promise.resolve();
    const run = prev.catch(() => {}).then(() => this.requestGrantSerial(ctx, rawInput));
    const tail = run.then(
      () => {},
      () => {},
    );
    this.grantRequestQueue.set(queueKey, tail);
    void tail.finally(() => {
      if (this.grantRequestQueue.get(queueKey) === tail) {
        this.grantRequestQueue.delete(queueKey);
      }
    });
    return run;
  }

  private async requestGrantSerial(
    ctx: DesktopGrantRequestContext,
    rawInput: DesktopGrantRequestInput,
  ): Promise<ToolAnswer> {
    const sessionId = typeof ctx.sessionId === 'string' ? ctx.sessionId.trim() : '';
    if (!sessionId) {
      throw new DesktopControlError(400, 'Provide a valid sessionId.', 'invalid_session');
    }
    if (typeof ctx.parentSessionId === 'string' && ctx.parentSessionId.trim()) {
      throw new DesktopControlError(
        403,
        'Child worker sessions cannot request new desktop grants. Ask your parent session or the user to request or delegate a grant.',
        'child_session_forbidden',
      );
    }
    if (ctx.isReviewSession) {
      throw new DesktopControlError(
        403,
        'Read-only review sessions cannot request desktop grants.',
        'review_session_forbidden',
      );
    }
    if (!ctx.isSessionActive()) {
      throw new DesktopControlError(
        409,
        'Session is not active or has been archived/exited.',
        'session_inactive',
      );
    }

    const posture = rawInput.posture;
    if (posture !== 'guide' && posture !== 'app' && posture !== 'desktop') {
      throw new DesktopControlError(
        400,
        'Desktop grant posture must be "guide", "app", or "desktop".',
        'invalid_posture',
      );
    }

    if (typeof rawInput.reason !== 'string') {
      throw new DesktopControlError(
        400,
        'Provide a plain-English reason (1..200 chars) explaining why desktop access is needed.',
        'invalid_reason',
      );
    }
    const reason = stripGrantControlChars(rawInput.reason);
    if (!reason || reason.length > MAX_GRANT_REASON_CHARS) {
      throw new DesktopControlError(
        400,
        `Reason must be 1..${MAX_GRANT_REASON_CHARS} characters explaining why desktop access is needed.`,
        'invalid_reason',
      );
    }

    let ttlMinutes = DEFAULT_GRANT_TTL_MINUTES;
    if (rawInput.ttlMinutes !== undefined) {
      if (typeof rawInput.ttlMinutes !== 'number' || !Number.isFinite(rawInput.ttlMinutes)) {
        throw new DesktopControlError(400, 'ttlMinutes must be a finite number between 1 and 60.', 'invalid_ttl');
      }
      ttlMinutes = Math.max(MIN_GRANT_TTL_MINUTES, Math.min(MAX_GRANT_TTL_MINUTES, Math.round(rawInput.ttlMinutes)));
    }

    let delegatable = false;
    if (rawInput.delegatable !== undefined) {
      if (typeof rawInput.delegatable !== 'boolean') {
        throw new DesktopControlError(400, 'delegatable must be a boolean.', 'invalid_delegatable');
      }
      delegatable = rawInput.delegatable;
    }
    if (posture === 'desktop' && delegatable) {
      throw new DesktopControlError(
        400,
        'Desktop posture grants cannot be delegated to child worker sessions ("app" or "guide" posture only).',
        'desktop_not_delegatable',
      );
    }

    let requestedDeviceId: string | undefined;
    if (rawInput.deviceId !== undefined) {
      if (typeof rawInput.deviceId !== 'string' || !DESKTOP_DEVICE_ID_RE.test(rawInput.deviceId.trim())) {
        throw new DesktopControlError(400, 'Provide a valid deviceId.', 'invalid_device');
      }
      requestedDeviceId = rawInput.deviceId.trim();
    }

    let requestedAppName: string | undefined;
    if (rawInput.appName !== undefined) {
      if (typeof rawInput.appName !== 'string') {
        throw new DesktopControlError(400, 'appName must be a string.', 'invalid_app_name');
      }
      const cleaned = stripGrantControlChars(rawInput.appName).slice(0, 120);
      if (cleaned) requestedAppName = cleaned;
    }

    let requestedBundleId: string | undefined;
    if (rawInput.bundleId !== undefined) {
      if (typeof rawInput.bundleId !== 'string') {
        throw new DesktopControlError(400, 'bundleId must be a string.', 'invalid_bundle_id');
      }
      const cleaned = stripGrantControlChars(rawInput.bundleId).slice(0, 160);
      if (cleaned) requestedBundleId = cleaned;
    }

    let requestedPid: number | undefined;
    if (rawInput.pid !== undefined) {
      if (typeof rawInput.pid !== 'number' || !Number.isInteger(rawInput.pid) || rawInput.pid <= 0) {
        throw new DesktopControlError(400, 'pid must be a positive integer.', 'invalid_pid');
      }
      requestedPid = rawInput.pid;
    }

    let requestedWindowId: number | undefined;
    if (rawInput.windowId !== undefined) {
      if (typeof rawInput.windowId !== 'number' || !Number.isInteger(rawInput.windowId) || rawInput.windowId <= 0) {
        throw new DesktopControlError(400, 'windowId must be a positive integer.', 'invalid_window_id');
      }
      requestedWindowId = rawInput.windowId;
    }

    const resolveEffectiveMode = (): PermissionMode => {
      const baseMode = ctx.resolvePermissionMode
        ? minPermissionMode(ctx.permissionMode, ctx.resolvePermissionMode())
        : ctx.permissionMode;
      return this.grants.resolveSessionEffectivePermissionMode(sessionId, baseMode);
    };

    if (resolveEffectiveMode() === 'plan' && posture !== 'guide') {
      throw new DesktopControlError(
        403,
        'Session is in Plan mode: only "guide" posture grants may be requested. Switch out of Plan mode to request "app" or "desktop" control.',
        'plan_mode_guide_only',
      );
    }

    if (posture === 'desktop' && !this.grants.getSettings().allowDesktopMode) {
      throw new DesktopControlError(
        403,
        'Desktop-wide posture ("desktop") is disabled on this host. Ask the user to enable Allow Desktop Mode in Settings → Safety & Host first.',
        'desktop_mode_disabled',
      );
    }

    // Fail-closed denylist check BEFORE resolving targets or prompting the user.
    const preDeniedReason = isDeniedDesktopTarget(requestedBundleId, requestedAppName);
    if (preDeniedReason) {
      throw new DesktopControlError(403, preDeniedReason, 'denied_target');
    }

    if (posture !== 'desktop' && !requestedAppName && requestedPid === undefined && requestedWindowId === undefined) {
      throw new DesktopControlError(
        400,
        `For "${posture}" posture, provide appName, windowId, or pid (call desktop_targets first to see open targets).`,
        'target_required',
      );
    }

    // Resolve target connected device cleanly (uses active session device if wired, never falls back silently when ambiguous).
    const resolvedDeviceId = this.resolveTargetDevice(requestedDeviceId, sessionId).deviceId;

    // Cross-check target against live desktop targets so the approval card shows real app/window details
    // and enforces the permanent denylist against real bundleId/appName even when requested by pid/windowId.
    let resolvedAppName = posture === 'desktop' ? 'Desktop' : (requestedAppName ?? '');
    let resolvedBundleId = posture === 'desktop' ? undefined : requestedBundleId;
    let resolvedPid = posture === 'desktop' ? undefined : requestedPid;
    let resolvedWindowId = posture === 'desktop' ? undefined : requestedWindowId;
    let resolvedWindowTitle: string | undefined;
    let liveMatchedWindowIds = new Set<number>();

    if (posture !== 'desktop') {
      const rawTargets = await this.bridge.listTargets(resolvedDeviceId);
      const normReqApp = requestedAppName ? normalizeTargetAppName(requestedAppName) : undefined;
      const normReqBundle = requestedBundleId ? requestedBundleId.toLowerCase() : undefined;

      const matches = rawTargets.filter((t) => {
        if (t.deviceId !== resolvedDeviceId) return false;
        if (requestedWindowId !== undefined) {
          return t.windowId === requestedWindowId && (requestedPid === undefined || t.pid === requestedPid);
        }
        if (requestedPid !== undefined) {
          return t.pid === requestedPid;
        }
        if (normReqBundle && t.bundleId?.toLowerCase() !== normReqBundle) return false;
        if (normReqApp && normalizeTargetAppName(t.appName) !== normReqApp) return false;
        return Boolean(normReqBundle || normReqApp);
      });

      for (const m of matches) {
        const denied = isDeniedDesktopTarget(m.bundleId, m.appName);
        if (denied) {
          throw new DesktopControlError(403, denied, 'denied_target');
        }
      }

      if (matches.length > 0) {
        for (const m of matches) {
          if (typeof m.windowId === 'number') liveMatchedWindowIds.add(m.windowId);
        }
        const primary = matches[0]!;
        resolvedAppName = primary.appName;
        resolvedBundleId = primary.bundleId ?? requestedBundleId;
        resolvedPid = primary.pid;
        // Pin `windowId` ONLY when explicitly requested; app-level grants ("Safari") must survive
        // window switches/reopens instead of failing 2 minutes later with stale_window!
        resolvedWindowId = requestedWindowId !== undefined ? primary.windowId : undefined;
        resolvedWindowTitle = requestedWindowId !== undefined ? primary.windowTitle : undefined;
      } else if (requestedPid === undefined && requestedWindowId === undefined) {
        throw new DesktopControlError(
          404,
          `Target "${requestedAppName ?? requestedBundleId}" was not found among open windows on device "${resolvedDeviceId}". Call desktop_targets first to inspect available targets.`,
          'target_not_found',
        );
      } else if (rawTargets.length > 0) {
        throw new DesktopControlError(
          404,
          `Requested target (${requestedWindowId !== undefined ? `windowId=${requestedWindowId}` : `pid=${requestedPid}`}) was not found on device "${resolvedDeviceId}". Call desktop_targets to refresh targets.`,
          'target_not_found',
        );
      } else if (!resolvedAppName) {
        throw new DesktopControlError(
          404,
          `No open targets were found on device "${resolvedDeviceId}" and appName was not provided.`,
          'target_not_found',
        );
      }

      const postDeniedReason = isDeniedDesktopTarget(resolvedBundleId, resolvedAppName);
      if (postDeniedReason) {
        throw new DesktopControlError(403, postDeniedReason, 'denied_target');
      }
    }

    if (ctx.isCancelled?.()) {
      return { text: JSON.stringify({ granted: false, reason: 'cancelled' }, null, 2) };
    }
    // Re-verify session activity & host policy synchronously AFTER async `listTargets` RPC
    // so archiving, stopping, mode-downgrading, or disabling Desktop Mode mid-lookup never leaves an orphaned approval card.
    if (!ctx.isSessionActive()) {
      return { text: JSON.stringify({ granted: false, reason: 'session_inactive' }, null, 2) };
    }
    if (posture === 'desktop' && !this.grants.getSettings().allowDesktopMode) {
      return { text: JSON.stringify({ granted: false, reason: 'desktop_mode_disabled' }, null, 2) };
    }
    if (resolveEffectiveMode() === 'plan' && posture !== 'guide') {
      return { text: JSON.stringify({ granted: false, reason: 'plan_mode_guide_only' }, null, 2) };
    }
    if (!this.bridge.isConnected(resolvedDeviceId)) {
      return { text: JSON.stringify({ granted: false, reason: 'device_offline' }, null, 2) };
    }

    // If an active direct grant already covers the requested (sessionId, deviceId, posture, target, delegatable),
    // return it immediately without nagging the user.
    const nowBeforePrompt = this.nowFn();
    const activeGrants = this.grants.list(sessionId, nowBeforePrompt);
    const existingGrant = activeGrants.find((g) => {
      if (g.sessionId !== sessionId || g.delegatedFromSessionId) return false;
      if (g.deviceId !== resolvedDeviceId) return false;
      if (POSTURE_RANK[g.posture] < POSTURE_RANK[posture]) return false;
      if (delegatable && g.delegatable !== true) return false;
      if (posture === 'desktop') {
        return g.posture === 'desktop' && g.pid === undefined && g.windowId === undefined;
      }
      if (g.posture === 'desktop' && g.pid === undefined && g.windowId === undefined) {
        return true;
      }
      if (g.windowId !== undefined) {
        const winMatches =
          resolvedWindowId !== undefined
            ? g.windowId === resolvedWindowId
            : liveMatchedWindowIds.has(g.windowId);
        return (
          winMatches &&
          (g.pid === undefined || resolvedPid === undefined || g.pid === resolvedPid)
        );
      }
      return g.pid !== undefined && resolvedPid !== undefined && g.pid === resolvedPid;
    });
    if (existingGrant) {
      return {
        text: JSON.stringify({ granted: true, alreadyActive: true, grant: existingGrant }, null, 2),
      };
    }

    // In explicit root `super` mode (never downgraded by lineage, never bypassed for Hard-Deny or
    // `allowDesktopMode === false`), mint the session grant cleanly without blocking on a redundant popup.
    if (resolveEffectiveMode() === 'super') {
      const superGrant = this.grants.grant({
        sessionId,
        deviceId: resolvedDeviceId,
        posture,
        appName: resolvedAppName,
        bundleId: resolvedBundleId,
        pid: resolvedPid,
        windowId: resolvedWindowId,
        delegatable,
        grantedBy: 'super_session',
        ttlMs: ttlMinutes * 60_000,
        now: this.nowFn(),
      });
      ctx.onGrantMinted?.(superGrant, 'super_session');
      return {
        text: JSON.stringify({ granted: true, autoGranted: true, grant: superGrant }, null, 2),
      };
    }

    // Build calm, Apple-quiet human-facing Approval Card (NEVER auto-approved in normal mode).
    const actor = stripGrantControlChars(ctx.agentLabel ?? '') || 'Ari';
    const deviceLabel = this.friendlyDeviceName(resolvedDeviceId);
    const ttlHuman = formatGrantDuration(ttlMinutes);
    const shortWindowTitle = resolvedWindowTitle ? truncateLabel(resolvedWindowTitle, 60) : undefined;

    const title =
      posture === 'desktop'
        ? `Allow ${actor} to control ${deviceLabel}?`
        : posture === 'app'
          ? `Allow ${actor} in ${resolvedAppName}?`
          : `Allow ${actor} to guide ${resolvedAppName}?`;

    const description =
      reason ||
      (posture === 'desktop'
        ? `Control apps on ${deviceLabel} for this chat`
        : posture === 'app'
          ? `Control ${resolvedAppName} on ${deviceLabel} for this chat`
          : `Highlight elements in ${resolvedAppName} on ${deviceLabel}`);

    const postureHuman =
      posture === 'desktop'
        ? 'Control apps'
        : posture === 'app'
          ? resolvedAppName
          : `Guide ${resolvedAppName}`;

    const decisionReason = [
      deviceLabel,
      postureHuman,
      ttlHuman,
      ...(delegatable ? ['Shared with sub-agents'] : []),
    ].join(' · ');

    const approvalInput: Record<string, unknown> = {
      target:
        posture === 'desktop'
          ? 'All apps'
          : shortWindowTitle
            ? `${resolvedAppName} — ${shortWindowTitle}`
            : resolvedAppName,
      device: deviceLabel,
      duration: ttlHuman,
      reason,
    };

    const decision = await ctx.requestApproval({
      kind: 'permission',
      toolName: 'desktop_request_grant',
      ...(ctx.toolUseId ? { toolUseId: ctx.toolUseId } : {}),
      title,
      description,
      decisionReason,
      requiresBiometric: false,
      defaultToNo: posture === 'desktop',
      suppressAlwaysAllowRule: true,
      input: approvalInput,
      since: this.nowFn(),
    });

    if (decision.behavior !== 'allow') {
      const rawReason = decision.reason ?? (ctx.isCancelled?.() ? 'cancelled' : 'denied_by_user');
      const userMessage = extractUserDenyMessage(decision.reason);
      return {
        text: JSON.stringify(
          {
            granted: false,
            reason: rawReason,
            ...(userMessage
              ? {
                  userMessage,
                  instruction:
                    'The user responded with a message instead of approving. Answer their message directly rather than retrying the grant request.',
                }
              : {}),
          },
          null,
          2,
        ),
      };
    }

    if (ctx.isCancelled?.()) {
      return { text: JSON.stringify({ granted: false, reason: 'cancelled' }, null, 2) };
    }
    // Re-verify session activity & host policy synchronously AFTER async `listTargets` RPC
    // so archiving, stopping, mode-downgrading, or disabling Desktop Mode mid-lookup never leaves an orphaned approval card.
    if (!ctx.isSessionActive()) {
      return { text: JSON.stringify({ granted: false, reason: 'session_inactive' }, null, 2) };
    }
    if (posture === 'desktop' && !this.grants.getSettings().allowDesktopMode) {
      return { text: JSON.stringify({ granted: false, reason: 'desktop_mode_disabled' }, null, 2) };
    }
    if (resolveEffectiveMode() === 'plan' && posture !== 'guide') {
      return { text: JSON.stringify({ granted: false, reason: 'plan_mode_guide_only' }, null, 2) };
    }
    if (!this.bridge.isConnected(resolvedDeviceId)) {
      return { text: JSON.stringify({ granted: false, reason: 'device_offline' }, null, 2) };
    }

    // Re-verify all safety invariants after human approval before minting (TOCTOU protection).
    if (!ctx.isSessionActive()) {
      return { text: JSON.stringify({ granted: false, reason: 'session_inactive' }, null, 2) };
    }
    if (posture === 'desktop' && !this.grants.getSettings().allowDesktopMode) {
      return { text: JSON.stringify({ granted: false, reason: 'desktop_mode_disabled' }, null, 2) };
    }
    if (resolveEffectiveMode() === 'plan' && posture !== 'guide') {
      return { text: JSON.stringify({ granted: false, reason: 'plan_mode_guide_only' }, null, 2) };
    }
    if (!this.bridge.isConnected(resolvedDeviceId)) {
      return { text: JSON.stringify({ granted: false, reason: 'device_offline' }, null, 2) };
    }
    if (isDeniedDesktopTarget(resolvedBundleId, resolvedAppName)) {
      return { text: JSON.stringify({ granted: false, reason: 'denied_target' }, null, 2) };
    }

    const grant = this.grants.grant({
      sessionId,
      deviceId: resolvedDeviceId,
      posture,
      appName: resolvedAppName,
      bundleId: resolvedBundleId,
      pid: resolvedPid,
      windowId: resolvedWindowId,
      delegatable,
      ttlMs: ttlMinutes * 60_000,
      now: this.nowFn(),
    });
    ctx.onGrantMinted?.(grant, decision.by);
    return {
      text: JSON.stringify({ granted: true, grant }, null, 2),
    };
  }

  private async captureApprovalTargetCrop(params: {
    requestId: string;
    sessionId: string;
    grant: DesktopGrantRecord;
    cropRect: DesktopRect;
  }): Promise<void> {
    if (!this.approvalCrops || !this.bridge.isConnected(params.grant.deviceId)) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const obsPromise = this.bridge.observe({
        grantId: params.grant.id,
        deviceId: params.grant.deviceId,
        posture: params.grant.posture,
        appName: params.grant.appName,
        bundleId: params.grant.bundleId,
        pid: params.grant.pid,
        windowId: params.grant.windowId,
        includeScreenshot: true,
        includeElements: false,
        cropRect: params.cropRect,
      });
      const timeoutPromise = new Promise<undefined>((resolve) => {
        timer = setTimeout(() => resolve(undefined), APPROVAL_CROP_TIMEOUT_MS);
        timer.unref?.();
      });
      const res = await Promise.race([obsPromise.catch(() => undefined), timeoutPromise]);
      if (!res?.image) return;
      if (!this.grants.hasGrantAccess(params.grant.id, params.sessionId, this.nowFn())) return;
      this.assertFenceMatchesGrant(res.fence, params.grant);
      const sanitized = sanitizeToolAnswerImages([res.image])[0];
      if (!sanitized) return;
      const data = Buffer.from(sanitized.data, 'base64');
      if (data.byteLength <= 0 || data.byteLength > MAX_EPHEMERAL_CROP_BYTES) return;
      this.approvalCrops.set({
        requestId: params.requestId,
        sessionId: params.sessionId,
        grantId: params.grant.id,
        mimeType: sanitized.mimeType,
        data,
        width: sanitized.width,
        height: sanitized.height,
      });
    } catch {
      // Best-effort only: missing or oversized crop must never block human approval.
    } finally {
      if (timer !== undefined) clearTimeout(timer);
    }
  }

  private recordObserveClocks(
    sessionId: string,
    grantId: string,
    frameId: string,
    clocks: { observeStartMs: number; frameCapturedMs: number; axSnapshotMs: number },
  ): void {
    const key = this.cacheKey(sessionId, grantId);
    this.observeClocksByGrant.delete(key);
    this.observeClocksByGrant.set(key, {
      sessionId,
      frameId,
      recordedAt: this.nowFn(),
      observeStartMs: clocks.observeStartMs,
      frameCapturedMs: clocks.frameCapturedMs,
      axSnapshotMs: clocks.axSnapshotMs,
    });
    if (this.observeClocksByGrant.size > MAX_TRACKED_ELEMENT_GRANTS) {
      const oldest = this.observeClocksByGrant.keys().next().value;
      if (oldest !== undefined) this.observeClocksByGrant.delete(oldest);
    }
  }

  private getObserveClocks(
    sessionId: string,
    grantId: string,
    expectedFrameId?: string,
  ): TrackedGrantClocks | undefined {
    const key = this.cacheKey(sessionId, grantId);
    const entry = this.observeClocksByGrant.get(key);
    if (!entry) return undefined;
    if (this.nowFn() - entry.recordedAt > ELEMENT_CACHE_TTL_MS) {
      this.observeClocksByGrant.delete(key);
      return undefined;
    }
    if (expectedFrameId !== undefined && entry.frameId !== expectedFrameId) {
      return undefined;
    }
    return entry;
  }

  private cacheKey(sessionId: string, grantId: string): string {
    return `${sessionId}\u0000${grantId}`;
  }

  private assertFenceMatchesGrant(
    fence: DesktopFrameFence,
    grant: { deviceId: string; pid?: number; windowId?: number },
  ): void {
    if (fence.deviceId !== grant.deviceId) {
      throw new DesktopControlError(
        502,
        'Desktop frame deviceId mismatch; refusing cross-device disclosure.',
        'device_mismatch',
      );
    }
    if (grant.pid !== undefined && fence.pid !== grant.pid) {
      throw new DesktopControlError(
        502,
        'Desktop frame PID mismatch; refusing cross-process disclosure.',
        'pid_mismatch',
      );
    }
    if (grant.windowId !== undefined && fence.windowId !== undefined && fence.windowId !== grant.windowId) {
      throw new DesktopControlError(
        502,
        'Desktop frame windowId mismatch; refusing cross-window disclosure.',
        'window_mismatch',
      );
    }
  }

  private rememberElementsForDiff(sessionId: string, grantId: string, elements: DesktopElementRef[]): void {
    const key = this.cacheKey(sessionId, grantId);
    this.previousElementsByGrant.delete(key);
    this.previousElementsByGrant.set(key, { sessionId, elements });
    if (this.previousElementsByGrant.size > MAX_TRACKED_ELEMENT_GRANTS) {
      const oldest = this.previousElementsByGrant.keys().next().value;
      if (oldest !== undefined) this.previousElementsByGrant.delete(oldest);
    }
  }

  private cacheObservedElements(
    sessionId: string,
    grantId: string,
    frameId: string,
    elements: DesktopElementRef[],
    windowFrame?: DesktopRect,
  ): void {
    const byN = new Map<number, DesktopElementRef>();
    for (const el of elements) byN.set(el.n, el);
    this.observedElements.set(this.cacheKey(sessionId, grantId), {
      sessionId,
      frameId,
      capturedAt: this.nowFn(),
      byN,
      ...(windowFrame ? { windowFrame } : {}),
    });
  }

  private getCachedObservation(sessionId: string, grantId: string): CachedObserveElements | undefined {
    const key = this.cacheKey(sessionId, grantId);
    const entry = this.observedElements.get(key);
    if (!entry) return undefined;
    if (this.nowFn() - entry.capturedAt > ELEMENT_CACHE_TTL_MS) {
      this.observedElements.delete(key);
      return undefined;
    }
    return entry;
  }
}
