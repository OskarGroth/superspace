<div align="center">

<h1>Superspace</h1>

<p><strong>The space for superintelligence.</strong></p>

<p>
  Operating systems were built for apps and windows. Superspace is an open-source, pure-Metal spatial workspace for
  the post-OS era, where <strong>Claude Code</strong>, <strong>Codex</strong>, and <strong>Antigravity</strong> plan,
  build, preview, and verify work together alongside <strong>Ari</strong>, your customizable companion.<br />
  Rendered at <strong>120Hz on Metal</strong> with <strong>zero Electron and zero standard widget trees</strong>
  (keeping one thin AppKit host strictly for macOS windowing, IME, and VoiceOver), summonable over any Mac app and
  reachable from your iPhone over private Tailscale.
</p>

<p>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-18181b?style=flat-square" /></a>
  <a href="SECURITY.md"><img alt="Zero Telemetry" src="https://img.shields.io/badge/telemetry-zero-18181b?style=flat-square" /></a>
  <img alt="Pure Metal 120Hz" src="https://img.shields.io/badge/ui-100%25%20Metal%20120Hz-18181b?style=flat-square" />
  <img alt="Zero Electron" src="https://img.shields.io/badge/runtime-Zero%20Electron-18181b?style=flat-square" />
  <img alt="macOS + Tailscale" src="https://img.shields.io/badge/platform-macOS%20%2B%20Tailscale-18181b?style=flat-square" />
</p>

<p>
  <a href="https://superspace.sh">Website</a> ·
  <a href="https://superspace.sh/changelog/">Changelog</a> ·
  <a href="#quickstart">Quickstart</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture</a> ·
  <a href="apps/macos/ARCHITECTURE.md">Metal Engine</a> ·
  <a href="SECURITY.md">Security</a>
</p>

<br />

<img src="docs/assets/hero-desktop.png" alt="Superspace pure-Metal macOS spatial workspace with multi-agent Constellation over living Obsidian Fold, rich Markdown, and Ari Companion Orb" width="960" />

</div>

---

## Why Superspace?

Desktop toolkits and Electron wrappers were built for static forms and boxed windows, not AI-authored interfaces or multi-agent collaboration. Superspace renders its entire workspace directly on Metal, keeping one thin AppKit host strictly for macOS windowing, IME, and VoiceOver:

- **A pure-Metal post-OS spatial layer:** Every glyph, optical blur, living Obsidian/Opal backdrop, and spring curve in `Superspace.app` renders directly on a custom **120Hz Metal compositor** with lockstep live resize, multi-display `NSTextInputClient` IME, lazy VoiceOver accessibility, and true **0Hz idle suspension**. Summon Superspace over any Mac app with `⌥Space` or a **5-finger trackpad pinch**, then fold it back into a floating Companion Orb.
- **Meet Ari, your customizable Companion Orb:** Ari is Superspace's default AI companion: a 3D refracting glass sphere that automatically adapts to your live Dark Obsidian or Light Opal backdrop, expresses real-time agent state, runs full-duplex local Apple Silicon voice with wake-word standby and dictation captions, and surfaces concise Decision Cards when your call matters.
- **Live SwiftUI `#Preview`, Simulator & generative surfaces:** Compile agent-authored SwiftUI views or local project `#Preview` macros inside a deny-by-default Seatbelt sandbox, stream zero-copy Retina frames over Mach `IOSurface` (zero Screen Recording prompts), embed a live iOS Simulator, materialize interactive HTML/SVG/JS artifacts with 1-click Undo, or pull live Mac windows via `ScreenCaptureKit` beside your thread.
- **Post-AI multi-agent orchestration (Constellation & Flow):** Run **Claude Code**, **OpenAI Codex**, and **Google Antigravity** side by side in isolated git worktrees. Agents spawn parallel cohorts, exchange durable host mail, and run blind read-only cross-model audits visualized live in **Constellation** with step-by-step **Replay**, while **Adaptive Flow** shifts fluidly across **Discuss ⇄ Decide ⇄ Observe**.
- **Strictly local & private:** Detached per-session runners survive restarts on your Mac, local Apple Silicon **Metal Whisper** and **Swift MLX TTS** handle all voice processing on device, and single-use 60-second **QR pairing** connects your iPhone over private **Tailscale Serve**. Zero cloud relays, zero API markups, zero telemetry.

