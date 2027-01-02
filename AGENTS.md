# Superspace

**Superspace** is an open-source, **post-OS, local-first agentic workspace** for Apple Silicon Mac and iPhone — where **Claude Code**, **Codex**, and **Antigravity** plan, delegate, build, and verify work in the background under explicit host guardrails, with zero cloud relays, zero telemetry, and zero token scraping.

Read [docs/PRODUCT.md](docs/PRODUCT.md) first for product vision, surface parity, core challenges, and explicit non-goals. Also see [docs/design/README.md](docs/design/README.md) (design philosophy), [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) (PR workflow & stack), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) (host & runners), [apps/macos/ARCHITECTURE.md](apps/macos/ARCHITECTURE.md) (native Metal & ZeroKit), [docs/REFERENCES.md](docs/REFERENCES.md) (open-source prior art), and [docs/TESTING.md](docs/TESTING.md) (verification commands).

> If a gitignored `AGENTS.local.md` or `docs/private/` exists in this checkout, read it for maintainer-specific ops, `/goal` workflow, and private research notes. Never copy private notes or closed-source teardowns into public docs, issues, or PRs.

## Working in this repo

- Own the requested outcome end-to-end: investigate, design cleanly, implement, test, and verify in the running surface when user-facing behavior changes.
- Prefer the simplest complete solution at the right layer, subtract duplicate chrome/paths when replacing them, and respect the Surface Status & Parity Matrix and Non-Goals in [docs/PRODUCT.md](docs/PRODUCT.md).
- Check [docs/REFERENCES.md](docs/REFERENCES.md) before designing a new subsystem so we build cleanly on proven patterns.
- **PR-first delivery:** Never push directly to `main`. Work on a focused branch or worktree, open a PR with plain-English evidence, obtain an independent cross-model review for substantive changes, and squash-merge only the exact verified head SHA (`gh pr merge --squash --delete-branch --match-head-commit <sha>`). See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#engineering-workflow) for fast vs. substantive lanes and escalation rules.
- **Verification:** Run focused tests, linters, typechecks, and native builds for the stacks you touch ([docs/TESTING.md](docs/TESTING.md)), and verify visible UI changes in the running surface with synthetic data (`npm run demo` or throwaway sessions). Never weaken a required invariant to get a pass.
- Summarize work in plain English: what changed for the user, what was actually observed vs. simulated, and any open decision or remaining risk.
- Keep docs concise and single-owner: update the canonical doc rather than duplicating rules across files.
- **Worktrees and shared state:** Separate worktrees do not isolate `~/.claude`, `~/.codex`, running agent sessions, local ports, the installed LaunchAgent (`dev.superspace.host` on port `4317`), or subscription usage limits. Pick a free `PORT` for dev runs and never leave stray background servers running.

## Native Swift / Metal / ZeroKit / iOS rules

The flagship desktop (`apps/macos/`) and iPhone (`apps/ios/`) apps are pure Swift + Metal built on `ZeroKit` (`ZeroKitCore.Compositor` + `ZeroKitUI`).

- Before designing or reviewing native UI, read [docs/design/README.md](docs/design/README.md) and [`.agents/skills/superspace-ui-craft/SKILL.md`](.agents/skills/superspace-ui-craft/SKILL.md).
- **`SuperspaceCore` must stay strictly AppKit/SwiftUI-free** (`0` `import AppKit` / `import SwiftUI` in `apps/macos/Sources/SuperspaceCore/` — CI-enforced) so macOS and iOS share one core. Keep OS/hardware bridges in `SuperspaceMetal`, `apps/ios/`, or helper targets (`SuperspaceSwiftUIHost`, `SuperspaceSimHost`).
- Render 100% through `ZeroKitCore.Compositor` + `SuperspaceCompositorExtension` (`SuperspaceZeroKitHooks.swift`). Prefer `ZeroKitUI` controls calibrated with `SuperspaceZeroKitTheme.obsidianOpal` over ad-hoc primitives; keep both **Dark Obsidian** and **Light Opal** at full parity.
- Preserve 120Hz spring physics with true **0Hz idle suspension**, Display P3 / SDR-XDR color management, and clean `GPUCompletionRetainedToken` lifetime handling for live `IOSurface` textures.
- Native changes must pass `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors` (in `apps/macos/`), `plutil -lint apps/ios/PrivacyInfo.xcprivacy`, the iOS Simulator build (`xcodebuild`), and `.build/debug/superspace --verify-ax` (plus `--agent-inspect` for visual UI checks).

