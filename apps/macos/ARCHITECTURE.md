# Superspace Native Metal Shell — Architecture Decision

> **Status:** Prototype architectural decision (`prototypes/metal-shell/`, isolated from production `server/`, `web/`, and `desktop/`).  
> **Goal:** Own the entire macOS compositor, 120Hz spring physics, and multi-pass optical shader pipeline while keeping Superspace's Node host + Solid 2 web app intact for Tailscale / mobile / cross-platform access.

---

## 1. Engine Evaluation (Apple Silicon macOS)

| Dimension | 1. Custom Rust + Metal / `wgpu` | 2. Zed's `GPUI` (Rust + Metal) | 3. Thin Swift + Metal + C FFI (**Selected**) |
| --- | --- | --- | --- |
| **Compositor & Custom Shaders** | Full ownership via WGSL (`wgpu`) or raw MSL (`objc2-metal`). However, `wgpu` abstracts over Metal and blocks direct Apple-native primitives without `wgpu-hal` `unsafe` escapes. | **Blocked without forking.** GPUI's Metal renderer compiles a fixed set of hardcoded primitives (`Quad`, `Shadow`, `Path`, `Sprite`, `Surface`). No public hook for offscreen framebuffer capture, Kawase blur pyramids, or custom Liquid Glass fragment shaders. | **100% native MSL ownership.** Direct `MTLDevice`, `MTLCommandBuffer`, multi-pass offscreen textures, dual-pass Kawase blur pyramid, squircle SDFs, and adaptive luminance-clamped Sky Smoke / Liquid Glass shaders. |
| **Zero-Copy `IOSurface` Binding (CEF OSR)** | Requires `wgpu-hal` `unsafe` downcast to `metal::Device` + manual `IOSurfaceRef` lifetime bridging (`objc2-metal` bypasses `wgpu` entirely). | Has a `Surface` primitive backed by `CVPixelBuffer` (can wrap `IOSurface`), but only fixed-function blitting — no custom squircle morph clipping or backdrop-blur feedback sampling. | **1-line zero-copy native API:** `device.makeTexture(descriptor:iosurface:plane:)` binds CEF's `IOSurfaceRef` directly as a Metal shader texture with zero CPU readback. |
| **120Hz ProMotion & Gesture Physics** | Needs manual `objc2` FFI subclassing for `NSWindow.displayLink` / `CAMetalDisplayLink` and `NSMagnificationGestureRecognizer`. | Runs at 120Hz, but immediate-mode layout/paint fights continuous velocity-preserving spring morphs across heterogeneous views (split column -> floating Sky capsule). | **First-class AppKit + Metal:** `NSWindow.displayLink` (macOS 14+ VRR/ProMotion 120Hz), `NSMagnificationGestureRecognizer` with phase/velocity, and decoupled 120Hz damped-harmonic spring solver. |
| **macOS IME, Text, & Accessibility** | Heavy `objc2` boilerplate to implement `NSTextInputClient` (CJK, dead keys, dictation, emoji), `NSAccessibility`, and `CoreText` fallback (or `cosmic-text` lacking full Apple emoji/SF-Symbol parity). | Good built-in macOS `NSTextInputClient` and CoreText atlas, though tightly coupled to GPUI's editor/element tree. | **Direct AppKit + CoreText:** Native `NSTextInputClient`, `NSPasteboard`, `NSAccessibility`, and `CoreText` (`CTFont`/`CTLine` with automatic SF Pro, SF Mono, Apple Color Emoji, and system fallback). |
| **C/C++/Zig/Rust FFI (`libghostty`, CEF, Blitz)** | Native Rust crates (`taffy`, `blitz`); C/C++ FFI works well, Obj-C/Swift FFI is awkward. | Same as Rust, plus heavy Zed monorepo dependency and rapidly churning internal APIs. | **Zero-cost C/C++ interoperability** via `module.modulemap` (same model as **Ghostty**). Easily hosts `libghostty` (Zig/C), CEF (C/C++), and optional Rust static libraries (`taffy`/`blitz`) via C ABI. |
| **Binary Size, Memory & Build Speed** | Tiny binary & low RSS (~35–60 MB), slower clean compiles due to `wgpu`/`objc2` crates. | Fast runtime, low RSS (~50–90 MB), very heavy clean builds & monorepo coupling. | **Zero external deps**, ~2–4s release builds (`swift build -c release`), ~1–3 MB binary, ~25–45 MB RSS. |

