import AppKit
import Metal
import Foundation
import Darwin

// MARK: - CLI Configuration

struct LaunchConfig {
    var urlString: String =
        ProcessInfo.processInfo.environment["SUPERSPACE_URL"]
        ?? SuperspaceClient.readSavedDesktopTargetURL()
        ?? "http://localhost:4317"
    var stateDir: String? = ProcessInfo.processInfo.environment["SUPERSPACE_STATE_DIR"]
    var pairCode: String? = nil
    var showHud: Bool = false
    var benchmarkMode: Bool = false
    var captureDir: String? = nil
    var width: CGFloat = 1360
    var height: CGFloat = 860

    static func parse(_ args: [String]) -> LaunchConfig {
        var cfg = LaunchConfig()
        var i = 1
        while i < args.count {
            let a = args[i]
            switch a {
            case "--url":
                if i + 1 < args.count { cfg.urlString = args[i + 1]; i += 1 }
            case "--state-dir":
                if i + 1 < args.count { cfg.stateDir = args[i + 1]; i += 1 }
            case "--pair":
                if i + 1 < args.count { cfg.pairCode = args[i + 1]; i += 1 }
            case "--hud":
                cfg.showHud = true
            case "--benchmark":
                cfg.benchmarkMode = true
            case "--capture-dir":
                if i + 1 < args.count { cfg.captureDir = args[i + 1]; i += 1 }
            case "--width":
                if i + 1 < args.count, let v = Double(args[i + 1]) { cfg.width = CGFloat(v); i += 1 }
            case "--height":
                if i + 1 < args.count, let v = Double(args[i + 1]) { cfg.height = CGFloat(v); i += 1 }
            default:
                break
            }
            i += 1
        }
        return cfg
    }
}

// MARK: - Application Delegate

final class SuperspaceMetalAppDelegate: NSObject, NSApplicationDelegate {
    let config: LaunchConfig
    let launchStartTime: CFAbsoluteTime

    var window: FramelessSuperspaceWindow?
    var metalView: MetalWorkspaceView?
    var state: WorkspaceState?
    var client: SuperspaceClient?
    var coldStartupMs: Double = 0

