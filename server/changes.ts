// Uncommitted changes in a session's folder, for reviewing what a session did: the git
// diff against HEAD plus new files. Read-only; nothing is staged, stashed or written.

import { createHash } from 'node:crypto';
import { lstat, open, readlink, realpath } from 'node:fs/promises';
import { constants } from 'node:fs';
import { dirname, join } from 'node:path';
import type { ChangedFile, Changes, DiffHunk } from '../shared/types.ts';
import { findRepo, insideTree, isolated, usesReftable, type Git } from './isolatedGit.ts';

// O_NOFOLLOW_ANY (macOS, not exported by Node): no symlink in any part of the path.
// Elsewhere only the last part is checked, and the inode check after opening does the rest.
const NO_LINKS = process.platform === 'darwin' ? 0x20000000 : constants.O_NOFOLLOW;

export const MAX_FILES = 300;
/** bb-style tiering thresholds: auto-render <= 500 lines, on-demand 501..20,000, too_large > 20,000. */
export const AUTO_DIFF_LINES = 500;
export const TOO_LARGE_DIFF_LINES = 20_000;
export const MAX_ON_DEMAND_BYTES = 2 * 1024 * 1024;

// Git runs isolated (server/isolatedGit.ts), so these only shape the output. Working-tree diffs
// pass `--ignore-submodules=all` so submodule configs/trees are never read; tree-to-tree and
// index-vs-HEAD diffs omit it so staged gitlink pointer changes remain reviewable and committable.
const DIFF_BASE = ['--no-color', '--no-ext-diff', '--no-textconv', '--src-prefix=a/', '--dst-prefix=b/', '-M', '-U3'];
const DIFF = [...DIFF_BASE, '--ignore-submodules=all'];

/**
 * Applies bb-style diff tiering to a list of changed files:
 * - `<= 500` lines: `tier: 'auto'` with hunks intact.
 * - `501..20,000` lines: `tier: 'on_demand'` with `hunks: []` unless `requestedFile === f.path`.
 * - `> 20,000` lines (or already marked `too_large`): `tier: 'too_large'`, `hunks: []`, `truncated: true`.
 */
export function applyDiffTiering(files: ChangedFile[], requestedFile?: string): ChangedFile[] {
  return files.map((f) => {
    if (f.binary) return { ...f, totalLines: f.totalLines ?? 0 };
    const totalLines = f.totalLines ?? f.added + f.removed;
    if (totalLines > TOO_LARGE_DIFF_LINES || f.tier === 'too_large') {
      return { ...f, hunks: [], tier: 'too_large', totalLines, truncated: true };
    }
    if (requestedFile && f.path === requestedFile) {
      return { ...f, tier: 'auto', totalLines };
    }
    if (totalLines > AUTO_DIFF_LINES) {
      const next: ChangedFile = { ...f, hunks: [], tier: 'on_demand', totalLines };
      delete next.truncated;
      return next;
    }
    return { ...f, tier: 'auto', totalLines };
  });
}

/** Decodes a Git C-quoted path token (`"..."`) back into its literal UTF-8 path string. */
function unquoteGitPath(raw: string): string {
  if (!raw.startsWith('"') || !raw.endsWith('"') || raw.length < 2) return raw;
  const inner = raw.slice(1, -1);
  const bytes: number[] = [];
  for (let i = 0; i < inner.length; i++) {
    const ch = inner[i];
    if (ch === '\\' && i + 1 < inner.length) {
      const next = inner[i + 1];
      if (next >= '0' && next <= '7' && i + 3 < inner.length && /^[0-7]{3}$/.test(inner.slice(i + 1, i + 4))) {
        bytes.push(parseInt(inner.slice(i + 1, i + 4), 8));
        i += 3;
        continue;
      }
      i++;
      switch (next) {
        case '"': bytes.push(0x22); break;
        case '\\': bytes.push(0x5c); break;
        case 'a': bytes.push(0x07); break;
        case 'b': bytes.push(0x08); break;
        case 'f': bytes.push(0x0c); break;
        case 'n': bytes.push(0x0a); break;
        case 'r': bytes.push(0x0d); break;
        case 't': bytes.push(0x09); break;
        case 'v': bytes.push(0x0b); break;
        default: bytes.push(...Buffer.from(next, 'utf8')); break;
      }
    } else {
      // Advance by full Unicode code point so supplementary characters (surrogate pairs like emoji)
      // encode as valid 4-byte UTF-8 sequences instead of corrupted UTF-16 code units.
      const cp = inner.codePointAt(i)!;
      const fullChar = String.fromCodePoint(cp);
      bytes.push(...Buffer.from(fullChar, 'utf8'));
      if (fullChar.length > 1) i += fullChar.length - 1;
    }
  }
  return Buffer.from(bytes).toString('utf8');
}