### Decision: **Option 3 — Thin Swift + Metal + C/Swift FFI**

Superspace already has a cross-platform Solid 2 web UI served by the local Node host for iPhone, iPad, and Tailscale browsers. The native macOS shell's *sole reason to exist* is to eliminate Chromium/Electron's memory footprint, OOPIF `backdrop-filter` dead zones, and DOM/layout jitter, delivering a quiet, 120Hz visionOS-grade Mac experience.

**Thin Swift + Metal** — the exact architecture proven in production by **Ghostty** (`AppKit` shell + `Metal` renderer + C-ABI core) — gives us:
1. Total ownership of the multi-pass Metal compositor (real framebuffer sampling behind Sky overlays — zero OOPIF blur dead zones).
2. Zero-copy `IOSurface` -> `MTLTexture` ingestion for live localhost web previews via CEF Accelerated OSR.
3. Zero-friction AppKit integration (`hiddenInset` frameless window, trackpad pinch gestures, `CADisplayLink` 120Hz ProMotion pacing, native clipboard/IME/VoiceOver).
4. Clean C-ABI boundary to embed `libghostty`, CEF, and (if desired later) Rust layout/HTML engines (`Taffy`, `Blitz`/`Vello`) without rewriting the compositor.

---

## 2. Multi-Pass Metal Frame Graph (Prototype)

Every frame runs a deterministic multi-pass GPU pipeline inside a single `MTLCommandBuffer` (triple-buffered via a non-corrupting 3-slot semaphore + pre-allocated ring buffers; 6–7 render encoders in split mode, 5 in full-bleed mode):

```text
┌────────────────────────────────────────────────────────────────────────────┐
│ Pass 0A/0B — Scene Offscreen (contoursHalfTex 0.5x -> sceneTex full res)  │
│   1. Native GPU Contours Atmospheric Backdrop at 0.5x res (skipped when   │
│      opaque artifact provably covers 100% of pixels with radius < 0.25px) │
│   2. Interactive Artifact Viewport (live animated GPU test scenes:        │
│      Stark White / Vivid Neon / Obsidian Void / Quad Stress, clipped by   │
│      continuous squircle SDF morphing corner radius 16pt -> 0pt)          │
├────────────────────────────────────────────────────────────────────────────┤
│ Pass 1 & 2 — Real Framebuffer Optical Blur Pyramid (4 Dual-Kawase passes) │
│   sceneTex -> blurHalfA (0.5x) -> blurQuarter (0.25x) -> blurHalfB ->     │
│   blurHalfA over ACTUAL `sceneTex` pixels (includes live artifact / CEF)  │
├────────────────────────────────────────────────────────────────────────────┤
│ Pass 3 — Unified Compositor -> CAMetalLayer Drawable                      │
│   1. Blit crisp `sceneTex` (Contours + squircle-clipped artifact)         │
│   2. Split workspace chrome (sidebar, hairline dividers, active pills,    │
│      chat thread & composer) morphing continuously with spring physics    │
│      into the bottom-center Sky Capsule + Wallet-style stacked turn cards │
│   3. Sky Smoke & Liquid Glass shader on floating overlays:                │
│      - Samples `blurHalfA` at exact screen UVs (zero OOPIF dead zones)    │
│      - Adaptive luminance clamping + smoked tint + Fresnel specular rim   │
│        + interleaved gradient noise micro-dither (legible on white/neon/  │
│        black without muddy grey box artifacts)                            │
│   4. CoreText Line/Run Texture Atlas pass (Retina 2x grayscale alpha +    │
│      color emoji quads)                                                   │
└────────────────────────────────────────────────────────────────────────────┘
```

