# Prior Art & Reference Projects

**Summary:** Superspace builds on ideas from open-source projects in the local-agent workspace space and integrates with official local agent harnesses. This page credits the projects that inspired Superspace's architecture and notes our own local-first design choices.

## Open-source inspirations

### 1. OpenClaw (`openclaw/openclaw`)
- **Inspiration:** Showed how a fast, reactive Control UI and local-first gateway can orchestrate unmodified local agent CLIs across concurrent sessions.
- **Ideas adapted:**
  - Fine-grained reactive UI architecture (`@solidjs/signals`, thin state adapters) for high-frequency streaming threads.
  - Driving unmodified local agent CLIs on the user's own logins.
  - Multi-agent attention rules and workspace isolation patterns.
- **Superspace's design choice:** Scoped strictly to a single-owner Mac host + private Tailscale Serve with no public gateway ports.

### 2. bb (`get-bb/bb`, Sawyer Hood)
- **Inspiration:** Demonstrated a malleable, artifact-oriented agent workspace where bespoke views and panels live directly alongside conversations.
- **Ideas adapted:**
  - Timeline/card ergonomics, one-indicator-per-thread calmness, and isolated worktree workflows.
  - Sandboxed iframe isolation for agent-generated UI previews and interactive artifacts.
- **Superspace's design choice:** Strictly local-only Mac host + Tailscale Serve with opaque-origin `default-src 'none'` CSP sandboxes and per-install key auth.

### 3. T3 Code (`pingdotgg/t3code`)
- **Inspiration:** Showed how a clean BYOS (Bring Your Own Subscription) multi-model control surface can drive Claude Code, Codex, and ACP-compatible CLIs side by side.
- **Ideas adapted:**
  - Unified multi-model backend abstraction (`server/backends.ts`) driving official installed CLIs/SDKs side by side.
  - Mid-thread model handoff, cross-model blind review workflows, isolated per-thread git worktrees, and streamlined diff review.
  - Decoupled host + web UI architecture (which Superspace pairs with its pure Swift + Metal native macOS flagship in `apps/macos/` and Solid 2 web/iPhone remote).
- **Superspace's design choice:** Self-hosted Tailscale Serve with `tailscale whois` device verification, single-use 60-second QR pairing, and zero telemetry.

### 4. ZeroKit (`OskarGroth/ZeroKit`)
- **Role:** Direct SwiftPM dependency (`ZeroKitCore`, `ZeroKitUI`, `ZeroKitMac`, `ZeroKitTestKit`) pinned in `apps/macos/Package.swift` for direct-to-Metal macOS & iOS UI primitives (`c8cbb60`, PR #23 Backdrop-style convergence).
- **Adopted directly & converging:**
  - `ZeroKitCore.SurfaceMaterial`, `ZeroKitCore.NavigationGestureRecognizers` (`ForceTouchStageLatch`, `TrackpadScrollGesturePhase`, `TrackpadSwipeBackRecognizer`), `ZeroKitCore.RenderScene.AgentRefusalCode`, `ZeroKitCore.MorphGroup` / `Spring1D` physics, and `ZeroKitMac.ZeroKitBackdropBlurView` (`CABackdropLayer` + `tracksLuma` adaptive polarity + native Reduce Transparency `onLumaCleared` fallback) on floating macOS overlays.
  - Backdrop-style convergence foundation: `SuperspaceZeroKitTheme.obsidianOpal` (`ZeroKitCore.Theme` with `respectsSystemAccent = false` + Obsidian/Opal `ControlSurfaceTokens` driving `ZeroKitUI.MacOSControls`), `SuperspaceCompositorExtension` (`CompositorRenderHooks` hosting Living Atmospheric Backdrop in `hooks.background` with hardware `backdropAlpha` fade / transparent sky clear and procedural GPU shader scenes in `hooks.preGlass` with SDR/XDR `CompositorFormatPipelineCache`), `GPUCompletionRetainedToken` for zero-tear `ctx.addTexture(..., retainedRefs:)` live `IOSurface` quads, and cross-platform `ZeroKitCore.TextFieldGroup` (`isSecure` + `redactInInspector`).
  - IEEE-safe `-fno-fast-math` Metal shader compilation + `zkSanitize4` 6-mip `.rgba16Float` optics, zero-texture `uiSolidPipeline`, single-pass blur pyramid telemetry, `ZeroKitTestKit` (`ShaderProbe` & `PixelOracle`), and `1 UIView` iOS `UITextInput` / persistent VoiceOver / `PrivacyInfo.xcprivacy` host patterns.
- **Superspace's design choice:** Preserves Dark Obsidian / Light Opal ceramic monochrome restraint and Superspace's specialized agentic engines (`ChatVirtualizer`, `LargeDocumentVirtualizer`, SkyLight OS Space, Chromium OSR, SwiftUI Preview, PTY Terminal, Living Orb, Work Ledger, Routines) as Superspace converges incrementally onto `ZeroKitCore.Compositor` + `ZeroKitUI` inside `SuperspaceMetalWindow`.

## Official local agent harnesses

Superspace drives official local CLIs and protocols strictly via their documented interfaces (Agent SDK, `app-server --stdio`, ACP `--stdio --sandbox`, MCP) on the user's own accounts — never bypassing official harnesses, scraping credentials, or mutating private app state ([AGENTS.md](../AGENTS.md#hard-limits-non-negotiable)):

- **Claude Code (`claude` CLI & official Agent SDK):** Scoped explicit approvals, structured clarifying-question and plan-review flows, multi-profile config directories, and read-only branched conversation import.
- **OpenAI Codex (`codex app-server --stdio`):** Sandboxed Seatbelt execution on ChatGPT login over stdio with host-enforced dynamic tools and blind read-only second opinions.
- **Antigravity (`agy acp --stdio --sandbox`):** Sandboxed ACP execution on personal Google login with live quota visibility and structured reviewable artifacts.
