// Read-only local discovery of custom slash commands and skills for composer `/` autocomplete.
// Security invariants:
// - Reads ONLY regular non-symlink `.md` / `SKILL.md` files strictly inside canonicalized command/skill roots.
// - Opens files with `O_NOFOLLOW_ANY` (macOS) / `O_NOFOLLOW` and checks `fh.stat().isFile()`, preventing
//   symlink escapes or accidental credential/secret reads.

import { constants } from 'node:fs';
import { lstat, open, readdir, realpath } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, join } from 'node:path';
import type { CommandOption } from '../shared/types.ts';

const CACHE_TTL_MS = 30_000;
const MAX_FRONTMATTER_BYTES = 2048;
const MAX_COMMANDS = 120;
const O_NOFOLLOW_ANY = 0x20000000;
const NO_LINKS = process.platform === 'darwin' ? O_NOFOLLOW_ANY : constants.O_NOFOLLOW;
const CASE_INSENSITIVE_FS = process.platform === 'darwin' || process.platform === 'win32';

const cache = new Map<string, { at: number; commands: Promise<CommandOption[]> }>();

function pathKey(p: string): string {
  const norm = p.length > 1 && p.endsWith('/') ? p.slice(0, -1) : p;
  return CASE_INSENSITIVE_FS ? norm.toLowerCase() : norm;
}

function isStrictlyInside(candidate: string, root: string): boolean {
  const c = pathKey(candidate);
  const r = pathKey(root);
  return c.startsWith(r + '/');
}

/** Extracts simple YAML frontmatter key/values (`name`, `description`, `argument-hint`) from markdown head. */
export function parseCommandFrontmatter(head: string): { name?: string; description?: string; argumentHint?: string } {
  const m = /^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/.exec(head);
  if (!m) return {};
  const out: { name?: string; description?: string; argumentHint?: string } = {};
  const lines = m[1]!.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const rawLine = lines[i]!;
    if (/^\s/.test(rawLine)) continue;
    const kv = /^([a-zA-Z0-9_-]+)\s*:\s*(.*)$/.exec(rawLine.trim());
    if (!kv) continue;
    const key = kv[1]!.toLowerCase();
    let val = kv[2]!.trim();
    if (val === '>' || val === '>-' || val === '|' || val === '|-') {
      const block: string[] = [];
      while (i + 1 < lines.length && (/^\s+\S/.test(lines[i + 1]!) || lines[i + 1]!.trim() === '')) {
        i++;
        const trimmed = lines[i]!.trim();
        if (trimmed) block.push(trimmed);
      }
      val = block.join(' ');
    } else if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) {
      val = val.slice(1, -1).trim();
    }
    if (!val) continue;
    if (key === 'name') out.name = val.replace(/^\/+/, '');
    else if (key === 'description') out.description = val.slice(0, 160);
    else if (key === 'argument-hint' || key === 'argumenthint') out.argumentHint = val.slice(0, 80);
  }
  return out;
}

/**
 * Symlink-safe, root-contained, handle-bound read of the first 2 KB of a markdown command/skill file.
 * Refuses symlinks at any segment inside `canonicalRoot` and refuses non-regular files.
 */
async function readContainedHead(canonicalRoot: string, relSegments: readonly string[]): Promise<string | undefined> {
  let cur = canonicalRoot;
  for (const seg of relSegments) {
    if (!seg || seg === '.' || seg === '..' || seg.includes('/') || seg.includes('\\')) return undefined;
    cur = join(cur, seg);
    try {
      const st = await lstat(cur);
      if (st.isSymbolicLink()) return undefined;
    } catch {
      return undefined;
    }
  }
  if (!isStrictlyInside(cur, canonicalRoot)) return undefined;
  let fh;
  try {
    fh = await open(cur, constants.O_RDONLY | NO_LINKS);
    const st = await fh.stat();
    if (!st.isFile()) return undefined;
    const buf = Buffer.allocUnsafe(Math.min(MAX_FRONTMATTER_BYTES, st.size));
    if (buf.length === 0) return '';
    const { bytesRead } = await fh.read(buf, 0, buf.length, 0);
    return buf.subarray(0, bytesRead).toString('utf8');
  } catch {
    return undefined;
  } finally {
    await fh?.close().catch(() => {});
  }
}

