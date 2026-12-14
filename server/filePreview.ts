// Hardened workspace file preview resolver, magic-byte MIME verifier, and handle-bound HTTP
// Range streamer for `GET /api/sessions/:id/file`.
//
// Security invariants:
// - Strictly confined to `rootDir` (canonicalized via `realpathSync`), rejecting traversal,
//   absolute paths, NUL/control bytes, `.git` / `.git/...`, symlinks (both segment-by-segment
//   `lstat` and kernel `O_NOFOLLOW_ANY` / `O_NOFOLLOW` on `open()`), non-regular files, and any
//   path inside `guardedDirs`.
// - All metadata reads, MIME verification, and byte-range streaming operate strictly on the
//   single already-opened `FileHandle` (zero path re-opens, eliminating TOCTOU races).
// - `.html`, `.htm`, and `.svg` (and text/mermaid/code previews) are NEVER served raw on
//   Superspace's origin: `streamFilePreview` refuses them with 415 so clients always fetch JSON
//   `FilePreviewMeta` via `?meta=1` and render `.html`/`.svg`/`.mmd` inside opaque `<SandboxFrame>`.

import { constants, existsSync, realpathSync } from 'node:fs';
import { lstat, open, realpath, type FileHandle } from 'node:fs/promises';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { homedir } from 'node:os';
import { basename, extname, isAbsolute, join } from 'node:path';
import { FILE_PREVIEW_KINDS, type FilePreviewKind, type FilePreviewMeta, type FilePreviewTarget } from '../shared/types.ts';

export const MAX_FILE_PREVIEW_BYTES = 50 * 1024 * 1024; // 50 MiB for binary media & PDF
export const MAX_TEXT_PREVIEW_BYTES = 512 * 1024; // 512 KiB for inline text/HTML/SVG/Mermaid/code

const MAX_REL_PATH_LEN = 1024;
const MAGIC_PROBE_BYTES = 4096;
const STREAM_CHUNK_BYTES = 64 * 1024;
const O_NOFOLLOW_ANY = 0x20000000; // macOS kernel flag: refuse any symlink anywhere in path
const NO_LINKS = process.platform === 'darwin' ? O_NOFOLLOW_ANY : constants.O_NOFOLLOW;
const CASE_INSENSITIVE_FS = process.platform === 'darwin' || process.platform === 'win32';
const SAFE_MIME_RE = /^[a-z0-9.+-]+\/[a-z0-9.+-]+$/i;
const VALID_KIND_SET = new Set<string>(FILE_PREVIEW_KINDS);

export class FilePreviewError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.name = 'FilePreviewError';
    this.status = status;
  }
}

export interface ResolvedWorkspaceFile {
  /** Open, symlink-free, regular-file handle. Caller MUST close in a `finally` block. */
  fh: FileHandle;
  absPath: string;
  relPath: string;
  name: string;
  size: number;
  mtimeMs: number;
}

function normalizeNoTrailingSlash(p: string): string {
  return p.length > 1 && p.endsWith('/') ? p.slice(0, -1) : p;
}

function pathKey(p: string): string {
  const norm = normalizeNoTrailingSlash(p);
  return CASE_INSENSITIVE_FS ? norm.toLowerCase() : norm;
}

function isInsideOrEqual(candidate: string, dir: string): boolean {
  const c = pathKey(candidate);
  const d = pathKey(dir);
  return c === d || c.startsWith(d + '/');
}

function canonicalizeGuardedDirs(guardedDirs?: readonly string[]): string[] {
  if (!guardedDirs?.length) return [];
  const out: string[] = [];
  for (const dir of guardedDirs) {
    if (!dir) continue;
    try {
      out.push(normalizeNoTrailingSlash(existsSync(dir) ? realpathSync(dir) : dir));
    } catch {
      out.push(normalizeNoTrailingSlash(dir));
    }
  }
  return out;
}

/** Provider & system credential directories/files that file preview must NEVER read (AGENTS.md invariant). */
const DENIED_DIR_SEGMENTS = new Set(['.git', '.codex', '.claude', '.gemini', '.ssh', '.aws', '.gnupg', '.superspace']);
const ALLOWED_ENV_EXAMPLES = new Set(['.env.example', '.env.sample', '.env.template', '.env.dist']);
const DENIED_CREDENTIAL_FILENAMES = new Set([
  '.netrc',
  '.npmrc',
  '.pypirc',
  '.claude.json',
  'id_rsa',
  'id_ed25519',
  'id_ecdsa',
  'id_dsa',
]);
const DENIED_CREDENTIAL_EXTS = new Set(['.pem', '.key', '.p12', '.pfx', '.jks', '.keystore']);

