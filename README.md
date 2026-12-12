<div align="center">

<h1>Superspace</h1>

<p><strong>The space for superintelligence.</strong></p>

<p>
  An open-source, local-first workspace for <strong>Claude Code</strong>, <strong>Codex</strong>, and <strong>Antigravity</strong>.<br />
  Agents orchestrate, delegate, and blind-audit each other on your Mac — rendered natively at <strong>120Hz in Swift + Metal</strong>,<br />
  and reachable from your iPhone over Tailscale. Zero cloud relays. Zero telemetry.
</p>

<p>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-18181b?style=flat-square" /></a>
  <a href="SECURITY.md"><img alt="Zero Telemetry" src="https://img.shields.io/badge/telemetry-zero-18181b?style=flat-square" /></a>
  <img alt="Swift + Metal 120Hz" src="https://img.shields.io/badge/native-Swift%20%2B%20Metal%20120Hz-18181b?style=flat-square" />
  <img alt="Solid 2 + Node" src="https://img.shields.io/badge/host-Node%20%2B%20Solid%202-18181b?style=flat-square" />
  <img alt="macOS + Tailscale" src="https://img.shields.io/badge/platform-macOS%20%2B%20Tailscale-18181b?style=flat-square" />
</p>

<p>
  <a href="https://superspace.sh">Website</a> ·
  <a href="#quickstart">Quickstart</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="docs/design/README.md">Design Philosophy</a>
</p>

<br />

<img src="docs/assets/hero-desktop.png" alt="Superspace native macOS app — 120Hz Metal workspace with live Constellation multi-agent orb topology, rich Markdown, and Liquid Glass Sky Capsule" width="960" />

</div>

---

## Why Superspace?

Most AI coding tools either route your repos through a **cloud relay** or force you to **babysit 100 chat tabs**. Superspace is built for what comes after:

- **Post-AI orchestration & Constellation:** Run **Claude Code**, **OpenAI Codex**, and **Google Antigravity** side by side in isolated git worktrees. Agents spawn parallel cohorts, exchange host-owned mail, and trigger blind read-only cross-model audits under explicit Goal budgets — visualized live in **Constellation** with 3D Glassen Orbs and a step-by-step **Replay scrubber**.
- **Native 120Hz Swift + Metal macOS flagship (`Superspace.app`):** Custom Metal compositor with **0Hz idle suspension**, Apple Liquid Glass **Sky Capsule**, Dark Obsidian + Nordic Daylight parity, and full macOS Accessibility. Summon Superspace over any app as a full-bleed **OS Space** via `⌥Space` or a **5-finger trackpad Exposé pinch** with live WindowServer background blur and a collapsible **Ambient Floating Orb**.
- **Living generative artifacts & real app windows:** Materialize interactive HTML/SVG/JS surfaces beside chat via a zero-copy Chromium `IOSurface` bridge — with automatic Quiet Obsidian styling (`system`) or full custom canvases (`custom`), incremental zero-flash patching, live theme sync, 1-click snapshot **Undo**, and live macOS window streaming (`ScreenCaptureKit`).
- **100% local voice & private Tailscale mobile:** Apple Silicon **Metal Whisper** real-time dictation, wake-word standby, and native **Swift MLX TTS** spoken turn briefs — plus 60-second single-use **QR pairing** to your iPhone over private **Tailscale Serve**. Zero cloud relays, zero API billing, zero telemetry.

<br />

<table>
  <tr>
    <td width="50%">
      <img src="docs/assets/hero-approval.png" alt="Explicit Apple Liquid Glass approval card over live syntax-highlighted git diff" />
      <p align="center"><sub><strong>Explicit Liquid Glass Approvals + Diffs</strong> — high-risk commands lead with Deny; approvals stay manual by default.</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/hero-daylight.png" alt="Superspace Nordic Daylight theme with Constellation Replay scrubber" />
      <p align="center"><sub><strong>Nordic Daylight + Constellation Replay</strong> — full light-theme parity and step-by-step handoff replay.</sub></p>
    </td>
  </tr>
