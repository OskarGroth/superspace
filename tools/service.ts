// Runs the Superspace host as a launchd agent for the current user: it starts at login,
// restarts if it fails, and keeps this Mac awake while it runs.
//
// It runs from its own copy of Superspace, not from a checkout agents work in: a release
// per commit under Superspace's state folder (releases/<commit>, each installed and built),
// with `app` a link to the current one. Updating is explicit: fetch, build the new release
// beside the running one, and only if that worked, switch the link and restart. A failed
// update changes nothing; the previous two releases stay for going back.
//
//   node tools/service.ts print            show the agent definition, change nothing
//   node tools/service.ts install [ref]    build <ref> (default main) and start it
//   node tools/service.ts update [ref]     build <ref> (default main), switch to it and restart
//   node tools/service.ts status           which commit is installed and which is running
//   node tools/service.ts pair             links that pair a browser with this install
//   node tools/service.ts uninstall        stop and remove the agent (the app copy and sessions stay)
//
// For a trial install beside the real one: SUPERSPACE_SERVICE_LABEL, PORT, SUPERSPACE_STATE_DIR,
// SUPERSPACE_LOG_DIR and SUPERSPACE_SERVE_SOCKET (e.g. "off") move each part elsewhere.
//
// A login agent, not a system daemon: claude reads its claude.ai login from the user's
// keychain, which is only unlocked in the user's session. So it runs while the user is
// logged in (after a reboot, that needs a login or automatic login), not across logout.
// Session runners are their own process groups and outlive the host (and this agent).

import { execFileSync } from 'node:child_process';
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { homedir, userInfo } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { rotate } from '../server/log.ts';
import { secretFile } from '../server/secret.ts';
import { REAL_STATE_DIR } from '../server/stateDir.ts';
import { stoppedFile } from '../server/db.ts';

const LABEL = process.env.SUPERSPACE_SERVICE_LABEL || 'dev.superspace.host';
const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const STATE = process.env.SUPERSPACE_STATE_DIR || REAL_STATE_DIR;
const APP = join(STATE, 'app');
const REPO = join(STATE, 'app-repo');
const RELEASES = join(STATE, 'releases');
const KEEP_RELEASES = 3;
const PLIST = join(homedir(), 'Library', 'LaunchAgents', `${LABEL}.plist`);
const LOGS = process.env.SUPERSPACE_LOG_DIR || join(homedir(), 'Library', 'Logs', 'Superspace');
const DOMAIN = `gui/${userInfo().uid}`;
const PORT = process.env.PORT || '4317';