function stripDiffPrefix(p: string, prefix: 'a/' | 'b/'): string {
  return p.startsWith(prefix) ? p.slice(prefix.length) : p;
}

/** Extracts the new path from a `diff --git ...` header, handling Git C-quoted filenames. */
function parseDiffGitPath(line: string): string {
  const rest = line.slice('diff --git '.length);
  if (rest.startsWith('"')) {
    // Scan first quoted token ("a/...")
    let i = 1;
    while (i < rest.length) {
      if (rest[i] === '\\') { i += 2; continue; }
      if (rest[i] === '"') { i++; break; }
      i++;
    }
    const second = rest.slice(i).trimStart();
    if (second.startsWith('"')) return stripDiffPrefix(unquoteGitPath(second), 'b/');
    if (second.startsWith('b/')) return second.slice(2);
  }
  const mixed = /^a\/(.*) ("(?:\\.|[^"\\])*")$/.exec(rest);
  if (mixed) return stripDiffPrefix(unquoteGitPath(mixed[2]), 'b/');
  const plain = /^a\/(.*) b\/(.*)$/.exec(rest);
  if (plain) return plain[2];
  return rest;
}

/** Parses `git diff` output (unified, no colour) into files and hunks. */
export function parseDiff(text: string, maxLines = TOO_LARGE_DIFF_LINES): ChangedFile[] {
  const files: ChangedFile[] = [];
  let file: ChangedFile | undefined;
  let hunk: DiffHunk | undefined;
  let inHunk = false;
  for (const line of text.split('\n')) {
    if (line.startsWith('diff --git ')) {
      file = { path: parseDiffGitPath(line), status: 'modified', hunks: [], added: 0, removed: 0 };
      files.push(file);
      hunk = undefined;
      inHunk = false;
    } else if (!file) {
      continue;
    } else if (!inHunk && line.startsWith('new file mode')) file.status = 'added';
    else if (!inHunk && line.startsWith('deleted file mode')) file.status = 'deleted';
    else if (!inHunk && line.startsWith('rename from ')) {
      file.status = 'renamed';
      file.oldPath = unquoteGitPath(line.slice(12));
    } else if (!inHunk && line.startsWith('rename to ')) file.path = unquoteGitPath(line.slice(10));
    else if (!inHunk && line.startsWith('Binary files')) file.binary = true;
    else if (line.startsWith('@@')) {
      inHunk = true;
      if (file.truncated) {
        hunk = undefined;
        continue;
      }
      const m = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/.exec(line);
      hunk = { oldStart: Number(m?.[1] ?? 0), oldLines: Number(m?.[2] ?? 1), newStart: Number(m?.[3] ?? 0), newLines: Number(m?.[4] ?? 1), lines: [] };
      file.hunks.push(hunk);
    } else if (inHunk && /^[ +\-\\]/.test(line)) {
      if (line.startsWith('\\')) continue; // "\ No newline at end of file"
      if (line.startsWith('+')) file.added++;
      else if (line.startsWith('-')) file.removed++;
      if (file.added + file.removed > maxLines) {
        file.truncated = true;
        hunk = undefined;
      } else if (hunk) {
        hunk.lines.push(line);
      }
    }
  }
  return files;
}

interface DiffMeta {
  path: string;
  oldPath?: string;
  status: ChangedFile['status'];
  added: number;
  removed: number;
  binary?: boolean;
}

