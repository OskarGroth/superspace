// Pluggable local loopback-only MLX pointer grounding client & 16pt AX grounding verifier
// for Superspace Embodied Desktop (Phase 4).
//
// Security invariants:
// - Loopback-only: strictly accepts `http://127.0.0.1:*`, `http://localhost:*`, or `http://[::1]:*`.
// - Rejects non-loopback hosts, non-http schemes, URL credentials, IP encoding tricks, and redirects
//   (`redirect: 'error'`) so masked screen frames can NEVER be exfiltrated to remote endpoints.
// - Pure read-only grounding: returns coordinates + confidence + honest AX verification metadata;
//   never injects clicks or persists screenshots.

import {
  MAX_DESKTOP_COORD_PT,
  MIN_DESKTOP_COORD_PT,
  type DesktopElementRef,
  type DesktopRect,
} from '../shared/types.ts';
import type { ToolAnswerImageMimeType } from './agentTools.ts';
import { DesktopControlError } from './desktopGrants.ts';

export const DEFAULT_MLX_POINTER_TIMEOUT_MS = 8_000;
export const MIN_MLX_POINTER_TIMEOUT_MS = 200;
export const MAX_MLX_POINTER_TIMEOUT_MS = 30_000;
export const DEFAULT_GROUNDING_TOLERANCE_PT = 16;
export const MAX_POINT_INSTRUCTION_CHARS = 300;
export const MAX_POINTER_URL_CHARS = 512;

const RAW_HTTP_HOST_RE = /^http:\/\/([^/?#]+)/i;
const STRICT_LOOPBACK_AUTHORITY_RE = /^(?:127\.0\.0\.1|localhost|\[::1\])(?::(\d{1,5}))?$/i;
const ALLOWED_PARSED_HOSTNAMES = new Set(['127.0.0.1', 'localhost', '[::1]', '::1']);

function stripControlChars(raw: string): string {
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const c = raw.charCodeAt(i);
    if (c >= 0x20 && c !== 0x7f) out += raw[i];
  }
  return out.trim();
}

/**
 * Strictly validates that a local MLX pointer server URL targets loopback HTTP only:
 * `http://127.0.0.1[:port]/...`, `http://localhost[:port]/...`, or `http://[::1][:port]/...`.
 *
 * Rejects any non-loopback host, HTTPS/file/data scheme, embedded credentials, backslashes,
 * or non-canonical IP representations (e.g. hex/octal/decimal loopback encodings) with
 * `DesktopControlError(400, ..., 'loopback_required')`.
 */
export function validateLoopbackPointerURL(rawUrl: unknown): string {
  if (typeof rawUrl !== 'string') {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL must be a loopback http:// URL (127.0.0.1, localhost, or [::1]).',
      'loopback_required',
    );
  }
  const trimmed = rawUrl.trim();
  if (!trimmed || trimmed.length > MAX_POINTER_URL_CHARS) {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL must be a non-empty loopback http:// URL (max 512 chars).',
      'loopback_required',
    );
  }
  for (let i = 0; i < trimmed.length; i++) {
    const c = trimmed.charCodeAt(i);
    if (c < 0x20 || c === 0x7f || trimmed[i] === '\\') {
      throw new DesktopControlError(
        400,
        'Local MLX pointer URL contains forbidden control characters or backslashes.',
        'loopback_required',
      );
    }
  }

  // Validate raw authority BEFORE URL parser normalizes decimal/hex/octal IPs or hides userinfo.
  const rawHostMatch = RAW_HTTP_HOST_RE.exec(trimmed);
  if (!rawHostMatch) {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL must use plain loopback http:// (http://127.0.0.1, http://localhost, or http://[::1]).',
      'loopback_required',
    );
  }
  const rawAuthority = rawHostMatch[1]!;
  if (rawAuthority.includes('@')) {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL must not contain embedded credentials.',
      'loopback_required',
    );
  }
  const authorityMatch = STRICT_LOOPBACK_AUTHORITY_RE.exec(rawAuthority);
  if (!authorityMatch) {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL must target loopback only (http://127.0.0.1, http://localhost, or http://[::1]).',
      'loopback_required',
    );
  }
  if (authorityMatch[1] !== undefined) {
    const portNum = Number(authorityMatch[1]);
    if (!Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
      throw new DesktopControlError(
        400,
        'Local MLX pointer URL port must be between 1 and 65535.',
        'loopback_required',
      );
    }
  }

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL is malformed.',
      'loopback_required',
    );
  }

  if (parsed.protocol !== 'http:') {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL must use plain loopback http://.',
      'loopback_required',
    );
  }
  if (parsed.username || parsed.password) {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL must not contain embedded credentials.',
      'loopback_required',
    );
  }
  if (!ALLOWED_PARSED_HOSTNAMES.has(parsed.hostname.toLowerCase())) {
    throw new DesktopControlError(
      400,
      'Local MLX pointer URL must target loopback only (127.0.0.1, localhost, or [::1]).',
      'loopback_required',
    );
  }

  return parsed.toString();
}

