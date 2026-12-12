<div align="center">

<h1>Superspace</h1>

<p><strong>The post-OS workspace for superintelligence.</strong></p>

<p>
  An open-source, local-first spatial layer for <strong>Claude Code</strong>, <strong>Codex</strong>, and <strong>Antigravity</strong>.<br />
  Built directly on <strong>Metal at 120Hz</strong> with <strong>zero AppKit UI, zero SwiftUI, and zero Electron</strong> —<br />
  summonable over any Mac app and reachable from your iPhone over Tailscale. Zero cloud relays. Zero telemetry.
</p>

<p>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-18181b?style=flat-square" /></a>
  <a href="SECURITY.md"><img alt="Zero Telemetry" src="https://img.shields.io/badge/telemetry-zero-18181b?style=flat-square" /></a>
  <img alt="Pure Metal 120Hz" src="https://img.shields.io/badge/ui-Pure%20Metal%20120Hz-18181b?style=flat-square" />
  <img alt="Zero AppKit / SwiftUI" src="https://img.shields.io/badge/toolkit-Zero%20AppKit%20%2F%20SwiftUI-18181b?style=flat-square" />
  <img alt="macOS + Tailscale" src="https://img.shields.io/badge/platform-macOS%20%2B%20Tailscale-18181b?style=flat-square" />
</p>

<p>
  <a href="https://superspace.sh">Website</a> ·
  <a href="#quickstart">Quickstart</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture</a> ·
  <a href="apps/macos/ARCHITECTURE.md">Metal Engine</a> ·
  <a href="SECURITY.md">Security</a>
</p>

<br />

<img src="docs/assets/hero-desktop.png" alt="Superspace pure-Metal macOS spatial workspace with live multi-agent Constellation, rich Markdown, and floating composer" width="960" />

</div>

---

## Why Superspace?

Traditional desktop toolkits (AppKit, SwiftUI, Electron) were built for static forms and boxed windows — not fluid, AI-authored surfaces or multi-agent work. Superspace skips them entirely:

- **A post-OS spatial layer (zero AppKit, zero SwiftUI, zero Electron):** Every glyph, optical blur, spring curve, and surface in `Superspace.app` is rendered directly by a custom **120Hz Metal compositor** with true **0Hz idle suspension** and a thin macOS Accessibility projection. Summon Superspace above any app with `⌥Space` or a **5-finger trackpad pinch** — melting your desktop into live OS background blur — and fold it back to a single floating orb.
- **Post-AI multi-agent orchestration (Constellation):** Run **Claude Code**, **OpenAI Codex**, and **Google Antigravity** side by side in isolated git worktrees. Agents spawn parallel cohorts, exchange durable host mail, and trigger blind read-only cross-model audits under explicit Goal budgets — visualized live on **Constellation** with a step-by-step **Replay scrubber**.
- **Generative interfaces & real Mac windows on one plane:** Agents materialize interactive HTML/SVG/JS artifacts beside your thread through a zero-copy Chromium `IOSurface` bridge — with zero-flash incremental patching, live theme sync, and 1-click Undo — right alongside live `ScreenCaptureKit` captures of your real Mac apps, diffs, and native PTYs.
- **Strictly local & private:** Detached per-session runners survive restarts on your Mac, 100% local Apple Silicon **Metal Whisper** + **Swift MLX TTS** handle voice dictation and spoken briefs, and single-use 60-second **QR pairing** connects your iPhone over private **Tailscale Serve**. Zero cloud relays, zero API markups, zero telemetry.

<br />

<table>
  <tr>
    <td width="50%">
      <img src="docs/assets/hero-approval.png" alt="Explicit optical glass approval card over live syntax-highlighted git diff" />
      <p align="center"><sub><strong>Explicit Approvals + Diffs</strong> — high-risk commands lead with Deny; approvals stay manual by default.</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/hero-daylight.png" alt="Superspace light mode with Constellation Replay scrubber" />
      <p align="center"><sub><strong>Light &amp; Dark Parity + Replay</strong> — live GPU theme transitions and step-by-step handoff replay.</sub></p>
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

To pair your iPhone or another browser, open **Settings (`⌘,`) → Connection → Pair a device → Show QR & code** and scan with your iPhone Camera.

---

## Non-Negotiable Trust Guarantees