/** Parses `git diff --name-status -M -z` output into status + path/oldPath entries. */
function parseNameStatusZ(raw: string): Map<string, { status: ChangedFile['status']; oldPath?: string }> {
  const parts = raw.split('\0');
  const map = new Map<string, { status: ChangedFile['status']; oldPath?: string }>();
  for (let i = 0; i < parts.length; ) {
    const code = parts[i++];
    if (!code) break;
    const ch = code[0];
    if (ch === 'R' || ch === 'C') {
      const oldPath = parts[i++] ?? '';
      const newPath = parts[i++] ?? '';
      if (newPath) map.set(newPath, { status: ch === 'R' ? 'renamed' : 'added', oldPath: ch === 'R' ? oldPath : undefined });
    } else {
      const path = parts[i++] ?? '';
      if (!path) continue;
      const status: ChangedFile['status'] = ch === 'A' ? 'added' : ch === 'D' ? 'deleted' : 'modified';
      map.set(path, { status });
    }
  }
  return map;
}

/** Parses `git diff --numstat -M -z` output, combining with `--name-status` metadata. */
function parseNumstatZ(raw: string, statusMap: Map<string, { status: ChangedFile['status']; oldPath?: string }>): DiffMeta[] {
  const parts = raw.split('\0');
  const out: DiffMeta[] = [];
  for (let i = 0; i < parts.length; ) {
    const entry = parts[i++];
    if (!entry) break;
    const t1 = entry.indexOf('\t');
    const t2 = t1 >= 0 ? entry.indexOf('\t', t1 + 1) : -1;
    if (t1 < 0 || t2 < 0) continue;
    const addStr = entry.slice(0, t1);
    const remStr = entry.slice(t1 + 1, t2);
    const pathPart = entry.slice(t2 + 1);
    let path: string;
    let oldPath: string | undefined;
    if (pathPart === '') {
      // Rename or copy in -z mode: `<add>\t<del>\t\0<oldPath>\0<newPath>\0`
      oldPath = parts[i++] ?? '';
      path = parts[i++] ?? '';
    } else {
      path = pathPart;
    }
    if (!path) continue;
    const binary = addStr === '-' && remStr === '-';
    const added = binary ? 0 : Number(addStr) || 0;
    const removed = binary ? 0 : Number(remStr) || 0;
    const st = statusMap.get(path);
    out.push({
      path,
      oldPath: st?.oldPath ?? oldPath,
      status: st?.status ?? (oldPath ? 'renamed' : 'modified'),
      added,
      removed,
      binary: binary || undefined,
    });
  }
  return out;
}

function sliceUtf8Bytes(text: string, maxBytes: number): { text: string; sliced: boolean } {
  const buf = Buffer.from(text, 'utf8');
  if (buf.length <= maxBytes) return { text, sliced: false };
  let end = maxBytes;
  // Walk back to avoid splitting a multi-byte UTF-8 sequence, then cut at the last newline.
  while (end > 0 && (buf[end] & 0xc0) === 0x80) end--;
  let slice = buf.subarray(0, end).toString('utf8');
  const nl = slice.lastIndexOf('\n');
  if (nl > 0) slice = slice.slice(0, nl);
  return { text: slice, sliced: true };
}

/** Extracts paths whose staged diff against HEAD involves a gitlink (mode `160000`) entry. */
function parseStagedGitlinkPaths(raw: string): Set<string> {
  const out = new Set<string>();
  const parts = raw.split('\0');
  for (let i = 0; i < parts.length; ) {
    const header = parts[i++];
    if (!header || !header.startsWith(':')) break;
    const fields = header.slice(1).split(' ');
    const oldMode = fields[0] ?? '';
    const newMode = fields[1] ?? '';
    const status = fields[4] ?? '';
    const p1 = parts[i++] ?? '';
    const p2 = status.startsWith('R') || status.startsWith('C') ? (parts[i++] ?? '') : undefined;
    const path = p2 ?? p1;
    if ((oldMode === '160000' || newMode === '160000') && path) out.add(path);
  }
  return out;
}

