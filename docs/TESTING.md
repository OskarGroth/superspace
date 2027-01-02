# Testing, Running & Inspecting Superspace

**Summary:** Pick verification evidence that matches the changed behavior. Use focused tests for deterministic logic, the running surface (Dark Obsidian + Light Opal) for anything a user sees or interacts with, and throwaway sessions for live agent checks. Never commit or attach real private session transcripts or screenshots.

Substantive PRs require an independent review before merge — see [DEVELOPMENT.md](DEVELOPMENT.md#branches-prs--merge-discipline).

---

## Verification Commands by Stack (CI Parity)

### 1. Host & Web (`server/`, `shared/`, `web/`, `site/`)
```bash
npm run typecheck          # TypeScript check across server, shared, web, tools
npm run lint               # oxlint --deny-warnings on web/src (Solid 2 rules)
npm run build              # Production Vite build for web/
npm run site:build         # Build superspace.sh site (when site/ changes)
npm test                   # Full Vitest suite
npx vitest run test/flow.test.ts test/routines.test.ts   # Focused lane
```

- **Backend SDK / CLI contract check** (required after every Claude Code or `@anthropic-ai/claude-agent-sdk` upgrade):
  ```bash
  npm run contract
  ```
  Runs one throwaway session through the pinned SDK against the installed `claude` binary in a temp folder with a planted fake API key, verifying login check, executable path, stdio permission prompts, echoes, deny rules, and scrubbed env (removes its temp folder/transcript afterward). Upgrading `@anthropic-ai/claude-agent-sdk` is always its own PR.

### 2. Native macOS (`apps/macos/`)
```bash
# CI gate: SuperspaceCore must stay strictly AppKit/SwiftUI-free
! grep -rn "import AppKit\|import SwiftUI" apps/macos/Sources/SuperspaceCore/

# Zero-warning build & test (includes SuperspaceCoreTests + ZeroKitTestKit ShaderProbe/PixelOracle)
(cd apps/macos && swift build -Xswiftc -warnings-as-errors && swift test -Xswiftc -warnings-as-errors)

# Accessibility self-test
apps/macos/.build/debug/superspace --verify-ax
```

- **Headless visual & hit-test inspection:** Use `apps/macos/.build/debug/superspace --agent-inspect` (or `tools/superspace-inspect-mcp.py`) for 2x Display P3 readback, `diagnoseClick`, and scene audit captures across both **Dark Obsidian** and **Light Opal** without disturbing your live workspace.

### 3. Native iOS (`apps/ios/`)
```bash
plutil -lint apps/ios/PrivacyInfo.xcprivacy
xcodebuild -project apps/ios/Superspace.xcodeproj -scheme Superspace \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

---

## Choosing the Right Evidence

| Area changed | Required evidence |
| --- | --- |
| Docs or operating policy | Link validity, instruction consistency, and `git diff --check` |
| Native Metal / iOS UI | Zero `AppKit`/`SwiftUI` in `SuperspaceCore`, zero-warning `swift build`/`swift test`, iOS Simulator build, `--verify-ax`, plus Dark Obsidian & Light Opal visual inspection (`--agent-inspect` or live synthetic run) |
| Web companion UI (`web/src/`) | `npm run typecheck`, `npm run lint`, `npm run build`, and observed desktop + phone-width behavior on synthetic data (`npm run demo`) |
| Host logic, orchestration, state, security | Focused `npx vitest run ...` covering the changed contracts (fake CLIs in `tools/fake-*.ts` + `tools/fake-tailscale.ts`); never weaken an invariant to pass |
| Live agent driver / import changes | Stubbed runner tests + throwaway scratch-folder session only (never real project sessions or committed real transcripts) |
| Remote access (Tailscale Serve / pairing) | Connect & reconnect from a second tailnet device (Mac/iPhone) on a throwaway session; confirm non-owner / non-tailnet requests are refused |
| Privacy & redaction | Regression test with planted fake secrets/paths confirming nothing leaks to git, logs, push notifications, or `/api/health` |

---

## Running Safely on Synthetic Data (Zero Real Sessions)

Quickest one-command synthetic launch (starts isolated demo fixtures + fake agent CLI + host):
```bash
npm run demo
```

Or run the demo fixture generator and host separately on a custom throwaway port (for screenshots, PRs, or native app inspection). Keep Terminal 1 running while Terminal 2 serves the host:

```bash
# Terminal 1 (loops continuously to keep synthetic sessions alive)
node tools/demo.ts /tmp/superspace-demo
```

```bash
# Terminal 2 (start after Terminal 1 initializes /tmp/superspace-demo)
SUPERSPACE_CLAUDE_DIR=/tmp/superspace-demo \
SUPERSPACE_STATE_DIR=/tmp/superspace-demo/state \
SUPERSPACE_CLAUDE_BIN=$PWD/tools/fake-claude.ts \
SUPERSPACE_SERVE_SOCKET=off \
PORT=4396 npm start
```

---

## Running Against Your Own Machine

Requires Node `>= 23.6`, macOS 14+ (for native builds), and at least one official local agent CLI signed in on your own subscription (`claude`, `codex`, or `agy`).

### Local dev host
```bash
npm install
PORT=4396 npm run dev      # Hot-reloading web UI + dev host (isolated state in Superspace Dev/port-4396)
```
Pair a browser once via the printed `#pair=...` link, **Settings (`⌘,`) → Safety & Host → Pair a device** (native), or **Settings → Remote & Pairing** (web) using a single-use 60s QR / 6-digit code.

### Background service (LaunchAgent on `:4317`)
The installed background service (`dev.superspace.host`) runs from commit-pinned releases under `~/Library/Application Support/Superspace/releases/` so your live workspace is never disturbed by checkout edits:

```bash
node tools/service.ts install        # Install LaunchAgent from main
node tools/service.ts update [ref]   # Atomic build + symlink switch + restart (runners survive)
node tools/service.ts status         # Installed vs. running commit + health summary
node tools/service.ts pair           # Print pairing links
node tools/service.ts uninstall      # Remove LaunchAgent (keeps sessions & releases)
```

Verify live service health: `curl -sf http://localhost:4317/api/health` (checks `ok: true`, `problems: []`, backend logins, Serve listener, disk space, and session counts). If a SQLite migration fails, the host stops cleanly (`node tools/service.ts status` shows `STOPPED` with the reason) without leaving half-migrated state; see [ARCHITECTURE.md](ARCHITECTURE.md#where-state-lives) for database recovery details.

### Private remote access (Tailscale Serve only)
```bash
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg --https=443 http://127.0.0.1:4318
```
Open `https://<host>.<tailnet>.ts.net` on your own untagged Tailscale device (or scan the pairing QR from `apps/ios/` or Safari). Undo with `tailscale serve --https=443 off`.

### Named Claude & Codex profiles
- Main Claude profile lives in `~/.claude`; additional profiles live in `~/.claude-profiles/<name>` (logged in once via `CLAUDE_CONFIG_DIR=~/.claude-profiles/<name> claude auth login --claudeai`).
- Named Codex profiles are managed through `server/profiles.ts` using Codex's own login — never credential scraping.
- At a usage limit, tapping **Continue in `<profile>`** creates a safe branched copy (for Claude, `--resume <path> --fork-session --session-id <new>` reads the original transcript read-only without mutating it).

---

## Test Suite Coverage Map (`test/*.test.ts`)

`npm test` exercises deterministic host and web contracts against stubbed/fake CLIs (`tools/fake-claude.ts`, `tools/fake-codex.ts`, `tools/fake-agy.ts`, `tools/fake-tailscale.ts`):
- **Core host & persistence:** SQLite migrations & rebuildable index (`db.test.ts`), state-dir isolation & locks (`stateDir.test.ts`), transcript parsing (`transcript.test.ts`), operational logs & `/api/health`, bounded growth & retention.
- **Security & remote access:** Pairing lockouts & HMAC proof (`pairing.test.ts`), Tailscale Serve gate & `Origin` checks, client device recording (`clientDevices.test.ts`), approval safety flags & `PreToolUse` guards (`approvalSafety.test.ts`, `permissionModes.test.ts`), Seatbelt & `SandboxProxy` (`sandbox.test.ts`).
- **Multi-model & orchestration:** Detached runners, multi-profile carry-over & quota (`profiles.test.ts`, `quota.test.ts`, `quotaCarryover.test.ts`), mid-thread switching (`threadSwitch.test.ts`), parent/child trees & mail (`sessionTree.test.ts`, `orchestration.test.ts`, `missions.test.ts`), Work/Flow/Briefs/Routines (`flow.test.ts`, `briefs.test.ts`, `routines.test.ts`, `presence.test.ts`), and web UI/outbox flows (`outbox.test.ts`, `webFlow.test.ts`, `webSettings.test.ts`, `workspace.test.ts`, `fileViewerAutocomplete.test.ts`).

## Shared State Warning

Separate git worktrees do **not** isolate `~/.claude`, `~/.codex`, running agent sessions, local ports, subscription limits, or the installed LaunchAgent (`:4317`). Always pick a free throwaway `PORT` (e.g. `4396+`) for dev/QA runs and stop temporary servers when finished.
