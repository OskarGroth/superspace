---
name: superspace-ui-craft
description: Enforce Superspace's Design Philosophy, macro spatial taste, and native Metal/Solid UI craft standards whenever designing, authoring, or reviewing any view, modal, control, or design token.
---

# Superspace UI Craft & Taste Standard

**Read [`docs/design/README.md`](../../../docs/design/README.md) first.** Checklists catch micro-slop, but design philosophy and macro taste are what make Superspace feel unmistakable. Before writing or approving any UI:

- **Start with the interaction state (`Discuss ⇄ Decide ⇄ Observe`):** What state is the user in, and what is the *minimum* affordance that makes it effortless? Never trap a standalone posture inside a cramped drawer beside an empty void, and never bolt IDE clutter onto a calm post-AI surface.
- **Subtract before adding:** Check macro composition across the whole window — what owns the screen, where does the eye rest, are any controls duplicated, and what can be deleted?
- **Hold equal craft in both themes:** Every surface must feel intentional and high-contrast in both **Dark Obsidian** (Dark) and **Light Opal** (Light).

Canonical contracts live in `shared/types.ts` and `server/`.

## 1. 3-Tier Surface Implementation, Living Backdrop & Signature Chrome

Verify every element sits in the right tier and earns its border:

- **Open flow surfaces (100% borderless flat tonal stepping & whitespace grouping, zero full-height dividers, clean empty default stage):** By default the Space starts with **zero companion slots open** (centered calm chat on the open obsidian canvas — never a forced empty Scratchpad/Artifacts pane), and every slot (including the last) can be dismissed back to empty. Sidebar, Chat, Changes/Diffs, Settings (`⌘,`), and Native Surfaces/Docs float directly on the living backdrop separated by whitespace, pure achromatic flat tonal surfaces (`borderWidth: 0` on panels, buttons, chips, code blocks, inline code pills, and unfocused input wells — zero GTK/Linux strokes or navy-blue casts), and optical `ContentBlurLayer` blur. Every surface entering, leaving, or morphing on the space animates with 120Hz Apple-tuned springs (`Spring1D.apple`), column resize handles stay invisible until hover/drag, and active rows use a borderless flat neutral fill.
- **Elevated Apple Liquid Glass UI (`mode == 1`, crystalline edge lensing + directional specular rim):** Sky Capsule composer, Approval/Decision cards, Turn Deck, Telemetry popover, `⌘K` Command Palette, New Session (`⌘N`), and Pair Host float cleanly above the canvas with airy curved optical edge lensing, gossamer diagonal luminous-white specular catchlights (never a uniform flat grey wireframe stroke), and soft wide ambient lift shadow underneath. All interior controls inside glass cards remain 100% borderless flat tonal surfaces.
- **Bounded foreign viewports (crisp 1px inner viewport frame only):** Terminal PTY, Live Web Preview (`IOSurface`), Live App Window (`ScreenCaptureKit`), Headless iOS Simulator (`CoreSimulator` `IOSurface`), SwiftUI `#Previews`, and sandboxed Widgets. Never flash developer-jargon loading copy (e.g. `"Booting Chromium…"`) during brief frame swaps, and keep pinch-to-fullscreen transitions 120Hz smooth without mid-gesture OSR reflow judder.
- **Styled synthetic UI vs. standalone user creations:** Agent-generated synthetic UI fragments default to `appearance: "system"` (inheriting Superspace's obsidian/light-opal CSS kit), while full HTML documents (`<!doctype`/`<html>`) or explicit `appearance: "custom"` / `<meta name="superspace-theme" content="none">` opt out cleanly onto a blank canvas with optional `--ss-*` tokens so custom visual designs are never forced into host styles.
- **Adaptive surface, full-canvas postures & focus ownership:** Primary standalone postures (**Flow** Focus/Overview, **Constellation**, **Settings**) expand cleanly across the full calm stage when active rather than cramming into a right-hand drawer beside an empty chat void; the Sky Capsule / Companion Orb stays calmly anchored at the bottom to steer or speak. Never clobber the user's occupied companion slots when background agent artifacts arrive — offer a quiet non-destructive peek pill (`Peek`) instead. Keep transient Focus Flow / Decision triage separate from durable `WorkspaceSpec` Undo history, advance via stable item IDs (never list index) on `Spring1D.apple`, show `"Resolved by worker"` when a decision is withdrawn, and settle to serene **Decision Zero** (*"All clear — N agents working quietly"*) with zero celebration confetti or noisy red badge counters. Never crowd the top ribbon or duplicate a control (such as `Follow`) in both the top ribbon and an inner surface header.

### Living Backdrop & Unified Blur Rules

- **Transient Space summon blur — opaque once settled:** Summoning or dismissing Superspace over macOS uses a transient window blur transition and settles **100% opaque** once open — never leave a permanent frosted/translucent window blur behind the workspace.
- **Living backdrop:** Full-bleed procedural Metal atmosphere (**`Void` + `Obsidian` default** for pure calm & 0Hz idle silence, plus `Aurora`; `Contours` shader kept in code for artifact compatibility only, not used by default) across curated **Dark Obsidian** and **Light Opal** palettes (`Obsidian`, `Twilight`, `Midnight`, `Dawn`).
- **Open canvas (Split Mode) — content-hugging `ContentBlurLayer` (`mode == 5`):** Pure neutral `0%`-fill optical blur sampling the pre-blurred backdrop (`~28pt` Dual-Kawase pyramid) that **hugs only actual drawn content blocks** (sidebar rows, chat header and visible turns, diff hunks, native surfaces/docs, Settings content, and top-right chrome) with feathered falloff so empty margins and open bottom space stay 100% sharp. Never draw dark `Sky Smoke` halos in Split Mode.
- **Fullscreen Sky over foreign content — adaptive `Sky Smoke` (`mode == 4`):** Fade in adaptive luminance-clamping `Sky Smoke` smoothly *only* as `expansionSpring` morphs into Fullscreen Sky (`expansion > 0.05`) behind floating Sky overlays so white controls stay legible over arbitrary `#FFFFFF` web pages or bright artifacts.

### Sky Capsule, Living Glass Companion Orb & Flush Atmospheric Top Ribbon

- **Sky Capsule + Living Glass Companion Orb:** Single morphing Apple Liquid Glass composer pill (docked under chat in Split Mode, centered over live content in Fullscreen Sky, and collapsing into a **draggable floating Pearl Orb / mini bar** when OS Space is hidden — both normal and Voice Mode). Anchored at its left (and flying smoothly to the centered Empty-Stage Hero and monumental Voice Mode stage), the **Living Glass Companion Orb** (`mode == 2`) renders expressive Pixar-inspired cabochon eyes (7 selectable eye colors, twin catchlights, blush, squash-and-stretch, double-blinks, 3D gaze & poke physics, proud/surprised/thinking emotes, 3D Eureka lightbulb) alongside semantic states (**working**, **needs-you** amber, **voice** live audio waves).
- **Flush Atmospheric Glass Top Ribbon:** Pure uninterrupted canvas at rest (whisper `36×2pt` top cue); on top-edge hover a borderless feathered Dual-Kawase smoked-glass mist blooms flush from `y = 0` (inhabiting the native `32pt` MBP notch band in OS Space with zero overlap; zero Waybar capsule or nested pills). Left shows quiet active project context (or `← Split` in fullscreen, plus borderless detected dev ports when Preview is open); right holds `Changes`, `Terminal`, muted host status, `Settings`, a minimal 3-bar telemetry icon (opening a compact top-right glass popover), and a tabular `EEE HH:mm` clock.

## 2. Five Hard Anti-Slop Bans

Reject any change that violates any of these bans:

1. **No ALL-CAPS tracked labels:** Never write `WORKSPACE FOLDER`, `APPROVAL MODE`, `SESSIONS`, etc. Use clean sentence case (`Folder`, `Backend`, `Mode`, `Prompt`, `Sessions`, `Artifacts`).
2. **No decorative shortcut keycap badges or footer shortcut legends:** Never draw `[⌘N]`, `[⌘P]`, or `[⌘K]` badges beside titles, and never draw footer legends (`Tab Cycle ↵ Start ⎋ Cancel`).
3. **Keep container & focus borders neutral (no colored perimeter outlines):** Panels, bounded viewports (like Terminal PTY), cards, pills, and focus states use subtle monochrome hairlines or borderless elevation rather than colored accent strokes. Primary CTAs are crisp white with obsidian ink in Dark Obsidian mode and crisp obsidian with white ink in **Light Opal** mode (`borderWidth: 0`). Reserve color for meaningful interior signals (status dots, diff `+`/`-` washes, syntax tokens, soft tinted fills for destructive or `Super` states) rather than tracing box perimeters.
4. **No stroked borders around every inactive button or chip:** Use soft borderless Apple segmented tracks where inactive segments have zero fill, zero border, and neutral muted text, and only the active segment lifts cleanly. Keep segmented labels concise and single-line (`Dark | Light`, `Void | Aurora`, `Super | Auto | Ask | Plan`) — never wrap segment labels across two lines. Keep quiet buttons and chips borderless (`borderWidth: 0`).
5. **Amber is strictly semantic:** Warm amber/apricot is reserved **only** for needs-you beacons, an *active* `Super` mode selection/badge, and active pins — never tint inactive labels or decorative chrome amber.

## 3. Structured Settings, Inspector & Adaptive Flow Surface Standard

Whenever building Settings (`⌘,`), Inspectors, or multi-control surfaces (> 5 controls):

- **2-tier navigation + instant filter:** Use a borderless left category rail (`~148pt`) beside a constrained `≤ 640pt` content column on wide slots, automatically falling back to compact horizontal category tabs when slot width `< 520pt`. Support `⌘F` instant search across setting titles, consequence descriptions, and keywords.
- **Grouped flat tonal cards (`radius: 12`, `borderWidth: 0`):** Group related rows inside quiet borderless tonal surfaces (`UIPrimitives.drawSettingsGroup`) separated internally by inset `0.5pt` hairlines (`UIPrimitives.drawSettingsRowDivider`) rather than floating bare full-width controls separated by full-bleed lines.
- **Two-column row anatomy with responsive narrow fallback (`UIPrimitives.drawSettingRow`):** Left side carries a sentence-case `12.6pt .medium` label plus an optional 1-line `11.1pt` muted consequence description; right side carries the compact control (`ToggleSwitch`, compact inline segmented control, swatch row, or quiet button). Never stack unlabeled controls under a single section header, and automatically stack the control below the label when width `< 340pt` so narrow split slots never clip.
- **Right control for the right type:** Simple boolean on/off settings MUST use a native `ToggleSwitch` (`UIPrimitives.drawToggleSwitch`) — never giant full-width 2-option segmented bars or ad-hoc text chips. Keep labels honest about scope (e.g. distinguish *"Active session mode"* from a future-session default).
- **Audience & progressive disclosure:** Never mix internal developer/engine diagnostics (`120Hz HUD`, `Stress Test`, `Chromium OSR` telemetry) into top-level consumer preferences — isolate them cleanly inside an `Advanced` category.
- **Hover, keyboard focus & 0Hz discipline:** Every interactive row, switch, chip, and rail item provides subtle pointer-hover tonal feedback, respects reduced motion, and suspends cleanly to 0Hz once springs settle (never hold 120Hz for static badges or idle counters).

## 4. Monochrome Palette, Full Light-Theme Parity & Canonical Naming

- Derive all colors through `SuperspaceZeroKitTheme.obsidianOpal` / `RenderContext.pal` (`ThemePalette`) and `mixColor(..., ..., pal.light)` so both **Dark Obsidian** (`light == 0`) and **Light Opal** (`light == 1`) remain crisp, high-contrast, and smoothly animatable (`respectsSystemAccent = false`).
- Never hardcode dark-only alpha values or white text without a matching light-mode pair.
- **Canonical naming:** Always call the left navigation **Sidebar** (never *"orbital rail"*) and the light theme **Light Opal** (never *"Nordic Daylight"*).

## 5. Shared `ZeroKitUI` & `UIPrimitives` Component Layer

Native macOS (`apps/macos/`) and iOS (`apps/ios/`) surfaces render **100% through `ZeroKitCore.Compositor` + `ZeroKitUI`** calibrated by `SuperspaceZeroKitTheme.obsidianOpal` (`apps/macos/Sources/SuperspaceCore/SuperspaceZeroKitTheme.swift`) and `SuperspaceCompositorExtension` (`SuperspaceZeroKitHooks.swift`). Both layers are strictly AppKit/SwiftUI-free (`0` `import AppKit` / `import SwiftUI` inside `SuperspaceCore`):

- **Prefer `ZeroKitUI` first** for standard native controls so they automatically inherit 120Hz spring physics, focus rings, LiftLayer optics, and accessibility:
  - `ZeroKitUI.MacOSControls` (switches, spinners, progress bars, standard controls) calibrated via `SuperspaceZeroKitTheme.obsidianOpal` (`ControlSurfaceTokens`).
  - `ZeroKitCore.TextFieldDescriptor` & `ZeroKitCore.TextFieldGroup` (including `isSecure` + `redactInInspector` for pairing keys/secrets).
  - `ZeroKitMac.ZeroKitBackdropBlurView` (`CABackdropLayer` + `tracksLuma` + `onLumaCleared` Reduce Transparency fallback) for floating macOS overlays.
- **Use `UIPrimitives` (`apps/macos/Sources/SuperspaceCore/UIPrimitives.swift`)** for Superspace-specific monochrome chrome and layout helpers built alongside `ZeroKitUI`:
  - `UIPrimitives.drawFieldLabel(...)` — sentence-case `11.5pt .medium` field/section labels.
  - `UIPrimitives.drawPrimaryButton(...)` — inverted monochrome primary CTA (`radius: 8`, `borderWidth: 0`).
  - `UIPrimitives.drawQuietButton(...)` — borderless secondary/ghost/danger/amber action (`radius: 8`, `borderWidth: 0`).
  - `UIPrimitives.drawTextWell(...)` — borderless recessed input well (`borderWidth: 0` unfocused; whisper `0.65pt` neutral hairline only when actively focused — never colored).
  - `UIPrimitives.drawSegmentedControl(...)` — borderless Apple segmented track with single lifted active pill (optional `amberIndex` strictly for `Super`).
  - `UIPrimitives.drawToggleSwitch(...)` — monochrome Apple pill switch (`36×20pt`, `borderWidth: 0`, backed by `ZeroKitUI` tokens).
  - `UIPrimitives.drawSettingsGroup(...)`, `UIPrimitives.drawSettingsRowDivider(...)`, and `UIPrimitives.drawSettingRow(...)` — borderless flat tonal cards (`radius: 12`) with responsive two-column rows and narrow-width stacked fallback.
  - `UIPrimitives.drawCategoryRailItem(...)` & `UIPrimitives.drawQuietChip(...)` — borderless rail items and compact chips (`h: 24`, `radius: 12`).
  - `UIPrimitives.drawModalChrome(...)` — dimming scrim, shadow, 6-mip Dual-Kawase Liquid Glass card, top specular line, clean `15pt .semibold` title (no keycap badge), optional subtitle, and borderless `24×24` circular `×` close button.
- Never duplicate raw modal chrome, button rects, setting rows, switches, or segmented tracks inline in view files.

## 6. Domain Contract Completeness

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

## 7. Mandatory Visual Verification Before Shipping

Before declaring any UI change complete:

1. Verify `(cd apps/macos && swift build -Xswiftc -warnings-as-errors && swift test -Xswiftc -warnings-as-errors)` passes with 0 errors and 0 warnings, confirm zero `import AppKit` / `import SwiftUI` inside `SuperspaceCore`, and confirm `apps/ios/` still builds for iOS Simulator.
2. Run `.build/debug/superspace --verify-ax`, and capture & visually inspect **both** **Dark Obsidian** and **Light Opal** screenshots (via `--agent-inspect` / `tools/superspace-inspect-mcp.py` or a live synthetic `npm run demo` run) of every affected surface, modal, narrow-width companion slot, and interactive state.
3. Audit the captures both **macro** and **micro**:
   - **Macro (Cold-Eyes):** Does the active posture own the screen cleanly with zero wasted half-screen void? Is the top ribbon quiet with zero duplicated controls? Is anything IDE creep or unnecessary chrome that should be deleted?
   - **Micro (5 Anti-Slop Bans):** Check typography alignment, contrast, zero premature ellipsis truncation, zero stray strokes/keycaps/ALL-CAPS labels, canonical naming (`Sidebar`, `Light Opal`), and clean negative space.
