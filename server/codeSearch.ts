// Hardened, read-only literal workspace code search for `GET /api/sessions/:id/search`.
//
// Security & performance invariants:
// - Strictly confined to the session's canonical `cwd` via `findFiles` + `resolveWorkspaceFile`
//   (inherits O_NOFOLLOW_ANY symlink rejection, root symlink/redirection rejection, `.git`/`.env`/
//   `.codex`/`.claude`/`.gemini`/`.pem`/bare-extension/`SuperspaceMetal` & `guardedDirs` blocking,
//   and handle-bound reads with zero TOCTOU re-opens).
// - Zero regex ReDoS (strictly literal case-insensitive matching).
// - Enforceable end-to-end deadline + AbortSignal cancellation across discovery & file scanning,
//   plus bounded concurrent search admission (`MAX_CONCURRENT_SEARCHES = 4`).
// - Inspects the ENTIRE bounded buffer (`<= 256 KiB`) for NUL bytes and fatal UTF-8 validity.
// - Previews strip C0/C1 controls (including U+009B CSI) and Unicode Bidi overrides (U+202E, etc.).

import { lstat, realpath } from 'node:fs/promises';
import type { WorkspaceSearchMatch, WorkspaceSearchResult } from '../shared/types.ts';
import { prepareGuardedDirs, resolveWorkspaceFile } from './filePreview.ts';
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
const MAX_CONCURRENT_SEARCHES = 4;

let activeSearches = 0;

// Strip C0, DEL, C1 (including U+009B CSI), and Unicode Bidi override/isolate controls.
// eslint-disable-next-line no-control-regex
const UNSAFE_CONTROLS_RE = /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g;
// Replace lone UTF-16 surrogates so code-point slicing never produces unpaired surrogates.
const LONE_SURROGATE_RE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g;

const fatalUtf8Decoder = new TextDecoder('utf-8', { fatal: true });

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

function raceWithDeadline<T>(
  promise: Promise<T>,
  deadlineMs: number,
  signal?: AbortSignal,
): Promise<{ timedOut: true } | { timedOut: false; value: T }> {
  const remaining = deadlineMs - Date.now();
  if (signal?.aborted || remaining <= 0) {
    return Promise.resolve({ timedOut: true });
  }
  return new Promise((resolve) => {
    let settled = false;
    const finish = (res: { timedOut: true } | { timedOut: false; value: T }) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      signal?.removeEventListener('abort', onAbort);
      resolve(res);
    };
    const onAbort = () => finish({ timedOut: true });
    const timer = setTimeout(() => finish({ timedOut: true }), remaining);
    signal?.addEventListener('abort', onAbort, { once: true });
    promise.then(
      (value) => finish({ timedOut: false, value }),
      () => finish({ timedOut: true }),
    );
  });
}

export interface WorkspaceSearchOptions {
  limit?: number;
  maxFilesScanned?: number;
  timeoutMs?: number;
  signal?: AbortSignal;
  expectedCanonicalRoot?: string;
}

/**
 * Searches workspace text files under `cwd` for literal case-insensitive matches of `rawQuery`.
 * Never follows symlinks, never reads credentials/guarded directories, and enforces strict time & concurrency bounds.
 */