export function sanitizePointInstruction(raw: unknown): string {
  if (typeof raw !== 'string') {
    throw new DesktopControlError(400, 'Provide a non-empty instruction string for desktop_point.');
  }
  const cleaned = stripControlChars(raw).replace(/\s+/g, ' ');
  if (!cleaned) {
    throw new DesktopControlError(400, 'Provide a non-empty instruction string for desktop_point.');
  }
  if (cleaned.length > MAX_POINT_INSTRUCTION_CHARS) {
    throw new DesktopControlError(
      400,
      `desktop_point instruction exceeds ${MAX_POINT_INSTRUCTION_CHARS} characters.`,
    );
  }
  return cleaned;
}

export interface GroundingVerificationResult {
  verifiedWithinPt: boolean;
  matchedElementRef?: number;
  matchedElementName?: string;
  nearestElementRef?: number;
  distancePt?: number;
}

export interface ImageToPointSpaceOptions {
  scaleFactor?: number;
  capturedWidth?: number;
  capturedHeight?: number;
  windowFrame?: DesktopRect;
}

/**
 * Converts MLX predicted image pixel coordinates `(xPx, yPx)` into canonical global Quartz
 * point coordinates `(xPt, yPt)`.
 *
 * When both actual captured image dimensions (`capturedWidth`, `capturedHeight`) and the
 * captured `windowFrame` (`{ x, y, width, height }` in global Quartz points) are supplied,
 * maps proportionally across downscaled Retina captures:
 *   `globalX = windowFrame.x + (px / capturedWidth) * windowFrame.width`
 *   `globalY = windowFrame.y + (py / capturedHeight) * windowFrame.height`
 *
 * Falls back to `scaleFactor` division ONLY when `capturedWidth`/`capturedHeight`/`windowFrame`
 * are unavailable (preserving backwards compatibility with legacy callers/tests).
 */
