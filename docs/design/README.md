# Superspace Design Philosophy — Quiet Obsidian Sci-Fi

Canonical visual and interaction direction for Superspace.

## Aesthetic compass

Think ***Ex Machina*, *Her*, and Apple visionOS** — **not** boxed IDE panes, **not** dense KPI telemetry dashboards, **not** noisy cyberpunk neon, and **not** a static chat-log viewer:

1. **A living, AI-powered obsidian surface:** Everything rests directly on a deep obsidian dark void with subtle, calm atmosphere. Chat is the voice and command channel; the real workspace is a living surface where **focused artifacts and bespoke interactive UIs materialize on demand**, coexist side-by-side, update live as agents work, and dissolve cleanly when dismissed (with 1-click Undo).
2. **One sculptural idea at a time — never a busy dashboard:** Generous negative space and monochrome restraint (obsidian void + crisp white typography; warm amber strictly for items needing your input or active pins). Never cram KPI tiles, ALL-CAPS telemetry headers, rainbow status numbers, or persistent dev-preview toolbars onto a surface.
   - **Instant native surfaces (<100ms):** calm comparisons, decision cards, diffs, file viewers, terminals, live app previews.
   - **Bespoke generative artifacts:** chromeless sandboxed live interactive HTML/SVG/JS surfaces that can be live-patched through conversation.
3. **One cohesive OS language:** Every agent-spawned artifact and widget inherits Superspace's shared obsidian design tokens, SF Pro / mono typography, whisper hairlines, and transparent canvas defaults automatically — so AI-generated UI looks crafted by the same operating system.
4. **Open-canvas vs. bounded-viewport rule:** The stage layout **never** draws rounded pane cards, enclosing borders, or duplicate wrapper headers around content. Primary chat stays visually invariant when companion surfaces open beside it.

   **When something earns a border (4-tier surface rule):**
   - **Open flow surfaces (zero borders, zero full-height dividers):** Sidebar, Chat, Changes/Diffs, and Native Surfaces/Docs float directly on the living backdrop, separated by whitespace and pure neutral `ContentBlurLayer` optical blur. Column resize splitters stay invisible until hover/drag, and active sidebar rows use a borderless soft frosted fill.
   - **Tactile interactive anchors (subtle rim only on actionable controls):** Sky Capsule composer, Approval/Decision cards (amber rim for needs-you), and active toggle chips.
   - **Bounded foreign viewports (crisp 1px inner viewport frame only):** Terminal PTY, Live Web Preview (`IOSurface`), and sandboxed Widgets so embedded screens stay legible and anchored.
   - **Floating Liquid Glass modals (elevated plane):** `⌘K` Command Palette, `⌘,` Settings, New Session, and Pair Host — 4-pass Dual-Kawase glass, soft elevation shadow, and specular top rim.
5. **Strictly one plane, zero gimmicky spectacle:** Workspace content lives on one non-overlapping plane (excluding true modals like Settings `⌘,` and Command Palette `⌘K`). Zero mouse-chasing spotlights, zero spinning neon borders, zero blank/blur reload flashes on chat switch, zero overlapping `position: fixed` utility drawers.
6. **Quiet restraint & tactile anchors:** Navigation floats borderlessly over the backdrop (soft frosted pill only on the active selection). Only tactile interactive anchors (composer pill, approval prompts, active pinned chips) carry subtle depth. Warm amber/apricot is reserved strictly for items needing your input or active pins. Always honor `prefers-reduced-motion` and full light-theme parity.
7. **Safe by construction:** Any agent-generated interactive artifact or widget executes strictly inside an opaque-origin sandboxed frame with zero access to Superspace's storage, pairing key, or external network ([SECURITY.md](../SECURITY.md)).

---

*Historical note: `1-glance-light.jpg`, `2-thread.jpg`, `6-workspace-diff.jpg`, and `11-overview.jpg` in this folder are archived early calm-prototype screens kept for reference.*