const FULL_OID = /^[0-9a-f]{40}([0-9a-f]{24})?$/;

/**
 * Diffs tracked files between `base` and `target` (or working tree when `target` is omitted)
 * using bb-style diff tiering. Reused by both `changesIn` and `checkpointDiff`.
 */
export async function diffTracked(
  git: Git,
  base: string,
  target?: string,
  opts?: { file?: string },
): Promise<{ files: ChangedFile[]; totalTracked: number }> {
  if (!FULL_OID.test(base) || (target !== undefined && !FULL_OID.test(target))) {
    throw new Error('Invalid git object id');
  }
  const revArgs = target ? [base, target] : [base];
  const isTreeToTree = target !== undefined;
  const submodFlag = isTreeToTree ? [] : ['--ignore-submodules=all'];
  const diffFlags = isTreeToTree ? DIFF_BASE : DIFF;
  const requested = opts?.file;

  type TrackedMeta = DiffMeta & { cachedOnly?: boolean };
  let meta: TrackedMeta[];
  try {
    const [numstatRaw, nameStatusRaw, cachedRaw, cachedNumRaw, cachedNsRaw] = await Promise.all([
      git(['diff', '--numstat', '-M', ...submodFlag, '-z', ...revArgs, '--']),
      git(['diff', '--name-status', '-M', ...submodFlag, '-z', ...revArgs, '--']),
      // For working-tree diffs, also inspect staged gitlink (160000) changes against HEAD without
      // `--ignore-submodules=all` (pure index-vs-HEAD, never reads submodule dirs/configs) while
      // never surfacing ordinary files whose working-tree contents already match HEAD.
      isTreeToTree ? Promise.resolve('') : git(['diff', '--cached', '--raw', '-z', base, '--']),
      isTreeToTree ? Promise.resolve('') : git(['diff', '--cached', '--numstat', '-M', '-z', base, '--']),
      isTreeToTree ? Promise.resolve('') : git(['diff', '--cached', '--name-status', '-M', '-z', base, '--']),
    ]);
    const statusMap = parseNameStatusZ(nameStatusRaw);
    meta = parseNumstatZ(numstatRaw, statusMap).filter((m) => insideTree(m.path) && (!m.oldPath || insideTree(m.oldPath)));
    if (!isTreeToTree && cachedRaw && cachedNumRaw) {
      const gitlinkPaths = parseStagedGitlinkPaths(cachedRaw);
      if (gitlinkPaths.size > 0) {
        const seen = new Set(meta.map((m) => m.path));
        const cachedStatus = parseNameStatusZ(cachedNsRaw);
        for (const cm of parseNumstatZ(cachedNumRaw, cachedStatus)) {
          if (gitlinkPaths.has(cm.path) && !seen.has(cm.path) && insideTree(cm.path) && (!cm.oldPath || insideTree(cm.oldPath))) {
            meta.push({ ...cm, cachedOnly: true });
            seen.add(cm.path);
          }
        }
      }
    }
  } catch {
    // Contents unavailable (e.g. a partial clone missing objects, which are never fetched
    // here): list the files without their diffs.
    const fallback = (await git(['diff', '--name-status', '--no-renames', '-z', ...submodFlag, ...revArgs, '--']).catch(() => ''))
      .split('\0')
      .filter(Boolean)
      .reduce<ChangedFile[]>((list, part, i, all) => {
        if (i % 2 === 0) {
          const p = all[i + 1] ?? part;
          if (insideTree(p) && (!requested || p === requested)) {
            list.push({
              path: p,
              status: part === 'A' ? 'added' : part === 'D' ? 'deleted' : 'modified',
              hunks: [],
              added: 0,
              removed: 0,
              tier: 'auto',
              totalLines: 0,
              truncated: true,
            });
          }
        }
        return list;
      }, []);
    return { files: fallback.slice(0, MAX_FILES), totalTracked: fallback.length };
  }

  // Single-file on-demand diff load (up to 20,000 lines / 2 MiB).
  if (requested) {
    const m = meta.find((entry) => entry.path === requested);
    if (!m) return { files: [], totalTracked: 0 };
    if (m.binary) {
      return {
        files: [{ path: m.path, oldPath: m.oldPath, status: m.status, hunks: [], added: 0, removed: 0, binary: true, totalLines: 0 }],
        totalTracked: 1,
      };
    }
    const totalLines = m.added + m.removed;
    if (totalLines > TOO_LARGE_DIFF_LINES) {
      return {
        files: [
          {
            path: m.path,
            oldPath: m.oldPath,
            status: m.status,
            hunks: [],
            added: m.added,
            removed: m.removed,
            tier: 'too_large',
            totalLines,
            truncated: true,
          },
        ],
        totalTracked: 1,
      };
    }
    const pathspecs = (m.oldPath ? [m.oldPath, m.path] : [m.path]).map((p) => `:(literal)${p}`);
    const raw = m.cachedOnly
      ? await git(['diff', '--cached', ...DIFF_BASE, base, '--', ...pathspecs])
      : await git(['diff', ...diffFlags, ...revArgs, '--', ...pathspecs]);
    const { text, sliced } = sliceUtf8Bytes(raw, MAX_ON_DEMAND_BYTES);
    const parsed = parseDiff(text, TOO_LARGE_DIFF_LINES);
    const match = parsed.find((f) => f.path === m.path) ?? parsed[0];
    if (!match) {
      return {
        files: [{ path: m.path, oldPath: m.oldPath, status: m.status, hunks: [], added: m.added, removed: m.removed, tier: 'auto', totalLines }],
        totalTracked: 1,
      };
    }
    const file: ChangedFile = {
      ...match,
      path: m.path,
      oldPath: m.oldPath ?? match.oldPath,
      status: m.status,
      added: m.added,
      removed: m.removed,
      totalLines,
      tier: 'auto',
      ...(sliced || match.truncated ? { truncated: true } : {}),
    };
    return { files: applyDiffTiering([file], requested), totalTracked: 1 };
  }

  // Overview load: only stream full hunks for files within AUTO_DIFF_LINES.
  const totalTracked = meta.length;
  const bounded = meta.slice(0, MAX_FILES);
  const autoMeta = bounded.filter((m) => !m.binary && m.added + m.removed <= AUTO_DIFF_LINES);
  const autoNormal = autoMeta.filter((m) => !m.cachedOnly);
  const autoCachedOnly = autoMeta.filter((m) => m.cachedOnly);
  const parsedByPath = new Map<string, ChangedFile>();

  if (autoNormal.length > 0) {
    const allAuto = autoNormal.length === totalTracked && autoCachedOnly.length === 0;
    const args = allAuto
      ? ['diff', ...diffFlags, ...revArgs, '--']
      : ['diff', ...diffFlags, ...revArgs, '--', ...autoNormal.flatMap((m) => (m.oldPath ? [m.oldPath, m.path] : [m.path])).map((p) => `:(literal)${p}`)];
    const raw = await git(args);
    for (const f of parseDiff(raw, AUTO_DIFF_LINES)) {
      if (insideTree(f.path)) parsedByPath.set(f.path, f);
    }
  }
  if (autoCachedOnly.length > 0) {
    const specs = autoCachedOnly.flatMap((m) => (m.oldPath ? [m.oldPath, m.path] : [m.path])).map((p) => `:(literal)${p}`);
    const raw = await git(['diff', '--cached', ...DIFF_BASE, base, '--', ...specs]);
    for (const f of parseDiff(raw, AUTO_DIFF_LINES)) {
      if (insideTree(f.path)) parsedByPath.set(f.path, f);
    }
  }

  const files: ChangedFile[] = bounded.map((m) => {
    if (m.binary) {
      return { path: m.path, oldPath: m.oldPath, status: m.status, hunks: [], added: 0, removed: 0, binary: true, totalLines: 0 };
    }
    const totalLines = m.added + m.removed;
    if (totalLines > TOO_LARGE_DIFF_LINES) {
      return { path: m.path, oldPath: m.oldPath, status: m.status, hunks: [], added: m.added, removed: m.removed, tier: 'too_large', totalLines, truncated: true };
    }
    if (totalLines > AUTO_DIFF_LINES) {
      return { path: m.path, oldPath: m.oldPath, status: m.status, hunks: [], added: m.added, removed: m.removed, tier: 'on_demand', totalLines };
    }
    const parsed = parsedByPath.get(m.path);
    if (parsed) {
      return {
        ...parsed,
        path: m.path,
        oldPath: m.oldPath ?? parsed.oldPath,
        status: m.status,
        added: m.added,
        removed: m.removed,
        tier: 'auto',
        totalLines,
      };
    }
    return { path: m.path, oldPath: m.oldPath, status: m.status, hunks: [], added: m.added, removed: m.removed, tier: 'auto', totalLines };
  });

  return { files: applyDiffTiering(files), totalTracked };
}

