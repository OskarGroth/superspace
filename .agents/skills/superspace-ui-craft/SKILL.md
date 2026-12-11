---
name: superspace-ui-craft
description: Enforce Superspace's Quiet Obsidian Sci-Fi UI Craft & Anti-Slop Standard whenever designing, authoring, or reviewing any native UI, Metal view, modal sheet, control, or design token.
---

# Superspace UI Craft & Anti-Slop Standard

Use this checklist before writing, editing, or signing off on any Superspace native view, Metal primitive, modal sheet, approval card, control, or design token. Canonical visual direction lives in `docs/design/README.md`, and canonical domain contracts live in `shared/types.ts` and `server/`.

## 1. 4-Tier Surface, Living Backdrop & Signature Chrome

Verify every element sits in the right tier and earns its border:

- **Open flow surfaces (100% borderless Gestalt flat tonal stepping, zero full-height dividers, clean empty default stage):** By default the Space starts with **zero companion slots open** (centered calm chat on the open obsidian canvas — never a forced empty Scratchpad/Artifacts pane), and every slot (including the last) can be dismissed back to empty. Sidebar, Chat, Changes/Diffs, Settings (`⌘,`), and Native Surfaces/Docs float directly on the living backdrop separated by whitespace, pure achromatic flat tonal surfaces (`borderWidth: 0` on panels, buttons, chips, code blocks, inline code pills, and unfocused input wells — zero GTK/Linux strokes or navy-blue casts), and optical `ContentBlurLayer` blur. Every surface entering, leaving, or morphing on the space animates with 120Hz Apple-tuned springs (`Spring1D.apple`), column resize handles stay invisible until hover/drag, and active rows use a borderless flat neutral fill.
- **Elevated Apple Liquid Glass UI (`mode == 1`, crystalline edge lensing + directional specular rim):** Sky Capsule composer, Approval/Decision cards, Turn Deck, Telemetry popover, `⌘K` Command Palette, New Session (`⌘N`), and Pair Host float cleanly above the canvas with airy curved optical edge lensing, gossamer diagonal luminous-white specular catchlights (never a uniform flat grey wireframe stroke), and soft wide ambient lift shadow underneath. All interior controls inside glass cards remain 100% borderless flat tonal surfaces.
- **Bounded foreign viewports (crisp 1px inner viewport frame only):** Terminal PTY, Live Web Preview (`IOSurface`), Live App Window (`ScreenCaptureKit`), and sandboxed Widgets. Never flash developer-jargon loading copy (e.g. `"Booting Chromium…"`) during brief frame swaps, and keep pinch-to-fullscreen transitions 120Hz smooth without mid-gesture OSR reflow judder.

### Living Backdrop & Unified Two-Regime Blur Rule

- **Living backdrop:** Full-bleed procedural Metal atmosphere (**`Void` + `Obsidian` default** for pure calm & 0Hz idle silence, plus `Aurora`; `Contours` shader kept in code for artifact compatibility only, not used by default) across curated Dark Obsidian and Nordic Daylight palettes (`Obsidian`, `Twilight`, `Midnight`, `Dawn`).
- **Open canvas (Split Mode) — content-hugging `ContentBlurLayer` (`mode == 5`):** Pure neutral `0%`-fill optical blur sampling the pre-blurred backdrop (`~28pt` Dual-Kawase pyramid) that **hugs only actual drawn content blocks** (sidebar rows, chat header and visible turns, diff hunks, native surfaces/docs, Settings content, and top-right chrome) with feathered falloff so empty margins and open bottom space stay 100% sharp. Never draw dark `Sky Smoke` halos in Split Mode.
- **Fullscreen Sky over foreign content — adaptive `Sky Smoke` (`mode == 4`):** Fade in adaptive luminance-clamping `Sky Smoke` smoothly *only* as `expansionSpring` morphs into Fullscreen Sky (`expansion > 0.05`) behind floating Sky overlays so white controls stay legible over arbitrary `#FFFFFF` web pages or bright artifacts.