function whichOptional(cmd: string): string | undefined {
  try {
    return execFileSync('/usr/bin/which', [cmd], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim() || undefined;
  } catch {
    return undefined;
  }
}

const run = (cmd: string, args: string[], cwd: string) => execFileSync(cmd, args, { cwd, stdio: 'inherit' });
const git = (cwd: string, ...args: string[]) => execFileSync('git', args, { cwd, encoding: 'utf8' }).trim();
const esc = (s: string) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

export function plist(): string {
  // Homebrew's stable symlink, so a Node upgrade doesn't break the agent.
  const node = existsSync('/opt/homebrew/bin/node') ? '/opt/homebrew/bin/node' : process.execPath;
  const cliDirs = ['claude', 'codex', 'agy']
    .map((bin) => whichOptional(bin))
    .filter((p): p is string => Boolean(p))
    .map((p) => dirname(p));
  if (cliDirs.length === 0) {
    throw new Error('Install at least one local agent CLI (`claude`, `codex`, or `agy`) before installing the service.');
  }
  // Installed agent CLIs and node must be on PATH for the host and its runners; nothing else is inherited.
  const path = [...new Set([...cliDirs, dirname(node), '/opt/homebrew/bin', '/usr/local/bin', '/usr/bin', '/bin', '/usr/sbin', '/sbin'])].join(':');
  // macOS Tailscale.app's sandboxed System Extension cannot dial unix: sockets, so use a
  // dedicated loopback TCP port (PORT + 1) when Tailscale.app is installed; unix socket otherwise.
  const defaultServe =
    process.platform === 'darwin' && existsSync('/Applications/Tailscale.app/Contents/MacOS/Tailscale')
      ? `tcp:${Number(PORT) + 1}`
      : join(homedir(), '.superspace', 'serve.sock');
  const env: Record<string, string> = {
    PATH: path,
    HOME: homedir(),
    PORT,
    SUPERSPACE_SERVICE: '1',
    SUPERSPACE_SERVE_SOCKET: process.env.SUPERSPACE_SERVE_SOCKET || defaultServe,
    SUPERSPACE_KEEP_AWAKE: '1',
    // The host's own log, which it rotates; launchd's file below only gets crash output.
    SUPERSPACE_LOG_FILE: join(LOGS, 'host.log'),
    ...(process.env.SUPERSPACE_STATE_DIR ? { SUPERSPACE_STATE_DIR: STATE } : {}),
  };
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${esc(node)}</string>
    <string>${esc(join(APP, 'server', 'main.ts'))}</string>
  </array>
  <key>WorkingDirectory</key><string>${esc(APP)}</string>
  <key>EnvironmentVariables</key>
  <dict>
${Object.entries(env)
  .map(([k, v]) => `    <key>${k}</key><string>${esc(v)}</string>`)
  .join('\n')}
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Standard</string>
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>${esc(join(LOGS, 'launchd.log'))}</string>
  <key>StandardErrorPath</key><string>${esc(join(LOGS, 'launchd.log'))}</string>
</dict>
</plist>
`;
}

function launchctl(...args: string[]): void {
  execFileSync('/bin/launchctl', args, { stdio: 'inherit' });
}

/** Unloads the agent if it is loaded; not being loaded is fine. */
function bootout(): void {
  try {
    execFileSync('/bin/launchctl', ['bootout', `${DOMAIN}/${LABEL}`], { stdio: 'ignore' });
  } catch {
    // Wasn't loaded.
  }
}

/**
 * A built release of `ref`, beside any running one: fetched into a bare clone of this
 * checkout's origin, checked out as its own worktree, installed and built. A release that
 * fails to build is removed again; nothing else changes.
 */
function release(ref: string): { commit: string; dir: string } {
  mkdirSync(RELEASES, { recursive: true });
  if (!existsSync(REPO)) run('git', ['clone', '--bare', git(ROOT, 'remote', 'get-url', 'origin'), REPO], STATE);
  // Branches follow origin exactly, so "main" is always origin's main.
  run('git', ['fetch', '--prune', '--force', 'origin', '+refs/heads/*:refs/heads/*'], REPO);
  const commit = git(REPO, 'rev-parse', '--verify', `${ref}^{commit}`);
  const dir = join(RELEASES, commit.slice(0, 12));
  if (existsSync(join(dir, 'dist', 'index.html'))) return { commit, dir };
  try {
    if (!existsSync(dir)) run('git', ['worktree', 'add', '--detach', dir, commit], REPO);
    run('npm', ['ci', '--no-audit', '--no-fund'], dir);
    run('npm', ['run', 'build'], dir);
    if (!existsSync(join(dir, 'dist', 'index.html'))) throw new Error('The web UI did not build');
  } catch (err) {
    try {
      run('git', ['worktree', 'remove', '--force', dir], REPO);
    } catch {
      rmSync(dir, { recursive: true, force: true });
    }
    throw err;
  }
  return { commit, dir };
}

/** Points `app` at `dir` in one step (a new link renamed over the old one). */
function switchTo(dir: string): void {
  if (existsSync(APP) && !lstatSync(APP).isSymbolicLink()) throw new Error(`${APP} is not a link to a release; move it away first`);
  const next = `${APP}.next`;
  rmSync(next, { force: true });
  symlinkSync(dir, next);
  renameSync(next, APP);
  // Marks it as the newest, so pruning keeps it (also after going back to an older release).
  const now = new Date();
  utimesSync(dir, now, now);
}

/** Removes all but the newest few releases (the current one always stays). */
function prune(current: string): void {
  const all = readdirSync(RELEASES)
    .map((name) => join(RELEASES, name))
    .sort((a, b) => statSync(b).mtimeMs - statSync(a).mtimeMs);
  for (const dir of all.filter((d) => d !== current).slice(KEEP_RELEASES - 1)) {
    try {
      run('git', ['worktree', 'remove', '--force', dir], REPO);
    } catch {
      // Leave it; it costs only space.
    }
  }
}

/**
 * Settings that move parts of the service (for a trial beside the real one) are honoured
 * only for another label, so a stray PORT or demo state folder in this shell can't move
 * the real install.
 */
function checkEnvironment(): void {
  const moved = ['PORT', 'SUPERSPACE_STATE_DIR', 'SUPERSPACE_LOG_DIR', 'SUPERSPACE_SERVE_SOCKET'].filter((k) => process.env[k]);
  // And a trial must have all of its own, so it can't switch, prune or share the real one's.
  const missing = ['PORT', 'SUPERSPACE_STATE_DIR', 'SUPERSPACE_LOG_DIR', 'SUPERSPACE_SERVE_SOCKET'].filter((k) => !process.env[k]);
  if (process.env.SUPERSPACE_SERVICE_LABEL && missing.length) {
    console.error(`A trial install (SUPERSPACE_SERVICE_LABEL) needs its own ${missing.join(', ')}, so it can't touch the real one.`);
    process.exit(1);
  }
  if (moved.length && !process.env.SUPERSPACE_SERVICE_LABEL) {
    const one = moved.length === 1;
    console.error(`${moved.join(', ')} ${one ? 'is' : 'are'} set in this shell, which would move ${one ? 'part' : 'parts'} of the service. For the real install, unset ${one ? 'it' : 'them'}; for a trial, also set SUPERSPACE_SERVICE_LABEL.`);
    process.exit(1);
  }
}

