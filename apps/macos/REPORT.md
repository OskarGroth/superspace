# Superspace Native macOS Flagship (`apps/macos/`) — Architecture, Status & Benchmarks

> **Branch:** `feat/macos-native-flagship` (`apps/macos/` self-contained native Swift + Metal app; `server/`, `web/`, and `desktop/` remain untouched).  
> **Strategic Endgame (confirmed):** `SuperspaceCore` + Metal (`apps/macos/`) becomes Superspace's **one and only full desktop workspace** (retiring `desktop/` after dogfooding). `web/` (Solid 2) stays frozen as a lean mobile-check-in / open-source fallback companion, and `SuperspaceCore` (`0` `import AppKit`) stays ready to power a thin iOS/iPadOS shell later.  
> **Live Dogfooding Target:** Built via `./apps/macos/build.sh` + `./apps/macos/bundle-app.sh --no-build --with-electron` and staged to `oskar@oskars-mbp-2:~/Desktop/SuperspaceMetal.app` (`codesign --verify --deep --strict`; never touch `/Applications/Superspace.app` or `:4317`).

---

## 0. Current State & What Comes Next

### Major Upgrades Completed Since Wave 2
1. **3-Round Cross-Model Architecture Hardening (Codex Astra + Claude Opus):**
   - Clean unidirectional pipeline: `WorkspaceState -> pure SceneBuilder.build() -> immutable RenderScene -> read-only MetalRenderer.encode(scene:)`.
   - Unified `WorkspaceController` + mutually exclusive `FocusTarget`, `WeakDisplayLinkProxy` (zero retain cycle), durable `0600` + `fsync` + `rename` outbox persistence with restart-safe echo reconciliation, CJK double-width + combining-mark terminal buffer fixes, and full-document off-screen `⌘F` search reveal.
   - Hardened OSR bridge (`HelperRun` epochs, strict `stateLock -> textureLock` ordering, non-blocking pipes, synchronous fail-closed navigation revocation + `navEpoch` frame gating, bundle-pinned helper discovery).
2. **Zero Apple UI Controls (`TextEditor.swift` + `NSTextInputClient`):**
   - Completely removed `NSTextView` and `NSScrollView` (`0` AppKit widgets left in the window). `MetalWorkspaceView` conforms directly to `NSTextInputClient` (native IME, dead keys, Swedish `åäö`, `⌃⌘Space` emoji picker, dictation, word jumps, drag/double/triple-click selection, undo/redo, `⌘C/X/V/A/Z`) while Metal renders 100% of composer text, frosted selection quads, preedit underline, and caret inside the single compositor.
3. **Quiet Obsidian Sci-Fi UI Craft & Anti-Slop Overhaul:**
   - Formalized timeless visual standard in `docs/design/README.md` + `.agents/skills/superspace-ui-craft/SKILL.md` (blind-tested with an isolated zero-tool agent and tightened for silent `revision`, button states, Sky Capsule/Pearl Orb, calm top-right chrome, single-line segmented labels, and neutral container/focus borders).
   - Built shared AppKit-free `UIPrimitives.swift` and migrated `ModalSheetsView`, `CommandPaletteView`, `SidebarView`, `ApprovalCardView`, `TerminalView`, `SkyOverlayView`, and `SettingsSurfaceView` onto calm monochrome obsidian + crisp white craft (restoring canonical `Super / Auto / Ask / Plan` ladder and full `PendingRequest` approval context).
4. **Living Surface Physics, Unified Blur & Open-Canvas Settings:**
   - **Unified Two-Regime Blur:** Pure neutral `0%`-fill `ContentBlurLayer` (`mode == 5`) hugging actual drawn content everywhere in Split Mode (zero dark `Sky Smoke` soot behind split composer); adaptive `Sky Smoke` (`mode == 4`) fades in strictly during Fullscreen Sky (`expansion > 0.05`).
   - **120Hz Apple Spring Space Transitions:** Per-slot `Spring1D.apple` presence springs (`slotPresenceSprings` / `slotTransitionOrder`) smoothly glide companion surfaces (Settings, Changes, Terminal, Surface, Web Preview) into and out of the space as neighboring columns reflow in real time.
   - **Hover-Only Spring Resize Handles:** Full-height pane dividers removed; floating vertical grab pills stay `0%` invisible at rest and smoothly fade in and track pointer Y on hover/drag.
   - **Open-Canvas Settings Surface & Agent-Editable `Backdrop` Artifact:** Clicking `👤` / `⌘,` opens `SettingsSurfaceView` directly on the open canvas with `Contours / Void / Aurora` shaders, `Obsidian / Twilight / Midnight / Dawn` palettes synced to `/api/workspace`, live parsing of any `"Backdrop"` Space artifact, and a **Customize with Agent** composer flow. Living backdrops drift continuously in foreground and suspend to 0Hz when `Void` or occluded.
   - **Full Host Switching, Pairing & Stress Harness:** Live host URL switching + `#pair-code` / 64-hex / 6-digit pairing (`SuperspaceMetal/target.json`), plus 1-click **200-Turn Rich Chat Stress Test** (`StressTestFixtures.swift`, 650 entries, 2,658 blocks, procedural `640×320` PNG chart) and `19/19` passing `SuperspaceCoreTests`.