    init(config: LaunchConfig, launchStartTime: CFAbsoluteTime) {
        self.config = config
        self.launchStartTime = launchStartTime
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMinimalMenu()

        guard let device = MTLCreateSystemDefaultDevice() else {
            fputs("Error: No Metal GPU device available.\n", stderr)
            NSApp.terminate(nil)
            return
        }

        guard let hostURL = URL(string: config.urlString) else {
            fputs("Error: Invalid URL \(config.urlString)\n", stderr)
            NSApp.terminate(nil)
            return
        }

        let wsState = WorkspaceState(hostURL: hostURL)
        wsState.showHud = config.showHud
        self.state = wsState

        do {
            let apiClient = try SuperspaceClient(baseURL: hostURL, stateDir: config.stateDir, state: wsState)
            self.client = apiClient
            apiClient.start(initialPairCode: config.pairCode)

            let win = FramelessSuperspaceWindow(contentRect: NSRect(x: 0, y: 0, width: config.width, height: config.height))
            let mView = try MetalWorkspaceView(frame: win.contentLayoutRect, device: device, state: wsState, client: apiClient)
            mView.launchStartTime = launchStartTime
            mView.autoresizingMask = [.width, .height]
            win.contentView = mView

            mView.onFirstFrame = { [weak self] ms in
                self?.coldStartupMs = ms
            }

            if config.benchmarkMode {
                mView.inHarnessMode = true
                mView.suppressOverlayComposer = true
                configureBenchmarkHarness(view: mView, state: wsState)
            } else if let capDir = config.captureDir {
                mView.inHarnessMode = true
                mView.suppressOverlayComposer = true
                configureCaptureHarness(view: mView, state: wsState, captureDir: capDir)
            }

            self.window = win
            self.metalView = mView

            // Show window cleanly; orderFrontRegardless ensures real WindowServer presentation timing in harnesses
            win.makeKeyAndOrderFront(nil)
            if !config.benchmarkMode && config.captureDir == nil {
                NSApp.activate(ignoringOtherApps: true)
            } else {
                win.orderFrontRegardless()
            }
        } catch {
            fputs("Initialization error: \(error.localizedDescription)\n", stderr)
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        metalView?.shutdown()
        client?.stop()
    }

    private func setupMinimalMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Quit Superspace Metal", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        // Standard Edit menu so AppKit routes ⌘Z / ⇧⌘Z / ⌘X / ⌘C / ⌘V / ⌘A natively into SkyComposerTextView
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Automated 120Hz Stress Benchmark + 0Hz Idle Suspension Verification

    private func configureBenchmarkHarness(view: MetalWorkspaceView, state: WorkspaceState) {
        state.showHud = false
        state.sceneMode = .webOSR
        let totalFrames = 420
        var finishedMotionPhase = false

        view.onTick = { [weak self] v, frame in
            guard let self, !finishedMotionPhase else { return nil }
            let now = CACurrentMediaTime()

            // Scripted 120Hz stress sequence:
            // 0..40: warmup split + live Chromium OSR + thread scroll
            // 40..120: continuous pinch-out gesture -> release with velocity into fullscreen over live Chromium OSR
            // 120..170: deck fan + Native Metal Tier-1 surface
            // 170..260: fullscreen Sky smoke across Vivid / White / Dark / Quad
            // 260..340: continuous pinch-in back to split + scroll momentum
            // 340..420: rapid interruptible pinch reversals
            switch frame {
            case 20:
                state.scrollSpring.animate(to: min(state.threadMaxScrollY, 160))
            case 40:
                state.expansionSpring.beginGesture(timestamp: now)
            case 41...95:
                state.expansionSpring.trackGesture(delta: 0.014, timestamp: now)
            case 96:
                _ = state.expansionSpring.endGesture()
            case 145:
                state.toggleDeckFan()
            case 160:
                state.sceneMode = .nativeSurface
            case 175:
                state.sceneMode = .white
            case 205:
                state.sceneMode = .dark
            case 235:
                state.sceneMode = .quad
            case 260:
                state.sceneMode = .webOSR
                state.expansionSpring.beginGesture(timestamp: now)
            case 261...310:
                state.expansionSpring.trackGesture(delta: -0.015, timestamp: now)
            case 311:
                _ = state.expansionSpring.endGesture()
            case 345:
                state.expansionSpring.animate(to: 1.0, impulseVelocity: 3.5)
            case 362:
                // Mid-flight reversal (proves velocity-preserving spring stability)
                state.expansionSpring.animate(to: 0.0)
            case 380:
                state.expansionSpring.animate(to: 1.0)
            default:
                break
            }

            if frame >= totalFrames {
                finishedMotionPhase = true
                // Snapshot active-motion telemetry before entering the 2-second calm 0Hz settle check
                let activeFrames = state.recentFrameIntervalsMs.sorted()
                let activePresented = state.recentPresentedIntervalsMs.sorted()
                let activeGpus = state.recentGpuTimesMs.sorted()
                let activeMem = currentProcessMemoryMB()
                let activeOSRFrames = v.renderer.osrBridge.frameCount

                // Transition cleanly into calm settled state and enable real 0Hz idle suspension
                state.sceneMode = .nativeSurface
                state.setFullscreen(false, immediate: true)
                state.setLightMode(false, immediate: true)
                state.skyCardsVisible = true
                state.skyCardsSpring.snap(to: 1.0)
                state.deckFanSpring.snap(to: 0.0)
                state.scrollSpring.snap(to: 0.0)
                state.artifactScrollSpring.snap(to: 0.0)
                state.livePhase = "idle"
                state.composerStatusNote = nil
                state.lastActivityWallTime = CFAbsoluteTimeGetCurrent()
                v.inHarnessMode = false

                // Verify true 0Hz idle suspension triggers during a 2.0-second calm settle check
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self else { return }
                    let finalOSRFrames = max(activeOSRFrames, v.renderer.osrBridge.frameCount)
                    self.printBenchmarkSummaryAndExit(
                        state: state,
                        frames: activeFrames,
                        presented: activePresented,
                        gpus: activeGpus,
                        mem: activeMem,
                        osrFramesReceived: finalOSRFrames
                    )
                }
            }
            return nil
        }
    }

