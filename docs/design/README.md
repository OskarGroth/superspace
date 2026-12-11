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

   **Unified two-regime blur rule:**
   - **Open canvas (Split Mode):** Use one blur language everywhere — pure neutral `0%`-fill `ContentBlurLayer` (`mode == 5`) behind drawn content — and never draw dark `Sky Smoke` halos around the composer or overlays in Split Mode.
   - **Fullscreen Sky over foreign content:** Fade in adaptive luminance-clamping `Sky Smoke` (`mode == 4`) smoothly *only* as `expansionSpring` morphs into Fullscreen Sky (`expansion > 0.05`) so floating white controls stay legible over arbitrary `#FFFFFF` web pages or bright artifacts.
5. **Strictly one plane, zero gimmicky spectacle:** Workspace content lives on one non-overlapping plane (excluding transient modals like Command Palette `⌘K`, New Session `⌘N`, and Pair Host; Settings `⌘,` lives directly on the open canvas as a companion surface). Zero mouse-chasing spotlights, zero spinning neon borders, zero blank/blur reload flashes on chat switch, zero overlapping `position: fixed` utility drawers.
6. **Quiet restraint & tactile anchors:** Navigation floats borderlessly over the backdrop (soft frosted pill only on the active selection). Only tactile interactive anchors (composer pill, approval prompts, active pinned chips) carry subtle depth. Warm amber/apricot is reserved strictly for items needing your input or active pins. Always honor `prefers-reduced-motion` and full light-theme parity.
7. **Safe by construction:** Any agent-generated interactive artifact or widget executes strictly inside an opaque-origin sandboxed frame with zero access to Superspace's storage, pairing key, or external network ([SECURITY.md](../SECURITY.md)).

---

## UI Craft & Anti-Slop Standard

Every native view, modal sheet, inspector, approval surface, and control in Superspace must hold to Apple-quiet craft — zero developer-tool chrome, zero neon bloat, and full fidelity to host contracts.

### Hard Anti-Slop Bans

1. **Zero ALL-CAPS tracked field or section labels:** Never render `WORKSPACE FOLDER`, `APPROVAL MODE`, `SESSIONS`, or similar uppercase telemetry headers. Always use clean sentence case (`Folder`, `Backend`, `Mode`, `Prompt`, `Sessions`, `Artifacts`).
2. **Zero decorative shortcut keycap badges or footer shortcut legends:** Never place `[⌘N]`, `[⌘P]`, or `[⌘K]` keycaps next to sheet titles, and never append footer shortcut legends (`Tab Cycle ↵ Start ⎋ Cancel`). Shortcuts live in menus and muscle memory, not visual clutter.
3. **Keep container & focus borders neutral (no colored perimeter outlines):** Panels, bounded viewports (such as Terminal PTY), cards, pills, and focus rings use subtle monochrome hairlines or borderless elevation rather than colored accent strokes. Let color carry semantic meaning inside content (status dots, diff `+`/`-` washes, syntax tokens, soft tinted fills for destructive or `Super` states) rather than tracing box perimeters.
   - **Primary CTA:** crisp white fill with obsidian ink in Dark Obsidian mode; crisp obsidian fill with white ink in Nordic Daylight mode (`borderWidth: 0`).
   - **Focus states:** subtle neutral hairline or live cursor/caret presence — never a bright colored outline around a whole panel or input.
4. **Zero stroked borders around every inactive button or chip:** Use soft, borderless Apple segmented tracks where inactive segments carry zero fill and zero border, and only the single selected segment lifts cleanly. Reserve subtle hairlines strictly for recessed input wells, elevated modal rims, and bounded foreign viewports.
5. **Strict semantic discipline for warm amber/apricot:** Reserve warm amber/apricot **strictly** for needs-you beacons (pending approvals, questions, plans), `Super` mode, and active pins. Never use amber as decorative highlight chrome.

### Domain Contract Completeness

Native views must honor the canonical contracts in [`shared/types.ts`](../../shared/types.ts) and `server/` rather than hardcoding partial subsets:

- **Permission mode ladder (`PRIMARY_PERMISSION_MODES`):** `Super / Auto / Ask / Plan` (`super`, `auto`, `default`, `plan`).
- **Plan approval modes (`PLAN_APPROVAL_MODES`):** `Ask / Accept edits / Auto` (`default`, `acceptEdits`, `auto` — never `Plan`, never `Super`).
- **Complete approval context (`PendingRequest`):** Render all relevant safety and provenance context supplied by the host: `description`, `blockedPath`, `cwd` / Folder, `decisionReason`, `mcpServer` provenance, `networkContext`, readable command preview, `defaultToNo` (suppress single-key approve and default focus to Decline), `suppressAlwaysAllowRule`, `ended`, and `revision`.

### Shared Component Layer

Use [`apps/macos/Sources/SuperspaceCore/UIPrimitives.swift`](../../apps/macos/Sources/SuperspaceCore/UIPrimitives.swift) (`UIPrimitives`) as the canonical AppKit-free Metal UI component layer (`drawFieldLabel`, `drawPrimaryButton`, `drawQuietButton`, `drawTextWell`, `drawSegmentedControl`, `drawQuietChip`, `drawModalChrome`) instead of hand-rolling ad-hoc rectangles, buttons, or modal chrome in individual views.

---

*Historical note: `1-glance-light.jpg`, `2-thread.jpg`, `6-workspace-diff.jpg`, and `11-overview.jpg` in this folder are archived early calm-prototype screens kept for reference.*
