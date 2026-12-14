# Superspace Design Philosophy — Quiet Obsidian Sci-Fi

Canonical visual and interaction direction for Superspace.

## Aesthetic compass

Think ***Ex Machina*, *Her*, and Apple visionOS** — **not** boxed IDE panes, **not** dense KPI telemetry dashboards, **not** noisy cyberpunk neon, and **not** a static chat-log viewer:

1. **A living, AI-powered obsidian surface:** Everything rests directly on a deep obsidian dark void with subtle, calm atmosphere. Chat is the voice and command channel; the real workspace is a living surface where **focused artifacts and bespoke interactive UIs materialize on demand**, coexist side-by-side, update live as agents work, and dissolve cleanly when dismissed (with 1-click Undo).
2. **One sculptural idea at a time — never a busy dashboard:** Generous negative space and monochrome restraint (obsidian void + crisp white typography; warm amber strictly for items needing your input or active pins). Never cram KPI tiles, ALL-CAPS telemetry headers, rainbow status numbers, or persistent dev-preview toolbars onto a surface.
   - **Instant native surfaces (<100ms):** calm comparisons, decision cards, diffs, file viewers, terminals, live app previews.
   - **Bespoke generative artifacts:** chromeless sandboxed live interactive HTML/SVG/JS surfaces that can be live-patched through conversation.
3. **One cohesive OS language (with clean opt-out for standalone creations):** Synthetic UIs and agent-spawned widgets inherit Superspace's shared obsidian/light-opal design tokens, SF Pro / mono typography, whisper hairlines, and transparent canvas defaults automatically — while standalone user-built pages/mockups can opt out cleanly (`<meta name="superspace-theme" content="none">`) so custom visual work is never overridden.
4. **Open-canvas vs. bounded-viewport rule:** The stage layout **never** draws rounded pane cards, enclosing borders, or duplicate wrapper headers around content. **By default the Space starts clean with zero companion slots open** (centered calm chat on the open obsidian canvas — never a forced empty Scratchpad/Artifacts pane). Companion surfaces materialize only when an agent presents one or you open them, every slot (including the last) can be dismissed back to the open canvas, and every surface entering, leaving, or resizing animates smoothly with 120Hz Apple-tuned springs rather than snapping.

   **When something earns a border (3-tier surface hierarchy):**
   - **Open flow surfaces (100% borderless flat tonal stepping & whitespace grouping, zero full-height dividers):** Sidebar, Chat, Changes/Diffs, Settings (`⌘,`), and Native Surfaces/Docs float directly on the living backdrop separated by whitespace, pure achromatic flat tonal stepping (`borderWidth: 0` on panels, buttons, chips, code blocks, inline code pills, and unfocused input wells — zero GTK/Linux strokes or navy-blue casts), and pure neutral `ContentBlurLayer` optical blur. Column resize handles stay invisible until pointer hover or drag, and active sidebar rows use a borderless flat neutral fill.
   - **Elevated Apple Liquid Glass UI (`mode == 1`, crystalline edge lensing + directional specular catchlights):** Sky Capsule composer, Approval/Decision cards, Turn Deck, Telemetry popover, `⌘K` Command Palette, New Session (`⌘N`), and Pair Host float above the canvas with airy curved optical edge lensing, gossamer diagonal luminous-white specular catchlights (never a uniform flat grey wireframe stroke), and a soft wide ambient lift shadow underneath. All interior controls inside elevated glass cards remain 100% borderless flat tonal surfaces.
   - **Bounded foreign viewports (crisp 1px inner viewport frame only):** Terminal PTY, Live Web Preview (`IOSurface`), Live App Window (`ScreenCaptureKit`), Headless iOS Simulator (`CoreSimulator` `IOSurface`), SwiftUI `#Previews`, and sandboxed Widgets so embedded screens stay legible and anchored (with zero developer-jargon loading text flashes during brief frame swaps, and 1:1 smooth 120Hz pinch resizing without mid-gesture reflow judder).

   **Living backdrop & unified blur rules:**
   - **Transient Space summon blur — opaque once settled:** Summoning or dismissing Superspace over macOS animates smoothly with a transient backdrop blur transition, then settles **100% opaque** once up — never leave a permanent frosted/translucent window background behind the active workspace.
   - **Living backdrop:** A full-bleed procedural Metal atmosphere (**`Void` + `Obsidian` default** for pure calm & 0Hz idle silence, plus `Aurora`; `Contours` shader kept in code for artifact compatibility only and not used by default) runs behind the entire workspace across curated Dark Obsidian and **Light Opal** palettes (`Obsidian`, `Twilight`, `Midnight`, `Dawn`), keeping the canvas serene without competing with content.
   - **Open canvas (Split Mode) — content-hugging `ContentBlurLayer` (`mode == 5`):** Use one blur language everywhere: a pure neutral `0%`-fill optical blur sampling the pre-blurred backdrop (`~28pt` Dual-Kawase pyramid) that **hugs only actual drawn content blocks** (sidebar rows, chat header and visible turns, diff hunks, native surfaces/docs, Settings sections, and top-right chrome) with soft feathered falloff. Empty canvas margins and open bottom space stay 100% sharp so the living backdrop breathes around content, with zero dark `Sky Smoke` halos in Split Mode.
   - **Fullscreen Sky over foreign content — adaptive `Sky Smoke` (`mode == 4`):** Fade in adaptive luminance-clamping `Sky Smoke` smoothly *only* as `expansionSpring` morphs into Fullscreen Sky (`expansion > 0.05`) behind floating Sky overlays (Sky Capsule and turn deck) so white controls stay legible over arbitrary `#FFFFFF` web pages or bright artifacts.