### Prioritized Next Steps
1. **Dogfooding polish from live MacBook Pro testing:** Address any real-world interaction/visual rough edges Oskar hits on `oskars-mbp-2` (typing feel, selection, pinch transitions, pairing, 200-turn scroll smoothness, Backdrop agent edits).
2. **macOS OS-Level Presence ("Summonable OS Plane + Ambient Floating Sky"):**
   - **Unified 120Hz `spaceSummonSpring` (`0.0` Ambient Sky ↔ `1.0` Full-Bleed OS Plane)** in a single `SpaceSurfaceController` (`SuperspaceMetal`, keeping `SuperspaceCore` 100% platform-free), backed by `dlsym`-loaded SkyLight `SLSSpace` (`SLSSpaceCreate` / `SLSSpaceSetAbsoluteLevel` / `SLSShowSpaces` / `SLSHideSpaces` — SIP-safe for our own process's windows, just like Backdrop) with a public AppKit `.canJoinAllSpaces` + `.fullScreenAuxiliary` fallback.
   - **Ambient Floating Sky (`0.0`, when outside the Space):** Transparent click-through overlay hovering quietly over whatever Mac app you're using (Xcode, Figma, Chrome, even fullscreen apps), showing only the **Sky Capsule + 4-state Pearl Orb** (plus an urgent Approval card or brief Turn Deck card when an agent needs you) without stealing focus until clicked.
   - **Summonable Full-Bleed OS Plane (`1.0`, global hotkey/gesture):** Pressing the summon hotkey (or lifting from the Sky Capsule) smoothly expands the living obsidian `Contours / Aurora` workspace edge-to-edge at 120Hz with zero macOS window chrome, traffic lights, or menu-bar drop-down fights; dismissing dissolves back down into the quiet floating Sky Capsule and returns focus to your previous Mac app.
   - Keep a standard windowed mode toggle in Settings for multi-window/side-by-side work.
3. **Unify remaining inputs onto `TextEditorState`:** Migrate `New Session`, `Pair Host`, `⌘K` Command Palette, and `⌘F` Find inputs from basic string append/backspace onto `TextEditorState` + `NSTextInputClient` so every input in the app shares full cursor movement, selection, IME, and undo/redo.
4. **Craft upgrades surfaced by the blind UI audit:** Add visual **Backdrop palette swatch thumbnails** in Settings, clean aligned **`Folder / Reason / Network`** rows in `ApprovalCardView`, and subtle **120Hz entrance springs** for transient modals (`⌘K`, `⌘N`, `Pair`) and Approval cards.
5. **Thin-bundle OSR & promotion to `main`:** Run a final fresh benchmark + cross-model audit pass, then prepare to merge `feat/macos-native-flagship` and retire `desktop/` once daily-driver dogfooding feels rock-solid.

---

## 1. Architecture Summary & Wave 2 Baseline Benchmarks

`apps/macos/` is Superspace's native Swift + Metal macOS flagship client. It connects strictly local-first (localhost or Tailscale `*.ts.net`, HMAC-SHA256 host proof + `0600` per-origin pairing keys, same-origin redirect enforcement) to the canonical Superspace Node host while rendering the entire workspace on a single unified **120Hz ProMotion Metal compositor** with true **0Hz idle suspension**, a **3-target cross-platform `SuperspaceCore` split (0 AppKit imports)** with **8 modular stateless `Views/`**, a **shaped `(CTFont, CGGlyph)` Glyph-ID atlas (`atlas_reset_count: 0`)**, **`O(log N)` virtualized rich Markdown chat with expandable tool drawers**, **local-first `AVAudioEngine` -> Whisper voice dictation**, **remote Tailscale PTY streaming**, a **Liquid Glass `⌘K` Command Palette**, and **on-demand zero-copy Chromium `IOSurface` Mach IPC**.

- **Zero-warning release build:** `./apps/macos/build.sh` builds with **0 errors, 0 warnings** (`2.4 MB` native binary + `78 KB` precompiled `Shaders.metallib` + `50 KB` `iosurface_sender.node`).
- **3-target cross-platform `SuperspaceCore` split (`0` AppKit imports):** Core networking, reactive state, Markdown/Diff/Terminal engines, and the entire Metal renderer + 8 stateless views live cleanly in `SuperspaceCore`, leaving `SuperspaceMetal` as a thin macOS AppKit/AVFoundation/IO shell ready for iOS/iPadOS/visionOS reuse.
- **Zero atlas churn (`atlas_reset_count: 0`):** True per-glyph `(CTFont, CGGlyph, size, scale)` caching rasterizes each unique glyph once (`839` glyphs in `--benchmark`, `1,045` across all 7 captures, `0` resets across the 540-frame 60fps demo recording) with full Apple Color Emoji RGB preservation.
- **Sub-8.33ms 120Hz GPU budget:** Live benchmark against `tools/demo.ts` on `127.0.0.1:4399` recorded **`2.03 ms` p50**, **`2.60 ms` avg**, **`5.75 ms` p95**, and **`6.68 ms` p99** GPU execution time (`2720 × 1720` Retina), **`116.11 MB` host RSS** with Chromium OSR strictly asleep (`osr_asleep_phase1: true`), verified **0Hz idle suspension** (`idle_suspended: true`, `idle_suspension_count: 1`), and verified **on-demand Chromium `IOSurface` wake** (`osr_frames_received: 8` in benchmark, `67` in captures, `2,934` in the 540-frame demo recording).

---

## 2. Flagship 3-Target Architecture Overview (`apps/macos/`)

```
apps/macos/
├── Package.swift                  # 3-target SwiftPM package: CMachIOSurface, SuperspaceCore (0 AppKit!), SuperspaceMetal
├── Sources/CMachIOSurface/        # Capability-scoped Mach port IOSurface receiver (`close` vs `destroy` UAF-safe)
├── Sources/SuperspaceCore/        # Pure Swift + Metal + CoreText + CryptoKit library (ZERO AppKit imports)
│   ├── MetalRenderer.swift        # 3-pass Retina compositor (12Hz Contours, Scissored Glass Backdrop, Z-layered Composite)
│   ├── RenderContext.swift        # Stateless Metal geometry/text/glass/orb batching & color palette context
│   ├── Shaders.swift              # Precompiled MSL (Jacobian-normal Contours, Squircle SDF, Dual-Kawase Sky Glass, Pearl Orb)
│   ├── GlyphAtlas.swift           # 2048×2048 shaped `(CTFont, CGGlyph)` RGBA8 atlas (SF Pro, SF Mono, CJK, Color Emoji)
│   ├── LayoutEngine.swift         # Pure-Swift Flexbox (`FlexLayout`), Grid & `ScrollViewport` viewport culling
│   ├── MarkdownParser.swift       # Streaming Markdown block & inline-run parser (`bold`, `italic`, `code`, `link`, `thinking`)
│   ├── ChatVirtualizer.swift      # O(log N) cached prefix-sum chat virtualizer + expandable tool drawers + live tail
│   ├── DiffSyntaxHighlighter.swift # Multi-language tokenizer & adaptive dark/light palette for Diffs & code blocks
│   ├── TextSelection.swift        # Cross-block native text selection (stable surface/block/ordinal anchors) & ⌘F search
│   ├── TerminalEmulator.swift     # Platform-agnostic VT100/xterm-256color/TrueColor terminal screen buffer
│   ├── TerminalSurfaceProvider.swift # Protocol bridging local `forkpty` or remote Tailscale PTY into Metal TerminalView
│   ├── WebTextureProvider.swift   # Protocol bridging zero-copy GPU `MTLTexture` web frames into Metal Pass 0B
│   ├── RemoteTerminalClient.swift # Local/Tailnet HTTP + SSE host PTY client (`/api/terminals`) with origin/redirect guards
│   ├── CommandPalette.swift       # Zero-dependency fuzzy subsequence ranker over sessions, surfaces, artifacts, previews & commands
│   ├── SuperspaceClient.swift     # Local/Tailnet HTTP + byte-level SSE client, `/earlier` pagination, HMAC proof, approvals
│   ├── WorkspaceState.swift       # Reactive state, multi-slot canvas model, HitAction snapshots, 120Hz spring bank, voice state
│   ├── SpringPhysics.swift        # Velocity-preserving Apple critically/under-damped 1D springs for pinch, scroll & theme
│   └── Views/                     # 8 stateless GPU view modules
│       ├── SidebarView.swift      # Session list, artifact picker, `+ New`, Settings trigger, interactive column splitter
│       ├── ChatView.swift         # Open-canvas virtualized Markdown chat, inline code pills, code cards (`Copy`), tool drawers
│       ├── DiffsView.swift        # Open-canvas syntax-highlighted Git diffs, file switcher, branch/stat header
│       ├── TerminalView.swift     # Bounded obsidian GPU PTY viewport with ANSI TrueColor & cursor rendering
│       ├── NativeSurfaceView.swift # Zero-DOM Tier-1 Declarative Native Surface (metrics, bars, compare, steps, code, actions)
│       ├── ApprovalCardView.swift # Floating `.skyFront` Liquid Glass approval & question cards (`defaultToNo`, `req.ended` guards)
│       ├── SkyOverlayView.swift   # Wallet Turn Deck, top-right stage bar, Sky Capsule, Voice Mic pill, Volumetric Pearl Sky Orb, HUD
│       └── CommandPaletteView.swift # Centered Liquid Glass `⌘K` Command Palette & `⌘,` Settings Sheet
├── Sources/SuperspaceMetal/       # Thin macOS AppKit / AVFoundation / Mach IPC host shell
│   ├── main.swift                 # CLI flags (--url, --state-dir, --pair, --hud, --benchmark, --capture-dir, --record-demo, --scale)
│   ├── AppWindow.swift            # Frameless NSWindow, 120Hz CADisplayLink + 0Hz idle, pinch, ⌘K palette, local/remote PTY, Voice
│   ├── VoiceRecorder.swift        # Local-first `AVAudioEngine` 16 kHz PCM WAV capture -> `POST /api/transcribe` + 60Hz RMS meter
│   ├── LocalTerminalPTY.swift     # Real macOS `forkpty` login shell conforming to `TerminalSurfaceProvider`
│   └── ChromiumOSRBridge.swift    # On-demand zero-copy Chromium IOSurface -> MTLTexture Mach IPC + 20s idle teardown
├── osr-helper/
│   ├── main.mjs                   # Isolated ephemeral Electron OSR helper (strict CSP + active-origin pinning)
│   └── iosurface_sender.cc        # Native N-API Mach port IOSurface sender with backpressure & port-right cleanup
├── build.sh                       # Compiles Swift release binary + Shaders.metallib + iosurface_sender.node
└── bundle-app.sh                  # Packages & ad-hoc signs dist/SuperspaceMetal.app (--with-electron + NSMicrophoneUsageDescription)
```

### Wave 2 Flagship Upgrades
1. **3-Target `SuperspaceCore` Cross-Platform Split (`0` AppKit Imports) + 8 Modular `Views/`:**
   - Extracted the entire GPU compositor, reactive state, networking, Markdown/Diff/Terminal engines, and 8 stateless `Views/` into `SuperspaceCore` with zero AppKit imports (`grep -rn "import AppKit" apps/macos/Sources/SuperspaceCore` -> 0 matches).
   - Mac-specific AppKit windowing (`AppWindow.swift`), `forkpty` (`LocalTerminalPTY.swift`), Mach IPC (`ChromiumOSRBridge.swift`), and `AVAudioEngine` voice capture (`VoiceRecorder.swift`) sit cleanly in the thin `SuperspaceMetal` executable target.
2. **Local-First Voice Dictation (`VoiceRecorder.swift` + `AppWindow.swift` + `SkyOverlayView.swift`):**
   - Click the composer mic pill (`◎` / `●`) or press `⌘⇧V` to capture 16 kHz mono 16-bit PCM WAV via `AVAudioEngine` and upload strictly to the verified localhost / `*.ts.net` host (`POST /api/transcribe` with same-origin redirect blocking, ephemeral cookie-free `URLSession`, and 10 MiB PCM cap).
   - Streams smoothed 30–60 Hz normalized RMS amplitude directly into `state.voiceAudioLevel`, pulsing the Metal Volumetric Pearl Sky Orb in live coral voice mode (`orbState == 3`) and inserting transcribed text cleanly into the native composer overlay.
   - Packaged with `NSMicrophoneUsageDescription` in `bundle-app.sh`'s `Info.plist`.
3. **Interactive Polish & 60fps Real-Time Metal Demo Recorder (`--record-demo <framesDir>`):**
   - Added clickable expandable tool output drawers (`HitAction.toggleToolExpand`), interactive column splitters (`sidebar` & `chat`), and a Liquid Glass `⌘,` Settings sheet.
   - Added `--record-demo <framesDir>` (with optional `--scale <1|2>`) stepping springs at deterministic `1/60s` intervals to capture a 540-frame (9.0s @ 60fps) real-time walkthrough straight off the live Metal compositor (`2560×1600` Retina -> `1600×1000` 60fps H.264 High `+faststart`).

---

## 3. Honest Before / After Benchmarks

All measurements were captured on **Apple M5 Max (`arm64`)**, `2720 × 1720` Retina framebuffer, connected to isolated synthetic `tools/demo.ts` + `server/main.ts` on `127.0.0.1:4399`:

| Metric | v1 Baseline (Shader Only) | v2 Prototype (Eager OSR) | v3 Hardened (Line Atlas) | v4 Wave B (Glyph-ID + `⌘K`) | **v5 Wave 2 (`SuperspaceCore` + 8 Views + Voice)** | Superspace Electron Desktop (`desktop/main.mjs`) | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Native Artifact Size** | `608 KB` | `996 KB` | `1.6 MB` | `1.9 MB` | **`2.5 MB`** (`2.4 MB` bin + `78 KB` `.metallib` + `50 KB` N-API addon) | ~250+ MB | Self-contained `.app` with `--with-electron` embeds OSR helper runtime |
| **Cold Startup (to 1st Metal commit)** | `120.13 ms` | `225.09 ms` | `144.63 ms` | `162.06 ms` | **`291.21 ms`** *(OSR asleep; includes cold AVFoundation link)* | ~1,000–1,800 ms *(est.)* | Sub-300ms cold startup with full 3-target stack + Glyph-ID atlas |
| **GPU Execution Time (`avg / p50 / p95 / p99`)** | `— / 5.48 / 7.47 / 8.02 ms` | `3.59 / 3.14 / 7.44 / 8.34 ms` | `2.76 / 2.41 / 5.55 / 5.94 ms` | `2.58 / 2.33 / 5.04 / 5.94 ms` | **`2.60 / 2.03 / 5.75 / 6.68 ms`** | Not exposed | **`p50 = 2.03 ms`** (fastest median yet) & **`p99 = 6.68 ms`** safely under `8.33 ms` 120Hz budget |
| **Glyph Atlas Resets (`atlas_reset_count`)** | N/A | Unbounded | Line-level churn | `0` (`848` bench) | **`0`** (`839` bench / `1,045` capture / `0` across 540-frame demo) | N/A | True `(CTFont, CGGlyph)` reuse eliminates streaming & terminal churn |
| **Display-Link Interval (`p50 / p95 / p99`)** | `16.67 / 16.67 / 16.67 ms` | `16.67 / 16.67 / 16.67 ms` | `16.67 / 16.67 / 16.67 ms` | `16.67 / 16.67 / 16.67 ms` | **`16.67 / 16.67 / 16.67 ms`** *(418 samples)* | Not instrumented | Attached display reports `display_max_hz: 60` |
| **True 0Hz Idle Suspension** | Not implemented | Verified (`count: 1`) | Verified (`count: 1`) | Verified (`count: 1`) | **Verified (`idle_suspended: true`, `count: 1`)** | 15–60Hz DOM/compositor | Pauses `CADisplayLink` cleanly after 1.2s calm settle |
| **Host Process RSS (OSR asleep)** | `92.33 MB` | `113.86 MB` *(+ eager Electron)* | `116.13 MB` | `116.22 MB` | **`116.11 MB`** *(0 MB Chromium while asleep!)* | `602.78 MB` *(5 processes)* | `osr_asleep_phase1: true`; OSR wakes on-demand (`osr_frames_received: 8` bench / `67` capture / `2,934` demo) |
| **Host Process Mach `phys_footprint`** | `299.22 MB` | `461.05 MB` | `327.58 MB` | `325.75 MB` | **`326.59 MB`** | ~650+ MB | Stable footprint across 2,500-entry virtualized history + Voice |

### Exact Final Wave 2 `--benchmark` JSON Output

```json
{
  "atlas_reset_count" : 0,
  "backing_scale" : 2,
  "cached_glyph_count" : 839,
  "cold_startup_ms" : 291.20999999999998,
  "device" : "Apple M5 Max",
  "display_max_hz" : 60,
  "frame_interval_ms" : {
    "avg" : 16.670000000000002,
    "p50" : 16.670000000000002,
    "p95" : 16.670000000000002,
    "p99" : 16.670000000000002
  },
  "gpu_exec_ms" : {
    "avg" : 2.6000000000000001,
    "p50" : 2.0299999999999998,
    "p95" : 5.75,
    "p99" : 6.6799999999999997
  },
  "idle_suspended" : true,
  "idle_suspension_count" : 1,
  "memory_mb" : {
    "phys_footprint_mb" : 326.58999999999997,
    "rss_mb" : 116.11
  },
  "osr_asleep_phase1" : true,
  "osr_frames_received" : 8,
  "presented_interval_ms" : {
    "avg" : 0,
    "p50" : 0,
    "p95" : 0,
    "p99" : 0
  },
  "presented_samples" : 0,
  "rss_mb_osr_asleep" : 116.11,
  "samples" : 418,
  "virtualized_chat_blocks" : 4,
  "window_px" : "2720x1720"
}
```

### Honest Measurement Notes (Observed vs. Simulated)
1. **60Hz Display & GPU P-State Observation:** The attached display reports `display_max_hz: 60` (`16.67 ms` cadence). Under 60Hz idle/low-clock GPU P-states, occasional single-frame GPU execution spikes appear larger in wall-clock ms than under sustained 120Hz ProMotion boost clocks; even under 60Hz P-states, Wave 2 achieved `p50 = 2.03 ms`, `p95 = 5.75 ms`, and `p99 = 6.68 ms` (`< 8.33 ms`).
2. **Headless/Background `presented_samples: 0`:** When invoked from a non-interactive CLI harness, WindowServer may withhold `MTLDrawable.presentedTime` (`0.0`); interactive foreground ProMotion runs populate live `presented_interval_ms` in the `⌘I` / `⌘⇧H` HUD.
3. **On-Demand OSR Memory Accounting:** `rss_mb_osr_asleep` (`116.11 MB`) measures `superspace-metal` with zero Electron/Chromium helper processes running. Opening a `.web` slot spawns the isolated OSR helper on demand and tears it down automatically after 20s idle so memory returns to baseline.

---

## 4. Security, Privacy & Metal/PTY Audit Invariants

All 13 Milestone 5 audit fixes plus Wave 2 Voice privacy invariants are enforced:

1. **HIGH #1 — `req.ended` Approval Invariant (`ApprovalCardView.swift`, `AppWindow.swift`, `SuperspaceClient.swift`):** Ended requests render an `"Ended — can only dismiss"` rose pill, disable question options, and expose only `Dismiss`.
2. **HIGH #2 — `"super"` Permission Mode Label & Tint (`ChatView.swift`, `AppWindow.swift`):** `"super"` / `"bypassPermissions"` displays `"Super"` with warm-amber tint and cycles cleanly through `["default", "auto", "plan", "super"]`.
3. **HIGH #3 — `expectedRevision` Render-Time Snapshot (`WorkspaceState.swift`, `ApprovalCardView.swift`, `AppWindow.swift`, `SuperspaceClient.swift`):** `HitAction` snapshots `req.revision` and `req.ended` at render time.
4. **HIGH #4 — OSR Sandbox CSP & Active-Origin Pinning (`osr-helper/main.mjs`, `ChromiumOSRBridge.swift`):** Enforces `Content-Security-Policy` in `'html'` mode, pins `'url'` mode strictly to exact `activeAllowedOrigin` (`http`/`https`/`ws`/`wss`), and serializes mode transitions through `about:blank`.
5. **HIGH #5 — `[weak self]` Lock Deadlock (`ChromiumOSRBridge.swift`):** Binds `guard let self` before locking in pipe readability handlers.
6. **HIGH #6 — Mid-Frame Atlas Reset Safety (`GlyphAtlas.swift`, `MetalRenderer.swift`):** Pre-frame `resetIfNearlyFull()` plus single-retry mid-frame guard; `atlas_reset_count` stays `0`.
7. **MEDIUM #7 — GPU Ring Buffer Growth & Multiple-of-6 Cap (`MetalRenderer.swift`):** Dynamically grows per-slot UI and text ring buffers so `.skyFront` / `.skyTop` never truncate.
8. **MEDIUM #8 — `scheduleIdleShutdown` Generation Race (`ChromiumOSRBridge.swift`):** Monotonic `idleShutdownGen` validated atomically under `lock` before teardown.
9. **MEDIUM #9 — PTY Env Scrubbing, `SIGPIPE`/`CLOEXEC`, `resize()` Serialization & `SIGKILL` Reap (`LocalTerminalPTY.swift`, `SuperspaceClient.swift`):** Full `AGENTS.md` env scrubbing, async-signal-safe FD cleanup & `SIGPIPE` restore, `O_CLOEXEC` on key storage, serialized `TIOCSWINSZ`, and blocking `waitpid` reap after `SIGKILL`.
10. **MEDIUM #10 — Alternate Screen `cursorRow` (`TerminalEmulator.swift`):** Explicit `inout Int` cursor row tracking across primary and alternate screen resizes.
11. **LOW #11 — Stable Text Selection Anchors (`TextSelection.swift`, `ChatView.swift`, `DiffsView.swift`):** Stable `(surface, blockId, lineOrdinal)` anchors across Chat and Diffs.
12. **LOW #12 — Clean Scissored Kawase & `fallbackGlassTex` (`MetalRenderer.swift`):** Zero unused blur passes; 2×2 zeroed fallback prevents render-target read/write aliasing.
13. **LOW #13 + Voice Privacy (`VoiceRecorder.swift`, `SuperspaceClient.swift`, `ChromiumOSRBridge.swift`):** Voice WAV uploads strictly validate localhost or `https://*.ts.net`, reject cross-origin redirects, use ephemeral cookie-free `URLSession`, enforce a `10 MiB` PCM cap, and cancel audio taps cleanly on shutdown.

---

## 5. Visual Capture Index (`apps/macos/captures/`)

All **7 Retina PNG proofs (`2720 × 1720`)** were freshly captured against the live synthetic `tools/demo.ts` + `server/main.ts` host on `http://127.0.0.1:4399` (`Live · 127.0.0.1:4399`, `atlas_reset_count=0`, `cached_glyphs=1045`, `osr_frames_received=67`), alongside a **9.0-second 60fps real-time H.264 showcase (`1600×1000`, 540 frames)**:

| # | State Verified | Capture |
| --- | --- | --- |
| 1 | **Multi-Slot Split Stage (`Changes` + `Terminal`):** Shaped Glyph-ID typography with native full-color Apple Emoji (`🐛`, `📝`), rich inline Markdown code pills (`onSubmit`, `onClick`), open-canvas syntax-highlighted Git Diffs, and bounded obsidian GPU Terminal PTY | [01-multislot-diffs-terminal.png](captures/01-multislot-diffs-terminal.png) |
| 2 | **Liquid Glass Approval Card:** Floating `.skyFront` approval card over live session respecting `defaultToNo: true` (prominent `Deny`, `Allow`, `Cancel`) and single-ellipsis composer placeholder | [02-approval-liquid-glass.png](captures/02-approval-liquid-glass.png) |
| 3 | **Tier-1 Declarative Native Surface:** Zero-DOM structured metrics, progress bars, comparison table, steps, syntax-highlighted code, and interactive action pills on open canvas | [03-native-tier1-surface.png](captures/03-native-tier1-surface.png) |
| 4 | **Fullscreen Sky Smoke over Live Chromium `IOSurface`:** On-demand zero-copy Chromium HTML/CSS/Canvas DOM rendered directly into Metal Pass 0B behind floating Sky Turn Card & Sky Capsule (`osr_frames_received=67`) | [04-fullscreen-sky-web-osr.png](captures/04-fullscreen-sky-web-osr.png) |
| 5 | **Mid-Morph 120Hz Expansion (`t = 0.52`):** Continuous spring morph over open-canvas Diffs with Z-layered Sky Overlay cleanly occluding split chat | [05-mid-morph-diffs.png](captures/05-mid-morph-diffs.png) |
| 6 | **Light Nordic Daylight Parity:** Smoothly interpolated light Contours atmosphere, dark ink, inline code pills, open-canvas Changes, and Tier-1 Native Surface | [06-split-light-parity.png](captures/06-split-light-parity.png) |
| 7 | **Liquid Glass `⌘K` Command Palette:** Centered Liquid Glass palette blurring live diffs & Contours behind it, with `⌘K` query input, caret, fuzzy-ranked sessions/commands/surfaces | [07-command-palette.png](captures/07-command-palette.png) |
| 8 | **Open-Canvas Settings Surface:** Frameless Settings companion slot with `Dark/Light`, `Contours/Void/Aurora`, `Obsidian/Twilight/Midnight/Dawn`, `Customize with Agent`, `Super/Auto/Ask/Plan`, Host & 200-turn Stress Test | [08-settings-surface.png](captures/08-settings-surface.png) |
| 9 | **De-Slopped New Session Sheet:** Pure-Metal `UIPrimitives` Liquid Glass sheet with sentence-case labels, monochrome CTA, and canonical `Super / Auto / Ask / Plan` ladder | [09-new-session-modal.png](captures/09-new-session-modal.png) |

---

## 6. Architectural Roadmap

1. **`SuperspaceCore` Cross-Platform Swift Package Split — Completed (Wave 2):**
   - `SuperspaceCore` builds cleanly with **0 AppKit imports** and 8 stateless GPU views (`Views/`), ready to drive iOS / iPadOS / visionOS (`UIKit` / `CompositorServices`) over Tailscale with remote host PTYs and local-first Whisper voice dictation.
2. **~2.5 MB Thin-Bundle OSR Architecture:**
   - Ship the default `SuperspaceMetal.app` bundle as a **~2.5 MB native macOS download** (binary + `Shaders.metallib` + `iosurface_sender.node` + `osr-helper/main.mjs`), reserving `--with-electron` for offline air-gapped packaging.
   - Discover an existing system/host Electron runtime or lazily download a pinned, SHA-256-verified Chromium OSR runtime into `~/Library/Application Support/SuperspaceMetal/osr-runtime/` ONLY on the user's first click of a `.web` / Live Preview slot — keeping base install size ~2.5 MB and baseline RAM ~116 MB (`0 MB` Chromium when asleep).

---

## 7. Runtime & Language Stack Decision (Observed M5 Max Trials)

Two independent hands-on trial investigations (isolated `/tmp` probes on Apple M5 Max, `swift 6.4.2`, `rustc 1.99.0`, `bun 1.4.2`, `node v26.12.1`) evaluated whether rewriting Superspace's **Mac frontend (`apps/macos/`)** or **host daemon (`server/`)** in Rust or Bun would outperform the current stack.

### Bottom Line
1. **Frontend (`apps/macos/`, 35k LOC) — Keep Swift + Metal (do NOT rewrite in Rust or Bun):**
   - **Swift vs. Rust (`objc2`):** Zero runtime win on macOS GPU/CoreText (`35.5 ms` vs. `36.2 ms` warm Metal+CoreText+IOSurface init; `1.76 ms` vs. `1.53 ms` per 10k CoreText calls; `0.013 ms` vs. `0.015 ms` per 10k ObjC calls; `19.8 MB` vs. `22.7 MB` RSS), while a 207-LOC `objc2` probe pulled 18 Cargo crates and took **16.99 s** clean debug compile vs. **7.49 s** for all 35k LOC of Swift (**0.89–0.99 s** incremental 1-line edit). Rust also adds heavy AppKit/IME (`NSTextInputClient`)/SkyLight bridging friction, loses GPUI/`wgpu` optical shader ergonomics, and forfeits zero-boilerplate iOS/iPadOS/visionOS reuse (`SuperspaceCore` already has 0 `import AppKit`). Only revisit Rust if a native GPU **Linux + Windows** desktop client (beyond `web/`) becomes a top-priority requirement.
   - **Swift vs. Bun (`bun:ffi` / Electrobun):** Pure `bun:ffi` is structurally blocked on macOS (`hasStructFFI = false` silently truncates `NSRange`/`CGRect` struct-by-value returns, single-thread `JSCallback` cannot service `AVAudioEngine`/Mach threads, `20–25×` slower ObjC dispatch, `59 MB` binary vs. `3.8 MB` full Swift app, `64.5 MB` empty RSS). Bun + WebView/Electrobun re-hits the exact `CALayerHost`/OOPIF compositor, 0Hz idle, and ~600 MB RAM walls that motivated `apps/macos/`.
   - **The Ghostty pattern:** Keep the Apple-native Swift + Metal shell; link selective C-ABI Rust/Zig libraries (e.g., `libghostty`, `tree-sitter`, `wasmtime`) into Swift only where a specific subsystem benefits, just as `CMachIOSurface` already does.
2. **Host Daemon (`server/`, 32.9k LOC) — Keep TypeScript; adopt Bun for packaging when ready (do NOT rewrite in Rust):**
   - **Bun is a near-drop-in upgrade, not a rewrite:** Unmodified `server/` booted on Bun `1.4.2` with 0 Bun regressions (`459/462` backend tests matching Node baseline), passed all 3 agent backends + `node:sqlite` WAL migrations, cut host idle RSS by **48%** (`114 → 59.3 MB`), Codex/ACP runner RSS by **37%** (`111 → 70 MB`), cold start **3.2×** (`201 → 62 ms`), and compiled host+runner into a single **62 MB** Mach-O binary (`bun build --compile`, `101 ms`) embeddable inside `SuperspaceMetal.app` with 4 small path/Vite adaptations.
   - **Rust host deferred:** Minimal Rust trial hit `2.8 MB` RSS / `5–9 ms` start, but rewriting 61 TS modules + 21.9k LOC of tests hits a structural wall on `@anthropic-ai/claude-agent-sdk` (TS/Python only) and introduces 3-way schema drift (Rust + TS + Swift) for negligible user-visible latency gain (`0.5 ms → 0.2 ms` local HTTP vs. LLM I/O). Because `RUNNER_PROTOCOL = 3` already isolates detached runners over Unix sockets + `stream.jsonl`, a Rust Codex/ACP runner could be swapped in surgically later if 20+ simultaneous sessions ever bottleneck JS runner RAM.