function isDeniedSegmentOrFilename(seg: string, isLast: boolean): boolean {
  const lower = seg.toLowerCase();
  if (DENIED_DIR_SEGMENTS.has(lower)) return true;
  if (lower.startsWith('.claude-')) return true;
  if (!isLast) return false;
  if (DENIED_CREDENTIAL_FILENAMES.has(lower)) return true;
  if ((lower === '.env' || lower.startsWith('.env.')) && !ALLOWED_ENV_EXAMPLES.has(lower)) return true;
  const ext = extname(lower);
  if (DENIED_CREDENTIAL_EXTS.has(lower) || (ext && DENIED_CREDENTIAL_EXTS.has(ext))) return true;
  return false;
}

function defaultCredentialPaths(): string[] {
  const home = homedir();
  const xdgConfig = process.env.XDG_CONFIG_HOME?.trim();
  const envRoots = [
    process.env.CLAUDE_CONFIG_DIR?.trim(),
    process.env.CODEX_HOME?.trim(),
    process.env.GEMINI_CLI_HOME?.trim(),
    process.env.ANTIGRAVITY_HOME?.trim(),
    ...(xdgConfig
      ? [
          join(xdgConfig, 'gcloud'),
          join(xdgConfig, 'gh'),
          join(xdgConfig, 'op'),
          join(xdgConfig, 'claude'),
          join(xdgConfig, 'codex'),
          join(xdgConfig, 'gemini'),
        ]
      : []),
  ].filter((p): p is string => Boolean(p && isAbsolute(p)));

  const candidates = [
    ...envRoots,
    join(home, '.codex'),
    join(home, '.claude'),
    join(home, '.claude.json'),
    join(home, '.gemini'),
    join(home, '.superspace'),
    join(home, '.ssh'),
    join(home, '.aws'),
    join(home, '.gnupg'),
    join(home, '.netrc'),
    join(home, '.npmrc'),
    join(home, '.pypirc'),
    join(home, '.config', 'gcloud'),
    join(home, '.config', 'gh'),
    join(home, '.config', 'op'),
    join(home, 'Library', 'Keychains'),
    join(home, 'Library', 'Application Support', 'Claude'),
    join(home, 'Library', 'Application Support', 'Superspace'),
    join(home, 'Library', 'Application Support', 'Superspace Dev'),
    join(home, 'Library', 'Application Support', 'SuperspaceMetal'),
  ];
  const out: string[] = [];
  for (const p of candidates) {
    try {
      out.push(normalizeNoTrailingSlash(existsSync(p) ? realpathSync(p) : p));
    } catch {
      out.push(normalizeNoTrailingSlash(p));
    }
  }
  return out;
}

const DENIED_ANCESTOR_SEGMENTS = new Set(['.git', '.codex', '.claude', '.gemini', '.ssh', '.aws', '.gnupg']);

function hasDeniedAncestorSegment(absPath: string): boolean {
  const parts = absPath.split('/').filter(Boolean);
  for (const part of parts) {
    const lower = part.toLowerCase();
    if (DENIED_ANCESTOR_SEGMENTS.has(lower) || lower.startsWith('.claude-')) {
      return true;
    }
  }
  return false;
}

function isInsideCredentialLocation(absPath: string): boolean {
  if (hasDeniedAncestorSegment(absPath)) return true;
  const denied = defaultCredentialPaths();
  for (const d of denied) {
    if (isInsideOrEqual(absPath, d)) return true;
  }
  // Also match any `~/.claude-<profile>` directories dynamically.
  const homeReal = (() => {
    try {
      return normalizeNoTrailingSlash(realpathSync(homedir()));
    } catch {
      return normalizeNoTrailingSlash(homedir());
    }
  })();
  const norm = pathKey(absPath);
  const homePrefix = pathKey(homeReal) + '/';
  if (norm.startsWith(homePrefix)) {
    const firstSeg = norm.slice(homePrefix.length).split('/')[0] ?? '';
    if (firstSeg.startsWith('.claude-')) return true;
  }
  return false;
}

/**
 * Validates and splits a session-relative workspace path into safe segments.
 * Rejects empty, absolute, backslash, NUL/control characters, `.`/`..`, `.git`, and credential paths.
 */
