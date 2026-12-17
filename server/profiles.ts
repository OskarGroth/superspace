// Multi-backend user profiles: Oskar's own subscription accounts, each isolated in its own
// official config folder and logged in exclusively through the provider's own CLI login flow.
//
// - Claude Code (`claude`): "main" is ~/.claude; named profiles live in ~/.claude-profiles/<name>
//   and run with CLAUDE_CONFIG_DIR=<dir>.
// - Codex (`codex`): "main" uses Codex's default config dir; named profiles live in
//   ~/.superspace/profiles/codex/<name> and run with BOTH CODEX_HOME=<dir> and
//   CODEX_SQLITE_HOME=<dir>. Logged in via `CODEX_HOME='<dir>' CODEX_SQLITE_HOME='<dir>' codex login`.
// - Antigravity (`acp`): single personal Google login only (`supportsNamedProfiles: false`).
//
// Hard limits (AGENTS.md):
// - Superspace NEVER reads, copies, symlinks, forwards, or inspects `~/.codex/auth.json`,
//   Google OAuth files, or Claude credentials.
// - Superspace only creates empty 0700 profile folders and hands Oskar the official CLI login command.

import { execFile } from 'node:child_process';
import { lstatSync, mkdirSync, readdirSync, realpathSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join, resolve, sep } from 'node:path';
import type { ProfileOption } from '../shared/types.ts';
import { checkAuth, type AuthStatus } from './claude.ts';
import { checkCodexAuth } from './codex.ts';
import { claudeDir } from './paths.ts';

export const MAIN = 'main';
const FAILED_FOR_MS = 10_000;
export const PROFILE_NAME = /^[a-z0-9][a-z0-9-]{0,30}$/;

export type ProfileBackend = 'claude' | 'codex' | 'acp';
export type ProfileBackendInput = ProfileBackend | 'antigravity';

export interface Profile {
  /** Which backend owns this profile (legacy entries without `backend` default to `'claude'`). */
  backend?: ProfileBackend;
  name: string;
  /** Isolated config folder for this profile (empty string for single-profile backends like `'acp'`). */
  dir: string;
}

export interface BackendProfileCapability {
  backend: ProfileBackend;
  supportsNamedProfiles: boolean;
  envVars: readonly string[];
  profilesRoot?: string;
  reason?: string;
}

/** Normalizes backend identifiers (`'antigravity'` -> `'acp'`, missing -> `'claude'`). */
export function normalizeProfileBackend(backend?: ProfileBackendInput): ProfileBackend {
  if (!backend || backend === 'claude') return 'claude';
  if (backend === 'codex') return 'codex';
  if (backend === 'acp' || backend === 'antigravity') return 'acp';
  throw new Error(`Unknown profile backend: ${String(backend)}`);
}

/** Default Codex config directory label for the main profile (never reads or touches auth.json). */
export function codexMainDir(): string {
  return process.env.SUPERSPACE_CODEX_DIR || process.env.CODEX_HOME || join(homedir(), '.codex');
}

/**
 * Where extra named profiles live for a backend.
 * Fixture hosts (`SUPERSPACE_CLAUDE_DIR` / `SUPERSPACE_CODEX_DIR`) never pick up real accounts
 * unless the corresponding profiles-dir env override is explicitly set.
 */
export function profilesRoot(backend: ProfileBackendInput = 'claude'): string | undefined {
  const b = normalizeProfileBackend(backend);
  if (b === 'claude') {
    if (process.env.SUPERSPACE_PROFILES_DIR) return process.env.SUPERSPACE_PROFILES_DIR;
    return process.env.SUPERSPACE_CLAUDE_DIR ? undefined : join(homedir(), '.claude-profiles');
  }
  if (b === 'codex') {
    if (process.env.SUPERSPACE_CODEX_PROFILES_DIR) return process.env.SUPERSPACE_CODEX_PROFILES_DIR;
    return process.env.SUPERSPACE_CODEX_DIR ? undefined : join(homedir(), '.superspace', 'profiles', 'codex');
  }
  // Antigravity (`acp`) does not document an isolated config directory; single Google login only.
  return undefined;
}