### Hardening Contracts Required Before Production
- **Explicit color-management contract:** The prototype uses untagged `.bgra8Unorm` targets with approximate perceptual luminance weights. Production must define a strict linear-light working space (`rgba16Float` or `.bgra8Unorm_srgb` with linear decode before luminance/blur/blending) and tagged output (`CGColorSpace.displayP3` or `sRGB`) from day one — P3/EDR cannot be bolted on at the end.
- **Ordered draw layers & atlas generations:** Production must interleave UI surface & text batches in true z-order (so foreground glass cards properly occlude background text and optionally capture intervening UI layers), and replace single-texture atlas clear-on-full with immutable generation-pinned atlas pages kept alive until GPU command-buffer completion.
- **Event-driven idle energy management:** Continuous 60–120Hz redrawing burns laptop battery. Production must treat damage-driven invalidation, idle display-link suspension (0Hz when springs settle & reduced-motion/occluded), and Contours frame-rate throttling as foundational Phase 0 architecture, not polish.
- **Native composer shortcut:** Rather than re-implementing a full macOS text engine on day one, production should seriously evaluate overlaying a transparent, borderless AppKit `NSTextView` (or TextKit 2) inside the Sky Capsule for immediate 100% CJK/IME, dictation, Undo, and accessibility correctness while keeping the rest of the workspace GPU-rendered.

### Coordinate & Synchronization Guarantees
- **Single-source spring state:** A 120Hz velocity-preserving damped harmonic spring (`Spring1D`) drives `expansion` (`0.0 = split`, `1.0 = fullscreen`), `cardDeckOpen`, `sidebarReveal`, and `scrollOffset`. Reversing a trackpad pinch mid-flight injects gesture velocity directly into the spring without snapping or resetting momentum.
- **Zero-stretch aspect stability:** The artifact tile renders its content in logical scene coordinates (or matches viewport pixel dimensions cleanly) while its outer squircle mask interpolates smoothly from the split tile rect (`r = 16pt`) to full-bleed window bounds (`r = 0pt`), eliminating aspect distortion and white resize flashes.
- **Zero mouse parallax:** Contours backdrop runs strictly on monotonic time + theme transition, honoring Superspace's quiet obsidian design philosophy.

---

## 3. Concrete Long-Term Subsystem Bridges

### A. Live Localhost Web Previews (`localhost:*`) — CEF Accelerated OSR -> `IOSurface` -> `MTLTexture`
Why not `WKWebView`? `WKWebView` renders out-of-process inside an opaque `CALayerHost` managed by WebKit's GPU process. You cannot sample its pixels in a custom Metal shader for Liquid Glass / Sky Smoke blur, nor reliably apply animated non-rectangular squircle SDF morphs synchronized frame-for-frame with a 120Hz Metal compositor without Core Animation jitter or compositor readback stalls.

**Concrete CEF Zero-Copy Bridge:**
1. **Out-of-process isolation:** Run CEF with standard multi-process architecture (`CefBrowserProcess` helper + sandboxed `CefRendererProcess`). Restrict navigation strictly to Superspace's local preview proxy origin (`http://127.0.0.1:<previewPort>`) — zero access to Superspace's pairing key, state directory, or file URLs.
2. **Accelerated OSR (`CefWindowInfo::SetAsWindowless` + `shared_texture_enabled = true`):**
   - Implement `CefRenderHandler::OnAcceleratedPaint(browser, type, dirtyRects, info)`.
   - Extract `IOSurfaceRef surface = (IOSurfaceRef)info.shared_texture_handle`.
   - Retain `IOSurface` (`CFRetain`), wrap into a zero-copy Metal texture:
     ```swift
     let desc = MTLTextureDescriptor.texture2DDescriptor(
         pixelFormat: .bgra8Unorm, // match CEF color space / sRGB conversion in shader
         width: IOSurfaceGetWidth(surface),
         height: IOSurfaceGetHeight(surface),
         mipmapped: false
     )
     desc.usage = [.shaderRead]
     desc.storageMode = .shared
     let tex = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0)
     ```
   - **Critical ownership, synchronization & resize hygiene (hardening required):**
     - `CFRetain` protects the `IOSurfaceRef` object lifetime, **not** pixel immutability if Chromium recycles the backing surface on the next paint! Production must either verify CEF's exact consumer-lease / GPU-fence contract for the pinned CEF version, OR execute a fast GPU-to-GPU blit copy inside `OnAcceleratedPaint` into a shell-owned `MTLTexture` (still **zero CPU readback**!).
     - Publish `(texture, logicalSizeDIP, backingScale, generationId)` atomically so pointer/scroll/IME transforms and popups never straddle mismatched resize generations during pinch animations or multi-monitor DPI transitions.
     - Note that OSR is a full browser-window surface: production must explicitly implement separate `PET_POPUP` painting (`<select>`, datepickers), context menus, tooltips, drag-and-drop, file dialogs, DevTools, and signed/notarized macOS CEF helper bundles (`Helper`, `Helper (GPU)`, `Helper (Renderer)`, `Helper (Plugin)`).
     - **Distinct sandbox boundaries:** Restricting top-level navigation alone is insufficient. Localhost previews and untrusted agent JS widgets require separate isolated `CefRequestContext`s, explicit subresource/WebSocket/worker/permission/external-scheme handlers, zero custom JS-to-native bridges, and true opaque-origin isolation for agent widgets.