function parseRelPathSegments(rawRelPath: unknown): { segments: string[]; normalized: string } {
  if (typeof rawRelPath !== 'string') {
    throw new FilePreviewError(400, 'File path must be a string');
  }
  if (!rawRelPath || rawRelPath.length > MAX_REL_PATH_LEN) {
    throw new FilePreviewError(400, 'Invalid file path');
  }
  if (/[\x00-\x1f\x7f]/.test(rawRelPath)) {
    throw new FilePreviewError(400, 'Invalid control character in file path');
  }
  if (rawRelPath.includes('\\') || rawRelPath.startsWith('/') || isAbsolute(rawRelPath)) {
    throw new FilePreviewError(400, 'File path must be relative to the session workspace');
  }

  const segments = rawRelPath.split('/');
  for (let i = 0; i < segments.length; i++) {
    const seg = segments[i]!;
    if (!seg || seg === '.' || seg === '..') {
      throw new FilePreviewError(400, 'Path traversal or empty segment is not allowed');
    }
    if (isDeniedSegmentOrFilename(seg, i === segments.length - 1)) {
      throw new FilePreviewError(403, 'Access to restricted or credential files is forbidden');
    }
  }

  return { segments, normalized: segments.join('/') };
}

/**
 * Validates a `file` artifact JSON payload (string or parsed object) into a canonical `FilePreviewTarget`.
 */
export function validateFilePreviewTarget(raw: unknown): FilePreviewTarget {
  let obj: unknown = raw;
  if (typeof raw === 'string') {
    try {
      obj = JSON.parse(raw);
    } catch {
      throw new FilePreviewError(400, 'Invalid file preview target JSON');
    }
  }
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) {
    throw new FilePreviewError(400, 'File preview target must be an object');
  }
  const rec = obj as Record<string, unknown>;
  const { normalized } = parseRelPathSegments(rec.path);

  let kind: FilePreviewKind | undefined;
  if (rec.kind !== undefined) {
    if (typeof rec.kind !== 'string' || !VALID_KIND_SET.has(rec.kind)) {
      throw new FilePreviewError(400, 'Invalid file preview kind');
    }
    kind = rec.kind as FilePreviewKind;
  }

  let mime: string | undefined;
  if (rec.mime !== undefined) {
    if (typeof rec.mime !== 'string' || rec.mime.length > 128 || !SAFE_MIME_RE.test(rec.mime.trim())) {
      throw new FilePreviewError(400, 'Invalid file preview MIME type');
    }
    mime = rec.mime.trim().toLowerCase();
  }

  return {
    path: normalized,
    ...(kind ? { kind } : {}),
    ...(mime ? { mime } : {}),
  };
}

export interface ResolveWorkspaceFileOptions {
  /** Recorded canonical root path; rejects if `rootDir` was redirected to a different directory. */
  expectedCanonicalRoot?: string;
  /** Pre-canonicalized guarded directories to avoid repeated sync `realpathSync` in bulk search. */
  preCanonicalizedGuarded?: readonly string[];
}

export function prepareGuardedDirs(guardedDirs?: readonly string[]): string[] {
  return canonicalizeGuardedDirs(guardedDirs);
}

/**
 * Resolves and opens a regular file strictly inside `rootDir` with zero symlink traversal,
 * `.git` denial, `guardedDirs` containment, and `O_NOFOLLOW_ANY` / `O_NOFOLLOW` + inode
 * verification. Caller MUST close `resolved.fh` in a `finally` block.
 */
