# Superspace Native Metal Engine (`apps/macos/` & `apps/ios/`)

**Summary:** Production architecture for Superspace's native Swift + Metal apps on macOS and iOS. Both clients share one AppKit/SwiftUI-free core library (`SuperspaceCore`) rendering **100% through `ZeroKitCore.Compositor` + `ZeroKitUI`** (`ZeroKit` v2.0.1+, pinned in [`apps/macos/Package.swift`](Package.swift)) at 120Hz ProMotion with true 0Hz idle suspension.

---

## 1. Multi-Target Layout

```text
apps/macos/                          # SwiftPM package ("SuperspaceMetal")
├── Package.swift                    # Pins ZeroKit v2.0.1+ (ZeroKitCore, ZeroKitUI, ZeroKitMac, ZeroKitTestKit)
├── Sources/
│   ├── CMachIOSurface/              # Capability-scoped Mach port IOSurface IPC receiver
│   ├── CSimulatorHost/              # CoreSimulator + IndigoHID C bridge
│   ├── SuperspaceCore/              # ZERO AppKit / SwiftUI imports (CI-enforced); shared by macOS + iOS
│   │   ├── SuperspaceZeroKitTheme.swift   # Dark Obsidian & Light Opal ZeroKitCore.Theme (respectsSystemAccent = false)
│   │   ├── SuperspaceZeroKitHooks.swift   # CompositorRenderHooks (backdrop, preGlass, postGlass, GPUCompletionRetainedToken)
│   │   ├── MetalRenderer.swift            # Drives ZeroKitCore.Compositor + SuperspaceCompositorExtension
│   │   ├── SceneBuilder.swift             # Pure WorkspaceState -> immutable RenderScene projection
│   │   ├── UIPrimitives.swift             # Superspace-specific chrome alongside ZeroKitUI controls
│   │   ├── ChatVirtualizer.swift          # Zero-drift virtualized chat & LargeDocumentVirtualizer
│   │   ├── TerminalEmulator.swift         # VT100 / TrueColor / OSC 133 screen buffer
│   │   ├── SuperspaceClient*.swift        # Localhost & Tailnet HTTP/SSE clients (sessions, work, flow, routines, mentions, sim)
│   │   ├── AgentInspectCore.swift         # Headless scene/hit-test inspection & click diagnostics
│   │   └── Views/                         # 19 stateless Metal view modules (Chat, Sidebar, Flow, Work, Diffs, Routines, Voice, ...)
│   ├── SuperspaceMetal/             # Thin macOS AppKit / AVFoundation / SkyLight / ScreenCaptureKit host shell
│   │   ├── AppWindow.swift                # Frameless Metal window, 120Hz display link + 0Hz idle, IME/AX bridges
│   │   ├── SpaceSurfaceController.swift   # OS Space summon (⌥Space / 5-finger pinch) & ambient floating orb/capsule
│   │   ├── RealtimeVoiceEngine.swift      # Full-duplex Ari Voice (VoiceProcessingIO AEC, Bluetooth Hi-Fi, local STT/TTS)
│   │   ├── ChromiumOSRBridge.swift        # On-demand zero-copy Chromium IOSurface Mach IPC
│   │   ├── ScreenCaptureWindowBridge.swift# Live Mac window embedding via ScreenCaptureKit
│   │   ├── SwiftUIPreviewBridge.swift     # IPC bridge to sandboxed superspace-swiftui-host
│   │   ├── LocalTerminalPTY.swift         # Local forkpty shell conforming to TerminalSurfaceProvider
│   │   ├── NativeAppUpdater.swift         # Ed25519 signature-verified app updater
│   │   └── AgentInspectCLI.swift / AccessibilitySelfTest.swift # --agent-inspect & --verify-ax harnesses
│   ├── SuperspaceSwiftUIHost/       # Seatbelt-sandboxed SwiftUI #Preview helper (IOSurface producer)
│   └── SuperspaceSimHost/           # Headless CoreSimulator IOSurface + IndigoHID helper
├── osr-helper/                      # On-demand Electron OSR helper (strict CSP + active-origin pinning + N-API Mach sender)
├── Tests/SuperspaceCoreTests/       # Unit, layout, scene-audit, ZeroKitTestKit ShaderProbe & PixelOracle tests
├── build.sh                         # Builds release targets, embedded Shaders.metallib, and iosurface_sender.node
└── bundle-app.sh                    # Packages & signs dist/Superspace.app (+ helpers; reads desktop/assets/icon.icns / Assets.car)

apps/ios/                            # Native iPhone Xcode project sharing SuperspaceCore
├── Sources/                         # 1 UIView Display P3 Metal canvas, UITextInput, persistent VoiceOver, Face ID, Keychain, QR, Voice
└── PrivacyInfo.xcprivacy            # Validated in CI via plutil -lint
```

---

## 2. Compositor & Rendering Pipeline (`ZeroKitCore.Compositor`)

Superspace runs entirely on **`ZeroKitCore.Compositor`** (the legacy duplicate compositor was removed) using a strict unidirectional frame pipeline:

`WorkspaceState` → pure `SceneBuilder.build()` → immutable `RenderScene` → `ZeroKitCore.Compositor` + `SuperspaceCompositorExtension`