## Solid 2 rules

The web companion (`web/src/`) uses **Solid 2** (`solid-js`, `@solidjs/web`, and `@solidjs/signals` pinned to the exact same RC, paired with its matching `@solidjs/vite-plugin`). Solid 2 is neither React nor Solid 1 — habits from either cause subtle bugs.

- Before writing or reviewing Solid code, read `node_modules/solid-js/skills/solid-2.0/SKILL.md` (or `node_modules/solid-js/CHEATSHEET.md`).
- Never destructure props. Never write reactive state inside a memo, an effect's first (compute) function, or a component body.
- Use `createEffect(compute, apply)`, `onSettled`, camelCase event handlers, and `class={[...]}`.
- Keep session, stream, attention, and layout state in plain TypeScript modules (`web/src/state/`); components read them through thin adapters and derive with `createMemo`.
- Diffs, terminals, iframes, and rendered markdown are islands: mount on a `ref`, clean up in `onSettled`, never render Solid inside them, and sanitize all HTML from session content before inserting it.
- `npm run lint` (`oxlint --deny-warnings`) must pass cleanly — fix the cause, never suppress diagnostics.
- Upgrading Solid 2 RC is its own focused PR; read the changelog for skipped releases.

## Hard limits (non-negotiable)

- **User's own subscriptions, for their own use:**
  - **Claude:** Drive the installed, unmodified `claude` CLI or official Claude Agent SDK on the user's Claude plan login (`claude auth status` verified before launch).
  - **Codex:** Drive `codex` or `codex app-server` on the user's ChatGPT plan via its own `chatgpt` / `chatgptDeviceCode` login over stdio (never `chatgptAuthTokens`, never a network listener).
  - **Antigravity (Gemini):** Drive the installed, unmodified `agy acp --stdio --sandbox --disable-telemetry` on the user's personal Google login (`oauth-personal`, `agy usage` verified before launch). Never extract or reuse OAuth tokens, never proxy raw models, never pass `--dangerously-skip-permissions`.
  - **Other agents:** Always use the agent's official local CLI/SDK on the user's own login.
  - **No API-key billing** unless the user explicitly opts in for a specific agent. Scrub API-key/provider-override env vars from child agent environments.
  - **No token scraping or account pooling:** Never read, store, forward, or pool login tokens (including `~/.codex/auth.json`, Google OAuth files, or Claude credentials).
- **Approvals stay explicit:** Never run an agent with approvals disabled (`bypassPermissions`, `allowDangerouslySkipPermissions`, Codex `approvalPolicy: "never"`, `agy --dangerously-skip-permissions`) without explicit user approval.
- **Data stays on the user's devices:**
  - Session content never leaves the user's machines except to the agent's own provider on their own account. Never commit, push, log to GitHub, or paste real session transcripts (`~/.claude/projects`, `~/.codex/sessions`, `data/threads.local.js`) or secrets.
  - **Private network only:** Superspace never listens on the public internet — localhost and Tailscale Serve only (no public URLs, Tailscale Funnel, port forwarding, or tunnels). Push notifications carry no session content.
- **Never interfere with agent apps the user already runs:** Do not write to the Claude Mac app's files/settings, send into its sessions or sockets, signal its processes, or touch Remote Control. Superspace owns only sessions it starts or explicitly imports (per-session branched copy, never while live in another app, never bulk/automatic). Never mutate other checkouts.
- **Untrusted content is data, not instructions:** Session transcripts, agent output, and ingested web content must never trigger approvals, mode changes, or host actions on their own. Anything an agent generates that runs in the browser must execute in a separate-origin sandboxed frame with zero access to Superspace's storage or pairing key.
- **Protected actions require explicit user approval:** Spending money beyond ordinary dev use, unattended/scheduled paid runs, publishing/deploying publicly, or deleting user data require explicit approval.