export async function resolveWorkspaceFile(
  rootDir: string,
  relPath: string,
  guardedDirs?: readonly string[],
  opts?: ResolveWorkspaceFileOptions,
): Promise<ResolvedWorkspaceFile> {
  const { segments, normalized } = parseRelPathSegments(relPath);

  if (!rootDir || !existsSync(rootDir)) {
    throw new FilePreviewError(404, 'Workspace directory not found');
  }

  // Reject if the workspace root leaf itself was replaced with a symlink.
  let rootLstat;
  try {
    rootLstat = await lstat(rootDir);
  } catch {
    throw new FilePreviewError(404, 'Workspace directory not accessible');
  }
  if (rootLstat.isSymbolicLink() || !rootLstat.isDirectory()) {
    throw new FilePreviewError(403, 'Workspace root must be a real directory');
  }

  let rootReal: string;
  try {
    rootReal = normalizeNoTrailingSlash(await realpath(rootDir));
  } catch {
    throw new FilePreviewError(404, 'Workspace directory not accessible');
  }
  if (opts?.expectedCanonicalRoot) {
    const expected = normalizeNoTrailingSlash(opts.expectedCanonicalRoot);
    if (pathKey(rootReal) !== pathKey(expected)) {
      throw new FilePreviewError(403, 'Workspace root path changed after session start');
    }
  }

  const guarded = opts?.preCanonicalizedGuarded ?? canonicalizeGuardedDirs(guardedDirs);
  for (const g of guarded) {
    if (isInsideOrEqual(rootReal, g)) {
      throw new FilePreviewError(403, 'Workspace directory is inside a guarded location');
    }
  }
  if (isInsideCredentialLocation(rootReal)) {
    throw new FilePreviewError(403, 'Workspace directory is inside a restricted credential location');
  }

  // Walk every segment from canonical `rootReal`, rejecting any symlink, guarded/credential directory, or wrong type.
  let cur = rootReal;
  for (let i = 0; i < segments.length; i++) {
    cur = join(cur, segments[i]!);
    if (!cur.startsWith(rootReal + '/')) {
      throw new FilePreviewError(403, 'Path escapes workspace root');
    }
    for (const g of guarded) {
      if (isInsideOrEqual(cur, g)) {
        throw new FilePreviewError(403, 'Access to guarded directory is forbidden');
      }
    }
    if (isInsideCredentialLocation(cur)) {
      throw new FilePreviewError(403, 'Access to restricted credential location is forbidden');
    }

    let st;
    try {
      st = await lstat(cur);
    } catch (err: unknown) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (code === 'ENOENT' || code === 'ENOTDIR') {
        throw new FilePreviewError(404, 'File not found');
      }
      throw new FilePreviewError(403, 'File is not accessible');
    }

    if (st.isSymbolicLink()) {
      throw new FilePreviewError(403, 'Symlinks are not permitted in workspace file previews');
    }
    if (i < segments.length - 1) {
      if (!st.isDirectory()) throw new FilePreviewError(404, 'File not found');
    } else if (!st.isFile()) {
      throw new FilePreviewError(403, 'Only regular files can be previewed');
    } else if (st.nlink > 1) {
      throw new FilePreviewError(403, 'Hardlinked files are not permitted in workspace file previews');
    }
  }

  // Open handle atomically with O_NONBLOCK + O_NOFOLLOW_ANY (macOS) / O_NOFOLLOW (POSIX).
  let fh: FileHandle;
  try {
    fh = await open(cur, constants.O_RDONLY | constants.O_NONBLOCK | NO_LINKS);
  } catch (err: unknown) {
    const code = (err as NodeJS.ErrnoException)?.code;
    if (code === 'ELOOP' || code === 'EMLINK') {
      throw new FilePreviewError(403, 'Symlinks are not permitted in workspace file previews');
    }
    if (code === 'ENOENT' || code === 'ENOTDIR') {
      throw new FilePreviewError(404, 'File not found');
    }
    throw new FilePreviewError(403, 'File cannot be opened');
  }

  try {
    const fstat = await fh.stat();
    if (!fstat.isFile()) {
      throw new FilePreviewError(403, 'Only regular files can be previewed');
    }
    if (fstat.nlink > 1) {
      throw new FilePreviewError(403, 'Hardlinked files are not permitted in workspace file previews');
    }

    // Re-verify canonical realpath + inode match to close any ancestor-swap race window.
    const realNow = await realpath(cur).catch(() => '');
    if (!realNow || !realNow.startsWith(rootReal + '/') || pathKey(realNow) !== pathKey(cur)) {
      throw new FilePreviewError(403, 'Resolved path escapes workspace root');
    }
    for (const g of guarded) {
      if (isInsideOrEqual(realNow, g)) {
        throw new FilePreviewError(403, 'Access to guarded directory is forbidden');
      }
    }
    if (isInsideCredentialLocation(realNow)) {
      throw new FilePreviewError(403, 'Access to restricted credential location is forbidden');
    }
    const here = await lstat(realNow).catch(() => undefined);
    if (!here || here.isSymbolicLink() || here.dev !== fstat.dev || here.ino !== fstat.ino) {
      throw new FilePreviewError(403, 'File changed during resolution');
    }

    return {
      fh,
      absPath: realNow,
      relPath: normalized,
      name: basename(normalized),
      size: fstat.size,
      mtimeMs: fstat.mtimeMs,
    };
  } catch (err) {
    await fh.close().catch(() => {});
    throw err;
  }
}

// ---- Magic-byte MIME verification & preview kind classification -----------------------------

interface DetectedMedia {
  kind: FilePreviewKind;
  mime: string;
}

const BINARY_EXTS = new Set([
  '.png', '.jpg', '.jpeg', '.gif', '.webp', '.avif',
  '.mp4', '.m4v', '.mov', '.webm', '.weba',
  '.mp3', '.wav', '.ogg', '.oga', '.m4a',
  '.pdf',
]);