export function convertImageCoordsToPointSpace(
  coords: { x: number; y: number },
  scaleFactorOrOpts: number | ImageToPointSpaceOptions = 1,
): { x: number; y: number } {
  if (typeof scaleFactorOrOpts === 'object' && scaleFactorOrOpts !== null) {
    const { scaleFactor, capturedWidth, capturedHeight, windowFrame } = scaleFactorOrOpts;
    if (
      windowFrame &&
      typeof windowFrame.x === 'number' &&
      Number.isFinite(windowFrame.x) &&
      typeof windowFrame.y === 'number' &&
      Number.isFinite(windowFrame.y) &&
      typeof windowFrame.width === 'number' &&
      Number.isFinite(windowFrame.width) &&
      windowFrame.width > 0 &&
      typeof windowFrame.height === 'number' &&
      Number.isFinite(windowFrame.height) &&
      windowFrame.height > 0 &&
      typeof capturedWidth === 'number' &&
      Number.isFinite(capturedWidth) &&
      capturedWidth > 0 &&
      typeof capturedHeight === 'number' &&
      Number.isFinite(capturedHeight) &&
      capturedHeight > 0
    ) {
      const globalX = windowFrame.x + (coords.x / capturedWidth) * windowFrame.width;
      const globalY = windowFrame.y + (coords.y / capturedHeight) * windowFrame.height;
      return {
        x: Math.round(globalX * 100) / 100,
        y: Math.round(globalY * 100) / 100,
      };
    }
    const scale =
      typeof scaleFactor === 'number' && Number.isFinite(scaleFactor) && scaleFactor > 0
        ? scaleFactor
        : 1;
    return {
      x: Math.round((coords.x / scale) * 100) / 100,
      y: Math.round((coords.y / scale) * 100) / 100,
    };
  }
  const scale =
    typeof scaleFactorOrOpts === 'number' && Number.isFinite(scaleFactorOrOpts) && scaleFactorOrOpts > 0
      ? scaleFactorOrOpts
      : 1;
  return {
    x: Math.round((coords.x / scale) * 100) / 100,
    y: Math.round((coords.y / scale) * 100) / 100,
  };
}

/**
 * Verifies whether a predicted `(x, y)` coordinate falls inside or within `tolerancePt` (default 16pt)
 * of a live AX element bounding box from `DesktopElementTable`.
 */
export function verifyGroundingWithinTolerance(
  predicted: { x: number; y: number },
  elements: readonly DesktopElementRef[],
  tolerancePt = DEFAULT_GROUNDING_TOLERANCE_PT,
): GroundingVerificationResult {
  if (
    !predicted ||
    typeof predicted.x !== 'number' ||
    !Number.isFinite(predicted.x) ||
    typeof predicted.y !== 'number' ||
    !Number.isFinite(predicted.y)
  ) {
    return { verifiedWithinPt: false };
  }
  const tol = typeof tolerancePt === 'number' && Number.isFinite(tolerancePt) && tolerancePt >= 0
    ? tolerancePt
    : DEFAULT_GROUNDING_TOLERANCE_PT;

  let bestEl: DesktopElementRef | undefined;
  let bestDist = Number.POSITIVE_INFINITY;
  let bestArea = Number.POSITIVE_INFINITY;

  for (const el of elements) {
    if (
      typeof el.x !== 'number' ||
      !Number.isFinite(el.x) ||
      typeof el.y !== 'number' ||
      !Number.isFinite(el.y) ||
      typeof el.w !== 'number' ||
      !Number.isFinite(el.w) ||
      typeof el.h !== 'number' ||
      !Number.isFinite(el.h)
    ) {
      continue;
    }
    const w = Math.max(0, el.w);
    const h = Math.max(0, el.h);
    const dx = Math.max(el.x - predicted.x, 0, predicted.x - (el.x + w));
    const dy = Math.max(el.y - predicted.y, 0, predicted.y - (el.y + h));
    const dist = Math.hypot(dx, dy);
    const area = w * h;

    if (
      dist < bestDist - 1e-6 ||
      (Math.abs(dist - bestDist) <= 1e-6 &&
        (area < bestArea - 1e-6 || (Math.abs(area - bestArea) <= 1e-6 && (!bestEl || el.n < bestEl.n))))
    ) {
      bestEl = el;
      bestDist = dist;
      bestArea = area;
    }
  }

  if (!bestEl) {
    return { verifiedWithinPt: false };
  }

  const roundedDist = Math.round(bestDist * 100) / 100;
  if (bestDist <= tol) {
    return {
      verifiedWithinPt: true,
      matchedElementRef: bestEl.n,
      ...(bestEl.name ? { matchedElementName: bestEl.name } : {}),
      distancePt: roundedDist,
    };
  }

  return {
    verifiedWithinPt: false,
    nearestElementRef: bestEl.n,
    distancePt: roundedDist,
  };
}