async function canonicalizeRoot(dir: string): Promise<string | undefined> {
  try {
    const st = await lstat(dir);
    if (st.isSymbolicLink() || !st.isDirectory()) return undefined;
    return await realpath(dir);
  } catch {
    return undefined;
  }
}

async function scanCommandsDir(rootDir: string, out: CommandOption[]): Promise<void> {
  const canonicalRoot = await canonicalizeRoot(rootDir);
  if (!canonicalRoot) return;

  const walk = async (relDir: string[], prefix: string): Promise<void> => {
    const fullDir = relDir.length ? join(canonicalRoot, ...relDir) : canonicalRoot;
    let entries;
    try {
      entries = await readdir(fullDir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const e of entries) {
      if (out.length >= MAX_COMMANDS) return;
      if (e.name.startsWith('.') || e.isSymbolicLink()) continue;
      if (e.isDirectory() && !prefix) {
        await walk([...relDir, e.name], `${e.name}:`);
      } else if (e.isFile() && e.name.endsWith('.md')) {
        const stem = basename(e.name, '.md');
        if (!stem || stem.toLowerCase() === 'readme') continue;
        const head = await readContainedHead(canonicalRoot, [...relDir, e.name]);
        if (head === undefined) continue;
        const fm = parseCommandFrontmatter(head);
        const name = fm.name || `${prefix}${stem}`;
        out.push({
          name,
          ...(fm.description ? { description: fm.description } : {}),
          ...(fm.argumentHint ? { argumentHint: fm.argumentHint } : {}),
        });
      }
    }
  };

  await walk([], '');
}

async function scanSkillsDir(rootDir: string, out: CommandOption[]): Promise<void> {
  const canonicalRoot = await canonicalizeRoot(rootDir);
  if (!canonicalRoot) return;

  let entries;
  try {
    entries = await readdir(canonicalRoot, { withFileTypes: true });
  } catch {
    return;
  }
  for (const e of entries) {
    if (out.length >= MAX_COMMANDS) return;
    // Reject symlinked skill directories strictly so external secrets/trees can never be read.
    if (e.name.startsWith('.') || e.isSymbolicLink() || !e.isDirectory()) continue;
    const head = await readContainedHead(canonicalRoot, [e.name, 'SKILL.md']);
    if (head === undefined) continue;
    const fm = parseCommandFrontmatter(head);
    const name = fm.name || e.name;
    out.push({
      name,
      ...(fm.description ? { description: fm.description } : {}),
      ...(fm.argumentHint ? { argumentHint: fm.argumentHint } : {}),
    });
  }
}

/** Merges runtime backend commands (winning on conflicts) with locally discovered commands/skills. */
export function mergeCommands(runtime: readonly CommandOption[] | undefined, local: readonly CommandOption[]): CommandOption[] {
  const seen = new Set<string>();
  const out: CommandOption[] = [];
  for (const list of [runtime ?? [], local]) {
    for (const c of list) {
      const norm = c.name.trim().replace(/^\/+/, '');
      if (!norm) continue;
      const key = norm.toLowerCase();
      if (seen.has(key)) continue;
      seen.add(key);
      out.push({ ...c, name: norm });
    }
  }
  return out;
}

/** Discovers custom commands and skills from workspace + user config folders (cached 30s). */
export async function discoverLocalCommands(cwd?: string, homeOverride?: string): Promise<CommandOption[]> {
  const home = homeOverride ?? homedir();
  const key = `${cwd ?? ''}::${home}`;
  let entry = cache.get(key);
  if (!entry || Date.now() - entry.at > CACHE_TTL_MS) {
    const load = async (): Promise<CommandOption[]> => {
      const found: CommandOption[] = [];
      if (cwd) {
        await scanCommandsDir(join(cwd, '.claude', 'commands'), found);
        await scanSkillsDir(join(cwd, '.claude', 'skills'), found);
        await scanSkillsDir(join(cwd, '.agents', 'skills'), found);
      }
      await scanCommandsDir(join(home, '.claude', 'commands'), found);
      await scanSkillsDir(join(home, '.claude', 'skills'), found);
      await scanSkillsDir(join(home, '.gemini', 'config', 'skills'), found);
      return mergeCommands(undefined, found);
    };
    cache.set(key, (entry = { at: Date.now(), commands: load() }));
  }
  return entry.commands;
}