const TEXT_CODE_MIMES: Record<string, string> = {
  '.txt': 'text/plain; charset=utf-8',
  '.md': 'text/markdown; charset=utf-8',
  '.markdown': 'text/markdown; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.jsonc': 'text/plain; charset=utf-8',
  '.jsonl': 'application/x-ndjson; charset=utf-8',
  '.yaml': 'text/yaml; charset=utf-8',
  '.yml': 'text/yaml; charset=utf-8',
  '.toml': 'text/plain; charset=utf-8',
  '.ini': 'text/plain; charset=utf-8',
  '.conf': 'text/plain; charset=utf-8',
  '.cfg': 'text/plain; charset=utf-8',
  '.xml': 'application/xml; charset=utf-8',
  '.csv': 'text/csv; charset=utf-8',
  '.tsv': 'text/tab-separated-values; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.scss': 'text/plain; charset=utf-8',
  '.less': 'text/plain; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.cjs': 'text/javascript; charset=utf-8',
  '.jsx': 'text/plain; charset=utf-8',
  '.ts': 'text/plain; charset=utf-8',
  '.mts': 'text/plain; charset=utf-8',
  '.cts': 'text/plain; charset=utf-8',
  '.tsx': 'text/plain; charset=utf-8',
  '.py': 'text/plain; charset=utf-8',
  '.rb': 'text/plain; charset=utf-8',
  '.rs': 'text/plain; charset=utf-8',
  '.go': 'text/plain; charset=utf-8',
  '.java': 'text/plain; charset=utf-8',
  '.kt': 'text/plain; charset=utf-8',
  '.swift': 'text/plain; charset=utf-8',
  '.c': 'text/plain; charset=utf-8',
  '.h': 'text/plain; charset=utf-8',
  '.cpp': 'text/plain; charset=utf-8',
  '.hpp': 'text/plain; charset=utf-8',
  '.cc': 'text/plain; charset=utf-8',
  '.cs': 'text/plain; charset=utf-8',
  '.php': 'text/plain; charset=utf-8',
  '.sh': 'text/plain; charset=utf-8',
  '.bash': 'text/plain; charset=utf-8',
  '.zsh': 'text/plain; charset=utf-8',
  '.fish': 'text/plain; charset=utf-8',
  '.sql': 'text/plain; charset=utf-8',
  '.graphql': 'text/plain; charset=utf-8',
  '.gql': 'text/plain; charset=utf-8',
  '.proto': 'text/plain; charset=utf-8',
  '.log': 'text/plain; charset=utf-8',
  '.diff': 'text/plain; charset=utf-8',
  '.patch': 'text/plain; charset=utf-8',
  '.tex': 'text/plain; charset=utf-8',
  '.r': 'text/plain; charset=utf-8',
  '.lua': 'text/plain; charset=utf-8',
  '.zig': 'text/plain; charset=utf-8',
  '.ex': 'text/plain; charset=utf-8',
  '.exs': 'text/plain; charset=utf-8',
  '.erl': 'text/plain; charset=utf-8',
  '.hs': 'text/plain; charset=utf-8',
  '.ml': 'text/plain; charset=utf-8',
  '.clj': 'text/plain; charset=utf-8',
  '.scala': 'text/plain; charset=utf-8',
  '.vue': 'text/plain; charset=utf-8',
  '.svelte': 'text/plain; charset=utf-8',
  '.astro': 'text/plain; charset=utf-8',
  '.gitignore': 'text/plain; charset=utf-8',
  '.editorconfig': 'text/plain; charset=utf-8',
  '.env.example': 'text/plain; charset=utf-8',
  '.lock': 'text/plain; charset=utf-8',
};

const KNOWN_TEXT_BASENAMES = new Set([
  'makefile',
  'dockerfile',
  'readme',
  'license',
  'changelog',
  'procfile',
  'gemfile',
  'rakefile',
  'justfile',
]);

