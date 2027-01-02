# Developing Superspace

**Summary:** Stack overview, PR workflow, and doc map for Superspace. Product vision, surface parity, challenges, and non-goals live in [PRODUCT.md](PRODUCT.md); hard limits and coding rules live in [AGENTS.md](../AGENTS.md); runtime architecture is in [ARCHITECTURE.md](ARCHITECTURE.md); verification commands are in [TESTING.md](TESTING.md).

## Stack overview

- **Canonical Host (`server/`, `shared/`):** Node `>= 23.6` running TypeScript directly, SQLite (`superspace.db`) for durable state and rebuildable transcript indexes, SSE event streams, detached background runners per active session, local Apple Silicon Whisper/TTS, and Seatbelt/proxy confinement.
- **Native macOS & iOS Flagships (`apps/macos/`, `apps/ios/`):** Pure Swift + Metal built 100% on **`ZeroKit` v2.0.1+** (`ZeroKitCore.Compositor` + `ZeroKitUI`, pinned in `apps/macos/Package.swift`). `SuperspaceCore` stays strictly AppKit/SwiftUI-free and powers both the macOS flagship (`SuperspaceMetal` + `SuperspaceSwiftUIHost` + `SuperspaceSimHost` + on-demand `osr-helper`) and the native iOS `1 UIView` Display P3 companion (`apps/ios/`). See [apps/macos/ARCHITECTURE.md](../apps/macos/ARCHITECTURE.md).
- **Web Companion (`web/src/`):** **Solid 2** (`solid-js`, `@solidjs/web`, `@solidjs/signals` pinned to `2.0.0-rc.15`, with matching `@solidjs/vite-plugin` `3.0.0-next.50`) + Vite + TypeScript + `oxlint` (`eslint-plugin-solid`) over `127.0.0.1` and Tailscale Serve. Follow the Solid 2 rules in [AGENTS.md](../AGENTS.md#solid-2-rules).
- **Legacy Electron Wrapper (`desktop/`):** Deprecated — do not add features. Currently retained only until `apps/macos/bundle-app.sh` no longer reads `desktop/assets/icon.icns` / `Assets.car` and the on-demand Chromium OSR Electron runtime moves out of `desktop/node_modules`.
- **Official Local Agent Backends (`server/backends.ts`):**
  - **Claude Code:** Pinned `@anthropic-ai/claude-agent-sdk` pointing `pathToClaudeCodeExecutable` at the installed `claude` CLI, `claude auth status` verified before launch, scrubbed env, explicit `canUseTool` prompts, and host `PreToolUse` guards.
  - **Codex:** `codex app-server --stdio` on ChatGPT login with macOS Seatbelt sandboxing, named profiles, and host-owned dynamic tools.
  - **Antigravity:** `agy acp --stdio --sandbox --disable-telemetry` on personal Google login with runner-local stdio MCP bridge.

## Engineering workflow

### Issues & priorities
- Track substantial outcomes as GitHub issues (`area:*` + `status:ready` / `status:active` / `status:blocked` / `needs:oskar`). An outcome is a user-visible result worth prioritizing and accepting — not a file or line count.
- Keep the pinned **Current priorities** issue (#1) concise and updated in place (Now / Next / Needs maintainer decision). Keep private ops or closed-source research notes strictly in gitignored `AGENTS.local.md` and `docs/private/` — never in public issues, docs, or PRs.

### Branches, PRs & merge discipline
- **`main` is the single trunk** and is updated only via Pull Requests (never direct pushes). Work in focused topic branches (`feat/...`, `fix/...`, `docs/...`, `chore/...`) or dedicated worktrees (`../superspace-worktrees/<slug>`, never `/tmp`), and delete branches on merge.
- **Fast lane (surgical fixes / low-risk tweaks):** Branch → PR with plain-English summary & verification → green CI (`Host, Web & Site` + `Native macOS`) → SHA-locked squash merge. Independent review may be skipped with a 1-line trivial rationale in the PR body.
- **Substantive lane (features, shared contracts, host/runner behavior, security/updater/signing, AX/IME, multi-agent messaging, data/state, core policy docs):** Linked GitHub issue (when applicable) → open PR early → run a **blind independent review** (another model family or fresh read-only reviewer given the actual diff, requirements, and evidence) and record reviewer, reviewed SHA, and finding dispositions in the PR → resolve material findings → SHA-locked squash merge (`gh pr merge --squash --delete-branch --match-head-commit <sha>`).
- **Escalation (`needs:oskar`):** Routine/approved fixes merge once CI and required review pass. Always pause for explicit maintainer approval before merging or executing: (1) unapproved product direction changes, (2) protected actions (public releases, production deploys, credentials, deletions, paid spend), (3) changes to approval/authority rules (`AGENTS.md`, workflow policies), or (4) unresolved disagreements with an independent reviewer.
- **Plain-English PR & closeout summaries:** Lead with what changed for the user, what was actually observed in the running app vs. unit-tested, any remaining risk, and explicitly separate *merged to `main`* from *released/deployed*. Use `Closes #N` only when the full promised outcome is complete.

### Verification
- **Host & Web:** `npm run typecheck`, `npm run lint`, `npm run build`, `npm run site:build` (when `site/` changes), and focused `npx vitest run ...` / `npm test`. Run `npm run contract` after Claude Code or Agent SDK updates.
- **Native macOS & iOS:**
  - Verify zero `AppKit`/`SwiftUI` imports in `apps/macos/Sources/SuperspaceCore/`
  - `cd apps/macos && swift build -Xswiftc -warnings-as-errors && swift test -Xswiftc -warnings-as-errors`
  - `plutil -lint apps/ios/PrivacyInfo.xcprivacy` and iOS Simulator `xcodebuild` (see [TESTING.md](TESTING.md))
  - `.build/debug/superspace --verify-ax` (and `--agent-inspect` / `tools/superspace-inspect-mcp.py` for visual UI verification)
- For any visible UI change, verify it in the running surface (Dark Obsidian + Light Opal, desktop and phone width) using synthetic data (`npm run demo` / `tools/demo.ts`) on a separate `PORT`. See [TESTING.md](TESTING.md) for the full runbook.

### Worktrees & shared state
- Remember that worktrees share `~/.claude`, `~/.codex`, local ports, subscription limits, and the installed LaunchAgent (`dev.superspace.host` on port `4317`). Always use a separate `PORT` for dev runs and stop temporary servers when done.
- Before removing any worktree, check `git -C <worktree> status --ignored --porcelain` so ignored scratch/logs aren't lost silently.

## Context map

| Area | Canonical Doc |
| --- | --- |
| Product vision, surface parity, challenges & non-goals | [PRODUCT.md](PRODUCT.md) |
| Agent rules, native/Solid guidelines & hard security limits | [AGENTS.md](../AGENTS.md) |
| Visual baseline & `Discuss ⇄ Decide ⇄ Observe` | [design/README.md](design/README.md) |
| Native Metal/ZeroKit UI craft & domain contracts | [.agents/skills/superspace-ui-craft/SKILL.md](../.agents/skills/superspace-ui-craft/SKILL.md) |
| Host, runners, `server/` subsystems & state map | [ARCHITECTURE.md](ARCHITECTURE.md) |
| Native Metal engine, `ZeroKit`, macOS/iOS shells & helpers | [apps/macos/ARCHITECTURE.md](../apps/macos/ARCHITECTURE.md) |
| Security & threat model | [SECURITY.md](SECURITY.md) |
| Running, testing, inspection & service management | [TESTING.md](TESTING.md) |
| Open-source prior art & official harnesses | [REFERENCES.md](REFERENCES.md) |
