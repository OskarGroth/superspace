# Contributing to Superspace

Thank you for your interest in Superspace! Before proposing features or architectural changes, please read [docs/PRODUCT.md](docs/PRODUCT.md) (vision, surface parity, and explicit non-goals) and [docs/design/README.md](docs/design/README.md) (design philosophy).

## Prerequisites

- **macOS 14+ (Apple Silicon recommended)** for native Metal builds (`apps/macos/`, `apps/ios/`) and local Apple Silicon Whisper/TTS voice
- **Xcode / Xcode Command Line Tools** (for Swift 6 / Metal / iOS Simulator builds)
- **Node.js >= 23.6** (uses native TypeScript stripping for `server/` and `tools/`)
- At least one installed local agent CLI on your own subscription:
  - [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`)
  - [OpenAI Codex CLI](https://github.com/openai/codex) (`codex`)
  - [Antigravity CLI](https://antigravity.google) (`agy`)

## Try Safely First (Zero Real Data)

```bash
npm install
npm run demo
```

`npm run demo` starts an isolated synthetic workspace so you can explore the UI and test changes without touching real `~/.claude` or `~/.codex` sessions.

## Verification Before Opening a PR

**Host & Web:**
```bash
npm run typecheck
npm run lint
npm run build
npm test
```

**Native macOS & iOS** (when touching `apps/macos/` or `apps/ios/`):
```bash
! grep -rn "import AppKit\|import SwiftUI" apps/macos/Sources/SuperspaceCore/
(cd apps/macos && swift build -Xswiftc -warnings-as-errors && swift test -Xswiftc -warnings-as-errors)
plutil -lint apps/ios/PrivacyInfo.xcprivacy
xcodebuild -project apps/ios/Superspace.xcodeproj -scheme Superspace -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

See [docs/TESTING.md](docs/TESTING.md) for focused test lanes, headless UI inspection (`--verify-ax`, `--agent-inspect`), and `npm run contract`.

## Architecture & Coding Rules

- **Native Swift / Metal / ZeroKit (`apps/macos/`, `apps/ios/`):** Keep `SuperspaceCore` strictly AppKit/SwiftUI-free, render through `ZeroKitCore.Compositor` + `ZeroKitUI`, preserve 0Hz idle suspension, and follow [`.agents/skills/superspace-ui-craft/SKILL.md`](.agents/skills/superspace-ui-craft/SKILL.md).
- **Solid 2 Web Companion (`web/src/`):** Never destructure props, never mutate signals inside memos/compute/component bodies, use `createEffect(compute, apply)` and `onSettled`. `npm run lint` (`oxlint --deny-warnings`) must pass with zero warnings.
- **Hard security limits:** Never add telemetry, cloud relays, token scraping, or automatic approval bypasses. See [AGENTS.md](AGENTS.md) and [docs/SECURITY.md](docs/SECURITY.md).
- **Design restraint:** Follow the calm open-canvas Dark Obsidian & Light Opal philosophy in [docs/design/README.md](docs/design/README.md).