/** Counts newline-delimited lines in a UTF-8 buffer without allocating strings. */
function countBufferLines(buf: Buffer): number {
  if (buf.length === 0) return 0;
  let lines = 0;
  for (let i = 0; i < buf.length; i++) {
    if (buf[i] === 0x0a) lines++;
  }
  if (buf[buf.length - 1] !== 0x0a) lines++;
  return lines;
}

/** A new, untracked file as an all-added diff (tiered; links aren't followed). */
async function newFile(root: string, path: string, opts?: { onDemand?: boolean }): Promise<ChangedFile> {
  const file: ChangedFile = { path, status: 'added', hunks: [], added: 0, removed: 0 };
  let fh;
  try {
    // The folder it's in must still be inside the repository (not swapped for a link since listing).
    const parent = await realpath(dirname(join(root, path)));
    if (parent !== root && !parent.startsWith(root + '/')) {
      file.binary = true;
      return file;
    }
    const st = await lstat(join(root, path));
    if (st.isSymbolicLink()) {
      // As git shows a link: its target, as the one line of the file.
      const target = await readlink(join(root, path));
      file.added = 1;
      file.totalLines = 1;
      file.tier = 'auto';
      file.hunks.push({ oldStart: 0, oldLines: 0, newStart: 1, newLines: 1, lines: [`+${target}`] });
      return file;
    }
    if (!st.isFile()) {
      file.binary = true;
      return file;
    }
    // No following a link anywhere in the path (macOS refuses it in the kernel, in one step,
    // so a folder swapped for a link can't race this), no blocking on a pipe swapped in.
    fh = await open(join(root, path), constants.O_RDONLY | constants.O_NONBLOCK | NO_LINKS);
    const opened = await fh.stat();
    // What was opened must be the file now at that path inside the repository: a folder on
    // the way swapped for a link (before or after the check) is caught here.
    const now = await realpath(join(root, path)).catch(() => '');
    const here = now.startsWith(root + '/') ? await lstat(now).catch(() => undefined) : undefined;
    if (!opened.isFile() || !here || here.dev !== opened.dev || here.ino !== opened.ino) {
      file.binary = true;
      return file;
    }
    const size = opened.size;
    const readLen = Math.min(size, MAX_ON_DEMAND_BYTES);
    const buf = Buffer.alloc(readLen);
    if (readLen > 0) await fh.read(buf, 0, readLen, 0);
    if (buf.includes(0)) {
      file.binary = true;
      return file;
    }
    const lineCount = countBufferLines(buf);
    file.added = lineCount;
    file.totalLines = lineCount;

    if (size > MAX_ON_DEMAND_BYTES || lineCount > TOO_LARGE_DIFF_LINES) {
      file.tier = 'too_large';
      file.truncated = true;
      return file;
    }
    if (!opts?.onDemand && lineCount > AUTO_DIFF_LINES) {
      file.tier = 'on_demand';
      return file;
    }
    const lines = buf.toString('utf8').split('\n');
    if (lines.at(-1) === '') lines.pop();
    file.added = lines.length;
    file.totalLines = lines.length;
    file.tier = 'auto';
    file.hunks.push({ oldStart: 0, oldLines: 0, newStart: 1, newLines: lines.length, lines: lines.map((l) => `+${l}`) });
  } catch {
    file.binary = true; // Unreadable (a directory symlink, permissions): listed without content.
  } finally {
    await fh?.close();
  }
  return file;
}

