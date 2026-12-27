# How Superspace works

**Summary:** One host process on your Mac starts Superspace's own multi-model agent sessions (Claude Code, Codex, Antigravity) under small detached background runners that outlive restarts, and imports an existing Claude conversation as its own branched copy when you pick one. The native Swift+Metal `Superspace.app` (on Mac, locally or paired over Tailscale) and the Solid 2 web UI (in a browser or on iPhone over Tailscale Serve) show those sessions and talk to the host. Session content stays strictly on your devices. This page maps the parts, where their state lives, and what happens in the main flows. [TESTING.md](TESTING.md) has the commands, and [SECURITY.md](SECURITY.md) has who can reach what.

## The parts

| Part | What it is | Code |
| --- | --- | --- |
| **Host** | One Node process, the background service or a dev host. It serves the web app and the API, keeps the session list, drives sessions and watches files. | `server/main.ts` |
| **Transcripts** | Reads the transcripts of Superspace's own sessions (`projects/…/<id>.jsonl` in their profile's folder), which stay the truth for what was said: the list's titles, checklists and latest replies, and the open conversation. Never writes them. | `server/sessions.ts`, `transcript.ts`, `entries.ts` |
| **Import** | Lists the Claude app and terminal conversations of every profile while the user picks one, and checks the running-session registry (`sessions/<pid>.json`) so a conversation that may still be live isn't imported. Read only, and only then. | `server/conversations.ts`, `registry.ts` |
| **Driver** | Starts, resumes, copies, and hands off Superspace's own sessions, including isolated git worktrees for Claude, Codex, and Antigravity. Reads runner logs into live state and sends user input and prompt answers. | `server/driver.ts`, `streamState.ts`, `worktrees.ts`, `handoff.ts` |
| **Runner** | One small detached process per running session. Runs the selected backend (Claude Agent SDK, Codex `app-server`, or Antigravity ACP). Logs everything that passes and takes commands on a local socket that needs its key. Keeps going when the host restarts or updates. | `server/runner.ts`, `claudeAgent.ts`, `codexAgent.ts`, `acpAgent.ts` |
| **Messaging** | Lets Superspace's sessions reach each other, and only each other: list them, write to one, start one with a brief, and hear when one they started or wrote to finishes a turn or needs the user. | `server/messaging.ts`, `agentTools.ts`, `shared/envelope.ts` |
| **Agent backend** | What's specific to the agent a session runs: its launch options, how the runner runs it, and the stream reducer. Supports Claude Code (Agent SDK), Codex (`codex app-server --stdio` + Seatbelt + `dynamicTools`), and Antigravity (`agy acp --stdio --sandbox` + Seatbelt + runner-local stdio MCP bridge). | `server/backends.ts`, `claude*.ts`, `codex*.ts`, `acp*.ts`, `mcpBridge.ts` |
| **Database** | Superspace's own data (the archive) plus a rebuildable index of what its own sessions' transcripts say. | `server/db.ts` |
| **Native macOS & iOS Apps** | Pure Swift + Metal compositor (`SuperspaceCore` strictly AppKit/SwiftUI-free, zero Electron, built with [ZeroKit](REFERENCES.md#4-zerokit-oskargrothzerokit) via SwiftPM) with macOS OS Space summon, draggable ambient orb/bar, `ZeroKitBackdropBlurView` floating overlays, full-duplex Ari Voice Mode, Living Glass Companion orb, Chromium OSR `IOSurface`, sandboxed SwiftUI `#Previews` (`superspace-swiftui-host`), headless `CoreSimulator` (`superspace-sim-host`), and a `1 UIView` Display P3 iOS host (`UITextInput`, persistent VoiceOver, Face ID approvals). | `apps/macos/`, `apps/ios/`, `server/swiftui.ts`, `server/simHost.ts` |
| **Web & iPhone UI** | Solid 2 UI (`web/src/`) with frameless Sidebar, live thread, Living Orb parity, File Viewer, Changes, Terminal, Triage, QR pairing, opaque-origin sandboxed inline visuals, and an offline outbox over Tailscale Serve. | `web/src/` |
| **Service tooling** | Installs releases, switches the running one and pairs browsers. | `tools/service.ts` |

## Where state lives

| What | Where | Notes |
| --- | --- | --- |
| Claude Code's sessions (main profile) | `~/.claude/projects`, `~/.claude/sessions` | Claude Code's files. Superspace reads its own sessions' transcripts, and others only while the user picks one to import. It never writes to a session it didn't start. |
| Other Claude profiles | `~/.claude-profiles/<name>/` | Each is a Claude Code config folder, logged in through Anthropic's own `claude auth login`. |
| The service's state | `~/Library/Application Support/Superspace/` | `secret` (the pairing key), `superspace.db` (archive, transcript index, and the agents' mailbox), `sessions/<id>/` per Superspace session (`meta.json`, `launch.json`, `runner.json`, `stream.jsonl`, `actions.jsonl`, `stderr.log`), the host lock, and `releases/` with `app` pointing at the running one. |
| Growth | the same folders | Runner logs leave attachments out, stderr is capped, and ended sessions untouched for 30 days are cut down to how they ended. The user can delete Superspace's record of an ended session. `GET /api/worktrees` inventories Superspace-managed worktrees with retention reasons (`keptBecause`), gitignored-file warnings, and approximate disk size, plus externally managed worktrees (such as `.claude/worktrees/*`) as read-only entries that Superspace refuses to delete. Explicit user-confirmed removal (`POST /api/worktrees/remove`) keeps the local branch by default (`deleteBranch: false`) unless the user explicitly opts in to delete a `superspace/*` branch. |
| A dev host's state | `~/Library/Application Support/Superspace Dev/port-<PORT>/` | Its own key and sessions, so it never touches the real ones. `SUPERSPACE_STATE_DIR` overrides it. |
| Remote listener | `127.0.0.1:4318` (macOS Tailscale.app) or `~/.superspace/serve.sock` | Owner-only listener that Tailscale Serve forwards tailnet HTTPS traffic to. |
| Logs | `~/Library/Logs/Superspace/host.log` | Rotated. It holds operational events, never session content. |
| Browser | `localStorage` | The pairing key, the outbox and a few view preferences. |

Every session Superspace starts is denied reading or changing the state folders and the socket folder, and changing the launch agent. It is also kept out of Claude Code's own messaging between sessions (`SendMessage`, `ListAgents`, and messages coming in), which would reach the Claude app's sessions. Runner sockets need the runner's own key, kept in `runner.json`.

## Flows

**The list.**
- It holds only Superspace's own sessions: the ones it started and the ones the user imported, under every profile. Their status comes from the host (working, needs you, ended), never from Claude Code's registry.
- For each session's transcript it reads the head (folder, first prompt) and the tail (titles, the checklist, the latest reply), and keeps them in the index, so a restart only re-reads files that changed.
- The list goes to every open page: the whole list on connect, then only what changed. After a restart it waits until the sessions are attached again, so a page never sees an empty list meanwhile.
- An open conversation has its own stream: a snapshot of its latest page, then what's new in the transcript and the live state as it changes. Older pages load on request.

**Importing a conversation.**
1. "Import a conversation", under New session, lists the Claude app and terminal conversations of every profile, most recent first, searchable by title or folder. They're read only now, kept in memory and never in the database. Superspace's own sessions are left out; one imported before names its copy, which opens instead.
2. The user picks one. The copy runs under the profile chosen there; in another profile than the original's, Claude Code resumes it by its transcript's path.
3. The host refuses a conversation that may still be running (in the registry, a registry entry it can't read, or a transcript written in the last two minutes). It makes a copy through the driver (`--resume <id> --fork-session`), which never writes the original, and the copy is an ordinary Superspace session from then on. Until its first message it shows the original. A request carries a client id, so asking again returns the same copy.

**Driving a session.**
1. *New session* checks the chosen profile's claude.ai login, then writes the session's `meta.json`. Start requests carry a client id, so a repeat does nothing new.
2. It writes `launch.json`: the backend, the installed `claude`, the launch options (mode, model, effort, resume or copy, and the deny rules as `settings`) and the profile's config folder.
3. It starts a runner. The runner starts the Agent SDK with a scrubbed environment, and the SDK starts that `claude` with Claude Code's own system prompt and settings, permission prompts through the SDK's `canUseTool`, and never `--bare` or a mode with approvals off.
4. The runner appends everything both ways to `stream.jsonl`, in the shape of Claude Code's stream-json, so logs from before the SDK read the same. The driver tails that log and folds it into live state with the reducer: the reply streaming in, pending prompts, mode and model, errors and usage limits.
5. The host pushes changes to the page as they happen.

**Messages and prompts.**
- **Sending.** A message goes into the browser's outbox with its own id. Every session's outbox keeps sending while the page is open, whichever thread is on screen. It retries after a dropped connection, a server error or a timeout, and waits while the browser isn't paired.
- **Delivery.** The host passes each id to Claude once. A message counts as read only when Claude Code echoes it back (`--replay-user-messages`); anything not echoed when `claude` exits shows as "not read", with Send again.
- **Prompts.** Permission prompts, questions and plans reach the runner through the SDK's `canUseTool` and wait there, so they survive a host restart. They show as "needs you", and the user's answer goes back through the runner's socket.
- **Records.** Messages and answers, with the device that sent them, are in `stream.jsonl`. Settings, renames, stops and dismissed "not read" messages, with their device, are in `actions.jsonl`.
- **Auto-answers.** Requests that never need human input stay with the Agent SDK: it answers hook callbacks, declines MCP elicitations, and refuses or leaves unanswered what it doesn't handle.

**Agents talking to each other.**
- **Tools.** Each runner gives its session tools through an in-process MCP server (or dynamic tools / runner-local stdio MCP bridge): `list_sessions`, `read_session` (another session's latest reply in full), `send_message`, `start_session`, and presentation tools. They are allowed without asking. A call is logged in the session's `stream.jsonl` and waits there; the host carries it out and answers over the runner's socket. So the caller is always the session whose runner logged the call, and a call made while the host restarts is answered once every session is loaded again. An answer is kept by call id, so a replayed call never acts twice. A call the agent gave up on (too slow, or its turn was stopped) is marked done in the log, so it never runs later.
- **Delivery.** Messages, notices, watches, dedupe answers and wake budgets live in `superspace.db` and update in atomic SQLite transactions (failed writes refuse the send and surface in `/api/health`). When the target's turn has ended and nothing waits for the user (a prompt or an error), queued mail goes in together as one message. That wakes an idle session, which is how an orchestrator continues when its workers finish. Each is wrapped as `<superspace-message>` or `<superspace-notice>`, saying it is another agent writing and not the user's approval. The page shows them as "From …", not as user input.
- **Starting sessions.** An ended session is started again for a message, never for notices alone.
- **Replies.** The sender hears once when the turn that read its message ends, with the start of the reply, or that the target ended before reading it. A session hears every turn end of the sessions it started, and each time one starts waiting for the user.
- **Authority.** Nothing here answers a prompt, changes a mode or raises permissions: a lower-privilege session cannot message a peer running with broader permissions, a message waits behind a pending prompt, and a session started this way gets its parent's permission mode, the same login check and the same guard rules.
- **Limits.** Limits on messages per sender and per pair, on waiting messages, and on sessions started per hour, running at once and in depth keep storms and runaway spawning in check. A refusal tells the agent why and is logged as `agent-refused`.
- **Without human input.** After other sessions have started 20 turns in a row in one session with no word from the user anywhere in its family (the sessions under the one they started), further mail waits until the user writes.
- **Surfaced to the user.** A hold, a refusal by a limit, or a failed start for a reason only a human can fix shows on the session as needing you, until you next write there.

**Reconnecting.**
- A page that loses its connection says "reconnecting…" and catches up when it returns: the whole list, then changes, and an open conversation reloads its latest page.
- Nothing typed is lost meanwhile; it waits in the outbox.

**A host restart.**
- Runners keep going.
- The new host takes the state-folder lock and re-attaches to each session by replaying its log.
- Until that's done, changes are answered "starting, try again" (503), which the outbox retries.
- A runner that died while the host was down (a crash, a reboot) is noted as ended in its log, and once in host.log.

**An update.** `node tools/service.ts update` does the following:
- builds the new commit as a release beside the running one;
- switches `app` only if the build worked;
- restarts the host.

Running sessions continue on their runners. A runner from an older version (its protocol number in `runner.json` differs) can only be ended, and the next message continues the session on a current one.

**Remote access.**
- Tailscale Serve, inside the tailnet only, forwards HTTPS to the owner-only socket.
- The host lets a request in only when `tailscale whois` names one of the owner's own untagged devices and Serve's login header names the owner.
- Every change also needs the install's key, which a browser gets once by pairing. Reads don't need it.
- On the host Mac itself the host listens on `127.0.0.1` only, and accepts only its own host names and its own page's origin. Nothing else listens on the network.

**Profiles and limits.**
- Each session runs under one profile.
- At a usage limit, the session offers to continue in another logged-in profile. That makes a copy there, resumed from the original transcript's path, which is only read, never written.
- Superspace never handles a login itself. It asks `claude auth status`, and to log a profile in it shows Anthropic's own `claude auth login` command, or opens it in Terminal when the page is on the host Mac.

**Health.**
- `GET /api/health` reports the `claude` version, login per profile, the Serve socket, disk space and session counts, with plain-language problems.
- host.log records operational events: exits, needs-you, refused logins and devices, and version changes.

## Extending it

- **Another agent:** add a backend in `server/backends.ts`, with its own `run` inside the runner. The runner's socket commands (send, answer, control, stop) and log format are already neutral. Reading Claude Code's own transcripts (the list, imports) stays Claude's.
- **Another view of the sessions:** add a component taking `ViewProps` in `web/src/views/`, and an entry in `VIEWS` there.
- **Something an agent shows that isn't a message:** an `extension` entry with a renderer in `web/src/extensions.ts`. Anything that runs in the page goes in a frame from a different origin, never with the key.
