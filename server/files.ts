// File paths in a session's folder, for @-mentions. Read-only: lists names, never contents.

import { readdir, realpath } from 'node:fs/promises';
import { join, relative } from 'node:path';
import { findRepo, insideTree, isolated } from './isolatedGit.ts';

const MAX_FILES = 20_000;
const SKIP = new Set(['.git', 'node_modules', '.build', 'dist', 'build', 'DerivedData', '.next', '.venv', '__pycache__']);
const cache = new Map<string, { at: number; files: Promise<string[]> }>();

/** Tracked and untracked-but-not-ignored files under git (read in isolation); otherwise a bounded walk. */
async function list(cwd: string): Promise<string[]> {
  const repo = await findRepo(cwd);
  if (repo) {
    try {
      // -z: names as they are (no quoting of non-ASCII or special characters).
      const out = await isolated(repo, (git) => git(['ls-files', '-z', '-co', '--exclude-standard']));
      const prefix = relative(repo.root, await realpath(cwd).catch(() => cwd));
      const all = out.split('\0').filter((p) => p && insideTree(p));
      // Paths relative to the session's folder, which may be inside the repository.
      return (prefix ? all.filter((p) => p.startsWith(prefix + '/')).map((p) => p.slice(prefix.length + 1)) : all).slice(0, MAX_FILES);
    } catch {
      // Fall through to walking the folder.
    }
  }
  return walk(cwd).catch(() => []);
}

async function walk(root: string): Promise<string[]> {
  const out: string[] = [];
  const queue = [root];
  while (queue.length && out.length < MAX_FILES) {
    const dir = queue.shift()!;
    let entries;
    try {
      entries = await readdir(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const e of entries) {
      if (e.name.startsWith('.') && e.name !== '.github') continue;
      const path = join(dir, e.name);
      if (e.isDirectory()) {
        if (!SKIP.has(e.name) && relative(root, path).split('/').length < 8) queue.push(path);
      } else if (e.isFile()) out.push(relative(root, path));
    }
  }
  return out;
}

function fuzzyScore(haystack: string, rawHaystack: string, query: string): number {
  let qi = 0;
  let score = 0;
  let first = -1;
  let prev = -2;
  for (let hi = 0; hi < haystack.length && qi < query.length; hi++) {
    if (haystack[hi] !== query[qi]) continue;
    if (first === -1) first = hi;
    const isBoundary =
      hi === 0 ||
      haystack[hi - 1] === '/' ||
      haystack[hi - 1] === '-' ||
      haystack[hi - 1] === '_' ||
      haystack[hi - 1] === '.' ||
      (rawHaystack[hi]! >= 'A' && rawHaystack[hi]! <= 'Z' && rawHaystack[hi - 1]! >= 'a' && rawHaystack[hi - 1]! <= 'z');
    if (hi === prev + 1) score += 0; // contiguous run
    else if (isBoundary) score += 1;
    else score += 3;
    prev = hi;
    qi++;
  }
  if (qi < query.length) return -1;
  const span = prev - first + 1;
  return score + (span - query.length) * 0.25;
}

/**
 * Scores how well `path` matches `query` (lower is better; `-1` means no match).
 * Tier 0: basename prefix · Tier 1: basename substring · Tier 2: path substring
 * Tier 3: fuzzy subsequence on basename · Tier 4: fuzzy subsequence on full path.
 */
export function scoreFileMatch(path: string, query: string): number {
  const q = query.trim().toLowerCase();
  if (!q) return 1;
  const p = path.toLowerCase();
  const slash = p.lastIndexOf('/');
  const name = slash >= 0 ? p.slice(slash + 1) : p;
  const rawName = slash >= 0 ? path.slice(slash + 1) : path;
  if (name.startsWith(q)) return 0;
  if (name.includes(q)) return 10 + name.indexOf(q) * 0.01;
  if (p.includes(q)) return 20 + p.indexOf(q) * 0.005;
  const nameFuzzy = fuzzyScore(name, rawName, q);
  if (nameFuzzy >= 0) return 30 + nameFuzzy;
  const pathFuzzy = fuzzyScore(p, path, q);
  if (pathFuzzy >= 0) return 60 + pathFuzzy;
  return -1;
}

/** Up to `limit` paths matching `query`, best first: prefix, substring, then fuzzy subsequence. */
export async function findFiles(cwd: string, query: string, limit = 30): Promise<string[]> {
  let entry = cache.get(cwd);
  if (!entry || Date.now() - entry.at > 30_000) cache.set(cwd, (entry = { at: Date.now(), files: list(cwd) }));
  const files = await entry.files;
  const scored: { path: string; score: number }[] = [];
  for (const path of files) {
    const score = scoreFileMatch(path, query);
    if (score >= 0) scored.push({ path, score });
  }
  scored.sort((a, b) => a.score - b.score || a.path.length - b.path.length || a.path.localeCompare(b.path));
  return scored.slice(0, limit).map((s) => s.path);
}
