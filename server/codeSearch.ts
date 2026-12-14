// Hardened, read-only pure-Node literal workspace code search for `GET /api/sessions/:id/search`.
//
// Security & performance invariants:
// - Strictly confined to the session's canonicalized `cwd` via `findFiles` + `resolveWorkspaceFile`
//   (inherits O_NOFOLLOW_ANY symlink rejection, `.git`/`.env`/`.codex`/`.claude`/`.gemini`/`.pem`/`.key`
//   and `guardedDirs` credential blocking, and handle-bound reads with zero TOCTOU re-opens).
// - Zero subprocess/shell spawning, zero regex ReDoS (strictly literal case-insensitive matching).
// - Strictly bounded: query 2..120 chars, <= 256 KiB read per file, binary NUL-byte files skipped,
//   <= 3 matches per file, <= 50 total matches, <= 750 ms wall-clock deadline.
// - Previews strip C0/C1 controls (including U+009B CSI) and Unicode Bidi overrides (U+202E, etc.).

import type { WorkspaceSearchMatch, WorkspaceSearchResult } from '../shared/types.ts';
import { resolveWorkspaceFile } from './filePreview.ts';
import { findFiles } from './files.ts';

const MIN_QUERY_LEN = 2;
const MAX_QUERY_LEN = 120;
const DEFAULT_LIMIT = 30;
const MAX_LIMIT = 50;
const MAX_MATCHES_PER_FILE = 3;
const MAX_FILE_BYTES = 256 * 1024;
const MAX_FILES_SCANNED = 1_500;
const DEFAULT_TIMEOUT_MS = 750;
const MAX_PREVIEW_CHARS = 160;
const BATCH_SIZE = 12;

// Strip C0, DEL, C1 (including U+009B CSI), and Unicode Bidi override/isolate controls.
// eslint-disable-next-line no-control-regex
const UNSAFE_CONTROLS_RE = /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g;

function sanitizePreview(line: string, matchIndex: number, queryLen: number): string {
  const expanded = line.replace(/\t/g, '  ').replace(UNSAFE_CONTROLS_RE, ' ');
  const trimmedLeading = expanded.length - expanded.trimStart().length;
  const trimmed = expanded.trim();
  if (!trimmed) return '';
  if (trimmed.length <= MAX_PREVIEW_CHARS) return trimmed;

  const relMatch = Math.max(0, matchIndex - trimmedLeading);
  const halfWindow = Math.floor((MAX_PREVIEW_CHARS - Math.min(queryLen, 40)) / 2);
  let start = Math.max(0, relMatch - halfWindow);
  let end = start + MAX_PREVIEW_CHARS;
  if (end > trimmed.length) {
    end = trimmed.length;
    start = Math.max(0, end - MAX_PREVIEW_CHARS);
  }
  const slice = trimmed.slice(start, end).trim();
  const prefix = start > 0 ? '…' : '';
  const suffix = end < trimmed.length ? '…' : '';
  const combined = `${prefix}${slice}${suffix}`;
  return combined.length <= MAX_PREVIEW_CHARS
    ? combined
    : `${combined.slice(0, MAX_PREVIEW_CHARS - 1)}…`;
}

export interface WorkspaceSearchOptions {
  limit?: number;
  maxFilesScanned?: number;
  timeoutMs?: number;
}

/**
 * Searches workspace text files under `cwd` for literal case-insensitive matches of `rawQuery`.
 * Never follows symlinks, never reads credentials/guarded directories, and never spawns a shell.
 */
export async function searchWorkspaceCode(
  cwd: string,
  rawQuery: string,
  guardedDirs?: readonly string[],
  opts?: WorkspaceSearchOptions,
): Promise<WorkspaceSearchResult> {
  const query = rawQuery.replace(UNSAFE_CONTROLS_RE, '').trim().slice(0, MAX_QUERY_LEN);
  if (query.length < MIN_QUERY_LEN) {
    return { query, matches: [], truncated: false };
  }

  const limit = Math.max(1, Math.min(MAX_LIMIT, Math.floor(opts?.limit ?? DEFAULT_LIMIT)));
  const maxFiles = Math.max(1, Math.min(MAX_FILES_SCANNED, Math.floor(opts?.maxFilesScanned ?? MAX_FILES_SCANNED)));
  const deadline = Date.now() + Math.max(50, Math.min(3_000, Math.floor(opts?.timeoutMs ?? DEFAULT_TIMEOUT_MS)));
  const lowerQuery = query.toLowerCase();

  const candidatePaths = (await findFiles(cwd, '', maxFiles + 1).catch(() => [])).slice(0, maxFiles + 1);
  let truncated = candidatePaths.length > maxFiles;
  const filesToScan = candidatePaths.slice(0, maxFiles);
  const matches: WorkspaceSearchMatch[] = [];

  for (let i = 0; i < filesToScan.length; i += BATCH_SIZE) {
    if (matches.length >= limit || Date.now() >= deadline) {
      truncated = true;
      break;
    }
    const batch = filesToScan.slice(i, i + BATCH_SIZE);
    const batchResults = await Promise.all(
      batch.map(async (relPath): Promise<WorkspaceSearchMatch[]> => {
        if (Date.now() >= deadline) return [];
        let resolved;
        try {
          resolved = await resolveWorkspaceFile(cwd, relPath, guardedDirs);
        } catch {
          return [];
        }
        try {
          if (resolved.size <= 0 || resolved.size > MAX_FILE_BYTES) return [];
          const buf = Buffer.allocUnsafe(resolved.size);
          let totalRead = 0;
          while (totalRead < resolved.size) {
            const { bytesRead } = await resolved.fh.read(buf, totalRead, resolved.size - totalRead, totalRead);
            if (bytesRead <= 0) break;
            totalRead += bytesRead;
          }
          if (totalRead <= 0) return [];
          const slice = totalRead === buf.length ? buf : buf.subarray(0, totalRead);
          // Skip binary files (NUL byte in initial probe)
          const probeLen = Math.min(slice.length, 4096);
          for (let b = 0; b < probeLen; b++) {
            if (slice[b] === 0) return [];
          }
          const text = slice.toString('utf8');
          if (!text.toLowerCase().includes(lowerQuery)) return [];

          const fileMatches: WorkspaceSearchMatch[] = [];
          const lines = text.split(/\r\n|\n|\r/);
          for (let lineIdx = 0; lineIdx < lines.length; lineIdx++) {
            const rawLine = lines[lineIdx]!;
            const colIdx = rawLine.toLowerCase().indexOf(lowerQuery);
            if (colIdx < 0) continue;
            fileMatches.push({
              path: resolved.relPath,
              line: lineIdx + 1,
              column: colIdx + 1,
              preview: sanitizePreview(rawLine, colIdx, query.length),
            });
            if (fileMatches.length >= MAX_MATCHES_PER_FILE) break;
          }
          return fileMatches;
        } catch {
          return [];
        } finally {
          await resolved.fh.close().catch(() => {});
        }
      }),
    );

    for (const fileHits of batchResults) {
      if (fileHits.length === 0) continue;
      for (const hit of fileHits) {
        if (matches.length >= limit) {
          truncated = true;
          break;
        }
        matches.push(hit);
      }
      if (truncated) break;
    }
  }

  return { query, matches, truncated };
}