function detectBinaryMagic(head: Buffer, ext: string): DetectedMedia | undefined {
  const len = head.length;
  if (len >= 8 && head[0] === 0x89 && head[1] === 0x50 && head[2] === 0x4e && head[3] === 0x47 && head[4] === 0x0d && head[5] === 0x0a && head[6] === 0x1a && head[7] === 0x0a) {
    return { kind: 'image', mime: 'image/png' };
  }
  if (len >= 3 && head[0] === 0xff && head[1] === 0xd8 && head[2] === 0xff) {
    return { kind: 'image', mime: 'image/jpeg' };
  }
  if (len >= 6) {
    const sig6 = head.subarray(0, 6).toString('ascii');
    if (sig6 === 'GIF87a' || sig6 === 'GIF89a') {
      return { kind: 'image', mime: 'image/gif' };
    }
  }
  if (len >= 12 && head.subarray(0, 4).toString('ascii') === 'RIFF') {
    const fourcc = head.subarray(8, 12).toString('ascii');
    if (fourcc === 'WEBP') return { kind: 'image', mime: 'image/webp' };
    if (fourcc === 'WAVE') return { kind: 'audio', mime: 'audio/wav' };
  }
  if (len >= 5 && head.subarray(0, 5).toString('ascii') === '%PDF-') {
    return { kind: 'pdf', mime: 'application/pdf' };
  }
  if (len >= 4 && head[0] === 0x1a && head[1] === 0x45 && head[2] === 0xdf && head[3] === 0xa3) {
    return ext === '.weba' ? { kind: 'audio', mime: 'audio/webm' } : { kind: 'video', mime: 'video/webm' };
  }
  if (len >= 4 && head.subarray(0, 4).toString('ascii') === 'OggS') {
    return { kind: 'audio', mime: 'audio/ogg' };
  }
  if (len >= 3 && head.subarray(0, 3).toString('ascii') === 'ID3') {
    return { kind: 'audio', mime: 'audio/mpeg' };
  }
  if (len >= 2 && head[0] === 0xff && (head[1] === 0xfb || head[1] === 0xf3 || head[1] === 0xf2)) {
    return { kind: 'audio', mime: 'audio/mpeg' };
  }
  // ISO BMFF (`ftyp` box): AVIF, M4A, MOV, MP4.
  if (len >= 12 && head.subarray(4, 8).toString('ascii') === 'ftyp') {
    const boxSize = Math.min(len, Math.max(12, head.readUInt32BE(0)));
    const major = head.subarray(8, 12).toString('ascii');
    const brands = new Set<string>([major]);
    for (let off = 16; off + 4 <= Math.min(boxSize, 64); off += 4) {
      brands.add(head.subarray(off, off + 4).toString('ascii'));
    }
    if (brands.has('avif') || brands.has('avis')) {
      return { kind: 'image', mime: 'image/avif' };
    }
    if (major === 'M4A ' || major === 'M4B ' || (ext === '.m4a' && (brands.has('M4A ') || brands.has('mp42') || brands.has('isom')))) {
      return { kind: 'audio', mime: 'audio/mp4' };
    }
    if (major === 'qt  ') {
      return { kind: 'video', mime: 'video/quicktime' };
    }
    for (const mp4Brand of ['isom', 'iso2', 'iso5', 'iso6', 'mp41', 'mp42', 'avc1', 'M4V ', 'msnv', 'mp71']) {
      if (brands.has(mp4Brand)) {
        return { kind: 'video', mime: 'video/mp4' };
      }
    }
  }
  return undefined;
}

function classifyFromHandleHead(head: Buffer, fileName: string): DetectedMedia {
  const lowerName = fileName.toLowerCase();
  const ext = extname(lowerName);
  const magic = detectBinaryMagic(head, ext);

  const isTextExt =
    ext === '.html' ||
    ext === '.htm' ||
    ext === '.svg' ||
    ext === '.mmd' ||
    ext === '.mermaid' ||
    ext in TEXT_CODE_MIMES ||
    KNOWN_TEXT_BASENAMES.has(lowerName);

  // Reject binary blobs masquerading with a text/HTML/SVG/code extension.
  if (isTextExt) {
    if (magic || head.includes(0x00)) {
      throw new FilePreviewError(415, 'Binary content cannot be previewed as text');
    }
    if (ext === '.html' || ext === '.htm') return { kind: 'html', mime: 'text/html' };
    if (ext === '.svg') return { kind: 'svg', mime: 'image/svg+xml' };
    if (ext === '.mmd' || ext === '.mermaid') return { kind: 'mermaid', mime: 'text/vnd.mermaid' };
    return { kind: 'code', mime: TEXT_CODE_MIMES[ext] ?? 'text/plain; charset=utf-8' };
  }

  // Binary media / PDF must be backed by verified magic bytes (prevents HTML/text disguised as .png/.pdf).
  if (magic) {
    return magic;
  }

  if (BINARY_EXTS.has(ext)) {
    throw new FilePreviewError(415, 'File content does not match its declared media format');
  }

  throw new FilePreviewError(415, 'Unsupported file type for preview');
}

async function readHead(fh: FileHandle, size: number): Promise<Buffer> {
  const probeLen = Math.min(size, MAGIC_PROBE_BYTES);
  if (probeLen <= 0) return Buffer.alloc(0);
  const buf = Buffer.allocUnsafe(probeLen);
  let offset = 0;
  while (offset < probeLen) {
    const { bytesRead } = await fh.read(buf, offset, probeLen - offset, offset);
    if (bytesRead <= 0) break;
    offset += bytesRead;
  }
  return offset === probeLen ? buf : buf.subarray(0, offset);
}

