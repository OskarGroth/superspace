# Superspace — Product Vision, Principles, Challenges & Non-Goals

**Read this alongside [`docs/design/README.md`](design/README.md) and [`AGENTS.md`](../AGENTS.md) before proposing features, designing UI, writing copy, or making architectural trade-offs.**

## What Superspace Is

Superspace is an open-source, **post-OS, local-first agentic workspace** for Apple Silicon Mac and iPhone — built for experienced builders orchestrating parallel local coding agents (**Claude Code**, **OpenAI Codex**, and **Google Antigravity**) on their own subscriptions, with zero cloud relays, zero telemetry, and zero token scraping.

Its core spark is twofold:
1. **Stop juggling hundreds of agent threads.** Agents should plan, delegate, coordinate through durable mail, and blind-audit each other in the background under explicit host guardrails — surfacing only what actually needs the human (decisions, finished outcomes, and live proof) with raw transcripts always one tap away.
2. **One calm, living spatial surface over your devices.** Drawn directly on 120Hz Metal (dropping to 0Hz at rest) on Mac and iPhone, with **Ari** bridging spatial touch and local Apple Silicon voice, plus a lean Solid 2 web companion over private Tailscale Serve.

**Tone:** Calm, adult, quiet competence. Copy should read like a finely engineered instrument — never AI hype, never snarky, never gamified, and never leaking developer jargon (e.g. `"Booting Chromium…"`) into consumer surfaces.

## Surface Status & Parity Matrix

Every client talks to one canonical local Node + SQLite host (`server/`). Know where a capability belongs before building:

| Surface | Path | Role & Parity Contract |
| --- | --- | --- |
| **Canonical Host** | `server/`, `shared/` | Single source of truth for detached per-session runners, multi-model backends, durable mail, Work/Goals/Routines, checkpoints, reviews, quota telemetry, voice STT/TTS, and sandboxes. |
| **macOS Flagship** | `apps/macos/` (`SuperspaceCore` + `SuperspaceMetal` + helpers) | **Primary full workspace.** Pure Swift + Metal on `ZeroKitCore.Compositor` + `ZeroKitUI`. Owns macOS-native moats: OS Space summon (`⌥Space` / 5-finger pinch), full-duplex Ari Voice, Chromium OSR `IOSurface`, sandboxed SwiftUI `#Preview`, headless `CoreSimulator`, and live Mac window embedding. |
| **iOS Companion** | `apps/ios/` (`SuperspaceCore` + thin UIKit Metal shell) | **Native pocket companion.** Shares `SuperspaceCore` on 120Hz Display P3 Metal over Tailscale Serve. Focuses on thumb-zone triage, approvals (Face ID), voice, Work/Routines, and fast check-ins — never shrunk desktop density. |
| **Web Companion** | `web/src/` (Solid 2 + Vite) | **Active open-source browser & remote fallback.** Keeps core session, triage, Work, Routines, `@mentions`, review, and sandboxed visual parity over `127.0.0.1` and Tailscale Serve without replicating macOS-only OS bridges or desktop-IDE chrome. |
| **Legacy Electron Wrapper** | `desktop/` | **Deprecated / legacy — do not add features.** Retained only until `apps/macos/bundle-app.sh` no longer reads `desktop/assets/icon.icns` / `Assets.car`, the on-demand Chromium OSR Electron runtime moves out of `desktop/node_modules`, and legacy `desktop:*` scripts are retired. |
| **Foreground Desktop CUA** | `DesktopFastCUEngine*`, Pilot v1 | **Permanently frozen.** Kept as an optional utility only. Do not invest in foreground voice-puppeteering, cursor-hijacking, or custom CUA model training. |

## Core Principles (Decision Tie-Breakers)

- **Delegation over babysitting:** Optimize for agents finishing work quietly in the background and interrupting only when stuck or returning with verified proof.
- **Subtraction beats addition:** Every visible control, badge, border, or panel must earn its space. Deleting duplicate chrome or collapsing crowded controls beats adding another tab.
- **Fluid `Discuss ⇄ Decide ⇄ Observe`:** Users enter and switch between focused conversation, lightweight decisions, and live work/proof in any order — never trapped in one rigid boxed layout ([docs/design/README.md](design/README.md)).
- **Bring Your Own Subscription & local-first privacy:** Drive unmodified official local CLIs on the user's own logins over localhost and private Tailscale Serve only. Never scrape credentials, pool tokens, or phone home.
- **Explicit human authority & safe reversibility:** Approvals stay manual by default, untrusted output never triggers host actions, and edits stay reversible through hidden-ref git checkpoints and 1-click Undo.
- **Native craft first, open fallback always:** Push macOS and iOS craft through pure Metal + `ZeroKit` while keeping the host and Solid 2 web companion clean, fast, and inspectable.

## Enduring Moats (Where We Invest)

