# Security Policy

Superspace is a local-first workspace that runs coding agents on your own machine using your own subscriptions. Security boundaries are enforced in code rather than by convention.

## Non-Negotiable Guarantees

- **Private network only:** The host binds strictly to `127.0.0.1` and exposes remote access only through Tailscale Serve (`whois` device verification + owner login check + per-install 256-bit pairing key + exact `Origin` check on every write). Never binds `0.0.0.0`, never uses cloud relays or Tailscale Funnel.
- **Bring Your Own Subscription (BYOS):** Drives official unmodified CLIs/SDKs (`claude`, `codex app-server --stdio`, `agy acp --stdio --sandbox`) on your own accounts. API-key and provider-override environment variables are scrubbed from child runners; login tokens are never read, stored, or pooled.
- **Explicit approvals by default:** Agents never run with approvals bypassed unless you explicitly opt in.
- **Sandboxed generative UI:** Markdown messages render through strict HTML sanitization (`rehype-sanitize`); interactive agent visuals and widgets execute inside opaque-origin `sandbox="allow-scripts"` frames (no `allow-same-origin`, zero network via `default-src 'none'` CSP) with zero access to Superspace storage or pairing keys.
- **Zero telemetry & zero-content push:** Zero analytics SDKs; push notifications and OS alerts never carry session titles, prompts, diffs, or file paths.
- **Hardened desktop wrapper:** The optional macOS Electron app enforces `contextIsolation: true`, `sandbox: true`, `nodeIntegration: false`, `webSecurity: true`, audio-only main-frame microphone permissions, and verifies a cryptographic HMAC host proof (`/api/pair/prove`) before auto-pairing over private IPC.

Read the full threat model — including what Superspace stops and what it doesn't — in [docs/SECURITY.md](docs/SECURITY.md).

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities. Use GitHub's private vulnerability reporting (**Security → Advisories → Report a vulnerability**) on `OskarGroth/superspace`, or contact the maintainer directly.