export interface QueryLocalMlxPointerParams {
  endpointUrl: string;
  imageBase64: string;
  mimeType: ToolAnswerImageMimeType;
  width?: number;
  height?: number;
  instruction: string;
  timeoutMs?: number;
  /** Optional dependency injection for tests (defaults to global `fetch`). */
  fetchImpl?: typeof fetch;
}

export interface LocalMlxPointerPrediction {
  x: number;
  y: number;
  confidence: number;
  label?: string;
}

function clampConfidence(raw: unknown): number {
  if (typeof raw !== 'number' || !Number.isFinite(raw)) return 0.5;
  return Math.max(0, Math.min(1, Math.round(raw * 1000) / 1000));
}

function extractPointFromObject(
  obj: Record<string, unknown>,
  dims: { width?: number; height?: number },
): LocalMlxPointerPrediction | null {
  let rawX: unknown = obj.x;
  let rawY: unknown = obj.y;

  if (
    (rawX === undefined || rawY === undefined) &&
    obj.point &&
    typeof obj.point === 'object' &&
    !Array.isArray(obj.point)
  ) {
    const pt = obj.point as Record<string, unknown>;
    rawX = pt.x;
    rawY = pt.y;
  }

  if (
    (rawX === undefined || rawY === undefined) &&
    Array.isArray(obj.coordinates) &&
    obj.coordinates.length >= 2
  ) {
    rawX = obj.coordinates[0];
    rawY = obj.coordinates[1];
  }

  if (typeof rawX !== 'number' || !Number.isFinite(rawX) || typeof rawY !== 'number' || !Number.isFinite(rawY)) {
    return null;
  }

  let x = rawX;
  let y = rawY;
  const isImplicitNormalized =
    obj.normalized !== false &&
    dims.width !== undefined &&
    dims.height !== undefined &&
    dims.width > 1 &&
    dims.height > 1 &&
    x >= 0 &&
    x <= 1 &&
    y >= 0 &&
    y <= 1;
  if ((obj.normalized === true || isImplicitNormalized) && dims.width && dims.height) {
    x = x * dims.width;
    y = y * dims.height;
  }
  if (
    x < MIN_DESKTOP_COORD_PT ||
    x > MAX_DESKTOP_COORD_PT ||
    y < MIN_DESKTOP_COORD_PT ||
    y > MAX_DESKTOP_COORD_PT
  ) {
    return null;
  }

  const rawLabel =
    typeof obj.label === 'string'
      ? obj.label
      : typeof obj.matchedText === 'string'
        ? obj.matchedText
        : undefined;
  const label = rawLabel ? stripControlChars(rawLabel).slice(0, 120) : undefined;

  return {
    x: Math.round(x * 100) / 100,
    y: Math.round(y * 100) / 100,
    confidence: clampConfidence(obj.confidence ?? obj.score),
    ...(label ? { label } : {}),
  };
}

function parseMlxPointerPayload(
  raw: unknown,
  dims: { width?: number; height?: number },
): LocalMlxPointerPrediction {
  if (raw && typeof raw === 'object' && !Array.isArray(raw)) {
    const obj = raw as Record<string, unknown>;
    const direct = extractPointFromObject(obj, dims);
    if (direct) return direct;

    // OpenAI-compatible chat completion envelope: { choices: [{ message: { content } }] }
    if (Array.isArray(obj.choices) && obj.choices.length > 0) {
      const first = obj.choices[0] as Record<string, unknown> | undefined;
      const msg = first?.message as Record<string, unknown> | undefined;
      const content = typeof msg?.content === 'string' ? msg.content.trim() : '';
      if (content) {
        const jsonMatch = /\{[\s\S]*\}/.exec(content);
        if (jsonMatch) {
          try {
            const parsed = JSON.parse(jsonMatch[0]) as Record<string, unknown>;
            const fromChoice = extractPointFromObject(parsed, dims);
            if (fromChoice) return fromChoice;
          } catch {
            // Fall through to error below.
          }
        }
      }
    }
  }
  throw new DesktopControlError(
    502,
    'Local MLX pointer server returned an invalid grounding response (expected finite x and y coordinates).',
    'mlx_pointer_invalid_response',
  );
}