function parsePorcelainV2Paths(status: string): string[] {
  const tokens = status.split('\0');
  const paths = new Set<string>();
  for (let i = 0; i < tokens.length; i++) {
    const rec = tokens[i];
    if (!rec) continue;
    const tag = rec[0];
    if (tag === '?') {
      const p = rec.slice(2);
      if (p) paths.add(p);
    } else if (tag === '1') {
      // 1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>
      let spaces = 0;
      for (let j = 0; j < rec.length; j++) {
        if (rec[j] === ' ' && ++spaces === 8) {
          paths.add(rec.slice(j + 1));
          break;
        }
      }
    } else if (tag === '2') {
      // 2 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <Xscore> <path>\0<origPath>
      let spaces = 0;
      for (let j = 0; j < rec.length; j++) {
        if (rec[j] === ' ' && ++spaces === 9) {
          paths.add(rec.slice(j + 1));
          break;
        }
      }
      if (i + 1 < tokens.length) i++;
    } else if (tag === 'u') {
      // u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>
      let spaces = 0;
      for (let j = 0; j < rec.length; j++) {
        if (rec[j] === ' ' && ++spaces === 10) {
          paths.add(rec.slice(j + 1));
          break;
        }
      }
    }
  }
  return [...paths].sort();
}

async function hashFileContentsNoFollow(absPath: string): Promise<string> {
  // O_NONBLOCK prevents blocking indefinitely if a regular file is swapped for a FIFO between lstat and open.
  const fh = await open(absPath, constants.O_RDONLY | NO_LINKS | constants.O_NONBLOCK);
  try {
    const fst = await fh.stat();
    if (!fst.isFile()) {
      throw new Error('Refusing to hash non-regular file');
    }
    const h = createHash('sha256');
    const buf = Buffer.allocUnsafe(64 * 1024);
    for (;;) {
      const { bytesRead } = await fh.read(buf, 0, buf.length, null);
      if (bytesRead === 0) break;
      h.update(buf.subarray(0, bytesRead));
    }
    return h.digest('hex');
  } finally {
    await fh.close();
  }
}