### Sky Capsule, Volumetric Obsidian Orb & Flush Atmospheric Top Ribbon

- **Sky Capsule + Glassen Refractive Superspace Orb:** Single morphing Apple Liquid Glass composer pill (docked under chat in Split Mode, centered over live content in Fullscreen Sky; chat text fades softly over a feathered scroll edge) with airy curved edge lensing + directional luminous-white catchlight rim, inline pure-Metal text editor, borderless voice mic toggle, and borderless trailing controls (inverted monochrome `↑` send when drafting, otherwise muted backend label + Fullscreen Sky `Cards`/`Deck`/`Stack`). The `20pt` **Glassen Refractive Orb** (`mode == 2`) on the left mirrors Superspace's twin interlocking crescent icon with pure analytical 3D glass normals and chromatic RGB optical refraction: **calm** (obsidian crystal + quiet warm-pearl gleam), **working** (incandescent platinum-pearl refraction), **waiting / needs-you** (molten warm amber), and **voice recording** (warm coral-pearl with live audio-reactive ring).
- **Flush Atmospheric Glass Top Ribbon:** Pure uninterrupted canvas at rest (whisper `36×2pt` top cue); on top-edge hover a borderless feathered Dual-Kawase smoked-glass mist blooms flush from `y = 0` (inhabiting the native `32pt` MBP notch band in OS Space with zero overlap; zero Waybar capsule or nested pills). Left shows quiet active project context (or `← Split` in fullscreen, plus borderless detected dev ports when Preview is open); right holds `Changes`, `Terminal`, muted host status, `Settings`, a minimal 3-bar telemetry icon (opening a compact top-right glass popover), and a tabular `EEE HH:mm` clock.

## 2. Five Hard Anti-Slop Bans

Reject any change that violates any of these bans:

1. **No ALL-CAPS tracked labels:** Never write `WORKSPACE FOLDER`, `APPROVAL MODE`, `SESSIONS`, etc. Use clean sentence case (`Folder`, `Backend`, `Mode`, `Prompt`, `Sessions`, `Artifacts`).
2. **No decorative shortcut keycap badges or footer shortcut legends:** Never draw `[⌘N]`, `[⌘P]`, or `[⌘K]` badges beside titles, and never draw footer legends (`Tab Cycle ↵ Start ⎋ Cancel`).
3. **Keep container & focus borders neutral (no colored perimeter outlines):** Panels, bounded viewports (like Terminal PTY), cards, pills, and focus states use subtle monochrome hairlines or borderless elevation rather than colored accent strokes. Primary CTAs are crisp white with obsidian ink in Dark Obsidian mode and crisp obsidian with white ink in Nordic Daylight mode (`borderWidth: 0`). Reserve color for meaningful interior signals (status dots, diff `+`/`-` washes, syntax tokens, soft tinted fills for destructive or `Super` states) rather than tracing box perimeters.
4. **No stroked borders around every inactive button or chip:** Use soft borderless Apple segmented tracks where inactive segments have zero fill, zero border, and neutral muted text, and only the active segment lifts cleanly. Keep segmented labels concise and single-line (`Dark | Light`, `Void | Aurora`, `Super | Auto | Ask | Plan`) — never wrap segment labels across two lines. Keep quiet buttons and chips borderless (`borderWidth: 0`).
5. **Amber is strictly semantic:** Warm amber/apricot is reserved **only** for needs-you beacons, an *active* `Super` mode selection/badge, and active pins — never tint inactive labels or decorative chrome amber.

## 3. Monochrome Palette & Full Light-Theme Parity

- Derive all colors through `RenderContext.pal` (`ThemePalette`) and `mixColor(..., ..., pal.light)` so both **Dark Obsidian** (`light == 0`) and **Nordic Daylight** (`light == 1`) remain crisp, high-contrast, and smoothly animatable.
- Never hardcode dark-only alpha values or white text without a matching light-mode pair.

## 4. Shared `UIPrimitives` Component Layer