    private func printBenchmarkSummaryAndExit(
        state: WorkspaceState,
        frames: [Double],
        presented: [Double],
        gpus: [Double],
        mem: MemoryStatsMB,
        osrFramesReceived: UInt64
    ) {
        func pct(_ arr: [Double], _ p: Double) -> Double {
            guard !arr.isEmpty else { return 0 }
            let idx = min(arr.count - 1, max(0, Int(Double(arr.count - 1) * p)))
            return arr[idx]
        }
        func r2(_ v: Double) -> Double { round(v * 100) / 100 }

        let avgFrame = frames.isEmpty ? 0 : frames.reduce(0, +) / Double(frames.count)
        let avgPresented = presented.isEmpty ? 0 : presented.reduce(0, +) / Double(presented.count)
        let avgGpu = gpus.isEmpty ? 0 : gpus.reduce(0, +) / Double(gpus.count)
        let displayMaxHz = NSScreen.main?.maximumFramesPerSecond ?? 60

        let report: [String: Any] = [
            "device": metalView?.renderer.device.name ?? "Apple GPU",
            "display_max_hz": displayMaxHz,
            "backing_scale": window?.backingScaleFactor ?? 2.0,
            "window_px": "\(Int(config.width * (window?.backingScaleFactor ?? 2.0)))x\(Int(config.height * (window?.backingScaleFactor ?? 2.0)))",
            "samples": frames.count,
            "presented_samples": presented.count,
            "cold_startup_ms": r2(coldStartupMs),
            "osr_frames_received": osrFramesReceived,
            "idle_suspended": state.isDisplaySuspended && state.idleSuspensionCount > 0,
            "idle_suspension_count": state.idleSuspensionCount,
            "frame_interval_ms": [
                "p50": r2(pct(frames, 0.50)),
                "p95": r2(pct(frames, 0.95)),
                "p99": r2(pct(frames, 0.99)),
                "avg": r2(avgFrame)
            ],
            "presented_interval_ms": [
                "p50": r2(pct(presented, 0.50)),
                "p95": r2(pct(presented, 0.95)),
                "p99": r2(pct(presented, 0.99)),
                "avg": r2(avgPresented)
            ],
            "gpu_exec_ms": [
                "p50": r2(pct(gpus, 0.50)),
                "p95": r2(pct(gpus, 0.95)),
                "p99": r2(pct(gpus, 0.99)),
                "avg": r2(avgGpu)
            ],
            "memory_mb": [
                "rss_mb": r2(mem.rssMB),
                "phys_footprint_mb": r2(mem.physFootprintMB)
            ]
        ]

        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }

    // MARK: - Deterministic Synthetic Retina Screenshot Capture Harness