/**
 * Queries a local loopback-only MLX pointer server (e.g. Dexter-1 0.8B or OpenAI-compatible
 * local vision-grounding server) with strict redirect blocking (`redirect: 'error'`) and
 * bounded timeout.
 */
export async function queryLocalMlxPointer(
  params: QueryLocalMlxPointerParams,
): Promise<LocalMlxPointerPrediction> {
  const safeUrl = validateLoopbackPointerURL(params.endpointUrl);
  const instruction = sanitizePointInstruction(params.instruction);
  if (typeof params.imageBase64 !== 'string' || !params.imageBase64) {
    throw new DesktopControlError(400, 'queryLocalMlxPointer requires a non-empty base64 image.');
  }

  const rawTimeout =
    typeof params.timeoutMs === 'number' && Number.isFinite(params.timeoutMs)
      ? Math.round(params.timeoutMs)
      : DEFAULT_MLX_POINTER_TIMEOUT_MS;
  const timeoutMs = Math.max(MIN_MLX_POINTER_TIMEOUT_MS, Math.min(MAX_MLX_POINTER_TIMEOUT_MS, rawTimeout));

  const parsedUrl = new URL(safeUrl);
  const isOpenAIChatEndpoint = /\/chat\/completions\/?$/i.test(parsedUrl.pathname);

  const payload = isOpenAIChatEndpoint
    ? {
        temperature: 0,
        max_tokens: 128,
        messages: [
          {
            role: 'system',
            content:
              'Return ONLY a compact JSON object {"x": number, "y": number, "confidence": number, "label": string} pointing to the requested UI target.',
          },
          {
            role: 'user',
            content: [
              { type: 'text', text: instruction },
              {
                type: 'image_url',
                image_url: { url: `data:${params.mimeType};base64,${params.imageBase64}` },
              },
            ],
          },
        ],
      }
    : {
        instruction,
        image: params.imageBase64,
        imageBase64: params.imageBase64,
        mimeType: params.mimeType,
        ...(params.width !== undefined ? { width: params.width } : {}),
        ...(params.height !== undefined ? { height: params.height } : {}),
      };

  const fetchFn = params.fetchImpl ?? fetch;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  timer.unref?.();

  try {
    const response = await fetchFn(safeUrl, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        accept: 'application/json',
      },
      body: JSON.stringify(payload),
      redirect: 'error',
      signal: controller.signal,
    });

    if (response.status >= 300 && response.status < 400) {
      throw new DesktopControlError(
        502,
        'Local MLX pointer server attempted an HTTP redirect, which is forbidden.',
        'mlx_pointer_redirect_blocked',
      );
    }
    if (!response.ok) {
      throw new DesktopControlError(
        502,
        `Local MLX pointer server returned HTTP ${response.status}.`,
        'mlx_pointer_http_error',
      );
    }

    const rawJson: unknown = await response.json();
    return parseMlxPointerPayload(rawJson, { width: params.width, height: params.height });
  } catch (err) {
    if (err instanceof DesktopControlError) throw err;
    if (err instanceof Error && err.name === 'AbortError') {
      throw new DesktopControlError(
        504,
        `Local MLX pointer server timed out after ${timeoutMs}ms.`,
        'mlx_pointer_timeout',
      );
    }
    throw new DesktopControlError(
      502,
      `Local MLX pointer request failed: ${err instanceof Error ? err.message : String(err)}`,
      'mlx_pointer_unavailable',
    );
  } finally {
    clearTimeout(timer);
  }
}