- **Color & Optics:** Linear-light `.rgba16Float` offscreen targets, IEEE-safe `-fno-fast-math` shaders, 6-mip Dual-Kawase Liquid Glass blur pyramid, SDR/XDR `CompositorFormatPipelineCache`, HDR glass rims, Display P3 output, and multi-page R8 `GlyphAtlas` with subpixel phases and Apple Color Emoji preservation.
- **Compositor Hooks (`SuperspaceZeroKitHooks.swift`):**
  - `hooks.background`: Living Atmospheric Backdrop (`Void` default at 0Hz, `Aurora`, hardware `backdropAlpha` summon fade), 1/8-res open-canvas `ContentBlurLayer` mist, and Pass-0 live foreign `IOSurface` slots (Chromium OSR, live Mac windows, SwiftUI `#Preview`, headless Simulator) with 4-corner matte handling.
  - `hooks.preGlass`: Procedural GPU artifact scenes, Mode 2 Living Companion Orb, and Fullscreen `Sky Smoke` halos before ZeroKit builds the 6-mip glass pyramid.
  - `hooks.postGlass`: Offscreen cropped Living Orb refraction sprites composited in painter order via `zk.withOrderedGroup`.
- **Zero-Tear Live Textures:** Foreign `IOSurface` frames are bound via `ctx.addTexture(..., retainedRefs:)` with `GPUCompletionRetainedToken` so backing surfaces stay pinned until `MTLCommandBuffer.addCompletedHandler` fires (and release immediately on aborted/idle frames).
- **Theme & Controls:** `SuperspaceZeroKitTheme.obsidianOpal` configures `ZeroKitCore.Theme` with `respectsSystemAccent = false`, driving `ZeroKitUI` controls (switches, spinners, progress bars, unified `TextFieldDescriptor` / `TextFieldGroup`, focus rings, and spring lift) in exact **Dark Obsidian** and **Light Opal** parity. Floating macOS overlays use `ZeroKitMac.ZeroKitBackdropBlurView` (`CABackdropLayer` + `tracksLuma` + Reduce Transparency fallback).
- **0Hz Idle & Memory Discipline:** Display-link updates suspend cleanly to 0Hz when springs settle and backdrop is `Void` or occluded, reclaiming idle GPU/VRAM resources automatically.

---

## 3. Foreign Viewports & Helper Processes

Foreign worlds render inside crisp 1px bounded viewports without breaking the Metal compositor or trust boundaries:

- **Live Web Previews & Sandboxed Widgets (`osr-helper/` + `ChromiumOSRBridge.swift`):** On-demand headless Chromium OSR streaming `IOSurface` handles over Mach IPC (`CMachIOSurface`), asleep at 0 MB when unused and torn down after idle timeout. Enforces active-origin pinning, separate opaque-origin sandbox contexts for untrusted agent visuals, and fail-closed navigation revocation.
- **Live SwiftUI `#Preview` (`SuperspaceSwiftUIHost`):** Compiles and renders agent-authored SwiftUI views or local project `#Preview` macros inside a deny-by-default macOS Seatbelt sandbox, publishing Retina `IOSurface` frames back to the workspace.
- **Headless iOS Simulator (`SuperspaceSimHost`):** Embeds a live `CoreSimulator` `IOSurface` frame stream with `IndigoHID` pointer/keyboard forwarding right beside the active thread.
- **Live Mac Windows (`ScreenCaptureWindowBridge.swift`):** Captures selected local macOS windows via `ScreenCaptureKit` directly as GPU textures.
- **Native GPU Terminals (`TerminalEmulator.swift`):** Renders local `forkpty` (`LocalTerminalPTY.swift`) or host-streamed Tailscale PTYs (`RemoteTerminalClient.swift`) with VT100/TrueColor and `OSC 133` semantic command awareness.

---

## 4. Native iOS Companion (`apps/ios/`)

`apps/ios/` links the exact same `SuperspaceCore` library inside a thin `1 UIView` UIKit Metal shell (`IOSMetalCanvasView` / `IOSMetalCanvasViewController`) targeting iOS 17+:

- **Native Text & Accessibility:** Full `UITextInput` (`IOSTextInputBridge`) for iOS keyboard/IME/dictation and persistent VoiceOver accessibility trees synced with `ZeroKit`.
- **Pocket Security & Pairing:** `IOSKeychainStore` for per-host pairing keys, `IOSQRScannerViewController` for 60-second single-use Tailscale Serve QR pairing, `IOSBiometricGate` for Face ID approval gating, and CI-validated `PrivacyInfo.xcprivacy`.
- **Ari Voice on iPhone:** `IOSVoiceEngine` bridges local audio capture/playback to the host over private Tailscale Serve.

---

## 5. Security, Inspection & Verification

- **Strict Network & Pairing Guards:** Native clients allow only `http://127.0.0.1:*`, `http://localhost:*`, or `https://*.ts.net`, use ephemeral cookie-free `URLSession`s with `SameOriginRedirectDelegate` (preventing `x-superspace-key` leaks across redirects), verify local hosts via HMAC-SHA256 `/api/pair/prove` before sending or installing the local `secret`, and store per-origin pairing keys with `0600` permissions (`hosts.json` on macOS, Keychain on iOS).
- **Signed Native Updates:** `NativeAppUpdater.swift` verifies release manifests against the pinned Ed25519 public key (`tools/updater-public-ed25519-key.txt`).
- **Headless Inspection & CI Gates:**
  - `0` `import AppKit` / `import SwiftUI` inside `SuperspaceCore/` (CI gate)
  - `swift build -Xswiftc -warnings-as-errors && swift test -Xswiftc -warnings-as-errors`
  - `plutil -lint apps/ios/PrivacyInfo.xcprivacy` + iOS Simulator `xcodebuild`
  - `.build/debug/superspace --verify-ax` (accessibility self-test) and `--agent-inspect` / `tools/superspace-inspect-mcp.py` (headless Display P3 readback, `diagnoseClick`, and scene audit).
