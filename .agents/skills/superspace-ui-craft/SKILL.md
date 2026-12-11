---
name: superspace-ui-craft
description: Enforce Superspace's Quiet Obsidian Sci-Fi UI Craft & Anti-Slop Standard whenever designing, authoring, or reviewing any native UI, Metal view, modal sheet, control, or design token.
---

# Superspace UI Craft & Anti-Slop Standard

Use this checklist before writing, editing, or signing off on any Superspace native view, Metal primitive, modal sheet, approval card, control, or design token. Canonical visual direction lives in `docs/design/README.md`, and canonical domain contracts live in `shared/types.ts` and `server/`.

## 1. 4-Tier Surface & Border Rule

Verify every element sits in the right tier and earns its border:

- **Open flow surfaces (zero borders, zero full-height dividers):** Sidebar, Chat, Changes/Diffs, and Native Surfaces/Docs float directly on the living backdrop separated by whitespace and optical `ContentBlurLayer` blur. Active sidebar rows use a borderless soft frosted fill.
- **Tactile interactive anchors (subtle neutral rim only where warranted):** Sky Capsule composer, Approval/Decision cards (neutral glass rim; warm amber beacon dot for needs-you), and recessed text input wells.
- **Bounded foreign viewports (crisp 1px inner viewport frame only):** Terminal PTY, Live Web Preview (`IOSurface`), and sandboxed Widgets.
- **Floating Liquid Glass modals (elevated plane):** 4-pass Dual-Kawase glass (`radius: 18`), soft continuous elevation shadow, `pal.glassBorder` hairline, and whisper top specular sheen.

### Unified Two-Regime Blur Rule

- **Open canvas (Split Mode):** Use one blur language everywhere — pure neutral `0%`-fill `ContentBlurLayer` (`mode == 5`) behind drawn content — and never draw dark `Sky Smoke` halos around the composer or overlays in Split Mode.
- **Fullscreen Sky over foreign content:** Fade in adaptive luminance-clamping `Sky Smoke` (`mode == 4`) smoothly *only* as `expansionSpring` morphs into Fullscreen Sky (`expansion > 0.05`) so floating white controls stay legible over arbitrary `#FFFFFF` web pages or bright artifacts.

## 2. Five Hard Anti-Slop Bans

Reject any change that violates any of these bans:

1. **No ALL-CAPS tracked labels:** Never write `WORKSPACE FOLDER`, `APPROVAL MODE`, `SESSIONS`, etc. Use clean sentence case (`Folder`, `Backend`, `Mode`, `Prompt`, `Sessions`, `Artifacts`).
2. **No decorative shortcut keycap badges or footer shortcut legends:** Never draw `[⌘N]`, `[⌘P]`, or `[⌘K]` badges beside titles, and never draw footer legends (`Tab Cycle ↵ Start ⎋ Cancel`).
3. **Keep container & focus borders neutral (no colored perimeter outlines):** Panels, bounded viewports (like Terminal PTY), cards, pills, and focus states use subtle monochrome hairlines or borderless elevation rather than colored accent strokes. Primary CTAs are crisp white with obsidian ink in Dark Obsidian mode and crisp obsidian with white ink in Nordic Daylight mode (`borderWidth: 0`). Reserve color for meaningful interior signals (status dots, diff `+`/`-` washes, syntax tokens, soft tinted fills for destructive or `Super` states) rather than tracing box perimeters.
4. **No stroked borders around every inactive button or chip:** Use soft borderless Apple segmented tracks where inactive segments have zero fill and zero border, and only the active segment lifts cleanly. Keep quiet buttons and chips borderless (`borderWidth: 0`).
5. **Amber is strictly semantic:** Warm amber/apricot is reserved **only** for needs-you beacons, `Super` mode, and active pins.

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
- **Approval cards (`PendingRequest`):** Surface complete host-provided context — `description`, `blockedPath`, `cwd` / Folder, `decisionReason`, `mcpServer`, `networkContext`, readable command preview — and enforce safety flags: `defaultToNo`, `suppressAlwaysAllowRule`, `ended`, and `revision`.

## 6. Mandatory Visual Verification Before Shipping

Before declaring any UI change complete:

1. Verify `swift build --package-path apps/macos` succeeds with 0 errors and 0 warnings, and confirm zero `import AppKit` inside `SuperspaceCore`.
2. Capture and visually inspect **both** **Dark Obsidian** and **Nordic Daylight** screenshots of every affected surface, modal, and interactive state.
3. Audit the captures line-by-line against the 5 anti-slop bans: check typography alignment, contrast, truncation, zero stray strokes/keycaps/ALL-CAPS labels, and clean negative space.