3. **Optical payoff:** Because the live web page is now a first-class `MTLTexture` drawn in Pass 0, our Kawase blur pyramid and Sky Smoke shader automatically sample the *real live DOM/Canvas/WebGL pixels* of any `localhost:*` app with **zero OOPIF blur dead zones**.

### B. Embeddable HTML/CSS Artifacts (`Blitz` / `Vello` vs Native Declarative GPU Surfaces)
Superspace renders two distinct classes of agent artifacts:
1. **Structured declarative artifacts** (`surface`, `decision`, `diff`, `file`, `mission`, `checklist` — defined in `shared/types.ts`): Render directly with Superspace's **native Metal UI primitives + CoreText** (unified obsidian tokens, zero web engine overhead).
2. **Rich HTML/CSS/SVG generative artifacts** (`superspace-ui` / `visual` / `widget`):
   - **Static/declarative HTML+CSS+SVG (no arbitrary JS):** Candidate path is **`Blitz`** (DioxusLabs' Servo-derived `stylo` + `taffy` + `parley` + `Vello`) via a C-ABI library rendering to an exported `MTLTexture`. **Spike gate required:** before relying on Blitz/Vello, prove exact `MTLDevice`/queue texture interop, benchmark representative artifacts, and enforce strict CPU/memory/asset-loading sandboxes (even without JS, untrusted HTML/SVG/fonts/images must never run unchecked in-process).
   - **Interactive JS widgets (untrusted agent code):** Keep strictly sandboxed in an **opaque-origin** isolated CEF OSR `CefRequestContext` with explicit script/CSP policy and zero access to Superspace credentials/storage (`AGENTS.md` hard limit).

### C. Native GPU Terminals (`libghostty`)
Candidate path to replace `xterm.js` inside Electron is **`libghostty`** (Ghostty's embeddable C-ABI terminal emulator + Metal renderer):
1. Link `libghostty` via `module.modulemap`.
2. **Spike gate required:** Before committing, pin a `libghostty` revision and empirically prove BOTH (a) caller-owned offscreen `MTLTexture` rendering (a hosted `CAMetalLayer` alone cannot be sampled by the Sky Glass backdrop compositor) and (b) feeding Superspace's host-owned remote PTY stream (`/api/terminals/:id/stream`) into `libghostty`'s external I/O backend with proper resize/backpressure, escape-sequence filtering, IME, and accessibility.

---

## 4. Security & Data-Flow Boundaries (Preserving `AGENTS.md` Invariants)

- **Localhost / Tailscale only + Same-Origin Redirect Guard:** The native shell validates target URLs strictly to `http://127.0.0.1:*`, `http://localhost:*`, or `https://*.ts.net`, uses an ephemeral cookie-free `URLSession`, and installs a `URLSessionTaskDelegate` (`SameOriginRedirectDelegate`) that rejects any cross-origin redirect so `x-superspace-key` can never leak off-origin.
- **Verified pairing without token scraping:** Never reads `~/.claude`, `~/.codex`, or Google OAuth files. For local hosts, it uses the exact same HMAC-SHA256 challenge-response proof (`GET /api/pair/prove?nonce=...`) against Superspace's own `0600` state-dir `secret` (respecting `SUPERSPACE_STATE_DIR` so dev/demo hosts never receive the production secret). Remote `.ts.net` targets require explicit user pairing rather than local secret discovery.
- **Zero production mutations:** All prototype code, build outputs, benchmarks, and synthetic screenshots remain isolated inside `prototypes/metal-shell/` on branch `prototype/metal-shell`.
