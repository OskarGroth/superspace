<div align="center">

<h1>Superspace</h1>

<p><strong>The space for superintelligence.</strong></p>

<p>
  Operating systems were built for apps and windows. Superspace is an open-source, Metal-rendered spatial workspace
  for the post-OS era, where <strong>Claude Code</strong>, <strong>Codex</strong>, and <strong>Antigravity</strong>
  plan, build, preview, and verify work together alongside <strong>Ari</strong>, your customizable companion.<br />
  Summon it over any Mac app or reach it from the native iOS app and Solid 2 web companion over private Tailscale.
  Zero cloud relays. Zero telemetry.
</p>

<p>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-18181b?style=flat-square" /></a>
  <a href="SECURITY.md"><img alt="Zero Telemetry" src="https://img.shields.io/badge/telemetry-zero-18181b?style=flat-square" /></a>
  <img alt="Metal 120Hz" src="https://img.shields.io/badge/ui-Metal%20120Hz-18181b?style=flat-square" />
  <img alt="macOS + iOS + Tailscale" src="https://img.shields.io/badge/platform-macOS%20%2B%20iOS%20%2B%20Tailscale-18181b?style=flat-square" />
</p>

<p>
  <a href="https://superspace.sh">Website</a> ·
  <a href="https://superspace.sh/changelog/">Changelog</a> ·
  <a href="#quickstart">Quickstart</a> ·
  <a href="docs/PRODUCT.md">Vision &amp; Non-Goals</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture</a> ·
  <a href="apps/macos/ARCHITECTURE.md">Metal Engine</a> ·
  <a href="SECURITY.md">Security</a>
</p>

<br />

<img src="docs/assets/hero-desktop.png" alt="Superspace macOS workspace with multi-agent Constellation, living Aurora backdrop, and Ari Companion Orb" width="960" />

</div>

---

## Why Superspace?

Desktop toolkits and Electron wrappers were built for static forms and boxed windows, not AI-authored interfaces or multi-agent work. Superspace draws its workspace directly on Metal at 120Hz (dropping to 0Hz when idle) so everything stays fluid:

- **A spatial layer over macOS:** Summon Superspace above any Mac app with `⌥Space` or a 5-finger trackpad pinch, then fold it back into a floating Companion Orb. Full Dark Obsidian and Light Opal parity with living GPU backdrops.
- **Meet Ari, your Companion Orb:** Superspace's default customizable companion. Ari animates its sculpted glass finish with live agent state, runs full-duplex local Apple Silicon voice with wake-word standby and dictation captions, and surfaces concise Decision Cards when your call matters.
- **Live SwiftUI `#Preview`, Simulator & generative surfaces:** Run agent-authored SwiftUI views or local project `#Preview` macros inside a sandbox, embed a live iOS Simulator, materialize interactive web artifacts with 1-click Undo, or pull live Mac windows beside your thread.
- **Multi-model orchestration:** Run **Claude Code**, **OpenAI Codex**, and **Google Antigravity** side by side in isolated git worktrees. Agents spawn parallel workers, coordinate through durable mail, and run blind cross-model audits visualized in **Constellation** with step-by-step **Replay**, while **Flow** shifts cleanly across **Discuss ⇄ Decide ⇄ Observe**.
- **Strictly local & private:** Detached per-session runners survive restarts on your Mac, voice transcription and speech run locally on Apple Silicon, and 60-second QR pairing connects your iPhone over private Tailscale Serve.

<br />

<table>
  <tr>
    <td width="50%">
      <img src="docs/assets/hero-ari.png" alt="Ari Companion Orb above a floating Decision Card in Voice Mode" />
      <p align="center"><sub><strong>Ari Companion Orb &amp; Voice</strong>: full-duplex local voice and floating Decision Cards.</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/hero-swiftui.png" alt="Live compiled SwiftUI #Preview inside Superspace" />
      <p align="center"><sub><strong>Live SwiftUI #Preview &amp; Simulator</strong>: sandboxed Retina previews embedded right in the workspace.</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="docs/assets/hero-approval.png" alt="Flow Focus mode presenting a single agent decision" />
      <p align="center"><sub><strong>Flow &amp; Explicit Decisions</strong>: single-focus decisions with manual approvals by default.</sub></p>
    </td>
    <td width="50%">
      <img src="docs/assets/hero-daylight.png" alt="Superspace Light Opal mode with Constellation Replay" />
      <p align="center"><sub><strong>Dark Obsidian &amp; Light Opal</strong>: live theme transitions and step-by-step Constellation replay.</sub></p>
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