/** Honest profile capability report per backend for Driver and Settings. */
export function getBackendProfileCapabilities(): Record<ProfileBackend, BackendProfileCapability> {
  return {
    claude: {
      backend: 'claude',
      supportsNamedProfiles: true,
      envVars: ['CLAUDE_CONFIG_DIR'],
      profilesRoot: profilesRoot('claude'),
    },
    codex: {
      backend: 'codex',
      supportsNamedProfiles: true,
      envVars: ['CODEX_HOME', 'CODEX_SQLITE_HOME'],
      profilesRoot: profilesRoot('codex'),
    },
    acp: {
      backend: 'acp',
      supportsNamedProfiles: false,
      envVars: [],
      reason: 'Antigravity (agy) uses a single personal Google login and does not document an isolated config directory.',
    },
  };
}

export function backendSupportsNamedProfiles(backend: ProfileBackendInput): boolean {
  return getBackendProfileCapabilities()[normalizeProfileBackend(backend)].supportsNamedProfiles;
}

/**
 * Resolves the isolated profile environment variables for a backend and explicit profile directory.
 * Never reads or copies credential files; returns `{}` when `profileDir` is unset or the backend
 * does not support isolated named profiles (e.g. `'acp'`).
 */
export function resolveBackendProfileEnv(backend: ProfileBackendInput, profileDir?: string): Record<string, string> {
  const b = normalizeProfileBackend(backend);
  const dir = typeof profileDir === 'string' ? profileDir.trim() : '';
  if (!dir) return {};
  if (dir.includes('\0')) throw new Error('Invalid profile directory');
  if (b === 'claude') return { CLAUDE_CONFIG_DIR: dir };
  if (b === 'codex') return { CODEX_HOME: dir, CODEX_SQLITE_HOME: dir };
  return {};
}

function safeRootBoundaries(): Set<string> {
  const out = new Set<string>(['/', '/tmp', '/private/tmp', resolve(homedir()), resolve(tmpdir())]);
  try {
    out.add(realpathSync(homedir()));
  } catch {
    // Ignore if unavailable.
  }
  try {
    out.add(realpathSync(tmpdir()));
  } catch {
    // Ignore if unavailable.
  }
  return out;
}

/**
 * Checks `target` and its parent components (stopping at trusted system/home/tmp roots) to ensure
 * no existing segment is a symlink or non-directory that could escape profile directory isolation.
 */
function hasUnsafeSymlinkAncestor(target: string): boolean {
  const stops = safeRootBoundaries();
  let cur = resolve(target);
  while (true) {
    try {
      const st = lstatSync(cur);
      if (st.isSymbolicLink() || !st.isDirectory()) return true;
    } catch (err) {
      if ((err as NodeJS.ErrnoException)?.code !== 'ENOENT') return true;
    }
    if (stops.has(cur)) break;
    const parent = dirname(cur);
    if (parent === cur) break;
    cur = parent;
    if (stops.has(cur)) break;
  }
  return false;
}

/** Main first, then named profiles sorted by name (defaults to `'claude'` for backward compatibility). */
export function listProfiles(backend: ProfileBackendInput = 'claude'): Profile[] {
  const b = normalizeProfileBackend(backend);
  if (b === 'acp') {
    return [{ backend: 'acp', name: MAIN, dir: '' }];
  }
  const mainDir = b === 'codex' ? codexMainDir() : claudeDir();
  const out: Profile[] = [{ backend: b, name: MAIN, dir: mainDir }];
  const root = profilesRoot(b);
  if (!root || hasUnsafeSymlinkAncestor(root)) return out;
  let names: string[];
  try {
    names = readdirSync(root);
  } catch {
    return out;
  }
  for (const name of names.sort()) {
    if (name === MAIN || !PROFILE_NAME.test(name)) continue;
    try {
      // Never follow symlinks inside a profiles root (prevents symlinked aliases escaping isolation).
      if (lstatSync(join(root, name)).isDirectory()) out.push({ backend: b, name, dir: join(root, name) });
    } catch {
      // Gone meanwhile.
    }
  }
  return out;
}

