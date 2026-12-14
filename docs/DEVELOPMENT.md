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

### Independent review
Substantive changes (shared contracts, host/runner behavior, security/privacy, database migrations, multi-model messaging, desktop IPC) should receive an independent review before merging. Provide the actual diff, requirements, and verification evidence.

### Verification
- Run focused tests (`npm test`), `npm run typecheck`, `npm run lint`, and `npm run build` for server/web changes, plus `cd apps/macos && swift build && swift test` (0 warnings, zero `import AppKit`/`import SwiftUI` in `SuperspaceCore`) for native macOS changes. See [TESTING.md](TESTING.md) for test lanes and `npm run contract` (required after Claude Code or Agent SDK updates).
- For any visible UI change, verify it in the running surface (desktop and phone width) using synthetic data (`tools/demo.ts`) on a separate `PORT`.

### Branches & shared state
- Work in clean branches or dedicated worktrees and delete branches once merged.
- Remember that worktrees share `~/.claude`, `~/.codex`, local ports, subscription limits, and the installed LaunchAgent (`dev.superspace.host` on port `4317`). Always use a separate `PORT` for dev runs and stop temporary servers when done.

## Context map

| Area | Doc |
| --- | --- |
| Agent instructions, hard limits & Solid 2 rules | [AGENTS.md](../AGENTS.md) |
| Prior art & official local harnesses | [REFERENCES.md](REFERENCES.md) |
| Visual baseline | [design/README.md](design/README.md) |
| Host, runner, messaging & state map | [ARCHITECTURE.md](ARCHITECTURE.md) |
| Security & trust boundaries | [SECURITY.md](SECURITY.md) |
| Running, testing & service management | [TESTING.md](TESTING.md) |