5. **Signature surface elements:**
   - **Sky Capsule & Living Glass Companion Orb:** One morphing Apple Liquid Glass composer pill anchors at the bottom of the chat column in Split Mode, centers over live artifacts in Fullscreen Sky, and collapses into a **draggable floating Pearl Orb / mini bar** when OS Space is hidden (both normal and Voice Mode). Anchored on its left — and flying smoothly to the centered Empty-Stage Hero and monumental Voice Mode stage — the **Living Glass Companion Orb** (`mode == 2`) renders Pixar-inspired cabochon eyes (7 selectable eye colors, twin catchlights, blush, squash-and-stretch, double-blinks, 3D gaze & poke physics, proud/surprised/thinking emotes, 3D Eureka lightbulb) alongside analytical semantic states (**working** eyes-first/progress, **needs-you** warm amber, **listening/speaking** live audio waves).
   - **Flush Atmospheric Glass Top Ribbon:** At rest, the top edge stays completely pure with only a whisper-quiet centered `36×2pt` translucent breath line. Moving the pointer to the top edge blooms a **borderless, full-bleed feathered Dual-Kawase atmospheric glass veil** flush at `y = 0` — zero Waybar capsule outline, zero nested grey pills, zero ASCII pipes, zero fake macOS app menu. On notched MacBook Pros in OS Space it inhabits the native `32pt` notch band (`y: 0..32`, flanking the camera housing left & right with zero overlap on content below), showing only quiet contextual project/workspace name (or `← Split` in fullscreen) on the left, and calm right-aligned controls (`Changes`, `Terminal`, muted host status, `Settings`, a minimal 3-bar telemetry icon opening a compact top-right glass popover, and a tabular `EEE HH:mm` clock) on the right.
6. **Strictly one plane, zero gimmicky spectacle:** Workspace content lives on one non-overlapping plane (excluding transient modals like Command Palette `⌘K`, New Session `⌘N`, and Pair Host; Settings `⌘,` lives directly on the open canvas as a companion surface). Zero mouse-chasing spotlights, zero spinning neon borders, zero blank/blur reload flashes on chat switch, zero overlapping `position: fixed` utility drawers.
7. **Quiet restraint & tactile anchors:** Navigation floats borderlessly over the backdrop (soft frosted pill only on the active selection). Only tactile interactive anchors (Sky Capsule, approval cards, recessed inputs) carry subtle depth. Warm amber/apricot is reserved strictly for items needing your input, `Super` mode, or active pins. Always honor `prefers-reduced-motion` and full light-theme parity.
8. **Safe by construction:** Any agent-generated interactive artifact or widget executes strictly inside an opaque-origin sandboxed frame with zero access to Superspace's storage, pairing key, or external network ([SECURITY.md](../SECURITY.md)).

---

## UI Craft & Anti-Slop Standard

Every native view, modal sheet, inspector, approval surface, and control in Superspace must hold to Apple-quiet craft — zero developer-tool chrome, zero neon bloat, and full fidelity to host contracts.

### Hard Anti-Slop Bans