/**
 * Computes a content-addressed snapshot token over HEAD, porcelain-v2 index/worktree metadata
 * (with `--ignore-submodules=all` so submodule configs are never traversed), and the exact
 * working-tree bytes/modes/symlink targets of every changed or untracked file.
 * Fails closed (throws) if git status or file hashing fails.
 */
export async function computeWorkingTreeStateToken(
  runGit: (args: string[]) => Promise<string>,
  repoRoot: string,
  headCommit: string | undefined,
): Promise<string> {
  const status = await runGit([
    'status',
    '--porcelain=v2',
    '-z',
    '--untracked-files=all',
    '--ignore-submodules=all',
    '--',
    '.',
    ':(exclude,literal).superspace/worktrees',
  ]);
  const digest = createHash('sha256');
  digest.update(headCommit ?? 'unborn');
  digest.update('\0');
  digest.update(status);

  for (const rel of parsePorcelainV2Paths(status)) {
    if (!insideTree(rel)) continue;
    const abs = join(repoRoot, rel);
    digest.update('\0ENTRY\0');
    digest.update(rel);
    digest.update('\0');
    const st = await lstat(abs).catch((err: NodeJS.ErrnoException) => {
      if (err?.code === 'ENOENT') return undefined;
      throw err;
    });
    if (!st) {
      digest.update('MISSING');
    } else if (st.isSymbolicLink()) {
      const target = await readlink(abs);
      digest.update(`LNK:${st.mode}:${target}`);
    } else if (st.isFile()) {
      const fileHash = await hashFileContentsNoFollow(abs);
      digest.update(`FILE:${st.mode}:${st.size}:${fileHash}`);
    } else if (st.isDirectory()) {
      digest.update(`DIR:${st.mode}`);
    } else {
      digest.update(`OTHER:${st.mode}`);
    }
  }
  return digest.digest('hex').slice(0, 20);
}

