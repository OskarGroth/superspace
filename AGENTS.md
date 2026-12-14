# Superspace

**Guiding vision:** Superspace is an open-source, **post-AI agentic workspace and control surface** — exploring how you work when you are no longer manually juggling hundreds of threads yourself, because agents are smart enough to orchestrate, delegate, and verify work across models on their own.

It brings together **T3 Code’s** BYOS multi-model control, **bb’s** malleable customizable workspace, **OpenClaw’s** Solid 2 speed, and **Apple-quiet craft** — strictly local-first over Tailscale with zero cloud relays, zero telemetry, and zero token scraping.

Read [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) for product direction and workflow, [docs/design/README.md](docs/design/README.md) for the design philosophy, [docs/REFERENCES.md](docs/REFERENCES.md) for open-source prior art (**OpenClaw**, **bb**, and **T3 Code**), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the host and runners work, and [docs/TESTING.md](docs/TESTING.md) for verification commands.

> If a gitignored `AGENTS.local.md` or `docs/private/` exists in this checkout, read it for maintainer-specific workflow and research notes.

## Product pillars

1. **Post-AI orchestration (stop juggling hundreds of threads):** Design around agents that can plan, spawn, message, and audit each other across models — surfacing what needs the human (decisions, outcomes, proof) rather than forcing the human to babysit raw chat logs.
2. **Remote access without harness caps:** One host on your Mac with detached per-session runners that survive restarts, reachable from desktop and phone over Tailscale only.
3. **Multi-model, multi-modal & cross-model messaging:** First-class support for multiple agent backends (Claude Code, Codex, Antigravity, and others behind a shared backend interface), multimodal inputs/outputs, and host-owned messaging so agents across different models can coordinate under explicit budgets and boundaries.
4. **Cross-account session carry-over:** Multiple user-owned profiles/accounts in one workspace, with explicit, safe session carry-over when hitting plan limits or switching models.
5. **Living adaptive AI surface:** A calm, sculptural *Ex Machina* / *Her* / visionOS surface across Dark Obsidian and Light Opal themes — adapting fluidly across **Discuss ⇄ Decide ⇄ Observe** so focused living artifacts, decisions, and bespoke sandboxed UIs materialize cleanly on demand with generous whitespace, monochrome restraint, zero busy KPI dashboards, and 1-click Undo (see [docs/design/README.md](docs/design/README.md)).

## Reference-first engineering

Before designing a new subsystem (multi-model runners, worktrees, plugin/extension surfaces, agent messaging, views), check how open-source prior art solved it — see [docs/REFERENCES.md](docs/REFERENCES.md) — and build cleanly on proven patterns.

## Working in this repo

- Own the requested outcome end-to-end: investigate, design cleanly, implement, test, and verify in the running surface when user-facing behavior changes.
- Prefer the simplest complete solution at the right layer, and remove obsolete paths when replacing them.
- **PR-first delivery:** Never push directly to `main`. Work on a focused branch or worktree, open a PR with plain-English evidence, obtain an independent cross-model review for substantive changes, and squash-merge only the exact verified head SHA (`gh pr merge --squash --delete-branch --match-head-commit <sha>`). See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#engineering-workflow) for the fast vs. substantive lane and escalation rules.
- Use focused tests for deterministic logic, `npm run typecheck` and `npm run lint` for TS/Solid changes, and the running UI (with synthetic data via `tools/demo.ts` or throwaway sessions) to verify visible behavior. Never weaken a required invariant to get a pass.
- Summarize work in plain English: what changed for the user, what was actually observed vs. simulated, and any open decision or remaining risk.
- Keep docs concise and single-owner: update the canonical doc rather than copying rules across files.
- **Open-canvas vs. bounded-viewport rule:** The stage layout never draws rounded pane boxes, enclosing borders, or duplicate wrapper headers around content. Open flow surfaces (chat threads, notes/docs, Changes) sit directly on the open canvas separated only by breathing room and whisper hairlines; only bounded foreign viewports (Terminal PTY, Live Preview iframe, sandboxed Widgets) draw a crisp inner viewport frame inside their slot.
- **Worktrees and shared state:** Separate worktrees do not isolate `~/.claude`, `~/.codex`, running agent sessions, local ports, the installed LaunchAgent (`dev.superspace.host` on port `4317`), or subscription usage limits. Pick a free `PORT` for dev runs and never leave stray background servers running.

## Solid 2 rules

The web UI uses **Solid 2** (`solid-js`, `@solidjs/web`, `@solidjs/signals`, `@solidjs/vite-plugin`, pinned to the same exact RC). Solid 2 is neither React nor Solid 1 — habits from either cause subtle bugs.

- Before writing or reviewing Solid code, read `node_modules/solid-js/skills/solid-2.0/SKILL.md` (or `node_modules/solid-js/CHEATSHEET.md`).
- Never destructure props. Never write reactive state inside a memo, an effect's first (compute) function, or a component body.
- Use `createEffect(compute, apply)`, `onSettled`, camelCase event handlers, and `class={[...]}`.
- Keep session, stream, attention, and layout state in plain TypeScript modules (`web/src/state/`); components read them through thin adapters and derive with `createMemo`.
- Diffs, terminals, iframes, and rendered markdown are islands: mount on a `ref`, clean up in `onSettled`, never render Solid inside them, and sanitize all HTML from session content before inserting it.
- `npm run lint` (oxlint + Solid rules) must pass cleanly — fix the cause, never suppress diagnostics.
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