function writePlist(): boolean {
  const next = plist();
  const changed = !existsSync(PLIST) || readFileSync(PLIST, 'utf8') !== next;
  if (changed) {
    mkdirSync(dirname(PLIST), { recursive: true });
    writeFileSync(PLIST, next);
  }
  return changed;
}

async function running(): Promise<{ commit?: string; protocol?: number } | undefined> {
  try {
    const res = await fetch(`http://localhost:${PORT}/api/version`, { signal: AbortSignal.timeout(2000) });
    return res.ok ? await res.json() : undefined;
  } catch {
    return undefined;
  }
}

const cmd = process.argv[2];
const ref = process.argv[3] || 'main';
if (cmd === 'install' || cmd === 'update') checkEnvironment();
if (cmd === 'print') {
  process.stdout.write(plist());
} else if (cmd === 'install') {
  const { commit, dir } = release(ref);
  switchTo(dir);
  mkdirSync(LOGS, { recursive: true });
  rotate(join(LOGS, 'launchd.log'));
  bootout();
  writePlist();
  launchctl('bootstrap', DOMAIN, PLIST);
  launchctl('enable', `${DOMAIN}/${LABEL}`);
  prune(dir);
  console.log(`Installed ${LABEL} at ${commit.slice(0, 12)} (${dir}). Logs in ${LOGS}. Local: http://localhost:${PORT}`);
  console.log('Pair a browser: node tools/service.ts pair');
} else if (cmd === 'update') {
  if (!existsSync(PLIST)) {
    console.error('Not installed. Run: node tools/service.ts install');
    process.exit(1);
  }
  const { commit, dir } = release(ref);
  switchTo(dir);
  rotate(join(LOGS, 'launchd.log'));
  if (writePlist()) {
    // The definition changed (paths, environment): load it afresh.
    bootout();
    launchctl('bootstrap', DOMAIN, PLIST);
  } else {
    launchctl('kickstart', '-k', `${DOMAIN}/${LABEL}`);
  }
  prune(dir);
  console.log(`Updated ${LABEL} to ${commit.slice(0, 12)} and restarted it. Running sessions keep going.`);
} else if (cmd === 'uninstall') {
  bootout();
  rmSync(PLIST, { force: true });
  console.log(`Removed ${LABEL}. The app copy and sessions stay in ${STATE}; Superspace sessions keep running until ended.`);
} else if (cmd === 'status') {
  const installed = existsSync(APP) ? git(APP, 'rev-parse', 'HEAD') : undefined;
  const live = await running();
  console.log(`Agent:     ${existsSync(PLIST) ? PLIST : 'not installed'}`);
  // A host that stopped on purpose (e.g. its database couldn't be updated) says why here.
  if (existsSync(stoppedFile(STATE))) {
    let note = '(reason unreadable; see host.log)';
    try {
      const stopped = JSON.parse(readFileSync(stoppedFile(STATE), 'utf8'));
      note = `since ${stopped.at}: ${stopped.reason}`;
    } catch {
      // Half-written or damaged: say so rather than fail.
    }
    console.log(`STOPPED:   ${note}`);
  }
  console.log(`Installed: ${installed ? `${installed.slice(0, 12)} (${git(APP, 'log', '-1', '--format=%cd %s', '--date=short')})` : 'none'}`);
  console.log(`Running:   ${live?.commit ? `${live.commit.slice(0, 12)}, runner protocol ${live.protocol}` : `nothing answers on port ${PORT}`}`);
  if (installed && live?.commit && live.commit !== installed) console.log('The running host is not the installed commit: run update to restart it.');
  try {
    launchctl('print', `${DOMAIN}/${LABEL}`);
  } catch {
    // Not loaded; said above.
  }
} else if (cmd === 'pair') {
  const file = secretFile(STATE);
  if (!existsSync(file)) {
    console.error('No key yet: the host makes one when it first starts.');
    process.exit(1);
  }
  const key = readFileSync(file, 'utf8').trim();
  console.log('Open one of these in the browser to pair it (once per browser). It carries the key: keep it to yourself.');
  console.log(`  This Mac:        http://localhost:${PORT}/#pair=${key}`);
  console.log(`  Another device:  https://<this Mac's tailnet name>/#pair=${key}`);
  console.log('Or paste the key into the "not paired" banner.');
} else {
  console.error('Usage: node tools/service.ts print | install [ref] | update [ref] | status | pair | uninstall');
  process.exit(1);
}