<br />

<table>
  <tr>
    <td width="50%">
      <img src="docs/assets/hero-ari.png" alt="Ari Companion Orb refracting Opal Horizon above a floating Decision Card in Voice Mode" />
      <p align="center"><sub><strong>Ari Companion Orb &amp; Voice Mode</strong>: full-duplex local voice, live backdrop refraction, and floating Decision Cards.</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/hero-swiftui.png" alt="Live compiled SwiftUI #Preview inside Seatbelt sandbox streamed over Mach IOSurface" />
      <p align="center"><sub><strong>Live SwiftUI #Preview &amp; Simulator</strong>: Seatbelt-sandboxed Retina previews streamed zero-copy into Metal.</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="docs/assets/hero-approval.png" alt="Adaptive Flow Focus mode presenting a single agent decision over living Obsidian Fold" />
      <p align="center"><sub><strong>Adaptive Flow &amp; Explicit Decisions</strong>: single-focus decision cards with manual approvals by default.</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/hero-daylight.png" alt="Superspace Light Opal mode with Opal Horizon backdrop and Constellation Replay scrubber" />
      <p align="center"><sub><strong>Dark Obsidian &amp; Light Opal Parity</strong>: live GPU theme transitions and step-by-step Constellation replay.</sub></p>
    </td>
  </tr>
</table>

---

## Quickstart

**Prerequisites:** Apple Silicon macOS 14+ · Node.js `>= 23.6` · Xcode Command Line Tools (for `Superspace.app`) · at least one local agent CLI (`claude`, `codex`, or `agy`) signed in on your own subscription.

### 1. Try in 10 seconds with synthetic data (touches zero real sessions)

```bash
git clone https://github.com/OskarGroth/superspace.git && cd superspace
npm install
npm run demo
```

### 2. Run on your own Mac (Pure-Metal App, Web, & iPhone over Tailscale)

```bash
# Local dev host (binds 127.0.0.1:4317)
npm run dev

# Optional: Install background LaunchAgent (detached runners survive restarts)
node tools/service.ts install

# Optional: Expose to your own devices over private Tailscale Serve
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg --https=443 http://127.0.0.1:4318

# Build & sign pure-Metal 120Hz macOS app (apps/macos/dist/Superspace.app)
./apps/macos/bundle-app.sh
open apps/macos/dist/Superspace.app
```

To pair your iPhone or another browser, open **Settings (`⌘,`) → Safety & Host → Pair a device → Show QR & code** and scan with your iPhone Camera.

---

## Non-Negotiable Trust Guarantees

| Guarantee | How Superspace Enforces It |
| --- | --- |
| **Bring Your Own Subscription** | Drives unmodified `claude`, `codex app-server --stdio`, and `agy acp --stdio --sandbox` on your own logins. Scrubs API-key env vars from child runners; never reads or pools credentials. |
| **Private Network Only** | Binds `127.0.0.1` + owner-only Tailscale Serve (`whois` device identity + owner login + 256-bit pairing key + exact `Origin` check on every write). Never binds `0.0.0.0`, never uses Funnel or cloud relays. |
| **Zero Telemetry** | Zero analytics SDKs and zero phone-home requests. Zero-content push and OS notifications carry no session titles, prompts, or paths. |
| **Explicit Approvals & Sandboxes** | Approvals stay manual by default with render-time `revision` guards. SwiftUI previews run inside deny-by-default macOS Seatbelt sandboxes; interactive web visuals execute in opaque-origin `sandbox="allow-scripts"` frames (`default-src 'none'` CSP, zero network/storage). |
| **Never Interferes With Other Apps** | Never writes to the Claude Mac app's settings or live sessions; optional conversation import creates an explicit forked copy. |

Read the full threat model, including every security boundary and its real limits, in [`SECURITY.md`](SECURITY.md) and [`docs/SECURITY.md`](docs/SECURITY.md).

