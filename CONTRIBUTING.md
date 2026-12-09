# Contributing to Superspace

Thank you for your interest in Superspace!

## Prerequisites

- **macOS** (Apple Silicon recommended for Metal Whisper voice dictation)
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

```bash
npm run typecheck
npm run lint
npm run build
npm test
```

## Architecture & Coding Rules

- **Solid 2 UI (`web/src/`):** Never destructure props, never mutate signals inside memos/compute/component bodies, use `createEffect(compute, apply)` and `onSettled`. `npm run lint` (`oxlint --deny-warnings`) must pass with zero warnings.
- **Hard security limits:** Never add telemetry, cloud relays, token scraping, or automatic approval bypasses. See [AGENTS.md](AGENTS.md) and [docs/SECURITY.md](docs/SECURITY.md).
- **Design restraint:** Follow the quiet obsidian open-canvas philosophy in [docs/design/README.md](docs/design/README.md).
