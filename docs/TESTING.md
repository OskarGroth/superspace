# Testing and Inspecting Superspace

**Summary:** Select evidence for the changed behavior. Use focused tests for deterministic logic, the running surface for anything a person sees or does, and throwaway sessions for anything that talks to real agents. Never use private session data as committed fixtures.

## Select evidence

Substantive PRs require [independent agent review](DEVELOPMENT.md#independent-pr-review) before merge. The lanes below select test and runtime evidence; review does not require a full suite.

| Change | Useful evidence |
| --- | --- |
| Documentation or operating policy | Links, instruction consistency and `git diff --check`; no build required |
| Surface (layout, motion, navigation, input) | Run it and observe the changed behavior in the browser: screenshots at desktop and phone width, the keyboard/trackpad paths touched, and the amber “needs you” state |
| Thread model, distiller, ingestion | Focused tests on synthetic or sample threads; a local run on real sessions may inform the PR, described in words, with its output never committed |
| Importing existing sessions | Synthetic fixtures, or fixtures recorded from throwaway sessions, for parsing; live checks read a real session only locally. Screenshots with real content must never be attached to PRs or issues |
| Driving sessions (take-over) | Focused tests against a stubbed stream where possible; live checks only against throwaway sessions in a scratch folder, never real project sessions |
| Remote access (host, network, phone) | From a second device on the Tailscale network (laptop or phone): connect, reconnect after a dropped connection, and talk to a throwaway session. Confirm the host refuses connections that don't come over Tailscale or from the owner's devices |
| Privacy (redaction, what is stored or sent) | A regression test with planted fake secrets and paths; confirm nothing private reaches git, logs or issues |

Choose evidence from likely material failures, not paths alone. Keep fast feedback local and let reviews run concurrently. Never weaken a still-required invariant to get a pass.

## Running Superspace

Requires Node 23.6 or later (runs the TypeScript server directly) and Claude Code signed in with claude.ai. From the checkout:

```bash
npm install
npm start
```

Open the pairing link the server prints (`http://localhost:4317/#pair=…`) once per browser: changes need the install's key (see [security](SECURITY.md)). It builds the web UI, then serves it. It shows Superspace's own sessions and lets you start them, talk to them and answer their prompts. A Claude app or terminal conversation comes in only through "Import a conversation" (under New session), as Superspace's own copy; the original is never written. `PORT` picks another port; `npm run dev` serves the UI with hot reload instead of a build.

Each Superspace session runs under a small background runner, so it keeps going (prompts included) when the server restarts. "End session" stops one; quitting the server does not.

**How Superspace's own records stay small.**
- **Runner logs** leave attachments out and keep only their size; the transcript has the files.
- **claude's stderr** starts afresh at about 2 MB, keeping one previous file.
- **Ended sessions** nobody has touched for 30 days (`SUPERSPACE_RETENTION_DAYS`) keep only how they ended in their runner log. Their transcript, settings and device records stay, so they can still be continued. Sessions that still need user input are left alone.
- **Delete from Superspace** (in an ended session's ⋯ menu, after a confirmation) removes Superspace's own record of a session, which then leaves the list. The conversation stays in Claude Code and can be imported again.
- **Worktrees** that sessions made with "Work in a new git worktree" are listed at `GET /api/worktrees` and counted in `/api/health`. They are never removed automatically.

**The database.** Superspace keeps its own data (the archive, and later names, profiles and views) and an index of what its own sessions' transcripts say in `superspace.db` (SQLite) in its state folder. The index is only a cache: deleting the file loses no conversation, since the agents' own files stay the truth and are never written to. A file that isn't a usable database is moved aside (`superspace.db.corrupt-<time>`) and a new one started. If an update of Superspace's own data fails, the host stops instead of running on half-updated data: `node tools/service.ts status` shows `STOPPED` with the reason (also in `host.log`), and the data is left as it was. It starts normally again once fixed.

**Claude profiles.** Each Claude account is its own Claude Code config folder:
- **Main** is the usual `~/.claude`.
- Others are folders in `~/.claude-profiles`. "Add a Claude profile" on New session makes one; `SUPERSPACE_PROFILES_DIR` names another place. A host reading fixtures (`SUPERSPACE_CLAUDE_DIR`) has no other profiles unless that's set.

Each profile is logged in once through Anthropic's own `CLAUDE_CONFIG_DIR=~/.claude-profiles/<name> claude auth login --claudeai`. New session shows the command, and opens it in Terminal when the page is on the host Mac. Superspace only asks `claude auth status` whether a profile is logged in.

- **The list:** it shows Superspace's sessions under every profile together. A thread's info menu names its profile.
- **Importing:** the picker lists every profile's conversations, and the copy runs under the profile chosen there.
- **New sessions:** a session runs under the profile picked on New session. New session offers the folders of Superspace's own sessions and those whose trust prompt was accepted in Claude Code, in any profile.
- **At a usage limit:** the session offers "Continue in <profile>" for the other logged-in profiles. It's only on a tap.

**Continuing in another profile** makes a copy. Under the new profile, the runner's Agent SDK starts `claude` with `resume` set to the original's transcript path, `forkSession` and the new session id (`claude --resume <path> --fork-session --session-id <new id>`) ([`--resume` takes a transcript path](https://code.claude.com/docs/en/cli-reference)). Claude Code reads the original transcript and writes the copy, history included, into the new profile's folder.

This is safe for three reasons:
- The original file is never written to.
- No login moves between profiles; each `claude` uses its own profile's login.
- Superspace never reads a token.

Tests check this with the fake `claude`. Check it once against the real one with two logged-in profiles:
- the copy's file is in the new profile's folder;
- the original's file is unchanged;
- after a host restart the copy resumes.

If Claude Code ever writes the copy elsewhere, Superspace refuses to start that copy over rather than lose what it said.

**State folders.** Only the background service uses the real one, `~/Library/Application Support/Superspace`, where your own sessions, the key and the archive live. Any other host (`npm start`, `npm run dev`, an agent trying something) gets its own folder per port, `~/Library/Application Support/Superspace Dev/port-<PORT>`, with its own key to pair, so it never sees or drives your real sessions. `SUPERSPACE_STATE_DIR` names another folder. A folder takes one host at a time: a second host on it refuses to start. The service already holds port 4317, so pick another `PORT` for development.

**From a second Mac or phone (Tailscale only).** The background service opens a separate Tailscale Serve listener (`127.0.0.1:4318` on macOS when Tailscale.app is installed, since macOS Tailscale’s sandboxed System Extension cannot dial `unix:` sockets; or `~/.superspace/serve.sock` on standalone `tailscaled`). Tailscale Serve forwards HTTPS from inside the tailnet to it:

```bash
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg --https=443 http://127.0.0.1:4318
```

Then open `https://<host>.<tailnet>.ts.net` on another of the owner's Tailscale devices (or scan the QR code under **Settings → Pair a device**). The host lets in only the owner's own untagged devices (other than the host Mac itself), named by `tailscale whois`, with Serve's `Tailscale-User-Login` naming the owner. It records the device on every action. Nothing listens on the network otherwise: `localhost` is for the host Mac itself. Undo with `tailscale serve --https=443 off`.

**As a background service** (a login agent that restarts on failure and keeps the host Mac awake while it runs). It runs from its own copy of Superspace, never from a checkout agents work in: a built release per commit in `~/Library/Application Support/Superspace/releases`, with `app` linking to the current one:

```bash
node tools/service.ts install
```

`install [ref]` and `update [ref]` fetch `ref` (default `main`, as on GitHub), build it as a new release beside the running one and, only if that worked, switch to it and (re)start the agent; a failed update changes nothing, and the two previous releases stay. Running sessions keep going. Settings that move the service (`PORT`, `SUPERSPACE_STATE_DIR`, `SUPERSPACE_LOG_DIR`, `SUPERSPACE_SERVE_SOCKET`) are refused unless `SUPERSPACE_SERVICE_LABEL` names a trial install. `status` shows the installed commit and the commit actually running; `pair` prints the links that pair a browser; `print` shows the agent without installing it; `uninstall` removes it (the app copy and sessions stay). The host writes `~/Library/Logs/Superspace/host.log` itself, starting a new one at about 8 MB and keeping three; launchd's `launchd.log` beside it only gets crash output.

**What the log and `/api/health` show.** Besides startup lines, the log gets one `event key=value` line per operational event, never anything from a session:
- **The host:** `host-started` (with its commit), and `claude-version` or `claude-version-changed`.
- **Sessions:** `session-needs-you` (usage limit, turn failed, stopped unexpectedly, messages not read) and `session-exited` (exit code or signal, and whether it was asked to stop; `foundAtStart` for one found ended after a crash or reboot).
- **Logins and runners:** `login-refused` (profile and reason) and `runner-start-failed`.
- **Remote access:** `remote-refused` (status, reason and the tailnet address, at most once a minute per device and reason, with a count) and `remote-error`.
- **Errors that used to be dropped:** `list-failed` and `sessions-load-failed`. Errors are named by their code, never their message.

`GET /api/health` reports `ok`, and in plain words any `problems` (a profile that's logged out, with the command that logs it in, or Superspace's own sessions failing to load at start), plus:
- the `claude` version (checked every 10 minutes);
- whether each profile is logged in;
- the Serve socket (`listening`, `not listening` or `off`);
- free disk space where the state lives (below 2 GB counts as a problem);
- how many Superspace sessions exist and are running.

`GET /api/health` is unkeyed like every read, and holds nothing from a session. It is a login agent because `claude` reads its login from the keychain, so it runs while the owner is logged in; after a reboot that needs a login or automatic login.

A host meets runners started by older versions after an update: those can only be ended (the session shows it), and the next message continues the session on a current runner.

To run on synthetic data (screenshots, PRs, anything shared), start the demo player, then point Superspace at it with the fake `claude`. It writes a few of Superspace's own sessions (ended, one needing you, one working, one imported) and Claude app conversations to import: one still running in the "app", and one in a real folder that can be imported and continued. Start the host after the demo, since it reads Superspace's sessions at start:
```bash
node tools/demo.ts /tmp/superspace-demo
```

```bash
SUPERSPACE_CLAUDE_DIR=/tmp/superspace-demo SUPERSPACE_STATE_DIR=/tmp/superspace-demo/state SUPERSPACE_CLAUDE_BIN=$PWD/tools/fake-claude.ts SUPERSPACE_SERVE_SOCKET=off PORT=4318 npm start
```

Checks:
- `npm test`: the host log (one line per event, nothing from a session, the past not repeated at a restart) and `/api/health`, the database (data migrations, a rebuildable index), only-what-changed list pushes, state folders and the one-host lock, transcript reader, conversations to import (search, Superspace's own left out, live ones marked), the registry, attachment limits, @-mention file search, uncommitted changes and transcript images, the remote gate (Serve socket, device identity, origins, "starting" until sessions are back) against a fake `tailscale`, the outbox (every waiting message sent whichever thread is open), bounded growth (attachments left out of runner logs, a capped stderr, ended sessions cut down after the retention period unless they still need the user, deleting Superspace's record without touching the transcript, worktrees listed and kept), and the driver against the fake `claude`, which each runner's Agent SDK starts and talks to exactly as it does the real one (how the SDK starts it: the named executable, stdio permission prompts, echoes, the deny rules, Claude Code's own system prompt and settings, never `--bare` or approvals off, a scrubbed environment; a start or copy done once per client id, across a double tap, a retry and a host restart; echo-confirmed delivery and messages claude never read, unexpected exits with their reason, usage limits and API errors, prompts Claude Code withdraws, elicitations declined, attachments, slash commands and skills, a device recorded for every change, permissions and Always allow, questions, plan approval, permission mode, model and effort switching, new worktrees, interrupt, stop and resume, a pending prompt surviving a host restart), the host end to end (only its own sessions listed, an import refused while the conversation may be running, one copy per client id, the original untouched), agent messaging against the fake `claude`, which calls Superspace's tools through each runner's Agent SDK (a session started with a brief and linked to its parent; a message held while the target is mid-turn or waiting on a prompt, then delivered, with the reply coming back once; a message never answering a prompt or running as a slash command; refusing other sessions, storms and too much spawning; the sender told when a message was never read; a waiting call, held mail and a missed turn end across a host restart), and Claude profiles (conversations to import from every profile, a session under its own profile, refusing one that isn't logged in, and carrying a conversation over at a usage limit with the original untouched).
- `npm run typecheck`.
- `npm run contract` after every Claude Code or Agent SDK update: one throwaway session through the pinned SDK against the installed `claude` in a temporary folder, with a fake API key set on purpose. It fails loudly if the contract changes: the login, the SDK running the installed `claude` (not its bundled one) with stdio permission prompts, echoes and the deny rules, `--bare` or approvals off creeping in, a leaked environment, capabilities. It prints the SDK's version and the one of Claude Code it was made for. It uses a few seconds of the subscription and removes its folder and transcript.
- The Agent SDK (`@anthropic-ai/claude-agent-sdk`) is pinned to an exact version. Upgrading it is its own PR: read its changelog for every release you skip, then run `npm test` and `npm run contract`. npm also installs the SDK's own `claude` binary as an optional dependency; Superspace never runs it.

## Shared state

Worktrees don't isolate `~/.claude`, running agent sessions, ports or subscription usage limits. Choose a free port per worktree, stop servers and agents you start, and don't send input to another project's sessions without explicit direction.

This guide grows with Superspace: add the real build, test and run commands here when they exist.
