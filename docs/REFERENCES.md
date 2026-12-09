# Prior Art & Reference Projects

**Summary:** Superspace builds on proven ideas from three open-source projects in the same category and integrates with official local agent harnesses. This page credits the open-source work that inspired Superspace's architecture and notes where our local-first privacy boundaries intentionally differ.

## Open-source inspirations

### 1. OpenClaw (`openclaw/openclaw`)
- **Why it matters:** Proved **Solid 2** works cleanly for high-frequency streaming agent Control UIs, reactive views, and multi-agent rosters running unmodified local CLIs.
- **Ideas adapted:**
  - Solid 2 architecture (`@solidjs/signals`, fine-grained updates across concurrent live threads, thin state adapters).
  - Running unmodified local agent CLIs on the user's own logins.
  - Multi-agent attention rules and workspace isolation patterns.
- **Where Superspace differs:** Strictly single-owner Mac host + Tailscale Serve with zero cloud sync layers and zero public gateway ports.

### 2. bb (`get-bb/bb`, Sawyer Hood)
- **Why it matters:** Demonstrated a malleable, artifact-oriented agent workspace where views and panels evolve cleanly alongside threads.
- **Ideas adapted:**
  - Timeline/card ergonomics, one-indicator-per-thread calmness, and isolated worktree workflows.
  - Sandboxed iframe isolation for agent-generated UI previews and interactive artifacts.
- **Where Superspace differs:** Zero credential reading or account pooling, zero hosted relays or telemetry, and strict opaque-origin `default-src 'none'` CSP sandboxes for agent-presented UI.

### 3. T3 Code (`pingdotgg/t3code`)
- **Why it matters:** Pioneered **BYOS (Bring Your Own Subscription)** multi-model harness control across Claude Code, Codex, and ACP-compatible CLIs.
- **Ideas adapted:**
  - Unified multi-model backend abstraction (`server/backends.ts`) driving official installed CLIs/SDKs side by side.
  - Mid-thread model handoff, cross-model blind review workflows, isolated per-thread git worktrees, and streamlined diff review.
  - Decoupled host + web + optional Electron macOS desktop wrapper (`desktop/`).
- **Where Superspace differs:** Zero hosted relay infrastructure and zero telemetry — remote access runs strictly over private Tailscale Serve with `tailscale whois` device verification and single-use 60-second QR pairing.

## Official local agent harnesses

Superspace drives official local CLIs and protocols strictly via their documented interfaces (Agent SDK, `app-server --stdio`, ACP `--stdio --sandbox`, MCP) on the user's own accounts — never reverse-engineering closed binaries, scraping credentials, or touching private app state ([AGENTS.md](../AGENTS.md#hard-limits-non-negotiable)):

- **Claude Code (`claude` CLI & official Agent SDK):** Scoped explicit approvals, structured clarifying-question and plan-review flows, multi-profile config directories, and read-only branched conversation import.
- **OpenAI Codex (`codex app-server --stdio`):** Sandboxed Seatbelt execution on ChatGPT login over stdio with host-enforced dynamic tools and blind read-only second opinions.
- **Antigravity (`agy acp --stdio --sandbox`):** Sandboxed ACP execution on personal Google login with live quota visibility and structured reviewable artifacts.