---

## Architecture

```text
  100% Metal Spatial Layer (120Hz, thin OS IME/AX host)  /  Web & iPhone (Solid 2)
    · OS-level spatial plane + 5-finger pinch             · 127.0.0.1:4317 / Tailscale Serve
    · Ari Companion Orb + living Obsidian/Opal shaders    · Zero-content Web Push
    · Seatbelt SwiftUI #Preview & iOS Simulator IOSurface · 60s single-use QR pairing
    · Zero-copy Chromium IOSurface & ScreenCaptureKit
                      └───────────────┬───────────────┘
                                      ▼
       Superspace Host (Node + SQLite + SSE + Metal Whisper + Swift MLX TTS)
              · Durable agent_mail, sealed cohorts, Goal contracts, Constellation log
         ┌────────────────────────────┼────────────────────────────┐
         ▼                            ▼                            ▼
   Claude Runner                Codex Runner               Antigravity Runner
  (Official SDK,               (codex app-server           (agy acp --stdio
   multi-profile)               --stdio + Seatbelt)         --sandbox)
```

---

## Capabilities

- **Post-OS Metal Engine:** Custom 120Hz GPU compositor (`SuperspaceCore` has zero `import AppKit` or `SwiftUI`, paired with a single thin macOS host surface for windowing, multi-display `NSTextInputClient` IME, and lazy VoiceOver / `NSAccessibility`), lockstep `presentsWithTransaction` live resize, 0Hz idle suspension, CoreText glyph atlas with full-color Apple Emoji, and cross-viewport selection.
- **Ari & Living Backdrops:** Default customizable **Ari** Companion Orb with real-time expressions, fluid SDF cognitive projections, and live Snell refraction over **Void**, **Obsidian Fold**, **Caustic Veil**, **Opal Horizon**, and **Aurora** in Dark Obsidian and Light Opal.
- **Live SwiftUI `#Preview`, iOS Simulator & Generative Surfaces:** Seatbelt-sandboxed native SwiftUI previews and embedded iOS Simulator over zero-copy Mach `IOSurface`, alongside Chromium HTML/SVG/JS artifacts with zero-flash `patch_artifact` edits, live theme sync, and 1-click Undo.
- **Constellation & Adaptive Flow:** Live GPU multi-agent graph, `agent_mail` handoff replay scrubber, lineage sidebar, clickable inline child worker rows, Goal contracts with Pause/Resume/Stop, `⌘K` Blind Second Opinion, and single-focus Decision Cards.
- **Git Worktrees, Diffs, PTY & Live Windows:** Isolated per-thread worktrees, syntax-highlighted multi-file Changes review, native OSC 133 PTY terminal with command pills, and live `ScreenCaptureKit` macOS app window capture.
- **100% Local Voice & Mobile:** Apple Silicon Metal Whisper dictation, full-duplex voice mode with wake-word standby and acoustic echo cancellation, local Swift MLX TTS spoken briefs, zero-content Web Push (pure Node VAPID + `aes128gcm`), and single-use 60s QR pairing.

---

## Documentation & License

- [Architecture](docs/ARCHITECTURE.md) — Host, detached runners, SQLite state, Solid 2 web UI, and Metal compositor
- [Metal Engine Architecture](apps/macos/ARCHITECTURE.md) — Custom 120Hz Metal compositor, 0Hz idle loop, SwiftUI & Chromium IOSurface bridges, and AppKit-free `SuperspaceCore`
- [Security & Threat Model](docs/SECURITY.md) — Private network, sandboxes, and trust boundaries
- [Design Philosophy](docs/design/README.md) — Open-canvas Dark Obsidian & Light Opal craft
- [Development & Testing](docs/TESTING.md) — Running checks, synthetic demo, and verification
- [Reference Projects](docs/REFERENCES.md) — Ideas adapted from OpenClaw, bb, and T3 Code
- [Contributing](CONTRIBUTING.md)

Licensed under the [MIT License](LICENSE). Built by [Oskar Groth](https://github.com/OskarGroth).
