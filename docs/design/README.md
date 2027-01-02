# Superspace Design Philosophy

Canonical design philosophy for Superspace. For concrete Metal/Swift craft rules, `UIPrimitives` usage, and domain contracts, see [`.agents/skills/superspace-ui-craft/SKILL.md`](../../.agents/skills/superspace-ui-craft/SKILL.md).

## 1. Calm, Sculptural Post-OS Craft

Think ***Ex Machina*, *Her*, and Apple visionOS** — never boxed IDE panes, dense telemetry dashboards, noisy neon, or static chat-log viewers.

- **Negative space is a feature:** Generous breathing room and visual stillness let the one thing that matters right now stand out effortlessly.
- **Subtraction beats addition:** Every visible label, border, icon, or bar must earn its place. If removing an element makes the surface calmer without losing clarity, remove it.
- **One calm plane:** Content lives on one coherent spatial canvas with smooth 120Hz physics — never stacking cluttered drawers, duplicate controls, or fighting chrome.
- **Instant & reversible:** Native surfaces feel immediate (`<100ms`), and agent-driven edits to living artifacts stay safe with 1-click Undo.

## 2. The Fluid Interaction State Machine (`Discuss ⇄ Decide ⇄ Observe`)

Users interact with agents across three fluid states that can be entered anywhere and transitioned between in any order — never a rigid linear flow:

- **Discuss:** Focused, uncluttered conversation — text chat or full-duplex voice — without competing workspace chrome.
- **Decide:** Lightweight, direct action — a crisp decision card, approval, or spoken choice — zero surrounding chat clutter required.
- **Observe:** Flexible visibility into work in motion — an agent graph/constellation, a live interactive artifact or preview being built, or full thread output — without forcing a permanent chat column.

The workspace dynamically adapts its affordances to match the active state, surfacing the right thing concisely at the right moment and dissolving everything else.

## 3. Material & Optical Honesty

Every element belongs to one of three physical tiers:

1. **Open flow surfaces (100% borderless):** Navigation, chat, decisions, diffs, settings, and native docs float directly on the living canvas separated solely by **whitespace, proximity, and pure achromatic flat tonal stepping** (`borderWidth: 0`), backed by subtle content-hugging optical blur so empty margins stay crisp.
2. **Elevated floating controls (Apple Liquid Glass):** Only elements that physically float above the canvas — Sky Capsule, Approval/Decision cards, Command Palette, modals, and hover-bloom top chrome — carry curved optical glass lensing, directional specular catchlights, and soft ambient lift shadows. Interior controls remain borderless flat tonal surfaces.
3. **Bounded foreign viewports (crisp 1px inner frame):** Embedded external worlds — Terminal PTY, Live Web Preview, Live App Windows, Headless iOS Simulator, SwiftUI `#Previews`, and sandboxed Widgets — draw a clean 1px inner frame so foreign content stays legible and anchored.

**Summon & backdrop stillness:** Summoning or dismissing Superspace over macOS animates smoothly through a transient backdrop blur transition and settles **100% opaque** once open (never a permanent frosted window). Behind the workspace sits a serene, subtle atmosphere that suspends cleanly to 0Hz at rest.

## 4. Monochrome Restraint & Two Equal Themes

Superspace is designed in **strict monochrome first** — hierarchy comes from typography, spacing, and tonal elevation before a single drop of color enters the frame.

- **Two equal themes:** **Dark Obsidian** (Dark mode) and **Light Opal** (Light mode — never *"Nordic Daylight"*). Both share the exact same monochrome contrast grammar, inverted primary CTAs, and optical depth — neither is an afterthought.
- **Canonical chrome naming:** Call the left navigation **Sidebar** (never *"orbital rail"*).
- **Color is strictly semantic:** Warm amber/apricot is reserved exclusively for items needing human input (`needs-you`), an active `Super` mode state, or active pins. Green/rose mark clear completion or destructive/error signals. Never use decorative accent outlines, ALL-CAPS telemetry headers, eyebrow labels above headings, or shortcut keycap clutter.

## 5. Living Companion Presence

Superspace has a singular, tactile companion presence — the **Living Glass Companion Orb** — bridging spatial touch and full-duplex voice (**Ari**):

- **Alive when engaged, quiet at rest:** Expressive optical eyes, subtle physics, and voice waveforms communicate state effortlessly without noisy status bars or gamified confetti, settling cleanly to 0Hz silence when idle.
- **Continuous across contexts:** Morphs smoothly between the anchored Sky Capsule, monumental Voice Mode, and a draggable ambient floating orb/capsule when the Space is tucked away.

## 6. Cohesive Canvas vs. User Sovereignty

- **Synthetic UIs feel native:** Agent-generated helper UIs and widgets automatically inherit Superspace's Dark Obsidian / Light Opal tokens, typography, and borderless restraint.
- **Standalone user creations stay untouched:** Full HTML mockups or user-built pages can opt out cleanly (`<meta name="superspace-theme" content="none">`) so custom visual designs are never overridden.
- **Safe by construction:** Any agent-generated interactive artifact runs strictly inside an opaque-origin sandboxed frame with zero access to Superspace storage, pairing keys, or external networks ([SECURITY.md](../SECURITY.md)).

---

*Historical note: `1-glance-light.jpg`, `2-thread.jpg`, `6-workspace-diff.jpg`, and `11-overview.jpg` in this folder are archived early calm-prototype screens kept for reference.*