export async function searchWorkspaceCode(
  cwd: string,
  rawQuery: string,
  guardedDirs?: readonly string[],
  opts?: WorkspaceSearchOptions,
): Promise<WorkspaceSearchResult> {
  const cleanedQuery = rawQuery.replace(UNSAFE_CONTROLS_RE, '').replace(LONE_SURROGATE_RE, '\uFFFD').trim();
  const query = Array.from(cleanedQuery).slice(0, MAX_QUERY_LEN).join('');
  if (query.length < MIN_QUERY_LEN || opts?.signal?.aborted) {
    return { query, matches: [], truncated: false };
  }

  if (activeSearches >= MAX_CONCURRENT_SEARCHES) {
    return { query, matches: [], truncated: true };
  }

  activeSearches += 1;
  let pendingBackgroundWork: Promise<unknown> | null = null;
  let released = false;
  const releaseSlot = () => {
    if (released) return;
    released = true;
    activeSearches = Math.max(0, activeSearches - 1);
  };
  try {
    const limit = Math.max(1, Math.min(MAX_LIMIT, Math.floor(opts?.limit ?? DEFAULT_LIMIT)));
    const maxFiles = Math.max(1, Math.min(MAX_FILES_SCANNED, Math.floor(opts?.maxFilesScanned ?? MAX_FILES_SCANNED)));
    const deadline = Date.now() + Math.max(50, Math.min(3_000, Math.floor(opts?.timeoutMs ?? DEFAULT_TIMEOUT_MS)));
    const lowerQuery = query.toLowerCase();

    // Upfront root symlink & canonical identity check inside deadline + abort race BEFORE discovery
    const rootCheckPromise = (async () => {
      const rootLstat = await lstat(cwd);
      if (rootLstat.isSymbolicLink() || !rootLstat.isDirectory()) return null;
      const rootReal = await realpath(cwd);
      if (opts?.expectedCanonicalRoot) {
        const expected = opts.expectedCanonicalRoot.replace(/\/+$/, '');
        const actual = rootReal.replace(/\/+$/, '');
        const ci = process.platform === 'darwin' || process.platform === 'win32';
        if ((ci ? actual.toLowerCase() : actual) !== (ci ? expected.toLowerCase() : expected)) {
          return null;
        }
      }
      return rootReal;
    })().catch(() => null);
    pendingBackgroundWork = rootCheckPromise;

    const rootRace = await raceWithDeadline(rootCheckPromise, deadline, opts?.signal);
    if (rootRace.timedOut) {
      return { query, matches: [], truncated: true };
    }
    pendingBackgroundWork = null;
    const rootReal = rootRace.value;
    if (!rootReal || opts?.signal?.aborted || Date.now() >= deadline) {
      return { query, matches: [], truncated: Boolean(opts?.signal?.aborted || Date.now() >= deadline) };
    }

    // Pre-canonicalize guardedDirs ONCE per search request
    const preCanonicalizedGuarded = prepareGuardedDirs(guardedDirs);
    if (opts?.signal?.aborted || Date.now() >= deadline) {
      return { query, matches: [], truncated: true };
    }

    // Enforce deadline + abort signal across discovery itself; retain slot until discovery settles if timed out!
    const discoveryPromise = findFiles(cwd, '', maxFiles + 1).catch(() => [] as string[]);
    pendingBackgroundWork = discoveryPromise;
    const discoveryRace = await raceWithDeadline(discoveryPromise, deadline, opts?.signal);
    if (discoveryRace.timedOut) {
      return { query, matches: [], truncated: true };
    }
    pendingBackgroundWork = null;

    const candidatePaths = discoveryRace.value.slice(0, maxFiles + 1);
    const candidatesTruncated = candidatePaths.length > maxFiles;
    const filesToScan = candidatePaths.slice(0, maxFiles);
    const matches: WorkspaceSearchMatch[] = [];
    let limitOrDeadlineTruncated = false;

    for (let i = 0; i < filesToScan.length; i += BATCH_SIZE) {
      if (matches.length >= limit || opts?.signal?.aborted || Date.now() >= deadline) {
        limitOrDeadlineTruncated = true;
        break;
      }
      const batch = filesToScan.slice(i, i + BATCH_SIZE);
      const batchPromise = Promise.all(
        batch.map(async (relPath): Promise<WorkspaceSearchMatch[]> => {
          if (opts?.signal?.aborted || Date.now() >= deadline) return [];
          let resolved;
          try {
            resolved = await resolveWorkspaceFile(cwd, relPath, guardedDirs, {
              expectedCanonicalRoot: rootReal,
              preCanonicalizedGuarded,
            });
          } catch {
            return [];
          }
          try {
            if (resolved.size <= 0 || resolved.size > MAX_FILE_BYTES) return [];
            if (opts?.signal?.aborted || Date.now() >= deadline) return [];
            const buf = Buffer.allocUnsafe(resolved.size);
            let totalRead = 0;
            while (totalRead < resolved.size) {
              if (opts?.signal?.aborted || Date.now() >= deadline) return [];
              const { bytesRead } = await resolved.fh.read(buf, totalRead, resolved.size - totalRead, totalRead);
              if (bytesRead <= 0) break;
              totalRead += bytesRead;
            }
            if (totalRead <= 0) return [];
            const slice = totalRead === buf.length ? buf : buf.subarray(0, totalRead);
            // Inspect the ENTIRE bounded buffer for NUL bytes (catches late binary NULs past 4 KiB)
            if (slice.includes(0)) return [];
            let text: string;
            try {
              text = fatalUtf8Decoder.decode(slice);
            } catch {
              return [];
            }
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
      pendingBackgroundWork = batchPromise;
      const batchRace = await raceWithDeadline(batchPromise, deadline, opts?.signal);

      if (batchRace.timedOut) {
        limitOrDeadlineTruncated = true;
        break;
      }
      pendingBackgroundWork = null;

      for (const fileHits of batchRace.value) {
        if (fileHits.length === 0) continue;
        for (const hit of fileHits) {
          if (matches.length >= limit) {
            limitOrDeadlineTruncated = true;
            break;
          }
          matches.push(hit);
        }
        if (limitOrDeadlineTruncated) break;
      }
      if (limitOrDeadlineTruncated) break;
    }

    return {
      query,
      matches,
      truncated: candidatesTruncated || limitOrDeadlineTruncated,
    };
  } finally {
    if (pendingBackgroundWork) {
      // Retain concurrency slot until underlying timed-out discovery/batch promise settles!
      void pendingBackgroundWork.finally(releaseSlot);
    } else {
      releaseSlot();
    }
  }
}
