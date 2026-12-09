import { homedir } from 'node:os';
import { existsSync } from 'node:fs';
import { dirname, join } from 'node:path';

/** Claude Code's config directory. SUPERSPACE_CLAUDE_DIR points Superspace at fixtures instead. */
export function claudeDir(): string {
  return process.env.SUPERSPACE_CLAUDE_DIR || process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude');
}

export const SESSION_ID = /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/;

/** Folder name Claude Code uses for a project under <claude>/projects. */
export function slugOf(cwd: string): string {
  return cwd.replace(/[^A-Za-z0-9]/g, '-');
}

/** Inside a git repository, so a session can start in a new worktree of it. */
export function inGitRepo(path: string): boolean {
  for (let dir = path; ; dir = dirname(dir)) {
    if (existsSync(join(dir, '.git'))) return true;
    if (dirname(dir) === dir) return false;
  }
}
