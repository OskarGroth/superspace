# Security

**Summary:** Superspace assumes the host Mac and your macOS user account on it are trusted. It is reachable only from that Mac and, through Tailscale Serve, from your own devices. Every change needs a per-install key that only paired clients have. A program running as your macOS user can still act if it reads that key, so Ask (Manual) stays the default mode, and Auto, Super, and Always allow are explicit per-session choices.

## Who can reach it

- **This Mac:** The host listens on `127.0.0.1` only. It checks the `Host` of every request and the `Origin` of every change, so other web pages in a browser cannot drive it.
- **Your remote devices:** Tailscale Serve forwards HTTPS from inside your tailnet to a dedicated loopback listener (`127.0.0.1:4318` for macOS Tailscale.app's sandboxed System Extension, or an owner-only Unix socket `~/.superspace/serve.sock` on standalone `tailscaled`). The host lets a request in only if `tailscale whois` names one of the owner's own untagged devices (not the host Mac itself) and Serve's login header names the owner. No Funnel and no public address are ever used.
- **Every change** (a message, an answer, a setting, a rename, an archive) must also carry the install's key, `secret` in the state folder (`0600`). A new device pairs in seconds via **Settings → Safety & Host → Pair a device** (native) or **Settings → Remote & Pairing** (web) using a single-use 60-second QR code or 6-digit code with per-device + global brute-force lockouts (permanent key never enters QR URLs or logs), or via `node tools/service.ts pair`. Note: read endpoints (`GET`) are unkeyed on loopback (`127.0.0.1`), so Superspace's threat model assumes a **single-user Mac** (on a shared multi-user Mac, another local OS user could reach loopback TCP).
- **Native macOS App (`apps/macos/` — `Superspace.app`) & iOS App (`apps/ios/`):**
  - Strictly validate target URLs to `http://127.0.0.1:*`, `http://localhost:*`, or `https://*.ts.net`, use ephemeral cookie-free `URLSession`s, and install `SameOriginRedirectDelegate` to reject any cross-origin redirect so `x-superspace-key` can never leak off-origin.
  - Before sending or installing the local state-dir `secret` during localhost auto-pairing, `Superspace.app` verifies an HMAC-SHA256 challenge-response proof (`GET /api/pair/prove`) against the local host (preventing localhost port-squatting attacks), and respects `SUPERSPACE_STATE_DIR` so dev/demo hosts never receive the production secret. Remote `.ts.net` hosts require explicit pairing.
  - Native app updates are verified against the pinned Ed25519 public key (`tools/updater-public-ed25519-key.txt`).
  - `apps/ios/` stores pairing keys in iOS Keychain (`IOSKeychainStore`), supports biometric approval gating (`IOSBiometricGate`), and ships a CI-validated `PrivacyInfo.xcprivacy`.
  - On-demand Chromium OSR (`apps/macos/osr-helper/`) runs out-of-process with strict active-origin pinning, fail-closed navigation revocation, and isolated opaque-origin contexts for untrusted agent visuals.
  - *(Legacy note: The deprecated Electron wrapper in `desktop/` enforces `contextIsolation: true`, `sandbox: true`, `nodeIntegration: false`, `webSecurity: true`, and `/api/pair/prove` if run directly, but is no longer the flagship `Superspace.app`.)*
- Re-key at any time by deleting `secret` in the state folder and restarting the host (every client then pairs again).

## What that stops, and what it doesn't

| Who | Can it change anything? |
| --- | --- |
| A web page in any browser | No: the `Origin` check, and no key. |
| Another device on the tailnet, or another Tailscale user | No: `whois` and the login check. |
| A program on the host Mac that forges the Serve headers (for example an agent with `curl`) | No, unless it also reads the key file. |
| A program running as your macOS user that reads the key file | **Yes.** This is the remaining risk: the host trusts your own OS account. |

That last row includes agents Superspace drives. In Auto/Super mode, or with broad Always-allow rules, a session could read the key and approve its own prompts. Hence Ask/Manual is the default, and Auto, Super, Accept edits, and Always allow are only ever explicit per-session choices.

Every session Superspace starts carries deny rules (plus an in-process Claude SDK `PreToolUse` guarded-path hook and macOS Seatbelt path guards across Claude, Codex, and Antigravity whenever guards are configured) blocking:
- reading or changing every Superspace state folder, the service's and the development hosts' (keys, databases, runner logs, the service's installed code);
- reading or changing the Serve socket folder;
- changing the service's launch agent.

What the rules cover and miss:
- **Covered:** File tools, recognised shell commands, in-process Claude `PreToolUse` checks, and macOS Seatbelt path denies covering Superspace's protected paths across Claude, Codex, and Antigravity. (Note: the Claude and Antigravity Seatbelt profile uses `(allow default)` with targeted denies for Superspace's protected paths rather than general OS confinement.)
- **Not covered when Seatbelt is absent or disabled:** Indirect shell/script reads outside Claude's path rules.
- **Not covered:** Sessions Superspace doesn't start, such as ones in the Claude app or a terminal. An imported copy is a Superspace session, so these rules cover it.
- **A trade-off:** A session asked to debug Superspace cannot read its logs or database; you read those directly.

**Runner sockets** (one per session) take commands only with that runner's own key. The key is in `runner.json` (`0600`) in the session's folder, which sessions may not read, so finding the socket is not enough to approve a prompt or send a message.

Moving the key to the macOS Keychain wouldn't help much: any program running as your macOS user can ask `security` for it.

## Other safeguards

- **BYOS & scrubbed environments:** Sessions run on your own subscriptions through unmodified official local CLIs (`claude`, `codex app-server --stdio`, `agy acp --stdio --sandbox`). Child environments are scrubbed of API keys, tokens, and provider switches, and login status is verified before launch.
- **Profiles without credential pooling:** Named Claude (`~/.claude-profiles/<name>`) and Codex profiles are your own accounts logged in via their official CLIs. Superspace never reads, stores, forwards, or pools login credentials, and never switches profiles without your tap. Carrying a Claude conversation to another profile resumes the original transcript read-only.
- **Only Superspace's own sessions:** The list and every action (send, answer, stop, archive, copy) apply only to sessions Superspace started or imported; anything else is "not found". Other Claude Code conversations are read only while you pick one to import, kept in memory and never stored in Superspace's database or log, and never written. An import is one conversation on your pick, never bulk or automatic, refused while live, and creates a branched copy so the original stays untouched.
- **Approval hardening & non-escalation:** Pending requests honor `defaultToNo`, `suppressAlwaysAllowRule`, `blockedPath`, `decisionReason`, `mcpServer` provenance, and revision-bound submission (`expectedRevision`) to reject stale clicks. Inter-agent messaging enforces monotone permission ceilings (a lower-privilege session cannot message a higher-privilege peer) and never answers prompts or changes modes.
- **Local Seatbelt & held-domain proxy:** Host-run Goal verification checks route outbound access through Superspace's loopback HTTP/SOCKS5 `SandboxProxy` (`server/sandboxProxy.ts`, `server/sandboxHost.ts`) with held-domain approval gates and live violation monitoring (`server/seatbeltMonitor.ts`). Claude, Codex, and Antigravity runner traffic is not currently gated by this proxy (`server/sandboxPolicy.ts`). SwiftUI `#Previews` compile and execute inside deny-by-default Seatbelt profiles (`superspace-swiftui-host`).
- **Session content stays on your devices:** Never committed, logged to GitHub, or sent anywhere except to the chosen provider on your own account. The service never logs the pairing key, and Web Push / OS notifications carry zero session content.
- **Isolated Git inspection:** Reading repository changes and capturing hidden-ref checkpoints runs with `core.hooksPath=/dev/null`, no fsmonitor, filters, or diff drivers, and no submodule execution. Untracked links are shown, never followed.
- **Transcript images & agent-generated UI:** Transcript images are served only as PNG, JPEG, GIF, or WebP with a blocking CSP. Standard Markdown renders through strict `rehype-sanitize` HTML sanitization. Static inline visuals render inside `sandbox=""` frames, and interactive agent artifacts/widgets execute inside opaque-origin `sandbox="allow-scripts"` frames (never `allow-same-origin`, no navigation, no popups, no forms) with strict `default-src 'none'` CSP (`script-src 'unsafe-inline'` for inline interactive artifacts only), giving them zero access to Superspace's storage, pairing key, DOM, or external network. Visual blocks are never enabled inside approval or plan cards. The host refuses to be framed itself (`X-Frame-Options: DENY`, `frame-ancestors 'none'`).
