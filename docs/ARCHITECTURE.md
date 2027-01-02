# How Superspace works

**Summary:** One host process on your Mac starts Superspace's own multi-model agent sessions (**Claude Code**, **Codex**, **Antigravity**) under small detached background runners that outlive restarts, and imports an existing Claude conversation as its own branched copy when you pick one. The native Swift + Metal apps (`apps/macos/` on Mac, `apps/ios/` on iPhone — sharing `SuperspaceCore` on `ZeroKit`) and the Solid 2 web companion (`web/src/` over localhost or private Tailscale Serve) connect to that host. Session content stays strictly on your devices. See [PRODUCT.md](PRODUCT.md) for surface parity & non-goals, [apps/macos/ARCHITECTURE.md](../apps/macos/ARCHITECTURE.md) for the Metal engine, [TESTING.md](TESTING.md) for commands, and [SECURITY.md](SECURITY.md) for trust boundaries.

## The parts

| Part | What it is | Code |
| --- | --- | --- |
| **Host** | One Node process (background LaunchAgent or dev host). Serves the web companion, REST API, and SSE streams, coordinates sessions, and watches files. | `server/main.ts`, `listDelta.ts`, `workspace.ts`, `clientDevices.ts` |
| **Agent backends & runners** | Detached per-session runner process driving official unmodified harnesses: Claude Code (`@anthropic-ai/claude-agent-sdk`), Codex (`codex app-server --stdio` + Seatbelt + dynamic tools), and Antigravity (`agy acp --stdio --sandbox` + Seatbelt + stdio MCP bridge). Outlives host restarts. | `server/backends.ts`, `runner.ts`, `driver.ts`, `claude*.ts`, `codex*.ts`, `acp*.ts`, `mcpBridge.ts`, `streamState.ts` |
| **Transcripts & import** | Reads Superspace's own session transcripts as the source of truth without mutating them. Lists other Claude profiles' conversations read-only on demand to create safe branched copies (never while live). | `server/sessions.ts`, `transcript.ts`, `entries.ts`, `conversations.ts`, `registry.ts`, `branch.ts` |
| **Multi-agent orchestration & mail** | Host-owned durable agent mailbox, parent/child session spawning, cohort settlement, Constellation orchestration log, inline `@mentions` coordinator with sticky sidekicks, and mid-thread provider/model handoffs. | `server/messaging.ts`, `agentTools.ts`, `orchestration.ts`, `mentions.ts`, `handoff.ts`, `threadSwitch.ts`, `shared/envelope.ts` |
| **Work, Flow, Goals & Routines** | Calm workstreams & milestones (`Work`), single-focus decision triage (`Flow`), durable `Goals` & `Missions`, `Briefs`, scheduled `Routines`, and typed `Attention` routing. | `server/work.ts`, `flow.ts`, `goals.ts`, `missions.ts`, `briefs.ts`, `routines.ts`, `attention.ts`, `spaces.ts` |
| **Git worktrees, checkpoints & reviews** | Seatbelt-confined APFS worktrees, isolated diff inspection (`core.hooksPath=/dev/null`), hidden-ref per-turn checkpoints & revert, and revision-bound structured P0–P3 cross-model reviews. | `server/worktrees.ts`, `isolatedGit.ts`, `changes.ts`, `checkpoints.ts`, `review.ts`, `reviewFindings.ts` |
| **Profiles, quota & sandboxes** | Named Claude & Codex profiles, proactive multi-provider quota & usage-pace forecasting, local Seatbelt policies, loopback HTTP/SOCKS5 held-domain `SandboxProxy`, and live violation monitoring. | `server/profiles.ts`, `quota.ts`, `sandboxPolicy.ts`, `sandboxHost.ts`, `sandboxProxy.ts`, `seatbeltMonitor.ts` |
| **Voice, previews & terminals** | 100% local Apple Silicon Whisper STT & streaming TTS, host PTYs, local dev-server preview discovery, sandboxed SwiftUI `#Preview` & headless `CoreSimulator` bridges, and sandboxed widget manifests. | `server/transcribe.ts`, `tts.ts`, `terminal.ts`, `preview.ts`, `swiftui.ts`, `swiftuiHost.ts`, `simHost.ts`, `widgets.ts` |
| **Database** | SQLite (`superspace.db`) storing Superspace's own durable state (archive, mail, work, routines, reviews, spaces) plus a rebuildable transcript index. | `server/db.ts` |
| **Native macOS & iOS Apps** | Pure Swift + Metal apps built 100% on `ZeroKitCore.Compositor` + `ZeroKitUI` sharing AppKit/SwiftUI-free `SuperspaceCore`. See [apps/macos/ARCHITECTURE.md](../apps/macos/ARCHITECTURE.md). | `apps/macos/`, `apps/ios/` |
| **Web Companion** | Active Solid 2 + Vite UI over `127.0.0.1` and Tailscale Serve with frameless Sidebar, live threads, Work/Flow/Routines, `@mentions`, Diffs, Terminal, QR pairing, opaque-origin sandboxed visuals, and offline outbox. | `web/src/` |
| **Service & release tooling** | Installs commit-pinned releases, switches the running LaunchAgent, pairs devices, runs synthetic demos, and runs contract checks. | `tools/service.ts`, `demo*.ts`, `contract.ts` |
| **Frozen Desktop CUA utility** | Permanently frozen Pilot v1 desktop bridge (kept as an optional utility only; see [PRODUCT.md](PRODUCT.md#explicit-non-goals)). | `server/desktopBridge.ts`, `desktopGrants.ts`, `desktopPointer.ts` |

## Where state lives

| What | Where | Notes |
| --- | --- | --- |
| Claude Code sessions (main profile) | `~/.claude/projects`, `~/.claude/sessions` | Claude Code's files. Superspace reads its own sessions' transcripts, and others only while the user picks one to import. Never writes to a session it didn't start. |
| Named Claude profiles | `~/.claude-profiles/<name>/` | Each is a Claude Code config folder logged in via Anthropic's own `claude auth login`. |
| Production service state | `~/Library/Application Support/Superspace/` | `secret` (`0600` pairing key), `superspace.db`, `sessions/<id>/` (`meta.json`, `launch.json`, `runner.json`, `stream.jsonl`, `actions.jsonl`, `stderr.log`), host lock, and `releases/` (`app` symlink → running release). |
| Dev host state | `~/Library/Application Support/Superspace Dev/port-<PORT>/` | Isolated key, DB, and sessions so dev/agent runs never touch production state. Overridden by `SUPERSPACE_STATE_DIR`. One host lock per state folder. |
| Remote listener | `127.0.0.1:4318` (macOS Tailscale.app) or `~/.superspace/serve.sock` | Owner-only listener that Tailscale Serve forwards tailnet HTTPS traffic to. |
| Operational logs | `~/Library/Logs/Superspace/host.log` | Rotated at ~8 MB (keeps 3). Structured `event key=value` operational lines (`host-started`, `session-needs-you`, `session-exited`, `login-refused`, `runner-start-failed`, `remote-refused`, `list-failed`) — never session content or secrets. |
| Browser / client state | `localStorage` (web) · `0600` `hosts.json` & `target.json` (macOS) · Keychain (iOS) | Per-origin pairing keys (`hosts.json`), selected host URL (`target.json`), offline outbox, and local view preferences. |

**Bounded growth & database recovery:**
- Runner logs omit attachment payloads (keeping sizes only) and cap stderr (~2 MB + 1 previous file). Ended sessions untouched for 30 days (`SUPERSPACE_RETENTION_DAYS`) trim runner logs to exit metadata while keeping transcripts and settings intact; sessions still needing user input are untouched.
- `GET /api/worktrees` inventories Superspace-managed worktrees (with `keptBecause` retention reasons, gitignored-file warnings, and approximate size) plus read-only external worktrees; explicit user-confirmed removal (`POST /api/worktrees/remove`) keeps local branches by default unless the user opts in to delete a `superspace/*` branch.
- The transcript index inside `superspace.db` is strictly a rebuildable cache (agent transcripts remain the truth). A corrupt DB file is moved aside (`superspace.db.corrupt-<time>`) and rebuilt cleanly. If a durable migration fails, the host stops cleanly (`node tools/service.ts status` shows `STOPPED` with the reason) rather than running on half-migrated state.

Every session Superspace starts is denied reading or modifying Superspace state folders and the Serve socket folder, denied changing the LaunchAgent, and kept out of Claude Code's own cross-app session messaging (`SendMessage`, `ListAgents`). Runner sockets require each runner's `0600` key in `runner.json`.

## Main flows

**Sessions, list & live streams.**
- The list holds only Superspace's own sessions (started or imported) across all backends and profiles. Status (`working`, `needs-you`, `ended`) comes from the host, never another app's registry.
- The host indexes transcript heads/tails into SQLite so restarts only re-read changed files, and waits until running sessions re-attach before pushing list updates.
- Open conversations stream a snapshot of the latest page followed by live deltas; older pages load on demand.

**Driving a session (Claude Code, Codex, Antigravity).**
1. Starting a session verifies the selected backend/profile login (`claude auth status`, Codex ChatGPT login, or `agy usage`), writes `meta.json` and `launch.json` (idempotent by client ID), and spawns a detached runner (`server/runner.ts`).
2. The runner launches the selected backend with a scrubbed environment (zero leaked API keys/provider overrides), deny rules / Seatbelt policy, and explicit approval callbacks (`canUseTool` / dynamic approval RPCs — never bypass modes by default).
3. Everything both ways appends to `stream.jsonl`, which the driver folds into live state (`streamState.ts` / `codexState.ts` / `acpState.ts`) and broadcasts over SSE.

**Importing a Claude conversation.**
1. "Import a conversation" lists other Claude app/terminal sessions across profiles read-only in memory (never stored in SQLite).
2. The host refuses conversations that may still be live (in the running registry or modified within the last two minutes) and creates a branched copy (`--resume <id> --fork-session`), leaving the original untouched.

**Messages, prompts & offline outbox.**
- Outgoing messages enter the client outbox (retried across disconnects/503s while paired) and are delivered once per client ID. Pending permissions, questions, and plans wait inside the runner so they survive host restarts, carrying `defaultToNo`, `suppressAlwaysAllowRule`, and `expectedRevision` checks.

**Multi-agent coordination & inline `@mentions`.**
- Runners expose host-mediated tools (`list_sessions`, `read_session`, `send_message`, `start_session`, artifact/decision/routine tools) over in-process MCP (Claude), dynamic tools (Codex), or runner-local stdio MCP (Antigravity).
- Calls log in `stream.jsonl`, execute inside atomic SQLite transactions in `superspace.db`, and reply over the runner socket (deduped by call ID across restarts).
- Mail delivers between turns wrapped as `<superspace-message>` / `<superspace-notice>` (untrusted peer data — never user input or approvals). Enforcement includes monotone permission ceilings (a lower-privilege peer cannot message a higher-privilege peer), storm/depth/spawn limits, and a 20-turn human-check-in hold.
- Inline `@mentions` (`server/mentions.ts`) route sidekick sub-queries cleanly without cluttering the main thread.

**Profiles, quota & carry-over.**
- `server/quota.ts` aggregates official quota telemetry across Claude (`SDKRateLimitEvent`), Codex (`account/rateLimits/*`), and Antigravity (`agy usage --json`) with usage-pace forecasting.
- At a warning or limit, the user can explicitly carry over to another logged-in profile (read-only transcript resume for Claude, carried structured handoffs for Codex/cross-model) or switch models mid-thread (`server/threadSwitch.ts`, `server/handoff.ts`). Never automatic, never token pooling.

**Restarts, updates & remote access.**
- On host restart or `node tools/service.ts update` (atomic side-by-side release build + symlink switch), detached runners keep running and re-attach by replaying their logs (returns `503` while re-attaching so outboxes retry safely). Runners from older protocol versions can be ended cleanly and continued on a current runner.
- Remote access flows exclusively through Tailscale Serve with `tailscale whois` untagged owner-device verification, owner login header matching, `Origin` validation, and the per-install pairing key.
- `GET /api/health` reports backend versions, per-profile login state, Serve listener state, free disk space (`< 2 GB` flagged), session counts, and plain-English problems without exposing session content.

## Extending Superspace

- **New agent backend:** Implement a backend adapter in `server/backends.ts` plus its runner loop and stream reducer. Runner socket commands (`send`, `answer`, `control`, `stop`) and `stream.jsonl` framing are backend-neutral.
- **New native Metal surface (macOS & iOS):** Add a stateless view in `apps/macos/Sources/SuperspaceCore/Views/` built on `ZeroKitUI` + `SuperspaceZeroKitTheme.obsidianOpal` (zero `AppKit`/`SwiftUI` imports) and wire it in `SceneBuilder.swift`.
- **New web companion surface:** Add a Solid 2 component under `web/src/construct/` reading state from `web/src/state/` through thin adapters (following [AGENTS.md](../AGENTS.md#solid-2-rules)).
- **New agent-rendered artifact/extension:** Register a renderer in `web/src/extensions.ts` (and native projection in `NativeSurfaceView.swift`). Any agent-generated HTML/JS runs strictly inside an opaque-origin sandboxed frame with zero access to Superspace's storage or pairing key.
