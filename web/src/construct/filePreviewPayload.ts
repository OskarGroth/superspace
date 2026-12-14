import {
  FILE_PREVIEW_KINDS,
  type FilePreviewKind,
  type FilePreviewTarget,
} from '../../../shared/types.ts';

export interface ParsedFileTarget extends FilePreviewTarget {
  startLine?: number;
  endLine?: number;
  /** When true (e.g. code-search jump), render text/HTML/SVG/Mermaid as escaped source so line highlights work safely. */
  viewSource?: boolean;
}

const VALID_KINDS = new Set<string>(FILE_PREVIEW_KINDS);

function parsePositiveInt(v: unknown): number | undefined {
  if (typeof v !== 'number' || !Number.isInteger(v) || v < 1 || v > 1_000_000) return undefined;
  return v;
}

/** Safely parses a `file` artifact's JSON content payload into a `ParsedFileTarget`. */
export function parseFilePreviewPayload(content?: string): ParsedFileTarget | undefined {
  if (!content) return undefined;
  let parsed: unknown;
  try {
    parsed = JSON.parse(content);
  } catch {
    return undefined;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return undefined;
  const rec = parsed as Record<string, unknown>;
  const path = typeof rec.path === 'string' ? rec.path.trim() : '';
  if (!path) return undefined;

  const kind =
    typeof rec.kind === 'string' && VALID_KINDS.has(rec.kind)
      ? (rec.kind as FilePreviewKind)
      : undefined;
  const mime = typeof rec.mime === 'string' && rec.mime.trim() ? rec.mime.trim() : undefined;
  const startLine = parsePositiveInt(rec.startLine);
  const rawEnd = parsePositiveInt(rec.endLine);
  const endLine = startLine && rawEnd && rawEnd >= startLine ? rawEnd : startLine;
  const viewSource = rec.viewSource === true;

  return {
    path,
    ...(kind ? { kind } : {}),
    ...(mime ? { mime } : {}),
    ...(startLine ? { startLine } : {}),
    ...(endLine ? { endLine } : {}),
    ...(viewSource ? { viewSource: true } : {}),
  };
}