</table>

---

## Quickstart

**Prerequisites:** Apple Silicon macOS 14+ · Node.js `>= 23.6` · Xcode Command Line Tools (for native `Superspace.app`) · at least one local agent CLI (`claude`, `codex`, or `agy`) signed in on your own subscription.

### 1. Try in 10 seconds with synthetic data (touches zero real sessions)

```bash
git clone https://github.com/OskarGroth/superspace.git && cd superspace
npm install
npm run demo
```

### 2. Run on your own Mac (Native Metal App, Web, & iPhone over Tailscale)

```bash
# Local dev host (binds 127.0.0.1:4317)
npm run dev

# Optional: Install background LaunchAgent (detached runners survive restarts)
node tools/service.ts install

# Optional: Expose to your own devices over private Tailscale Serve
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg --https=443 http://127.0.0.1:4318

# Build & sign native 120Hz Swift + Metal macOS app (apps/macos/dist/Superspace.app)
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
  Native Mac App (Swift + Metal 120Hz)   /   Web & iPhone (Solid 2, QR Paired)
    · OS Space + 5-Finger Exposé                · 127.0.0.1:4317 / Tailscale Serve
    · Zero-copy Chromium IOSurface              · Zero-content Web Push
    · ScreenCaptureKit Live Windows             · Full touch + voice dictation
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

- **Constellation & Cross-Model Orchestration:** Live 3D Glassen Orb topology, `agent_mail` handoff replay scrubber, lineage sidebar, clickable inline child worker rows, Goal contracts with Pause/Resume/Stop, and `⌘K` Blind Second Opinion / Cross-Model Handoff.
- **Native 120Hz Metal Craft:** Open-canvas Gestalt flat-tonal surfaces, Apple Liquid Glass Sky Capsule, 0Hz idle suspension, rich Markdown tables/code/blockquotes, full-color Apple Emoji, cross-viewport selection with soft-wrap copy fidelity, and native VoiceOver / NSAccessibility support.
- **OS Space & Multitouch:** Summon Superspace as a live-blurred spatial layer over any macOS app (`⌥Space` or 5-finger trackpad pinch/spread), collapsing smoothly to a click-through Ambient Floating Orb.
- **Living Generative Surfaces:** Zero-copy Chromium `IOSurface` rendering with `system` (automatic Quiet Obsidian Design Kit) and `custom` modes, surgical `patch_artifact` updates with hold-last-frame zero-flash swaps, live Dark/Light theme sync, and 1-click snapshot-backed Undo.
- **Git Worktrees, Diffs & Native PTY:** Isolated per-thread worktrees, syntax-highlighted Changes view, native PTY terminal slot, and live `ScreenCaptureKit` macOS app window capture.
- **100% Local Voice & Mobile:** Apple Silicon Metal Whisper dictation, wake-word standby, local Swift MLX TTS spoken turn briefs, zero-content Web Push (pure Node VAPID + `aes128gcm`), and single-use 60s QR pairing.

---

## Documentation & License

- [Architecture](docs/ARCHITECTURE.md) — Host, detached runners, SQLite state, Solid 2 web UI, and native macOS Metal shell
- [macOS Native Architecture](apps/macos/ARCHITECTURE.md) — Metal compositor, 0Hz idle loop, Chromium IOSurface bridge, and AppKit-free `SuperspaceCore`
- [Security & Threat Model](docs/SECURITY.md) — Private network, sandboxes, and trust boundaries
- [Design Philosophy](docs/design/README.md) — Quiet obsidian sci-fi open-canvas craft
- [Development & Testing](docs/TESTING.md) — Running checks, synthetic demo, and verification
- [Reference Projects](docs/REFERENCES.md) — Ideas adapted from OpenClaw, bb, and T3 Code
- [Contributing](CONTRIBUTING.md)

Licensed under the [MIT License](LICENSE). Built by [Oskar Groth](https://github.com/OskarGroth).
