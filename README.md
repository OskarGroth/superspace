<div align="center">

<h1>Superspace</h1>

<p><strong>The space for superintelligence.</strong></p>

<p>
  An open-source, local-first workspace for <strong>Claude Code</strong>, <strong>Codex</strong>, and <strong>Antigravity</strong>.<br />
  Agents orchestrate and cross-check each other on your Mac — surfacing only decisions and proof,<br />
  at your desk or on your iPhone over Tailscale. Zero cloud relays. Zero telemetry.
</p>

<p>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-18181b?style=flat-square" /></a>
  <a href="SECURITY.md"><img alt="Zero Telemetry" src="https://img.shields.io/badge/telemetry-zero-18181b?style=flat-square" /></a>
  <img alt="Solid 2 + Node" src="https://img.shields.io/badge/stack-Solid%202%20%2B%20Node-18181b?style=flat-square" />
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

<img src="docs/assets/hero-desktop.png" alt="Superspace macOS Desktop App — calm studio workspace with explicit Bash approval card" width="960" />

</div>

---

## Why Superspace?

Most AI coding tools either put your repos on a **cloud relay** or ask you to **babysit 100 agent tabs**. Superspace is built for what comes after:

- **Post-AI orchestration, not tab babysitting:** Run **Claude Code**, **OpenAI Codex**, and **Google Antigravity** side by side in isolated git worktrees. Agents delegate, message, and blind-audit each other under host-enforced budgets — surfacing only clear decisions, diffs, and proof.
- **A living workspace surface:** Built from scratch in **Solid 2** (~53k SLOC TypeScript, 18 runtime dependencies) with a dedicated macOS desktop app (`Superspace.app`), `@file` & `/slash` autocomplete, syntax-highlighted File Viewer, 100% local **Metal Whisper** voice dictation, and opaque-origin sandboxed generative artifacts.
- **Strictly yours:** One background host on your Mac with detached per-session runners that survive restarts and updates. Pair your iPhone in 2 seconds with a single-use 60-second **QR code** over private **Tailscale Serve** — zero cloud relays, zero API billing, zero telemetry.

---

## Quickstart

**Prerequisites:** macOS · Node.js `>= 23.6` · at least one local agent CLI (`claude`, `codex`, or `agy`) signed in on your own subscription.

### 1. Try in 10 seconds with synthetic data (touches zero real sessions)

```bash
git clone https://github.com/OskarGroth/superspace.git && cd superspace
npm install
npm run demo
```

### 2. Run on your own Mac (Web, macOS Desktop App, & iPhone over Tailscale)

```bash
# Local dev host (binds 127.0.0.1:4317)
npm run dev

# Optional: Install background LaunchAgent (detached runners survive restarts)
node tools/service.ts install

# Optional: Expose to your own devices over private Tailscale Serve
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg --https=443 http://127.0.0.1:4318

# Optional: Build standalone macOS desktop app (desktop/dist/Superspace.app)
npm --prefix desktop install && node desktop/node_modules/electron/install.js
npm run desktop:build
```

To pair your iPhone or another browser, open **Settings (`⌘,`) → Connection → Pair a device → Show QR & code** and scan with your iPhone Camera.

---

## Non-Negotiable Trust Guarantees

| Guarantee | How Superspace Enforces It |
| --- | --- |
| **Bring Your Own Subscription** | Drives unmodified `claude`, `codex app-server --stdio`, and `agy acp --stdio --sandbox` on your own logins. Scrubs API-key env vars from child runners; never reads or pools credentials. |
| **Private Network Only** | Binds `127.0.0.1` + owner-only Tailscale Serve (`whois` device identity + owner login + 256-bit pairing key + exact `Origin` check on every write). Never binds `0.0.0.0`, never uses Funnel or cloud relays. |
| **Zero Telemetry** | Literally zero analytics SDKs or phone-home requests. Zero-content push & OS notifications carry no session titles, prompts, or paths. |
| **Explicit Approvals & Sandboxes** | Approvals stay manual by default. Markdown is sanitized HTML; interactive agent visuals execute inside opaque-origin `sandbox="allow-scripts"` frames (`default-src 'none'` CSP, no `allow-same-origin`) with zero access to storage, network, or keys. |
| **Never Interferes With Other Apps** | Never writes to the Claude Mac app's settings or live sessions; optional conversation import creates an explicit forked copy. |

Read the full threat model — including what Superspace stops and what it doesn't — in [`SECURITY.md`](SECURITY.md) and [`docs/SECURITY.md`](docs/SECURITY.md).

---

## Architecture

```text
  macOS App (Superspace.app)  /  Web Browser  /  iPhone Safari (QR Paired)
                 │                                      │
          127.0.0.1:4317                      Tailscale Serve (Owner HTTPS)
                 └──────────────────┬───────────────────┘
                                    ▼
              Superspace Host (Node + SQLite + SSE + Metal Whisper)
         ┌──────────────────────────┼──────────────────────────┐
         ▼                          ▼                          ▼
   Claude Runner              Codex Runner              Antigravity Runner
  (Official SDK,             (codex app-server         (agy acp --stdio
  multi-profile)             --stdio + Seatbelt)        --sandbox)
```

---

## Capabilities

- **Multi-Model & Cross-Model Council:** Claude Code, Codex, and Antigravity behind one unified surface with mid-thread handoff, blind read-only second opinions, and cross-account carry-over.
- **Git Worktrees & Diff Review:** Isolated per-thread worktrees, side-by-side diffs, inline File Viewer (`#Lstart-Lend`), and embedded xterm worktree terminals.
- **Voice & Mobile:** 100% local Apple Silicon **Metal Whisper** dictation (~600ms), iPhone-tuned typography, zero-content Web Push (pure Node VAPID + `aes128gcm`), and single-use 60s QR pairing.
- **macOS Desktop App (`Superspace.app`):** Dedicated macOS window (integrated title bar, zero browser chrome), automatic local pairing with HMAC host verification, Dock badge, Menu Bar Tray, and native zero-content Notifications.

---

## Documentation & License

- [Architecture](docs/ARCHITECTURE.md) — Host, detached runners, SQLite state, and Solid 2 UI
- [Security & Threat Model](docs/SECURITY.md) — Private network, sandboxes, and trust boundaries
- [Design Philosophy](docs/design/README.md) — Quiet obsidian open-canvas craft
- [Development & Testing](docs/TESTING.md) — Running checks, synthetic demo, and verification
- [Reference Projects](docs/REFERENCES.md) — Ideas adapted from OpenClaw, bb, and T3 Code
- [Contributing](CONTRIBUTING.md)

Licensed under the [MIT License](LICENSE). Built by [Oskar Groth](https://github.com/OskarGroth).
