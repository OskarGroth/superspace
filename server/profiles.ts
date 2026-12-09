// Claude profiles: Oskar's Claude accounts, each its own Claude Code config folder, logged in
// once through Anthropic's own flow (`claude auth login` with that CLAUDE_CONFIG_DIR).
//
// - "main" is Claude Code's usual folder (~/.claude). Others are folders in ~/.claude-profiles.
// - Superspace never reads, stores or forwards a login: it only asks `claude auth status`
//   whether a profile is logged in, and runs `claude` with the profile's folder.
// - Superspace creates a profile's empty folder when asked and hands Oskar the login command
//   (or opens it in Terminal when he's at the Mac). Logging in stays Anthropic's own flow.

import { execFile } from 'node:child_process';
import { lstatSync, mkdirSync, readdirSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import type { ProfileOption } from '../shared/types.ts';
import { checkAuth, type AuthStatus } from './claude.ts';
import { claudeDir } from './paths.ts';

export const MAIN = 'main';
const FAILED_FOR_MS = 10_000;
export const PROFILE_NAME = /^[a-z0-9][a-z0-9-]{0,30}$/;

export interface Profile {
  name: string;
  /** Its Claude Code config folder. */
  dir: string;
}

/**
 * Where extra profiles live. A host reading fixtures (SUPERSPACE_CLAUDE_DIR) has none unless
 * SUPERSPACE_PROFILES_DIR says where, so a test or demo never picks up Oskar's real accounts.
 */
export function profilesRoot(): string | undefined {
  if (process.env.SUPERSPACE_PROFILES_DIR) return process.env.SUPERSPACE_PROFILES_DIR;
  return process.env.SUPERSPACE_CLAUDE_DIR ? undefined : join(homedir(), '.claude-profiles');
}

/** Main first, then the others by name. */
export function listProfiles(): Profile[] {
  const out: Profile[] = [{ name: MAIN, dir: claudeDir() }];
  const root = profilesRoot();
  if (!root) return out;
  let names: string[];
  try {
    names = readdirSync(root);
  } catch {
    return out;
  }
  for (const name of names.sort()) {
    if (name === MAIN || !PROFILE_NAME.test(name)) continue;
    try {
      // Never follow symlinks inside ~/.claude-profiles (prevents symlinked aliases escaping isolation).
      if (lstatSync(join(root, name)).isDirectory()) out.push({ name, dir: join(root, name) });
    } catch {
      // Gone meanwhile.
    }
  }
  return out;
}

export function profileNamed(name: string | undefined): Profile | undefined {
  return listProfiles().find((p) => p.name === (name ?? MAIN));
}

/** The environment change that runs `claude` under a profile; none for main. */
export function profileEnv(profile: Profile | undefined): Record<string, string> {
  return profile && profile.name !== MAIN ? { CLAUDE_CONFIG_DIR: profile.dir } : {};
}

/** Claude Code's global config file for a profile (it lists folders whose trust prompt was accepted). */
export function profileConfigFile(profile: Profile): string {
  if (profile.name !== MAIN) return join(profile.dir, '.claude.json');
  if (process.env.CLAUDE_CONFIG_DIR) return join(process.env.CLAUDE_CONFIG_DIR, '.claude.json');
  if (process.env.SUPERSPACE_CLAUDE_DIR) return join(process.env.SUPERSPACE_CLAUDE_DIR, '.claude.json');
  return join(homedir(), '.claude.json');
}

const SAFE_UNQUOTED_PATH = /^[~A-Za-z0-9_./:-]+$/;

function shellQuote(arg: string): string {
  if (SAFE_UNQUOTED_PATH.test(arg)) return arg;
  return `'${arg.replace(/'/g, `'\\''`)}'`;
}

/** The command Oskar runs to log a profile in: Anthropic's own flow, on his subscription. */
export function loginCommand(profile: Profile): string {
  if (profile.name === MAIN) return 'claude auth login --claudeai';
  const short = profile.dir.startsWith(homedir() + '/') ? `~${profile.dir.slice(homedir().length)}` : profile.dir;
  // Never single-quote a `~`-prefixed path (the shell treats `'~/...'` literally); quote the absolute path instead.
  const arg = SAFE_UNQUOTED_PATH.test(short) ? short : shellQuote(profile.dir);
  return `CLAUDE_CONFIG_DIR=${arg} claude auth login --claudeai`;
}

/** Makes a new profile's empty folder (owner only). Its login is Oskar's, through Anthropic. */
export function createProfile(name: string): Profile {
  const root = profilesRoot();
  if (!root) throw new Error('This host has no profiles folder');
  if (!PROFILE_NAME.test(name) || name === MAIN) throw new Error('Use lowercase letters, digits and dashes');
  const dir = join(root, name);
  mkdirSync(root, { recursive: true, mode: 0o700 });
  mkdirSync(dir, { mode: 0o700 });
  return { name, dir };
}

/**
 * Opens Terminal on this Mac with the login command, for when Oskar is at it. The command
 * runs in his own shell, as if he typed it; Superspace sees none of it.
 */
export function openLogin(profile: Profile, scriptDir: string): Promise<void> {
  mkdirSync(scriptDir, { recursive: true, mode: 0o700 });
  const script = join(scriptDir, `login-${profile.name}.command`);
  const env = profile.name === MAIN ? '' : `export CLAUDE_CONFIG_DIR='${profile.dir.replace(/'/g, `'\\''`)}'\n`;
  writeFileSync(script, `#!/bin/zsh -l\n${env}exec claude auth login --claudeai\n`, { mode: 0o700 });
  return new Promise((resolve, reject) => execFile('/usr/bin/open', ['-a', 'Terminal', script], (err) => (err ? reject(err) : resolve())));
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
      listProfiles().map(async (p) => {
        const s = await this.status(p);
        return { name: p.name, ready: s.ok, ...(s.ok ? {} : { reason: s.reason, login: loginCommand(p) }) };
      }),
    );
  }
}