### 2. Run on your own Mac (Native App, Web, & iPhone over Tailscale)

```bash
# Local dev host (binds 127.0.0.1:4317)
npm run dev

# Optional: Install background LaunchAgent (detached runners survive restarts)
node tools/service.ts install

# Optional: Expose to your own devices over private Tailscale Serve
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg --https=443 http://127.0.0.1:4318

# Build & sign macOS app (apps/macos/dist/Superspace.app)
./apps/macos/bundle-app.sh
open apps/macos/dist/Superspace.app
```

To pair your iPhone or another browser, open **Settings (`⌘,`) → Safety & Host → Pair a device → Show QR & code** and scan with your iPhone Camera.

---

## Trust & Security

| Guarantee | How Superspace Enforces It |
| --- | --- |
| **Bring Your Own Subscription** | Drives unmodified `claude`, `codex app-server --stdio`, and `agy acp --stdio --sandbox` on your own logins. Scrubs API-key env vars from child runners; never reads or pools credentials. |
| **Private Network Only** | Binds `127.0.0.1` + owner-only Tailscale Serve with device identity, 256-bit pairing keys, and exact `Origin` checks on every write. Never binds `0.0.0.0`, never uses Funnel or cloud relays. |
| **Zero Telemetry** | No analytics SDKs and no phone-home requests. Push and OS notifications carry zero session content. |
| **Explicit Approvals & Sandboxes** | Approvals stay manual by default. SwiftUI previews run inside deny-by-default macOS Seatbelt sandboxes; interactive web visuals run inside isolated opaque-origin sandbox frames with zero network or storage access. |
| **Never Interferes With Other Apps** | Never writes to the Claude Mac app's settings or live sessions; optional conversation import creates an explicit forked copy. |

Read the full threat model in [`SECURITY.md`](SECURITY.md) and [`docs/SECURITY.md`](docs/SECURITY.md).

---

## Architecture

```text
  macOS & iOS Metal Apps (ZeroKit 120Hz, 0Hz idle)  /  Web Companion (Solid 2)
    · Shared AppKit/SwiftUI-free SuperspaceCore       · 127.0.0.1:4317 / Tailscale Serve
    · Spatial overlay, Ari Orb & full-duplex voice    · Zero-content Web Push
    · Sandboxed SwiftUI #Preview & Simulator (macOS)  · 60s single-use QR pairing
    · Native iOS triage, VoiceOver & Face ID (iOS)    · Opaque-origin sandboxed visuals
                      └───────────────┬───────────────┘
                                      ▼
       Superspace Host (Node + SQLite + SSE + Local Whisper & MLX Voice)
              · Durable agent mail, parallel cohorts, Work/Goals, Routines,
                inline @mentions, git checkpoints, quota & Seatbelt proxy
         ┌────────────────────────────┼────────────────────────────┐
         ▼                            ▼                            ▼
   Claude Runner                Codex Runner               Antigravity Runner
  (Official SDK,               (codex app-server           (agy acp --stdio
   multi-profile)               --stdio + Seatbelt)         --sandbox)
```

---

## Documentation & License

- [Product Vision, Principles & Non-Goals](docs/PRODUCT.md) — What Superspace is, surface parity, core challenges, and explicit boundaries
- [Architecture](docs/ARCHITECTURE.md) — Host, detached runners, SQLite state, `server/` subsystems, native apps, and Solid 2 web companion
- [Metal Engine Internals](apps/macos/ARCHITECTURE.md) — `ZeroKitCore.Compositor`, `SuperspaceCore`, macOS/iOS shells, and sandboxed helpers
- [Security & Threat Model](docs/SECURITY.md) — Private network, sandboxes, and trust boundaries
- [Design Philosophy](docs/design/README.md) — Open-canvas Dark Obsidian & Light Opal craft
- [Development & Testing](docs/TESTING.md) — Running checks, synthetic demo, and verification across Node, Web, macOS, and iOS
- [Reference Projects](docs/REFERENCES.md) — Ideas adapted from OpenClaw, bb, T3 Code, and ZeroKit
- [Contributing](CONTRIBUTING.md)

Licensed under the [MIT License](LICENSE). Built by [Oskar Groth](https://github.com/OskarGroth).