export async function changesIn(cwd: string, opts?: { file?: string }): Promise<Changes> {
  const repo = await findRepo(cwd);
  if (!repo) return { git: false, files: [] };
  if (await usesReftable(repo)) return { git: true, root: repo.root, files: [], note: 'This repository keeps its refs in a reftable, which Superspace can’t read yet.' };
  const requested = opts?.file;
  if (requested !== undefined && !insideTree(requested)) {
    return { git: true, root: repo.root, files: [], note: 'Invalid file path.' };
  }
  return isolated(repo, async (git, head) => {
    // An index naming paths outside the working tree would make git read files there.
    const indexed = (await git(['ls-files', '-z', '--cached'])).split('\0').filter(Boolean);
    if (indexed.some((p) => !insideTree(p))) {
      return { git: true, root: repo.root, branch: head.branch, files: [], note: 'This repository’s index lists paths outside it, so Superspace won’t read its changes.' };
    }
    // Against HEAD (staged and unstaged together). A repository without commits yet is
    // compared with the empty tree, so staged new files show too.
    const base = head.commit ?? (await git(['hash-object', '-t', 'tree', '/dev/null'])).trim();

    if (requested) {
      const tracked = await diffTracked(git, base, undefined, { file: requested });
      if (tracked.files.length > 0) {
        return { git: true, root: repo.root, branch: head.branch, ...(head.commit ? { headOid: head.commit } : {}), files: tracked.files, more: false };
      }
      const untracked = (await git(['ls-files', '-z', '--others', '--exclude-standard', '--', `:(literal)${requested}`]))
        .split('\0')
        .filter((p) => p === requested && insideTree(p));
      if (untracked.length > 0) {
        const f = await newFile(repo.root, requested, { onDemand: true });
        return { git: true, root: repo.root, branch: head.branch, ...(head.commit ? { headOid: head.commit } : {}), files: applyDiffTiering([f], requested), more: false };
      }
      return { git: true, root: repo.root, branch: head.branch, ...(head.commit ? { headOid: head.commit } : {}), files: [], more: false };
    }

    // Verify snapshot stability across diff collection (retry once if a concurrent edit occurred
    // while reading; omit stateToken so commits fail closed until Oskar refreshes an idle snapshot).
    let files: ChangedFile[] = [];
    let totalTracked = 0;
    let untracked: string[] = [];
    let stateToken: string | undefined;
    let unstableNote: string | undefined;

    for (let attempt = 0; attempt < 2; attempt++) {
      const tokenBefore = await computeWorkingTreeStateToken(git, repo.root, head.commit).catch(() => undefined);
      const tracked = await diffTracked(git, base);
      files = tracked.files;
      totalTracked = tracked.totalTracked;
      untracked = (await git(['ls-files', '-z', '--others', '--exclude-standard'])).split('\0').filter((p) => p && insideTree(p));
      for (const path of untracked.slice(0, Math.max(0, MAX_FILES - files.length))) {
        files.push(await newFile(repo.root, path));
      }
      const tokenAfter = await computeWorkingTreeStateToken(git, repo.root, head.commit).catch(() => undefined);
      if (tokenBefore && tokenAfter && tokenBefore === tokenAfter) {
        stateToken = tokenAfter;
        unstableNote = undefined;
        break;
      }
      stateToken = undefined;
      unstableNote = !tokenBefore || !tokenAfter
        ? 'Could not verify a stable working-tree snapshot (unreadable or special file). Refresh before committing.'
        : 'Files changed while reading the diff. Refresh once edits settle before committing.';
    }

    return {
      git: true,
      root: repo.root,
      branch: head.branch,
      ...(head.commit ? { headOid: head.commit } : {}),
      ...(stateToken ? { stateToken } : {}),
      ...(unstableNote ? { note: unstableNote } : {}),
      files: applyDiffTiering(files.slice(0, MAX_FILES)),
      more: totalTracked + untracked.length > MAX_FILES,
    };
  });
}
