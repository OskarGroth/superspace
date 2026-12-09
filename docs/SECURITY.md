# Security

**Summary:** Superspace assumes the host Mac and your macOS user account on it are trusted. It is reachable only from that Mac and, through Tailscale Serve, from your own devices. Every change needs a per-install key that only paired browsers have. A program running as your macOS user can still act if it reads that key, so Manual (Ask) stays the default mode, and Auto and Always allow are explicit per-session choices.

## Who can reach it

- **This Mac:** the host listens on `127.0.0.1` only. It checks the `Host` of every request and the `Origin` of every change, so other web pages in a browser can't drive it.
- **Your remote devices:** Tailscale Serve forwards HTTPS from inside your tailnet to a dedicated loopback listener (`127.0.0.1:4318` for macOS Tailscale.app's sandboxed System Extension, or an owner-only Unix socket `~/.superspace/serve.sock` on standalone `tailscaled`). The host lets a request in only if `tailscale whois` names one of the owner's own untagged devices (not the host Mac itself) and Serve's login header names the owner. No Funnel and no public address are ever used.
- **Every change** (a message, an answer, a setting, a rename, an archive) must also carry the install's key, `secret` in the state folder (`0600`). A new device pairs in 2 seconds via **Settings → Pair a device** (single-use 60-second QR code or 6-digit code with per-device + global brute-force lockouts; permanent key never enters QR URLs or logs), or via legacy `node tools/service.ts pair`. Note: read endpoints (`GET`) are currently unkeyed on loopback (`127.0.0.1`), so Superspace's threat model assumes a **single-user Mac** (on a shared multi-user Mac, another local OS user could reach loopback TCP).
- **Optional macOS Desktop App (`Superspace.app`):** runs with `contextIsolation: true`, `sandbox: true`, `nodeIntegration: false`, `webSecurity: true`, blocks off-origin redirects and popups, gates audio-only microphone permission strictly to the verified localhost main frame, and verifies an HMAC challenge-response proof (`/api/pair/prove`) against the local host before releasing `secret` over private IPC (preventing localhost port-squatting attacks).
- Re-key at any time by deleting `secret` in the state folder and restarting the host (every browser then pairs again).

## What that stops, and what it doesn't

| Who | Can it change anything? |
| --- | --- |
| A web page in any browser | No: the Origin check, and no key. |
| Another device on the tailnet, or another Tailscale user | No: `whois` and the login check. |
| A program on the host Mac that forges the Serve headers (for example an agent with `curl`) | No, unless it also reads the key file. |
| A program running as your macOS user that reads the key file | **Yes.** This is the remaining risk: the host trusts your own OS account. |

That last row includes agents Superspace drives. In Auto mode, or with broad Always-allow rules, a session could read the key and approve its own prompts. Hence Ask/Manual is the default, and Auto, Accept edits, and Always allow are only ever explicit per-session choices.

Every session Superspace starts also carries deny rules (passed with `--settings`, added to your own) for reading or changing:
- every Superspace state folder, the service's and the development hosts' (keys, databases, runner logs, the service's installed code);
- the Serve socket folder;
- the service's launch agent.

What the rules cover and miss:
- **Covered:** Claude Code applies these rules to its file tools and to shell file commands it recognises (`cat`, `head`, `sed`, redirections) when they name a path inside those folders.
- **Not covered:** a command that names only a parent folder (`grep -r` over Application Support, say), or a script that opens files itself. Only an OS sandbox would stop those, so the rules narrow the remaining risk rather than remove it.
- **Not covered:** sessions Superspace doesn't start, such as ones in the Claude app or a terminal. An imported copy is a Superspace session, so these rules cover it.
- **A trade-off:** a session asked to debug Superspace can't read its logs or database; you read those directly.

**Runner sockets** (one per session) take commands only with that runner's own key. The key is in `runner.json` (`0600`) in the session's folder, which sessions may not read, so finding the socket isn't enough to approve a prompt or send a message.

Moving the key to the Keychain wouldn't help much: any program running as your macOS user can ask `security` for it.

## Other safeguards

- Sessions run on your own subscriptions through the unmodified official local CLIs (`claude`, `codex app-server --stdio`, `agy acp --stdio --sandbox`). Child environments are scrubbed of API keys, tokens, and provider switches, and login status is verified before launch.
- **Claude profiles** are your own accounts, each in its own Claude Code config folder and logged in through Anthropic's own `claude auth login`. Superspace never reads, stores, forwards, or pools login credentials, and never switches profiles without your tap. Carrying a conversation to another profile resumes the original transcript read-only (see [TESTING.md](TESTING.md#running-superspace)).
- **Only Superspace's own sessions.** The list and every action (send, answer, stop, archive, copy) are for sessions Superspace started or imported; anything else is "not found". Other Claude Code conversations are read only while you pick one to import, kept in memory and never in Superspace's database or log, and never written. An import is one conversation on your pick, never bulk or automatic, refused while the conversation may still be running, and makes a branched copy so the original stays untouched.
- Session content stays on your devices. It is never committed, logged to GitHub, or sent anywhere except to the chosen provider on your own account. The service never logs the pairing key, and Web Push / OS notifications carry zero session content.
- Reading a repository's changes runs nothing the repository configures: no fsmonitor, filters, or diff drivers, and no checks inside submodules. Untracked links are shown, never followed.
- Transcript images are served only as PNG, JPEG, GIF, or WebP, with a CSP that blocks running anything.
- **Anything an agent makes that runs in the page:** Standard Markdown messages are rendered through strict `rehype-sanitize` HTML sanitization. Static inline visuals render inside `sandbox=""` frames, and interactive agent artifacts/widgets execute inside opaque-origin `sandbox="allow-scripts"` frames (never `allow-same-origin`, no navigation, no popups, no forms) with a strict `default-src 'none'` CSP (`script-src 'unsafe-inline'` for inline interactive artifacts only), giving them zero access to Superspace's storage, pairing key, DOM, or external network. Visual blocks are never enabled inside approval or plan cards. The host refuses to be framed itself (`X-Frame-Options: DENY`, `frame-ancestors 'none'`).