Active sprint priorities live in GitHub Issue #1 (never duplicate short-lived roadmaps here). Long-term investment stays focused on six enduring moats:

- **Background multi-model orchestration:** Detached restart-proof runners across Claude Code, Codex, and Antigravity with isolated APFS worktrees, durable host mail, cohort settlement, inline `@mentions`, and blind cross-model review.
- **Ari Companion & local Apple Silicon voice:** Expressive Living Glass Orb paired with full-duplex local voice (hardware AEC, Bluetooth Hi-Fi preservation, local Whisper STT, streaming local TTS) at zero cloud API cost.
- **High-velocity verification & live proof:** Continuous multi-file diffs, revision-bound structured reviews, sandboxed SwiftUI `#Preview`, headless `CoreSimulator`, and cohesive sandboxed interactive artifacts.
- **Frictionless multi-profile & quota continuity:** Proactive quota visibility across subscriptions and explicit one-tap session carry-over or mid-thread model handoffs before turns stall.
- **Calm Work, Goals & Routines:** Agent-maintained workstreams, milestones, and scheduled routines with zero manual ticketing ceremonies.
- **Mac + iPhone private continuity:** Seamless Tailscale Serve pairing, offline outbox, and zero-content push so work started on Mac can be unblocked from iPhone in seconds.

## Core Challenges & Architectural Tensions

Agents working on Superspace should design *around* these six hard tensions rather than accidentally regressing one side:

1. **Calmness vs. Multi-Agent Observability:** Showing parallel sessions, cohorts, diffs, routines, and terminals strongly pulls toward IDE panes and noisy telemetry dashboards. *Tie-breaker:* Default to an uncluttered open canvas; surface blockers and proof concisely; keep raw transcripts and deep inspection one tap away.
2. **Multi-Surface Coherence vs. Platform Specialization:** `server/` feeds macOS Metal, iOS Metal, and Solid 2 Web. *Tie-breaker:* Put shared state, orchestration, and policy in `server/` + `shared/`; put portable native rendering in `SuperspaceCore` (macOS + iOS); keep macOS OS bridges out of `SuperspaceCore` and keep iPhone thumb-first rather than shrinking desktop layouts.
3. **Background Autonomy vs. Local-Account Trust Boundaries:** The host runs as the user's macOS account and drives paid subscriptions. *Tie-breaker:* Agents coordinate freely within host budgets, but untrusted output never approves prompts, changes modes, escalates peer privileges, or hijacks the user's foreground cursor/focus.
4. **ZeroKit Convergence & Portable `SuperspaceCore` vs. Native Velocity:** `SuperspaceCore` compiles for both macOS and iOS with zero `AppKit`/`SwiftUI` imports and renders 100% through `ZeroKitCore.Compositor` + `ZeroKitUI`. *Tie-breaker:* Reuse `ZeroKitUI` and `SuperspaceZeroKitTheme.obsidianOpal` instead of hand-rolling duplicate controls, preserve 0Hz idle suspension, and keep iOS Simulator builds green on every native change.
5. **Detached Local Runners & Fast-Moving External CLIs:** Claude Code, Codex, and Antigravity evolve constantly, and runners must outlive host restarts without interfering with other agent apps. *Tie-breaker:* Keep backend specifics behind `server/backends.ts`, persist durable orchestration state in SQLite/runner logs (never host RAM only), and verify SDK upgrades with `npm run contract`.
6. **Cohesive Agent-Generated UI vs. Sandboxing & User Sovereignty:** Agent-built helper visuals should feel native to Dark Obsidian and Light Opal while user-authored HTML mockups stay untouched. *Tie-breaker:* Never weaken opaque-origin `sandbox` + `default-src 'none'` CSP or macOS Seatbelt boundaries for styling convenience, and always honor explicit theme opt-out (`appearance: "custom"`).

## Explicit Non-Goals

- **Not a code editor or manual search IDE:** Agents read, search, edit, and verify code. Do not build IDE file-tree browsers, manual workspace grep UIs (`⌘⌥F`), or line-by-line manual edit editors unless explicitly requested.
- **No foreground cursor-hijacking or voice-puppeteering CUA:** Users do not want to sit and watch an agent click through 100 GUI steps on their live desktop. Future GUI automation must stay silent and background/headless (e.g. headless Simulator, isolated browser/VM, or background AX) and surface only decisions or verified results.
- **No cloud relays, accounts, telemetry, or credential scraping:** Never introduce hosted relays, Tailscale Funnel, public binds (`0.0.0.0`), analytics SDKs, API-key defaults, or OAuth/Keychain token reads.
- **No silent approval bypasses or untrusted self-triggers:** Never enable bypass modes by default or let transcript/web content trigger approvals, mode changes, or host actions.
- **No dashboard bloat, gamification, or boxed IDE chrome:** No KPI walls, streaks, XP, celebration confetti, noisy red badge spam, ALL-CAPS telemetry headers, or nested bordered pane boxes.
