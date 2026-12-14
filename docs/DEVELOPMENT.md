# Developing Superspace

**Summary:** Product direction, stack decisions, and engineering practices for Superspace. Hard security and subscription boundaries live in [AGENTS.md](../AGENTS.md); runtime architecture is in [ARCHITECTURE.md](ARCHITECTURE.md); verification commands are in [TESTING.md](TESTING.md).

## Product direction

Superspace is an open-source, **post-AI agentic workspace and control surface** — built to solve daily harness friction and explore how you work when you are **no longer manually juggling hundreds of agent threads yourself**, because agents can orchestrate, delegate, and verify work across models under explicit host guardrails.

It combines **T3 Code’s** BYOS multi-model control, **bb’s** malleable workspace ideas, **OpenClaw’s** Solid 2 speed, and **Apple-quiet craft** — strictly local-first over Tailscale with zero cloud relays, zero telemetry, and zero token scraping.

### Core pillars

1. **Post-AI orchestration & calm human-in-the-loop**
   - Let capable agents orchestrate, delegate, and blind-audit work across models while Superspace surfaces what actually needs the human (clear decisions, finished outcomes, diffs, and blockers) with raw transcripts always one tap away.

2. **Remote access without harness caps**
   - One host runs on your Mac as a background service (`dev.superspace.host`) with detached per-session runners that survive restarts and updates.
   - Desktop (`Superspace.app` or browser) and iPhone clients connect over `127.0.0.1` or private Tailscale Serve with `tailscale whois` device identity, 60-second single-use QR pairing, offline outbox, and zero-content Web Push.

3. **Multi-model, multi-modal, and cross-model agent messaging**
   - Official local harnesses (**Claude Code**, **OpenAI Codex**, and **Google Antigravity**) live behind `server/backends.ts`.
   - Multimodal inputs (images, `@file` autocomplete, 100% local Apple Silicon Metal Whisper dictation) and rich outputs (syntax-highlighted File Viewer, diffs, embedded worktree terminals, sandboxed visuals) work across desktop and phone.
   - Agents coordinate through host-owned mailboxes and tools (`server/messaging.ts`, `server/agentTools.ts`) under host-enforced turn, depth, and permission boundaries.

4. **Session carry-over across accounts and models**
   - Multiple user-owned profiles live side by side in one workspace (`~/.claude` and `~/.claude-profiles/<name>`), alongside structured mid-thread model handoffs and cross-model blind audits.
   - Carry-over is always explicit (never silent token pooling).

5. **Living quiet-obsidian surface**
   - Calm, sculptural visual baseline ([docs/design/README.md](design/README.md)) in Dark Obsidian and Light Opal, frameless open canvas, Living Glass Companion orb, and 1-click Undo.
   - Styled synthetic UIs inherit Superspace's cohesive design tokens by default while standalone user creations can opt out cleanly; all agent-generated interactive artifacts execute strictly inside opaque-origin sandboxed frames with zero access to Superspace's storage or pairing key ([SECURITY.md](SECURITY.md)).

## Stack notes