| Guarantee | How Superspace Enforces It |
| --- | --- |
| **Bring Your Own Subscription** | Drives unmodified `claude`, `codex app-server --stdio`, and `agy acp --stdio --sandbox` on your own logins. Scrubs API-key env vars from child runners; never reads or pools credentials. |
| **Private Network Only** | Binds `127.0.0.1` + owner-only Tailscale Serve (`whois` device identity + owner login + 256-bit pairing key + exact `Origin` check on every write). Never binds `0.0.0.0`, never uses Funnel or cloud relays. |
| **Zero Telemetry** | Literally zero analytics SDKs or phone-home requests. Zero-content push & OS notifications carry no session titles, prompts, or paths. |
| **Explicit Approvals & Sandboxes** | Approvals stay manual by default with render-time `revision` guards. Interactive agent visuals execute inside opaque-origin `sandbox="allow-scripts"` frames (`default-src 'none'` CSP, zero network/storage) — static visuals enforce `script-src 'none'`. |
| **Never Interferes With Other Apps** | Never writes to the Claude Mac app's settings or live sessions; optional conversation import creates an explicit forked copy. |

Read the full threat model — including what Superspace stops and what it doesn't — in [`SECURITY.md`](SECURITY.md) and [`docs/SECURITY.md`](docs/SECURITY.md).

---

## Architecture

```text
  Pure-Metal Spatial Layer (120Hz, 0 AppKit/SwiftUI)  /  Web & iPhone (Solid 2)
    · OS-level spatial plane + 5-finger pinch             · 127.0.0.1:4317 / Tailscale Serve
    · Zero-copy Chromium IOSurface artifacts              · Zero-content Web Push
    · ScreenCaptureKit live Mac app windows               · 60s single-use QR pairing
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

- **Post-OS Metal Engine:** Custom 120Hz GPU compositor (`SuperspaceCore` has literally zero `import AppKit` or `SwiftUI`), 0Hz idle suspension, custom CoreText glyph atlas with full-color Apple Emoji, cross-viewport selection with soft-wrap copy fidelity, and native VoiceOver / NSAccessibility support.
- **OS-Level Spatial Plane:** Summon Superspace above any macOS app (`⌥Space` or 5-finger trackpad pinch/spread) with live WindowServer OS blur, collapsing cleanly into a click-through floating orb.
- **Constellation & Cross-Model Orchestration:** Live GPU node graph, `agent_mail` handoff replay scrubber, lineage sidebar, clickable inline child worker rows, Goal contracts with Pause/Resume/Stop, and `⌘K` Blind Second Opinion / Cross-Model Handoff.
- **Living Generative Surfaces:** Zero-copy Chromium `IOSurface` rendering with shared `parse5` sanitization, surgical `patch_artifact` edits with zero-flash swaps, live theme sync, and 1-click snapshot-backed Undo.
- **Git Worktrees, Diffs, PTY & Live Windows:** Isolated per-thread worktrees, syntax-highlighted Changes view, native PTY terminal slot, and live `ScreenCaptureKit` macOS app window capture.
- **100% Local Voice & Mobile:** Apple Silicon Metal Whisper dictation, wake-word standby, local Swift MLX TTS spoken briefs, zero-content Web Push (pure Node VAPID + `aes128gcm`), and single-use 60s QR pairing.

---

## Documentation & License

- [Architecture](docs/ARCHITECTURE.md) — Host, detached runners, SQLite state, Solid 2 web UI, and Metal compositor
- [Metal Engine Architecture](apps/macos/ARCHITECTURE.md) — Custom 120Hz Metal compositor, 0Hz idle loop, Chromium IOSurface bridge, and AppKit-free `SuperspaceCore`
- [Security & Threat Model](docs/SECURITY.md) — Private network, sandboxes, and trust boundaries
- [Design Philosophy](docs/design/README.md) — Open-canvas Gestalt craft
- [Development & Testing](docs/TESTING.md) — Running checks, synthetic demo, and verification
- [Reference Projects](docs/REFERENCES.md) — Ideas adapted from OpenClaw, bb, and T3 Code
- [Contributing](CONTRIBUTING.md)

Licensed under the [MIT License](LICENSE). Built by [Oskar Groth](https://github.com/OskarGroth).