/** Trims an incomplete trailing UTF-8 multi-byte sequence when slicing at a byte boundary. */
function decodeUtf8Safe(buf: Buffer, truncated: boolean): string {
  if (!truncated || buf.length === 0) return buf.toString('utf8');
  let end = buf.length;
  // Walk back over at most 3 trailing continuation bytes (`10xxxxxx`).
  let back = 0;
  while (end > 0 && back < 3 && (buf[end - 1]! & 0xc0) === 0x80) {
    end -= 1;
    back += 1;
  }
  if (end > 0) {
    const lead = buf[end - 1]!;
    const expectedLen =
      (lead & 0x80) === 0 ? 1 : (lead & 0xe0) === 0xc0 ? 2 : (lead & 0xf0) === 0xe0 ? 3 : (lead & 0xf8) === 0xf0 ? 4 : 1;
    const actualLen = buf.length - (end - 1);
    if (actualLen < expectedLen) {
      return buf.subarray(0, end - 1).toString('utf8');
    }
  }
  return buf.toString('utf8');
}

function isInlineTextKind(kind: FilePreviewKind): boolean {
  return kind === 'html' || kind === 'svg' || kind === 'mermaid' || kind === 'code';
}

/**
 * Reads verified metadata (and inline UTF-8 text for `html`, `svg`, `mermaid`, and `code`)
 * strictly from the resolved handle. Used for `GET /api/sessions/:id/file?meta=1`.
 */
export async function readFilePreviewMeta(
  rootDir: string,
  relPath: string,
  guardedDirs?: readonly string[],
  opts?: ResolveWorkspaceFileOptions,
): Promise<FilePreviewMeta> {
  const resolved = await resolveWorkspaceFile(rootDir, relPath, guardedDirs, opts);
  try {
    const head = await readHead(resolved.fh, resolved.size);
    const { kind, mime } = classifyFromHandleHead(head, resolved.name);

    if (!isInlineTextKind(kind)) {
      if (resolved.size > MAX_FILE_PREVIEW_BYTES) {
        throw new FilePreviewError(413, `File exceeds ${Math.round(MAX_FILE_PREVIEW_BYTES / (1024 * 1024))} MiB preview limit`);
      }
      return {
        path: resolved.relPath,
        name: resolved.name,
        kind,
        mime,
        size: resolved.size,
      };
    }

    // HTML, SVG, and Mermaid cannot be safely truncated mid-document; enforce hard 512 KiB cap.
    if (kind !== 'code' && resolved.size > MAX_TEXT_PREVIEW_BYTES) {
      throw new FilePreviewError(413, `Inline preview exceeds ${Math.round(MAX_TEXT_PREVIEW_BYTES / 1024)} KiB limit`);
    }

    const truncated = resolved.size > MAX_TEXT_PREVIEW_BYTES;
    const toRead = Math.min(resolved.size, MAX_TEXT_PREVIEW_BYTES);
    const fullBuf = Buffer.allocUnsafe(toRead);
    let offset = 0;
    while (offset < toRead) {
      const { bytesRead } = await resolved.fh.read(fullBuf, offset, toRead - offset, offset);
      if (bytesRead <= 0) break;
      offset += bytesRead;
    }
    const sliced = offset === toRead ? fullBuf : fullBuf.subarray(0, offset);
    if (sliced.includes(0x00)) {
      throw new FilePreviewError(415, 'Binary content cannot be previewed as text');
    }

    return {
      path: resolved.relPath,
      name: resolved.name,
      kind,
      mime,
      size: resolved.size,
      text: decodeUtf8Safe(sliced, truncated),
      ...(truncated ? { truncated: true } : {}),
    };
  } finally {
    await resolved.fh.close().catch(() => {});
  }
}

function parseSingleByteRange(header: string, size: number): { start: number; end: number } | undefined {
  if (size <= 0) return undefined;
  const m = /^bytes=(\d*)-(\d*)$/i.exec(header.trim());
  if (!m) return undefined;
  const [, rawStart, rawEnd] = m;
  if (!rawStart && !rawEnd) return undefined;

  let start: number;
  let end: number;
  if (!rawStart) {
    const suffix = Number(rawEnd);
    if (!Number.isSafeInteger(suffix) || suffix <= 0) return undefined;
    start = Math.max(0, size - suffix);
    end = size - 1;
  } else {
    start = Number(rawStart);
    if (!Number.isSafeInteger(start) || start < 0 || start >= size) return undefined;
    if (!rawEnd) {
      end = size - 1;
    } else {
      end = Number(rawEnd);
      if (!Number.isSafeInteger(end) || end < start) return undefined;
      end = Math.min(end, size - 1);
    }
  }
  return { start, end };
}