- **Runtime:** Node `>= 23.6` running TypeScript directly on the server, SQLite (`superspace.db`) for Superspace state and rebuildable transcript indexes, detached background runners per active session.
- **Native macOS Flagship (`apps/macos/`):** Pure Swift + Metal compositor (`SuperspaceCore` strictly AppKit/SwiftUI-free, zero Electron) with 120Hz Apple springs, pure-Metal text editor & virtualized chat, full-duplex Ari Voice Mode (hardware `VoiceProcessingIO` AEC + Bluetooth A2DP Hi-Fi preservation + streaming TTS), Living Glass Companion orb, zero-copy Chromium OSR `IOSurface`, sandboxed SwiftUI `#Previews` (`superspace-swiftui-host`), and headless `CoreSimulator` `IOSurface` + `IndigoHID` embedding (`superspace-sim-host`).
- **Web & iPhone Remote Surface (`web/src/`):** **Solid 2** (`2.0.0-rc.15`, pinned across `@solidjs/*` packages) + Vite + TypeScript + `oxlint` (`eslint-plugin-solid`) over Tailscale Serve. Follow the Solid 2 rules in [AGENTS.md](../AGENTS.md#solid-2-rules).
- **Backends:**
  - **Claude Code:** Pinned `@anthropic-ai/claude-agent-sdk` pointing `pathToClaudeCodeExecutable` at the installed `claude` CLI, `claude auth status` verified before launch, scrubbed env, explicit `canUseTool` prompts.
  - **Codex:** `codex app-server --stdio` on ChatGPT login with macOS Seatbelt sandboxing and host-owned dynamic tools.
  - **Antigravity:** `agy acp --stdio --sandbox --disable-telemetry` on personal Google login with runner-local stdio MCP bridge.

## Engineering workflow

### Issues & priorities
- Track substantial outcomes as GitHub issues (`area:*` + `status:ready` / `status:active` / `status:blocked` / `needs:oskar`). An outcome is a user-visible result worth prioritizing and accepting — not a file or line count.
- Keep the pinned **Current priorities** issue (#1) concise and updated in place (Now / Next / Needs maintainer decision). Keep private ops or research notes strictly in gitignored `AGENTS.local.md` and `docs/private/` — never in public issues or PRs.

### Branches, PRs & merge discipline
- **`main` is the single trunk** and is updated only via Pull Requests (never direct pushes). Work in focused topic branches (`feat/...`, `fix/...`, `chore/...`) or dedicated worktrees (`../superspace-worktrees/<slug>`, never `/tmp`), and delete branches on merge.
- **Fast lane (surgical fixes / low-risk tweaks):** Branch → PR with plain-English summary & verification → green CI (`Host, Web & Site` + `Native macOS`) → SHA-locked squash merge. Independent review may be skipped with a 1-line trivial rationale in the PR body.
- **Substantive lane (features, shared contracts, host/runner behavior, security/updater/signing, AX/IME, multi-agent messaging, data/state):** Linked GitHub issue → open PR early → run a **blind independent review** (another model family or fresh read-only reviewer given the actual diff, requirements, and evidence) and record reviewer, reviewed SHA, and finding dispositions in the PR → resolve material findings → SHA-locked squash merge (`gh pr merge --squash --delete-branch --match-head-commit <sha>`).
- **Escalation (`needs:oskar`):** Routine/approved fixes merge once CI and required review pass. Always pause for explicit maintainer approval before merging or executing: (1) unapproved product direction changes, (2) protected actions (public releases, production deploys, credentials, deletions, paid spend), (3) changes to approval/authority rules (`AGENTS.md`, workflow policies), or (4) unresolved disagreements with an independent reviewer.
- **Plain-English PR & closeout summaries:** Lead with what changed for the user, what was actually observed in the running app vs. unit-tested, any remaining risk, and explicitly separate *merged to `main`* from *released/deployed*. Use `Closes #N` only when the full promised outcome is complete.

### Verification
- Run focused tests (`npm test`), `npm run typecheck`, `npm run lint`, and `npm run build` for server/web changes, plus `cd apps/macos && swift build -Xswiftc -warnings-as-errors && swift test -Xswiftc -warnings-as-errors` (0 warnings, zero `import AppKit`/`import SwiftUI` in `SuperspaceCore`) and `.build/debug/superspace-metal --verify-ax` for native macOS changes. See [TESTING.md](TESTING.md) for test lanes and `npm run contract` (required after Claude Code or Agent SDK updates).
- For any visible UI change, verify it in the running surface (desktop and phone width) using synthetic data (`tools/demo.ts`) on a separate `PORT`.

### Worktrees & shared state
- Remember that worktrees share `~/.claude`, `~/.codex`, local ports, subscription limits, and the installed LaunchAgent (`dev.superspace.host` on port `4317`). Always use a separate `PORT` for dev runs and stop temporary servers when done.
- Before removing any worktree, check `git -C <worktree> status --ignored --porcelain` so ignored scratch/logs aren't lost silently.

## Context map

| Area | Doc |
| --- | --- |
| Agent instructions, hard limits & Solid 2 rules | [AGENTS.md](../AGENTS.md) |
| Prior art & official local harnesses | [REFERENCES.md](REFERENCES.md) |
| Visual baseline | [design/README.md](design/README.md) |
| Host, runner, messaging & state map | [ARCHITECTURE.md](ARCHITECTURE.md) |
| Security & trust boundaries | [SECURITY.md](SECURITY.md) |
| Running, testing & service management | [TESTING.md](TESTING.md) |