export function profileNamed(name: string | undefined, backend: ProfileBackendInput = 'claude'): Profile | undefined {
  return listProfiles(backend).find((p) => p.name === (name ?? MAIN));
}

/** The environment change that runs a backend under a named profile; empty for main or single-profile backends. */
export function profileEnv(profile: Profile | undefined): Record<string, string> {
  if (!profile || profile.name === MAIN) return {};
  return resolveBackendProfileEnv(profile.backend ?? 'claude', profile.dir);
}

/** Claude Code's global config file for a profile (it lists folders whose trust prompt was accepted). */
export function profileConfigFile(profile: Profile): string {
  if (profile.name !== MAIN) return join(profile.dir, '.claude.json');
  if (process.env.CLAUDE_CONFIG_DIR) return join(process.env.CLAUDE_CONFIG_DIR, '.claude.json');
  if (process.env.SUPERSPACE_CLAUDE_DIR) return join(process.env.SUPERSPACE_CLAUDE_DIR, '.claude.json');
  return join(homedir(), '.claude.json');
}

const SAFE_UNQUOTED_PATH = /^[~A-Za-z0-9_./:-]+$/;

function shellSingleQuote(arg: string): string {
  return `'${arg.replace(/'/g, `'\\''`)}'`;
}

function shellQuote(arg: string): string {
  if (SAFE_UNQUOTED_PATH.test(arg)) return arg;
  return shellSingleQuote(arg);
}

/** The command Oskar runs to log a profile in using the provider's own official CLI flow. */
export function loginCommand(profile: Profile): string {
  const b = normalizeProfileBackend(profile.backend);
  if (b === 'codex') {
    if (profile.name === MAIN) return 'codex login';
    const quoted = shellSingleQuote(profile.dir);
    return `CODEX_HOME=${quoted} CODEX_SQLITE_HOME=${quoted} codex login`;
  }
  if (b === 'acp') {
    return 'agy login';
  }
  if (profile.name === MAIN) return 'claude auth login --claudeai';
  const short = profile.dir.startsWith(homedir() + '/') ? `~${profile.dir.slice(homedir().length)}` : profile.dir;
  // Never single-quote a `~`-prefixed path (the shell treats `'~/...'` literally); quote the absolute path instead.
  const arg = SAFE_UNQUOTED_PATH.test(short) ? short : shellQuote(profile.dir);
  return `CLAUDE_CONFIG_DIR=${arg} claude auth login --claudeai`;
}

/**
 * Makes a new profile's empty folder (owner only, mode 0700).
 * Never reads, copies, symlinks, or touches `~/.codex/auth.json` or any other account credentials.
 */
export function createProfile(name: string, backend: ProfileBackendInput = 'claude'): Profile {
  const b = normalizeProfileBackend(backend);
  if (b === 'acp') {
    throw new Error('Antigravity does not support named profiles (single Google login only)');
  }
  const root = profilesRoot(b);
  if (!root) throw new Error('This host has no profiles folder');
  if (hasUnsafeSymlinkAncestor(root)) throw new Error('Profiles folder path must not traverse a symlink');
  if (!PROFILE_NAME.test(name) || name === MAIN) throw new Error('Use lowercase letters, digits and dashes');
  const resolvedRoot = resolve(root);
  const dir = join(root, name);
  const resolvedDir = resolve(dir);
  if (!resolvedDir.startsWith(resolvedRoot + sep)) {
    throw new Error('Invalid profile name');
  }
  mkdirSync(root, { recursive: true, mode: 0o700 });
  mkdirSync(dir, { mode: 0o700 });
  return { backend: b, name, dir };
}

/**
 * Opens Terminal on this Mac with the login command, for when Oskar is at it. The command
 * runs in his own shell, as if he typed it; Superspace sees none of it.
 */
export function openLogin(profile: Profile, scriptDir: string): Promise<void> {
  const b = normalizeProfileBackend(profile.backend);
  mkdirSync(scriptDir, { recursive: true, mode: 0o700 });
  const prefix = b === 'claude' ? 'login' : `login-${b}`;
  const script = join(scriptDir, `${prefix}-${profile.name}.command`);
  let body: string;
  if (b === 'codex') {
    const q = shellSingleQuote(profile.dir);
    const env = profile.name === MAIN ? '' : `export CODEX_HOME=${q}\nexport CODEX_SQLITE_HOME=${q}\n`;
    body = `#!/bin/zsh -l\n${env}exec codex login\n`;
  } else if (b === 'acp') {
    body = '#!/bin/zsh -l\nexec agy login\n';
  } else {
    const env = profile.name === MAIN ? '' : `export CLAUDE_CONFIG_DIR=${shellSingleQuote(profile.dir)}\n`;
    body = `#!/bin/zsh -l\n${env}exec claude auth login --claudeai\n`;
  }
  writeFileSync(script, body, { mode: 0o700 });
  return new Promise((resolveDone, reject) => execFile('/usr/bin/open', ['-a', 'Terminal', script], (err) => (err ? reject(err) : resolveDone())));
}