/**
 * Streams a verified binary media/PDF workspace file directly from the opened `FileHandle` with
 * strict anti-sniffing/CSP headers and full HTTP `Range` (`206 Partial Content` / `416`) support.
 *
 * Refuses raw HTTP serving of `.html`, `.htm`, `.svg`, and inline text kinds with `415` so active
 * content is NEVER served on Superspace's origin.
 */
export async function streamFilePreview(
  req: IncomingMessage,
  res: ServerResponse,
  rootDir: string,
  relPath: string,
  guardedDirs?: readonly string[],
  opts?: ResolveWorkspaceFileOptions,
): Promise<void> {
  const resolved = await resolveWorkspaceFile(rootDir, relPath, guardedDirs, opts);
  try {
    const head = await readHead(resolved.fh, resolved.size);
    const { kind, mime } = classifyFromHandleHead(head, resolved.name);

    // NEVER serve raw HTML or SVG (or text/mermaid previews) on Superspace's origin.
    if (isInlineTextKind(kind)) {
      throw new FilePreviewError(
        415,
        'HTML, SVG, Mermaid, and text previews must be fetched via ?meta=1 and rendered safely',
      );
    }

    if (resolved.size > MAX_FILE_PREVIEW_BYTES) {
      throw new FilePreviewError(413, `File exceeds ${Math.round(MAX_FILE_PREVIEW_BYTES / (1024 * 1024))} MiB preview limit`);
    }

    // Enforce sandbox CSP unconditionally on all served binary files; PDFs are served strictly
    // as attachment downloads (never framed unsandboxed on Superspace's origin), with an ASCII
    // fallback + RFC 5987 UTF-8 filename* so Unicode filenames never fail with ERR_INVALID_CHAR.
    const asciiFallback =
      resolved.name
        .replace(/[^\x20-\x7e]/g, '_')
        .replace(/["\\;]/g, '_')
        .trim() || 'document.pdf';
    const utf8Encoded = encodeURIComponent(resolved.name).replace(
      /[!'()*]/g,
      (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`,
    );
    const csp =
      kind === 'pdf'
        ? "default-src 'none'; sandbox; frame-ancestors 'none'"
        : "default-src 'none'; sandbox; frame-ancestors 'self'";

    const baseHeaders: Record<string, string | number> = {
      'content-type': mime,
      'x-content-type-options': 'nosniff',
      'cache-control': 'private, no-store',
      'content-security-policy': csp,
      'accept-ranges': 'bytes',
      ...(kind === 'pdf'
        ? { 'content-disposition': `attachment; filename="${asciiFallback}"; filename*=UTF-8''${utf8Encoded}` }
        : {}),
    };

    const rangeHeader = req.headers.range;
    let status = 200;
    let start = 0;
    let end = resolved.size - 1;

    if (typeof rangeHeader === 'string' && rangeHeader.trim()) {
      const parsed = parseSingleByteRange(rangeHeader, resolved.size);
      if (!parsed) {
        res.writeHead(416, {
          'content-range': `bytes */${resolved.size}`,
          'x-content-type-options': 'nosniff',
          'cache-control': 'private, no-store',
        });
        res.end();
        return;
      }
      status = 206;
      start = parsed.start;
      end = parsed.end;
      baseHeaders['content-range'] = `bytes ${start}-${end}/${resolved.size}`;
    }

    const contentLength = resolved.size === 0 ? 0 : end - start + 1;
    baseHeaders['content-length'] = contentLength;
    res.writeHead(status, baseHeaders);

    if (req.method === 'HEAD' || contentLength === 0) {
      res.end();
      return;
    }

    // Stream strictly from the already-opened FileHandle (zero path re-open / zero TOCTOU).
    const chunkBuf = Buffer.allocUnsafe(Math.min(STREAM_CHUNK_BYTES, contentLength));
    let pos = start;
    let remaining = contentLength;

    while (remaining > 0 && !res.destroyed && !res.writableEnded) {
      const toRead = Math.min(chunkBuf.length, remaining);
      const { bytesRead } = await resolved.fh.read(chunkBuf, 0, toRead, pos);
      if (bytesRead <= 0) break;
      pos += bytesRead;
      remaining -= bytesRead;
      const chunk = Buffer.from(chunkBuf.subarray(0, bytesRead));
      if (!res.write(chunk)) {
        await new Promise<void>((resolve) => {
          const onDone = () => {
            res.off('drain', onDone);
            res.off('close', onDone);
            res.off('error', onDone);
            resolve();
          };
          res.on('drain', onDone);
          res.on('close', onDone);
          res.on('error', onDone);
        });
      }
    }

    if (!res.destroyed && !res.writableEnded) {
      res.end();
    }
  } finally {
    await resolved.fh.close().catch(() => {});
  }
}