    private func configureCaptureHarness(view: MetalWorkspaceView, state: WorkspaceState, captureDir: String) {
        state.showHud = false
        state.sceneMode = .webOSR
        let startWall = CFAbsoluteTimeGetCurrent()
        var readyFrame = -1
        var capturedCount = 0

        view.onTick = { [weak self] v, frame in
            guard let self else { return nil }
            let waited = CFAbsoluteTimeGetCurrent() - startWall

            // Wait cleanly for live synthetic data AND at least 1 live Chromium IOSurface frame (up to 4.0s)
            if readyFrame < 0 {
                let hasLiveData = (state.connected && !state.sessions.isEmpty && !state.entries.isEmpty) || waited > 2.5
                let hasOSRFrame = v.renderer.osrBridge.frameCount >= 1 || !v.renderer.osrBridge.isAvailable || waited > 4.0
                if hasLiveData && hasOSRFrame {
                    if !state.connected || state.sessions.isEmpty {
                        state.populateOfflineFallbackIfEmpty()
                    }
                    readyFrame = frame
                }
                return nil
            }

            let rel = frame - readyFrame
            switch rel {
            case 6:
                // 1. Split Stage — Markdown chat + Live Chromium IOSurface -> MTLTexture artifact
                state.setLightMode(false, immediate: true)
                state.setFullscreen(false, immediate: true)
                state.sceneMode = .webOSR
                state.elapsedTime = 4.2
                capturedCount += 1
                return "\(captureDir)/01-split-web-osr.png"

            case 10:
                // Expand to fullscreen & resize Chromium OSR cleanly to full window dimensions before snapping shot 2
                state.setLightMode(false, immediate: true)
                state.setFullscreen(true, immediate: true)
                state.skyCardsVisible = true
                state.skyCardsSpring.snap(to: 1.0)
                state.deckFanSpring.snap(to: 0.0)
                state.sceneMode = .webOSR
                v.renderer.osrBridge.updateViewportSize(
                    widthPt: Int(v.bounds.width.rounded()),
                    heightPt: Int(v.bounds.height.rounded()),
                    immediate: true
                )
                return nil

            case 36:
                // 2. Fullscreen Live Chromium IOSurface with Sky Smoke & Liquid Glass floating over live DOM
                state.setLightMode(false, immediate: true)
                state.setFullscreen(true, immediate: true)
                state.skyCardsVisible = true
                state.skyCardsSpring.snap(to: 1.0)
                state.deckFanSpring.snap(to: 0.0)
                state.sceneMode = .webOSR
                state.elapsedTime = 5.0
                capturedCount += 1
                return "\(captureDir)/02-fullscreen-sky-web-osr.png"

            case 44:
                // 3. Split Stage — Markdown chat + Native Metal Tier-1 Surface
                state.setLightMode(false, immediate: true)
                state.setFullscreen(false, immediate: true)
                state.sceneMode = .nativeSurface
                state.elapsedTime = 5.6
                capturedCount += 1
                return "\(captureDir)/03-split-native-surface.png"

            case 52:
                // 4. Mid-Transition Morph (t = 0.52) verifying fixed Z-order occlusion
                state.setLightMode(false, immediate: true)
                state.expansionSpring.snap(to: 0.52)
                state.skyCardsVisible = true
                state.skyCardsSpring.snap(to: 1.0)
                state.deckFanSpring.snap(to: 0.0)
                state.sceneMode = .webOSR
                state.elapsedTime = 6.1
                capturedCount += 1
                return "\(captureDir)/04-mid-morph.png"

            case 56:
                // Switch to a 2-turn demo session if available to showcase fanned 2-card Wallet deck on Quad stress
                if let twoTurn = state.sessions.first(where: { $0.title.contains("Footer links") }) {
                    self.client?.selectSession(twoTurn.id)
                }
                return nil

            case 68:
                // 5. Fullscreen Sky Smoke over Quad Stress shader (White + Vivid + Obsidian simultaneously)
                state.setLightMode(false, immediate: true)
                state.setFullscreen(true, immediate: true)
                state.skyCardsVisible = true
                state.skyCardsSpring.snap(to: 1.0)
                state.skyDeckFanned = true
                state.deckFanSpring.snap(to: 1.0)
                state.sceneMode = .quad
                state.elapsedTime = 6.8
                capturedCount += 1
                return "\(captureDir)/05-fullscreen-sky-quad.png"

            case 76:
                // 6. Split Stage — Light Nordic Daylight parity
                state.setLightMode(true, immediate: true)
                state.setFullscreen(false, immediate: true)
                state.skyDeckFanned = false
                state.deckFanSpring.snap(to: 0.0)
                state.sceneMode = .nativeSurface
                state.elapsedTime = 7.4
                capturedCount += 1
                return "\(captureDir)/06-split-light.png"

            case 82:
                print("Captured \(capturedCount) Retina PNG visual proofs to \(captureDir) (osr_frames_received=\(v.renderer.osrBridge.frameCount))")
                DispatchQueue.main.async {
                    NSApp.terminate(nil)
                }
                return nil

            default:
                return nil
            }
        }
    }
}

// MARK: - Process Entry

signal(SIGPIPE, SIG_IGN)
let launchStart = CFAbsoluteTimeGetCurrent()
let config = LaunchConfig.parse(CommandLine.arguments)
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = SuperspaceMetalAppDelegate(config: config, launchStartTime: launchStart)
app.delegate = delegate
app.run()