/** Login state per profile, asked of `claude auth status` and kept for a short while. */
export class ProfileAuth {
  private cache = new Map<string, { at: number; status: Promise<AuthStatus> }>();
  private check: (profile: Profile) => Promise<AuthStatus>;
  constructor(claudeBin: string, check?: (profile: Profile) => Promise<AuthStatus>) {
    this.check = check ?? ((p) => checkAuth(claudeBin, profileEnv(p)));
  }

  /**
   * `fresh` asks again (before starting a session); otherwise a recent answer will do: a
   * minute for "logged in", a few seconds for "not logged in" (Oskar may have just logged in).
   */
  status(profile: Profile, fresh = false): Promise<AuthStatus> {
    const hit = this.cache.get(profile.dir);
    if (!fresh && hit && Date.now() - hit.at < 60_000) return hit.status;
    const status = this.check(profile);
    this.cache.set(profile.dir, { at: Date.now(), status });
    // "Not logged in" is asked again after a few seconds: soon enough for Check again, not on every request.
    void status.then((s) => {
      if (!s.ok && this.cache.get(profile.dir)?.status === status) this.cache.set(profile.dir, { at: Date.now() - 60_000 + FAILED_FOR_MS, status });
    });
    return status;
  }

  async options(): Promise<ProfileOption[]> {
    return Promise.all(
      listProfiles('claude').map(async (p) => {
        const s = await this.status(p);
        return { name: p.name, ready: s.ok, ...(s.ok ? {} : { reason: s.reason, login: loginCommand(p) }) };
      }),
    );
  }
}

/**
 * Login state per Codex profile (main + isolated `~/.superspace/profiles/codex/<name>` folders),
 * keyed by resolved `configDir` so main and named profiles never pollute each other's auth cache.
 */
export class CodexProfileAuth {
  private cache = new Map<string, { at: number; status: Promise<AuthStatus> }>();
  private check: (configDir?: string) => Promise<AuthStatus>;
  constructor(codexBin: string, check?: (configDir?: string) => Promise<AuthStatus>) {
    this.check = check ?? ((configDir) => checkCodexAuth(codexBin, configDir));
  }

  status(profile?: Profile, fresh = false): Promise<AuthStatus> {
    const configDir = profile && profile.name !== MAIN ? profile.dir : undefined;
    const key = configDir ?? '';
    const hit = this.cache.get(key);
    if (!fresh && hit && Date.now() - hit.at < 30_000) return hit.status;
    const status = this.check(configDir);
    this.cache.set(key, { at: Date.now(), status });
    void status.then((s) => {
      if (!s.ok && this.cache.get(key)?.status === status) {
        this.cache.set(key, { at: Date.now() - 30_000 + FAILED_FOR_MS, status });
      }
    });
    return status;
  }

  async options(): Promise<ProfileOption[]> {
    return Promise.all(
      listProfiles('codex').map(async (p) => {
        const s = await this.status(p);
        return { name: p.name, ready: s.ok, ...(s.ok ? {} : { reason: s.reason, login: loginCommand(p) }) };
      }),
    );
  }
}