- Build native controls and modal sheets in `apps/macos/Sources/SuperspaceCore/` on top of `UIPrimitives` (`apps/macos/Sources/SuperspaceCore/UIPrimitives.swift`), which is strictly AppKit-free (`Foundation`, `CoreGraphics`, `simd` only):
  - `UIPrimitives.drawFieldLabel(...)` — sentence-case `11.5pt .medium` field/section labels.
  - `UIPrimitives.drawPrimaryButton(...)` — inverted monochrome primary CTA (`radius: 8`, `borderWidth: 0`).
  - `UIPrimitives.drawQuietButton(...)` — borderless secondary/ghost/danger/amber action (`radius: 8`, `borderWidth: 0`).
  - `UIPrimitives.drawTextWell(...)` — recessed input well with subtle neutral hairline (never blue).
  - `UIPrimitives.drawSegmentedControl(...)` — borderless Apple segmented track with single lifted active pill (optional `amberIndex` strictly for `Super`).
  - `UIPrimitives.drawQuietChip(...)` — borderless compact chip (`h: 24`, `radius: 12`).
  - `UIPrimitives.drawModalChrome(...)` — dimming scrim, shadow, 4-pass Dual-Kawase Liquid Glass card, top specular line, clean `15pt .semibold` title (no keycap badge), optional subtitle, and borderless `24×24` circular `×` close button.
- Do not duplicate raw modal chrome, button rects, or segmented tracks inline in view files.

## 5. Domain Contract Completeness

Cross-check every control and card against `shared/types.ts` and `server/`:

- **Permission modes (`PRIMARY_PERMISSION_MODES`):** `Super / Auto / Ask / Plan` (`super`, `auto`, `default`, `plan`).
- **Plan approval modes (`PLAN_APPROVAL_MODES`):** `Ask / Accept edits / Auto` (`default`, `acceptEdits`, `auto` — never `Plan`, never `Super`).
- **Approval cards (`PendingRequest`) — visible context vs. silent invariants:**
  - **Render visibly:** `description`, `blockedPath`, `cwd` / Folder, `decisionReason`, `mcpServer` provenance, `networkContext`, and a readable command preview (up to 12 lines with overflow indicator).
  - **Enforce silently (never render `revision` visibly):** Snapshot `revision` strictly at render time and pass it back as `expectedRevision` to reject stale clicks — **never** display `revision` as visible text or a badge. Also enforce `defaultToNo`, `suppressAlwaysAllowRule`, and `ended`.
- **Approval button states:**
  - **Standard (`defaultToNo == false`):** Inverted monochrome primary `Allow` (`borderWidth: 0`), followed by quiet neutral `Deny`, plus optional `Session`, `Always` (suppressed when `suppressAlwaysAllowRule == true`), and `Cancel` (when `canCancelTurn`).
  - **High-risk (`defaultToNo == true`):** Suppress single-key approve; prominent filled rose **`Deny`** leads first and **`Allow`** demotes to a quiet neutral secondary button.
  - **Plan (`kind == "plan"`):** Primary monochrome `Ask`, followed by quiet `Accept edits`, `Auto`, and `Deny`.
  - **Question (`kind == "question"`):** Selectable option chips + primary monochrome `Submit` and quiet `Dismiss`.
  - **Ended (`ended == true`):** Rose beacon dot + `Ended — can only dismiss` pill, disabled options, and a single quiet **`Dismiss`** button only.

## 6. Mandatory Visual Verification Before Shipping

Before declaring any UI change complete:

1. Verify `swift build --package-path apps/macos` succeeds with 0 errors and 0 warnings, and confirm zero `import AppKit` inside `SuperspaceCore`.
2. Capture and visually inspect **both** **Dark Obsidian** and **Nordic Daylight** screenshots of every affected surface, modal, and interactive state.
3. Audit the captures line-by-line against the 5 anti-slop bans: check typography alignment, contrast, truncation, zero stray strokes/keycaps/ALL-CAPS labels, and clean negative space.