1. **Zero ALL-CAPS tracked field or section labels:** Never render `WORKSPACE FOLDER`, `APPROVAL MODE`, `SESSIONS`, or similar uppercase telemetry headers. Always use clean sentence case (`Folder`, `Backend`, `Mode`, `Prompt`, `Sessions`, `Artifacts`).
2. **Zero decorative shortcut keycap badges or footer shortcut legends:** Never place `[⌘N]`, `[⌘P]`, or `[⌘K]` keycaps next to sheet titles, and never append footer shortcut legends (`Tab Cycle ↵ Start ⎋ Cancel`). Shortcuts live in menus and muscle memory, not visual clutter.
3. **Keep container & focus borders neutral (no colored perimeter outlines):** Panels, bounded viewports (such as Terminal PTY), cards, pills, and focus rings use subtle monochrome hairlines or borderless elevation rather than colored accent strokes. Let color carry semantic meaning inside content (status dots, diff `+`/`-` washes, syntax tokens, soft tinted fills for destructive or `Super` states) rather than tracing box perimeters.
   - **Primary CTA:** crisp white fill with obsidian ink in Dark Obsidian mode; crisp obsidian fill with white ink in **Light Opal** mode (`borderWidth: 0`).
   - **Focus states:** subtle neutral hairline or live cursor/caret presence — never a bright colored outline around a whole panel or input.
4. **Zero stroked borders around every inactive button or chip:** Use soft, borderless Apple segmented tracks where inactive segments carry zero fill, zero border, and neutral muted text, and only the single selected segment lifts cleanly. Keep segmented labels concise and single-line (`Dark | Light`, `Void | Aurora`, `Super | Auto | Ask | Plan`) — never wrap segment text onto two lines. Reserve subtle hairlines strictly for elevated Apple Liquid Glass rims and bounded foreign viewports — keep interior input wells, buttons, chips, and code blocks 100% borderless flat tonal surfaces.
5. **Strict semantic discipline for warm amber/apricot:** Reserve warm amber/apricot **strictly** for needs-you beacons (pending approvals, questions, plans), an *active* `Super` mode selection/badge, and active pins. Never tint inactive labels or decorative chrome amber.

### Domain Contract Completeness

Native views must honor the canonical contracts in [`shared/types.ts`](../../shared/types.ts) and `server/` rather than hardcoding partial subsets:

- **Permission mode ladder (`PRIMARY_PERMISSION_MODES`):** `Super / Auto / Ask / Plan` (`super`, `auto`, `default`, `plan`).
- **Plan approval modes (`PLAN_APPROVAL_MODES`):** `Ask / Accept edits / Auto` (`default`, `acceptEdits`, `auto` — never `Plan`, never `Super`).
- **Complete approval context (`PendingRequest`):** Render all relevant safety and provenance context supplied by the host: `description`, `blockedPath`, `cwd` / Folder, `decisionReason`, `mcpServer` provenance, `networkContext`, and a readable command preview (up to 12 lines with an explicit overflow indicator).
- **Internal safety invariants (never render `revision` visibly):** Enforce `defaultToNo`, `suppressAlwaysAllowRule`, `ended`, and render-time `revision` snapshotting. Capture `revision` silently at render time and send it as `expectedRevision` so stale clicks are rejected — **never** display `revision` as visible UI text or a badge.
- **Approval button states:**
  - **Standard tool approval (`defaultToNo == false`):** Inverted monochrome primary `Allow` (`borderWidth: 0`), followed by quiet neutral `Deny`, plus optional `Session`, `Always` (omitted when `suppressAlwaysAllowRule == true`), and `Cancel` (when `canCancelTurn`).
  - **High-risk (`defaultToNo == true`):** Suppresses single-key approve and flips visual emphasis so prominent filled rose **`Deny`** leads first while **`Allow`** demotes to a quiet neutral secondary button.
  - **Plan review (`kind == "plan"`):** Primary monochrome `Ask`, followed by quiet `Accept edits`, `Auto`, and `Deny` (never `Plan`, never `Super`).
  - **Question (`kind == "question"`):** Selectable option chips plus primary monochrome `Submit` and quiet `Dismiss`.
  - **Ended (`ended == true`):** Header dot turns rose with an `Ended — can only dismiss` pill, option chips disable, and only a single quiet **`Dismiss`** button is shown.

### Shared Component Layer

Use [`apps/macos/Sources/SuperspaceCore/UIPrimitives.swift`](../../apps/macos/Sources/SuperspaceCore/UIPrimitives.swift) (`UIPrimitives`) as the canonical AppKit-free Metal UI component layer (`drawFieldLabel`, `drawPrimaryButton`, `drawQuietButton`, `drawTextWell`, `drawSegmentedControl`, `drawQuietChip`, `drawModalChrome`) instead of hand-rolling ad-hoc rectangles, buttons, or modal chrome in individual views.

---

*Historical note: `1-glance-light.jpg`, `2-thread.jpg`, `6-workspace-diff.jpg`, and `11-overview.jpg` in this folder are archived early calm-prototype screens kept for reference.*
