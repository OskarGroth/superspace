import AppKit
import Metal
import Foundation
import Darwin
import SuperspaceCore

// MARK: - CLI Configuration

struct LaunchConfig {
    var urlString: String = "http://localhost:4317"
    var hasExplicitHostURL: Bool = false
    var stateDir: String? = ProcessInfo.processInfo.environment["SUPERSPACE_STATE_DIR"]
    var pairCode: String? = nil
    var showHud: Bool = false
    var showMenuBar: Bool = false
    var startInOSSpace: Bool = false
    var afterTCCRestart: Bool = false
    var benchmarkMode: Bool = false
    var verifyAXMode: Bool = false
    var demoMode: Bool = false
    var captureDir: String? = nil
    var recordDemoDir: String? = nil
    var scaleOverride: CGFloat? = nil
    var width: CGFloat = 1360
    var height: CGFloat = 860

    static func parse(_ args: [String]) -> LaunchConfig {
        var cfg = LaunchConfig()
        var explicitURL: String? = nil
        var customWidth = false
        var customHeight = false
        var i = 1
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--url=") {
                explicitURL = String(a.dropFirst("--url=".count))
            } else if a.hasPrefix("--host=") {
                explicitURL = String(a.dropFirst("--host=".count))
            } else if a.hasPrefix("--state-dir=") {
                cfg.stateDir = String(a.dropFirst("--state-dir=".count))
            } else if a.hasPrefix("--benchmark=") {
                cfg.benchmarkMode = true
            } else if a.hasPrefix("--capture-dir=") {
                cfg.captureDir = String(a.dropFirst("--capture-dir=".count))
            } else if a.hasPrefix("--record-demo=") {
                cfg.recordDemoDir = String(a.dropFirst("--record-demo=".count))
            } else {
                switch a {
                case "--url", "--host":
                    if i + 1 < args.count { explicitURL = args[i + 1]; i += 1 }
                case "--state-dir":
                    if i + 1 < args.count { cfg.stateDir = args[i + 1]; i += 1 }
                case "--pair":
                    if i + 1 < args.count { cfg.pairCode = args[i + 1]; i += 1 }
                case "--hud":
                    cfg.showHud = true
                case "--show-menubar":
                    cfg.showMenuBar = true
                case "--os-space":
                    cfg.startInOSSpace = true
                case PermissionCoachModel.afterTCCRestartFlag:
                    cfg.afterTCCRestart = true
                case "--benchmark":
                    cfg.benchmarkMode = true
                case "--verify-ax":
                    cfg.verifyAXMode = true
                case "--demo", "--demo-approval":
                    cfg.demoMode = true
                case "--capture-dir":
                    if i + 1 < args.count { cfg.captureDir = args[i + 1]; i += 1 }
                case "--record-demo":
                    if i + 1 < args.count { cfg.recordDemoDir = args[i + 1]; i += 1 }
                case "--scale":
                    if i + 1 < args.count, let v = Double(args[i + 1]), v >= 1.0 && v <= 3.0 {
                        cfg.scaleOverride = CGFloat(v)
                        i += 1
                    }
                case "--width":
                    if i + 1 < args.count, let v = Double(args[i + 1]) {
                        cfg.width = CGFloat(v)
                        customWidth = true
                        i += 1
                    }
                case "--height":
                    if i + 1 < args.count, let v = Double(args[i + 1]) {
                        cfg.height = CGFloat(v)
                        customHeight = true
                        i += 1
                    }
                default:
                    break
                }
            }
            i += 1
        }
        // Single-source-of-truth harness detection shared with `SuperspaceClient.cliRequestsDemoMode`.
        if SuperspaceClient.cliRequestsDemoMode(arguments: args) {
            cfg.demoMode = true
        }
        let isHarness = cfg.benchmarkMode || cfg.verifyAXMode || cfg.demoMode || cfg.captureDir != nil || cfg.recordDemoDir != nil
        let envURL = ProcessInfo.processInfo.environment["SUPERSPACE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyEnvURL = (envURL?.isEmpty == false) ? envURL : nil
        cfg.hasExplicitHostURL = (explicitURL != nil || nonEmptyEnvURL != nil)
        let trimmedStateDir = cfg.stateDir?.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.stateDir = (trimmedStateDir?.isEmpty == false) ? trimmedStateDir : nil
        cfg.urlString = explicitURL
            ?? nonEmptyEnvURL
            ?? (isHarness ? nil : SuperspaceClient.readSavedDesktopTargetURL(stateDir: cfg.stateDir))
            ?? "http://localhost:4317"
        // Default `--record-demo` to 1280×800 (16:10) unless caller specifies explicit dimensions
        if cfg.recordDemoDir != nil {
            if !customWidth { cfg.width = 1280 }
            if !customHeight { cfg.height = 800 }
        }
        return cfg
    }
}

// MARK: - Application Delegate

final class SuperspaceAppDelegate: NSObject, NSApplicationDelegate {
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

        let rawURLString = config.urlString
        let cleanOriginString = PairHostSheetState.sanitizeHostOrigin(rawURLString)
        guard !cleanOriginString.isEmpty, let hostURL = URL(string: cleanOriginString) else {
            // SECURITY (P1-3): Never print raw launch URLs to stderr — they may carry `#pair=` / `#pair-code=` credentials!
            fputs("Error: Invalid host URL (credentials redacted)\n", stderr)
            NSApp.terminate(nil)
            return
        }
        // SECURITY (P1-2): If launch URL carried an embedded `#pair=` / `#pair-code=` fragment,
        // extract it strictly as an initial pair secret and NEVER leave it in `state.hostURL`!
        let effectiveInitialPairCode: String? = config.pairCode
            ?? PairHostSheetState.extractPairToken(from: rawURLString)
            ?? PairHostSheetState.extractDirectKey(from: rawURLString)

        let wsState = WorkspaceState(hostURL: hostURL, demoMode: config.verifyAXMode)
        wsState.showHud = config.showHud
        if config.showMenuBar {
            wsState.menuBarPinnedOpen = true
            wsState.syncMenuBarSpring(immediate: true)
        }
        let isAutomatedHarness = config.benchmarkMode || config.verifyAXMode || config.demoMode || config.captureDir != nil || config.recordDemoDir != nil
        let harnessTempDir: URL? = (isAutomatedHarness && config.stateDir == nil)
            ? FileManager.default.temporaryDirectory
                .appendingPathComponent("superspace-harness-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            : nil
        let effectiveStateDir: String? = config.stateDir ?? harnessTempDir?.path
        // Automated harnesses run strictly offline unless the caller explicitly passed a target `--url` (e.g. throwaway demo host).
        let runOfflineOnly = config.verifyAXMode || (isAutomatedHarness && !config.hasExplicitHostURL)
        let isolatedPrefsURL: URL? = AppPreferences.preferencesFileURL(stateDir: effectiveStateDir)
        if !isAutomatedHarness {
            let savedPrefs = AppPreferences.load(from: isolatedPrefsURL)
            wsState.ambientOrbMode = savedPrefs.ambientOrbMode
            wsState.ambientAnchorNormX = savedPrefs.ambientAnchorNormX
            wsState.ambientAnchorNormY = savedPrefs.ambientAnchorNormY
            wsState.ambientOrbPositionsByDisplay = savedPrefs.ambientOrbPositionsByDisplay ?? [:]
            wsState.fiveFingerSpaceGesture = savedPrefs.fiveFingerSpaceGesture
            wsState.autoCheckUpdates = savedPrefs.autoCheckUpdates
            wsState.preferencesParked = AppPreferences.hasParkedPreferences(for: isolatedPrefsURL)
            wsState.wakeWordEnabled = savedPrefs.wakeWordEnabled
            wsState.wakePhrase = savedPrefs.wakePhrase
            wsState.voiceAutoSend = savedPrefs.voiceAutoSend
            wsState.voiceHoldToTalkEnabled = savedPrefs.voiceHoldToTalkEnabled
            wsState.voiceReplyMode = savedPrefs.voiceReplyMode
            wsState.voiceReplyPersona = savedPrefs.voiceReplyPersona
            wsState.setLightMode(savedPrefs.lightMode, immediate: true)
            wsState.setPaletteContrast(savedPrefs.paletteContrast, immediate: true)
            wsState.setCompanionEyeColor(savedPrefs.companionEyeColor)
            // Companion Orb glass finish now adapts automatically to theme & live backdrop atmosphere
            wsState.companionExpressivity = savedPrefs.companionExpressivity
            wsState.companionIdleStyle = savedPrefs.companionIdleStyle
            wsState.backdropConfig.style = savedPrefs.backdropStyle
            if let savedEnv = savedPrefs.backdropEnvironment {
                wsState.backdropConfig.environment = savedEnv
                wsState.hasLocalEnvironmentPreference = true
            }
            if config.startInOSSpace || savedPrefs.presentationMode == .osPlane {
                wsState.setPresentationMode(.osPlane, summoned: true, immediate: true)
            }
        } else if config.startInOSSpace {
            wsState.setPresentationMode(.osPlane, summoned: true, immediate: true)
        }
        self.state = wsState

        do {
            let apiClient = try SuperspaceClient(
                baseURL: hostURL,
                stateDir: effectiveStateDir,
                state: wsState,
                offlineOnly: runOfflineOnly
            )
            self.client = apiClient
            if !runOfflineOnly {
                apiClient.start(initialPairCode: effectiveInitialPairCode)
            }

            let startInOSPlane = (wsState.presentationMode == .osPlane && !isAutomatedHarness)
            let win = FramelessSuperspaceWindow(
                contentRect: NSRect(x: 0, y: 0, width: config.width, height: config.height),
                startInOSPlane: startInOSPlane
            )
            let mView = try MetalWorkspaceView(frame: win.contentLayoutRect, device: device, state: wsState, client: apiClient)
            mView.controller.preferencesURL = isolatedPrefsURL
            mView.launchStartTime = launchStartTime
            mView.autoresizingMask = [.width, .height]
            win.contentView = mView

            mView.onFirstFrame = { [weak self] ms in
                self?.coldStartupMs = ms
            }

            if let scaleOverride = config.scaleOverride {
                mView.backingScaleOverride = scaleOverride
                mView.metalLayer.contentsScale = scaleOverride
            }

            if config.verifyAXMode {
                mView.inHarnessMode = true
                mView.suppressOverlayComposer = true
                self.window = win
                self.metalView = mView
                win.makeKeyAndOrderFront(nil)
                let failures = WorkspaceAccessibilityBridge.verifyAllSecondaryFieldsAndFocus(on: mView)
                if failures.isEmpty {
                    print("[AX VERIFY] PASS: all 10 secondary text fields, secure pairCode invariants, keyboard-focused button, and composer AXTextArea verified cleanly.")
                    fflush(stdout)
                    mView.shutdown()
                    apiClient.stop()
                    exit(0)
                } else {
                    for f in failures {
                        fputs("[AX VERIFY] FAIL: \(f)\n", stderr)
                    }
                    fflush(stderr)
                    mView.shutdown()
                    apiClient.stop()
                    exit(1)
                }
            } else if config.benchmarkMode {
                mView.inHarnessMode = true
                mView.suppressOverlayComposer = true
                configureBenchmarkHarness(view: mView, state: wsState)
            } else if let capDir = config.captureDir {
                mView.inHarnessMode = true
                mView.suppressOverlayComposer = true
                configureCaptureHarness(view: mView, state: wsState, captureDir: capDir)
            } else if let demoDir = config.recordDemoDir {
                mView.inHarnessMode = true
                mView.suppressOverlayComposer = true
                mView.isRecordingDemo = true
                configureRecordDemoHarness(view: mView, state: wsState, framesDir: demoDir)
            }

            self.window = win
            self.metalView = mView

            // Show window cleanly; orderFrontRegardless ensures real WindowServer presentation timing in harnesses
            win.makeKeyAndOrderFront(nil)
            if !config.benchmarkMode && config.captureDir == nil && config.recordDemoDir == nil {
                NSApp.activate(ignoringOtherApps: true)
                mView.activateAfterLaunch()
                if config.afterTCCRestart && !isAutomatedHarness {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak mView] in
                        mView?.openDesktopPermissionsCoach()
                    }
                }
            } else {
                win.orderFrontRegardless()
            }
        } catch {
            fputs("Initialization error: \(error.localizedDescription)\n", stderr)
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let state, state.presentationMode == .osPlane && !state.isSummonedTarget {
            metalView?.controller.handle(action: .toggleSpaceSummon)
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        metalView?.activateAfterLaunch()
        return true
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
        let checkUpdatesItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdatesMenuAction(_:)),
            keyEquivalent: ""
        )
        checkUpdatesItem.target = self
        appMenu.addItem(checkUpdatesItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Hide Superspace", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthersItem = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Superspace", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        // Standard Edit menu so AppKit routes ⌘Z / ⇧⌘Z / ⌘X / ⌘C / ⌘V / ⌘A natively into MetalWorkspaceView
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

        // Standard macOS Window menu
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func checkForUpdatesMenuAction(_ sender: Any?) {
        metalView?.controller.executePaletteCommand(.checkForUpdates)
    }

    // MARK: - Automated 120Hz Stress Benchmark (Phase 1 OSR-Asleep + 0Hz Idle + Phase 2 On-Demand OSR Wake)

    private func configureBenchmarkHarness(view: MetalWorkspaceView, state: WorkspaceState) {
        state.showHud = false
        // Phase 1: Strictly OSR-asleep multi-slot native stage ([.diffs, .surface])
        state.companionSlots = [.diffs, .surface]
        state.activeFullscreenSlotIndex = 0
        state.sceneMode = .nativeSurface
        if state.sessionChanges == nil {
            state.sessionChanges = WorkspaceState.offlineSyntheticChanges
            state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
        }

        let totalFrames = 420
        var finishedMotionPhase = false

        view.onTick = { [weak self] v, frame in
            guard let self, !finishedMotionPhase else { return nil }
            let now = CACurrentMediaTime()

            // Phase 1 scripted 120Hz stress sequence (OSR strictly asleep!):
            // 0..40: multi-slot [.diffs, .surface] + thread & diff scroll
            // 40..120: continuous pinch-out gesture -> velocity release into fullscreen over Diffs + Sky Smoke
            // 120..200: deck fan + switch fullscreen slot to Tier-1 Surface
            // 200..280: pinch-in back to split + scroll momentum + light/dark morph
            // 280..420: rapid interruptible pinch reversals exercising scissored Dual-Kawase blur
            switch frame {
            case 20:
                state.scrollSpring.animate(to: min(state.threadMaxScrollY, 140))
                state.diffScrollSpring.animate(to: min(state.diffMaxScrollY, 80))
            case 40:
                state.expansionSpring.beginGesture(timestamp: now)
            case 41...95:
                state.expansionSpring.trackGesture(delta: 0.014, timestamp: now)
            case 96:
                _ = state.expansionSpring.endGesture()
            case 145:
                state.toggleDeckFan()
            case 170:
                state.activeFullscreenSlotIndex = 1 // Tier-1 Native Surface fullscreen
            case 205:
                state.setLightMode(true)
            case 235:
                state.setLightMode(false)
            case 260:
                state.expansionSpring.beginGesture(timestamp: now)
            case 261...310:
                state.expansionSpring.trackGesture(delta: -0.015, timestamp: now)
            case 311:
                _ = state.expansionSpring.endGesture()
            case 345:
                state.expansionSpring.animate(to: 1.0, impulseVelocity: 3.5)
            case 362:
                state.expansionSpring.animate(to: 0.0)
            case 380:
                state.expansionSpring.animate(to: 1.0)
            default:
                break
            }

            if frame >= totalFrames {
                finishedMotionPhase = true
                // Snapshot Phase 1 active-motion telemetry while Chromium OSR is strictly asleep!
                let activeFrames = state.recentFrameIntervalsMs.sorted()
                let activePresented = state.recentPresentedIntervalsMs.sorted()
                let activeGpus = state.recentGpuTimesMs.sorted()
                let memAsleep = currentProcessMemoryMB()
                let osrAsleepDuringPhase1 = !v.osrBridge.isRunning

                // Transition cleanly into calm settled split state and enable real 0Hz idle suspension
                state.companionSlots = [.diffs, .surface]
                state.snapSpaceSlotTransitions()
                state.activeFullscreenSlotIndex = 0
                state.sceneMode = .nativeSurface
                state.setFullscreen(false, immediate: true)
                state.setLightMode(false, immediate: true)
                state.skyCardsVisible = true
                state.skyCardsSpring.snap(to: 1.0)
                state.deckFanSpring.snap(to: 0.0)
                state.scrollSpring.snap(to: 0.0)
                state.artifactScrollSpring.snap(to: 0.0)
                state.diffScrollSpring.snap(to: 0.0)
                state.livePhase = "idle"
                state.composerStatusNote = nil
                state.allowLivingBackdropIdleSuspend = true
                state.lastActivityWallTime = CFAbsoluteTimeGetCurrent()
                v.inHarnessMode = false

                // 1.8s calm settle verification -> confirm true 0Hz idle suspension
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                    guard let self else { return }
                    let idleSuspended = state.isDisplaySuspended && state.idleSuspensionCount > 0
                    let idleCount = state.idleSuspensionCount

                    // Phase 2: On-demand Chromium OSR wake verification (toggle `.web` on, wait up to 4s for IOSurface frames)
                    v.inHarnessMode = true
                    state.toggleCompanionSlot(.web)
                    v.syncOSRLifecycle()
                    v.requestRender()

                    let phase2Start = CFAbsoluteTimeGetCurrent()
                    func pollOSRWake() {
                        let elapsed = CFAbsoluteTimeGetCurrent() - phase2Start
                        let osrFrames = v.osrBridge.frameCount
                        if osrFrames > 0 || elapsed >= 4.0 {
                            // Toggle `.web` off and clean up
                            state.setPrimarySlot(.surface)
                            v.syncOSRLifecycle()
                            self.printBenchmarkSummaryAndExit(
                                state: state,
                                frames: activeFrames,
                                presented: activePresented,
                                gpus: activeGpus,
                                memAsleep: memAsleep,
                                osrAsleepDuringPhase1: osrAsleepDuringPhase1,
                                idleSuspended: idleSuspended,
                                idleCount: idleCount,
                                osrFramesReceived: osrFrames
                            )
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                pollOSRWake()
                            }
                        }
                    }
                    pollOSRWake()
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
        memAsleep: MemoryStatsMB,
        osrAsleepDuringPhase1: Bool,
        idleSuspended: Bool,
        idleCount: Int,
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
            "atlas_reset_count": metalView?.renderer.activeAtlasResetCount ?? 0,
            "cached_glyph_count": metalView?.renderer.activeCachedGlyphCount ?? 0,
            "virtualized_chat_blocks": metalView?.renderer.chatVirtualizer.blocks.count ?? 0,
            "osr_asleep_phase1": osrAsleepDuringPhase1,
            "osr_frames_received": osrFramesReceived,
            "idle_suspended": idleSuspended,
            "idle_suspension_count": idleCount,
            "rss_mb_osr_asleep": r2(memAsleep.rssMB),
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
                "rss_mb": r2(memAsleep.rssMB),
                "phys_footprint_mb": r2(memAsleep.physFootprintMB)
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

    // MARK: - Deterministic Synthetic Retina Screenshot Capture Harness (6 Visual Proofs)

    private func configureCaptureHarness(view: MetalWorkspaceView, state: WorkspaceState, captureDir: String) {
        state.showHud = false
        state.companionSlots = [.diffs, .terminal]
        state.activeFullscreenSlotIndex = 0
        state.sceneMode = .nativeSurface
        let startWall = CFAbsoluteTimeGetCurrent()
        var readyFrame = -1
        var capturedCount = 0
        var terminalSeeded = false
        var osrStartedForShot4 = false
        var shot4ReadyFrame = -1

        view.onTick = { [weak self] v, frame in
            guard let self else { return nil }
            let waited = CFAbsoluteTimeGetCurrent() - startWall

            // Wait cleanly for live synthetic demo data (up to 2.8s)
            if readyFrame < 0 {
                let hasLiveData = (state.connected && !state.sessions.isEmpty && !state.entries.isEmpty) || waited > 2.8
                if hasLiveData {
                    if !state.connected || state.sessions.isEmpty {
                        state.populateOfflineFallbackIfEmpty()
                    }
                    if state.sessionChanges == nil || (state.sessionChanges?.files.isEmpty ?? true) {
                        state.sessionChanges = WorkspaceState.offlineSyntheticChanges
                        state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
                    }
                    if !terminalSeeded {
                        terminalSeeded = true
                        // Seed crisp ANSI terminal session output so shot 1 displays an authentic interactive shell
                        let sampleANSI =
                            "\u{1B}[38;2;130;178;236msuper@macbook\u{1B}[0m \u{1B}[38;2;132;214;170m~/superspace\u{1B}[0m \u{1B}[90m(feat/macos-native-flagship)\u{1B}[0m\r\n" +
                            "\u{1B}[1;36m❯\u{1B}[0m git status -sb\r\n" +
                            "\u{1B}[32m## feat/macos-native-flagship\u{1B}[0m\r\n" +
                            " \u{1B}[33mM\u{1B}[0m apps/macos/Sources/SuperspaceMetal/MetalRenderer.swift\r\n" +
                            " \u{1B}[33mM\u{1B}[0m apps/macos/Sources/SuperspaceMetal/AppWindow.swift\r\n" +
                            " \u{1B}[32mA\u{1B}[0m apps/macos/Sources/SuperspaceMetal/NativeTerminalPTY.swift\r\n" +
                            "\r\n" +
                            "\u{1B}[1;36m❯\u{1B}[0m ./apps/macos/build.sh\r\n" +
                            "\u{1B}[90m[1/3]\u{1B}[0m Compiling Swift release binary...\r\n" +
                            "\u{1B}[90m[2/3]\u{1B}[0m Precompiling Shaders.metallib via xcrun metal...\r\n" +
                            "\u{1B}[90m[3/3]\u{1B}[0m Building iosurface_sender.node...\r\n" +
                            "\u{1B}[32m✓ Build complete (0 warnings · 120Hz Metal ready)\u{1B}[0m\r\n" +
                            "\r\n" +
                            "\u{1B}[1;36m❯\u{1B}[0m "
                        v.terminalPTY.feedRemoteOutput(Data(sampleANSI.utf8))
                        state.terminalFocused = true
                    }
                    readyFrame = frame
                }
                return nil
            }

            let rel = frame - readyFrame

            // 1. Split multi-slot: Markdown Chat + Syntax-Highlighted Diffs + Native GPU Terminal PTY
            if rel == 8 {
                state.setLightMode(false, immediate: true)
                state.setFullscreen(false, immediate: true)
                state.companionSlots = [.diffs, .terminal]
                state.snapSpaceSlotTransitions()
                state.activeFullscreenSlotIndex = 0
                state.terminalFocused = true
                state.elapsedTime = 4.2
                capturedCount += 1
                return "\(captureDir)/01-multislot-diffs-terminal.png"
            }

            // Prepare shot 2: Select live `Archive old orders` `needs-you` demo session!
            if rel == 12 {
                state.terminalFocused = false
                state.companionSlots = [.diffs]
                state.snapSpaceSlotTransitions()
                state.activeFullscreenSlotIndex = 0
                let approvalSession = state.sessions.first(where: { $0.title.localizedCaseInsensitiveContains("Archive old orders") })
                    ?? state.sessions.first(where: { $0.pendingCount > 0 || $0.status == "waiting" })
                if let approvalSession {
                    self.client?.selectSession(approvalSession.id)
                }
                return nil
            }

            // 2. Floating Liquid Glass Approval Card over live `Archive old orders` demo session
            if rel == 30 {
                // Ensure a realistic pending approval card is visible if demo host session hasn't streamed it yet
                if state.pendingRequests.isEmpty {
                    state.pendingRequests = [
                        PendingRequestModel(
                            requestId: "capture-req-archive",
                            kind: "permission",
                            toolName: "Bash",
                            title: "Archive orders older than 2024",
                            description: "Runs the database archival script with explicit review.",
                            blockedPath: nil,
                            decisionReason: "Shell execution requires explicit approval",
                            defaultToNo: true,
                            suppressAlwaysAllowRule: true,
                            canCancelTurn: true,
                            ended: false,
                            revision: "cap-rev-1",
                            plan: nil,
                            sessionRule: nil,
                            alwaysRule: nil,
                            inputSummary: "node scripts/archive-orders.mjs --before 2024-01-01 --apply",
                            questions: []
                        )
                    ]
                    state.livePendingCount = 1
                }
                if state.sessionChanges == nil || (state.sessionChanges?.files.isEmpty ?? true) {
                    state.sessionChanges = WorkspaceState.offlineSyntheticChanges
                    state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
                }
                state.setLightMode(false, immediate: true)
                state.setFullscreen(false, immediate: true)
                state.elapsedTime = 4.8
                capturedCount += 1
                return "\(captureDir)/02-approval-liquid-glass.png"
            }

            // Prepare shot 3: Switch back to a clean session + Tier-1 Native Surface with all blocks
            if rel == 34 {
                state.pendingRequests = []
                state.livePendingCount = 0
                if let cleanSession = state.sessions.first(where: { $0.pendingCount == 0 && !$0.title.localizedCaseInsensitiveContains("Archive old orders") }) {
                    self.client?.selectSession(cleanSession.id)
                }
                state.companionSlots = [.surface]
                state.snapSpaceSlotTransitions()
                state.activeFullscreenSlotIndex = 0
                state.sceneMode = .nativeSurface
                state.selectedArtifactId = WorkspaceState.defaultNativeSurface.id
                if !state.spaceArtifacts.contains(where: { $0.id == WorkspaceState.defaultNativeSurface.id }) {
                    state.spaceArtifacts.insert(WorkspaceState.defaultNativeSurface, at: 0)
                }
                return nil
            }

            // 3. Tier-1 Declarative Native Surface (metrics, bars, compare, steps, code, actions)
            if rel == 48 {
                state.setLightMode(false, immediate: true)
                state.setFullscreen(false, immediate: true)
                state.companionSlots = [.surface]
                state.snapSpaceSlotTransitions()
                state.activeFullscreenSlotIndex = 0
                state.sceneMode = .nativeSurface
                state.selectedArtifactId = WorkspaceState.defaultNativeSurface.id
                state.elapsedTime = 5.4
                capturedCount += 1
                return "\(captureDir)/03-native-tier1-surface.png"
            }

            // Prepare shot 4: On-demand Chromium OSR live web artifact in fullscreen under Sky Smoke glass!
            if rel == 52 && !osrStartedForShot4 {
                osrStartedForShot4 = true
                state.companionSlots = [.web]
                state.snapSpaceSlotTransitions()
                state.activeFullscreenSlotIndex = 0
                state.sceneMode = .webOSR
                state.setLightMode(false, immediate: true)
                state.setFullscreen(true, immediate: true)
                state.skyCardsVisible = true
                state.skyCardsSpring.snap(to: 1.0)
                state.deckFanSpring.snap(to: 0.0)
                v.syncOSRLifecycle()
                v.osrBridge.updateViewportSize(
                    widthPt: Int(v.bounds.width.rounded()),
                    heightPt: Int(v.bounds.height.rounded()),
                    immediate: true
                )
                return nil
            }

            // Wait dynamically for live Chromium IOSurface frame before snapping shot 4 (up to 4s)
            if osrStartedForShot4 && shot4ReadyFrame < 0 {
                if v.osrBridge.frameCount >= 2 || (rel > 52 && waited > 8.5) {
                    shot4ReadyFrame = frame
                }
                return nil
            }

            if shot4ReadyFrame > 0 {
                let post = frame - shot4ReadyFrame
                switch post {
                case 8:
                    // 4. Fullscreen Live Chromium IOSurface Web Artifact under Sky Smoke glass
                    state.setLightMode(false, immediate: true)
                    state.setFullscreen(true, immediate: true)
                    state.skyCardsVisible = true
                    state.skyCardsSpring.snap(to: 1.0)
                    state.deckFanSpring.snap(to: 0.0)
                    state.companionSlots = [.web]
                state.snapSpaceSlotTransitions()
                    state.activeFullscreenSlotIndex = 0
                    state.sceneMode = .webOSR
                    state.elapsedTime = 6.2
                    capturedCount += 1
                    return "\(captureDir)/04-fullscreen-sky-web-osr.png"

                case 16:
                    // 5. 120Hz Mid-Morph Expansion (t = 0.52) over Diffs with Z-layered Sky Overlay
                    if state.sessionChanges == nil || (state.sessionChanges?.files.isEmpty ?? true) {
                        state.sessionChanges = WorkspaceState.offlineSyntheticChanges
                        state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
                    }
                    state.setLightMode(false, immediate: true)
                    state.companionSlots = [.diffs]
                state.snapSpaceSlotTransitions()
                    state.activeFullscreenSlotIndex = 0
                    state.sceneMode = .nativeSurface
                    state.expansionSpring.snap(to: 0.52)
                    state.skyCardsVisible = true
                    state.skyCardsSpring.snap(to: 1.0)
                    state.deckFanSpring.snap(to: 0.0)
                    state.elapsedTime = 6.8
                    v.syncOSRLifecycle()
                    capturedCount += 1
                    return "\(captureDir)/05-mid-morph-diffs.png"

                case 24:
                    // 6. Light Nordic Daylight Parity (Split Chat + Tier-1 Native Surface)
                    state.setLightMode(true, immediate: true)
                    state.setFullscreen(false, immediate: true)
                    state.companionSlots = [.diffs, .surface]
                    state.snapSpaceSlotTransitions()
                    state.activeFullscreenSlotIndex = 0
                    state.sceneMode = .nativeSurface
                    state.selectedArtifactId = WorkspaceState.defaultNativeSurface.id
                    state.elapsedTime = 7.4
                    capturedCount += 1
                    return "\(captureDir)/06-split-light-parity.png"

                case 30:
                    // 7. Liquid Glass `⌘K` Command Palette over Multi-Slot Obsidian Stage
                    state.setLightMode(false, immediate: true)
                    state.setFullscreen(false, immediate: true)
                    state.companionSlots = [.diffs, .terminal]
                state.snapSpaceSlotTransitions()
                    state.activeFullscreenSlotIndex = 0
                    state.terminalFocused = false
                    v.renderer.commandPalette.open(state: state)
                    v.renderer.commandPalette.moveSelection(delta: 1)
                    state.elapsedTime = 8.0
                    capturedCount += 1
                    return "\(captureDir)/07-command-palette.png"

                case 36:
                    // 8. Open-Canvas Settings Surface (Contours/Void/Aurora + Environments + Super Mode)
                    v.renderer.commandPalette.close()
                    state.setLightMode(false, immediate: true)
                    state.setFullscreen(false, immediate: true)
                    state.companionSlots = [.settings]
                    state.snapSpaceSlotTransitions()
                    state.activeFullscreenSlotIndex = 0
                    state.settingsScrollSpring.snap(to: 0)
                    state.elapsedTime = 8.4
                    capturedCount += 1
                    return "\(captureDir)/08-settings-surface.png"

                case 42:
                    // 9. De-Slopped New Session Liquid Glass Sheet with Inline Directory Browser
                    state.companionSlots = [.diffs]
                    state.snapSpaceSlotTransitions()
                    state.newSessionSheet.isOpen = true
                    state.newSessionSheet.folders = [
                        "/Users/demo/Backdrop",
                        "/Users/demo/Sensei3",
                        "/Users/demo/superspace",
                        "/Users/demo/mintly",
                        "/Users/demo/acme-app",
                        "/Users/demo/field-notes"
                    ]
                    state.newSessionSheet.selectedFolderIndex = 0
                    state.newSessionSheet.folderBrowserOpen = true
                    state.newSessionSheet.folderSearchQuery = ""
                    state.newSessionSheet.folderHighlightIndex = 2
                    state.newSessionSheet.selectedBackendIndex = 0
                    state.newSessionSheet.selectedModeIndex = 0
                    state.elapsedTime = 8.8
                    capturedCount += 1
                    return "\(captureDir)/09-new-session-modal.png"

                case 48:
                    // 10. Ambient Floating Sky over transparent OS Plane (Sky Capsule + Pearl Orb + Approval Card)
                    state.newSessionSheet.isOpen = false
                    state.setLightMode(false, immediate: true)
                    state.setFullscreen(false, immediate: true)
                    state.ambientAutoTuck = false
                    state.setPresentationMode(.osPlane, summoned: false, immediate: true)
                    state.pendingRequests = [
                        PendingRequestModel(
                            requestId: "capture-ambient-req",
                            kind: "permission",
                            toolName: "Bash",
                            title: "Run staging schema migration",
                            description: "Applies migration 0042 against staging Postgres.",
                            blockedPath: nil,
                            decisionReason: "Shell execution requires explicit approval",
                            defaultToNo: false,
                            suppressAlwaysAllowRule: true,
                            canCancelTurn: true,
                            ended: false,
                            revision: "cap-ambient-1",
                            plan: nil,
                            sessionRule: nil,
                            alwaysRule: nil,
                            inputSummary: "npm run db:migrate -- --env=staging",
                            questions: []
                        )
                    ]
                    state.livePendingCount = 1
                    state.elapsedTime = 9.2
                    capturedCount += 1
                    return "\(captureDir)/10-ambient-floating-sky.png"

                case 54:
                    // 11. Flush Atmospheric Glass Top Ribbon (Window Mode, Revealed)
                    state.pendingRequests = []
                    state.livePendingCount = 0
                    if let firstId = state.sessions.first?.id {
                        state.activeSessionId = firstId
                    }
                    state.setPresentationMode(.window, summoned: true, immediate: true)
                    state.setLightMode(false, immediate: true)
                    state.setFullscreen(false, immediate: true)
                    state.companionSlots = [.diffs, .surface]
                    state.snapSpaceSlotTransitions()
                    state.activeFullscreenSlotIndex = 0
                    state.safeArea = .zero
                    state.menuBarPinnedOpen = true
                    state.syncMenuBarSpring(immediate: true)
                    state.elapsedTime = 9.6
                    capturedCount += 1
                    return "\(captureDir)/11-vision-menubar-revealed.png"

                case 60:
                    // 12. Vision AI Menu Bar Strip in Full-Bleed OS Space (below simulated MBP 32pt Notch Safe Area)
                    state.setPresentationMode(.osPlane, summoned: true, immediate: true)
                    state.setLightMode(false, immediate: true)
                    state.setFullscreen(false, immediate: true)
                    state.companionSlots = [.diffs, .terminal]
                    state.snapSpaceSlotTransitions()
                    state.safeArea = SafeAreaInsets(
                        top: 32,
                        topCutoutRectPt: CGRect(x: Double(config.width - 185) * 0.5, y: 0, width: 185, height: 32)
                    )
                    state.menuBarPinnedOpen = true
                    state.showHud = true
                    state.syncMenuBarSpring(immediate: true)
                    state.elapsedTime = 10.0
                    capturedCount += 1
                    return "\(captureDir)/12-vision-menubar-os-space-notch.png"

                case 64:
                    // 13. Multi-Agent Constellation (Dark Obsidian, live working + amber needs-you + Goal)
                    state.showHud = false
                    state.menuBarPinnedOpen = false
                    state.syncMenuBarSpring(immediate: true)
                    state.safeArea = .zero
                    state.setPresentationMode(.window, summoned: true, immediate: true)
                    state.setLightMode(false, immediate: true)
                    state.setFullscreen(false, immediate: true)
                    state.orchestrationSnapshot = WorkspaceState.demoOrchestrationSnapshot
                    state.selectedOrchestrationNodeId = "demo-aud"
                    state.orchestrationReplayStep = nil
                    state.orchestrationReplayPlaying = false
                    state.companionSlots = [.orchestration]
                    state.snapSpaceSlotTransitions()
                    state.elapsedTime = 10.6
                    capturedCount += 1
                    return "\(captureDir)/13-constellation-dark.png"

                case 68:
                    // 14. Multi-Agent Constellation (Nordic Daylight, Replay scrubber mid-run)
                    state.setLightMode(true, immediate: true)
                    state.orchestrationReplayStep = 3
                    state.selectedOrchestrationNodeId = "demo-orch"
                    state.elapsedTime = 11.2
                    capturedCount += 1
                    return "\(captureDir)/14-constellation-light.png"

                case 72:
                    state.setLightMode(false, immediate: true)
                    state.orchestrationReplayStep = nil
                    state.showHud = false
                    state.menuBarPinnedOpen = false
                    state.syncMenuBarSpring(immediate: true)
                    state.safeArea = .zero
                    state.setPresentationMode(.window, summoned: true, immediate: true)
                    print("Captured \(capturedCount) Retina PNG visual proofs to \(captureDir) (osr_frames_received=\(v.osrBridge.frameCount), atlas_reset_count=\(v.renderer.activeAtlasResetCount), cached_glyphs=\(v.renderer.activeCachedGlyphCount))")
                    DispatchQueue.main.async {
                        NSApp.terminate(nil)
                    }
                    return nil

                default:
                    return nil
                }
            }

            return nil
        }
    }

    // MARK: - 60fps Real-Time Demo Recorder (`--record-demo <framesDir>`, 540 frames = 9.0s)

    private func configureRecordDemoHarness(view: MetalWorkspaceView, state: WorkspaceState, framesDir: String) {
        try? FileManager.default.createDirectory(atPath: framesDir, withIntermediateDirectories: true)
        state.showHud = false
        state.companionSlots = [.diffs, .terminal]
        state.activeFullscreenSlotIndex = 0
        state.sceneMode = .nativeSurface
        state.setLightMode(false, immediate: true)
        state.setFullscreen(false, immediate: true)

        let totalDemoFrames = 540
        let startWall = CFAbsoluteTimeGetCurrent()
        var isReady = false
        var terminalSeeded = false
        var initialCleanSessionId: String? = nil

        var demoFrame = 0
        var osrWarmStarted = false
        var osrWarmStartWall: CFAbsoluteTime = 0
        var osrWarmed = false

        var archiveSwitchStarted = false
        var archiveSwitchStartWall: CFAbsoluteTime = 0
        var archiveReady = false
        var archiveTargetId: String? = nil

        var cleanReturnStarted = false
        var cleanReturnStartWall: CFAbsoluteTime = 0
        var cleanReturnReady = false

        var finished = false

        view.onTick = { [weak self] v, _ in
            guard let self, !finished else { return nil }
            let nowWall = CFAbsoluteTimeGetCurrent()

            // 0. Wait cleanly for live synthetic demo host data before Frame 0
            if !isReady {
                let waited = nowWall - startWall
                let hasLiveData = (state.connected && !state.sessions.isEmpty && !state.entries.isEmpty) || waited > 2.8
                if !hasLiveData { return nil }

                if !state.connected || state.sessions.isEmpty {
                    state.populateOfflineFallbackIfEmpty()
                }
                if state.sessionChanges == nil || (state.sessionChanges?.files.isEmpty ?? true) {
                    state.sessionChanges = WorkspaceState.offlineSyntheticChanges
                    state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
                }
                initialCleanSessionId = state.activeSessionId
                    ?? state.sessions.first(where: { $0.pendingCount == 0 && !$0.title.localizedCaseInsensitiveContains("Archive old orders") })?.id
                    ?? state.sessions.first?.id

                if !terminalSeeded {
                    terminalSeeded = true
                    let sampleANSI =
                        "\u{1B}[38;2;130;178;236msuper@macbook\u{1B}[0m \u{1B}[38;2;132;214;170m~/superspace\u{1B}[0m \u{1B}[90m(feat/macos-native-flagship)\u{1B}[0m\r\n" +
                        "\u{1B}[1;36m❯\u{1B}[0m git status -sb\r\n" +
                        "\u{1B}[32m## feat/macos-native-flagship\u{1B}[0m\r\n" +
                        " \u{1B}[33mM\u{1B}[0m apps/macos/Sources/SuperspaceMetal/AppWindow.swift\r\n" +
                        " \u{1B}[32mA\u{1B}[0m apps/macos/Sources/SuperspaceCore/MetalRenderer.swift\r\n" +
                        " \u{1B}[32mA\u{1B}[0m apps/macos/Sources/SuperspaceMetal/VoiceRecorder.swift\r\n" +
                        "\r\n" +
                        "\u{1B}[1;36m❯\u{1B}[0m ./apps/macos/build.sh\r\n" +
                        "\u{1B}[90m[1/3]\u{1B}[0m Compiling SuperspaceCore + superspace...\r\n" +
                        "\u{1B}[90m[2/3]\u{1B}[0m Precompiling Shaders.metallib (120Hz MSL)...\r\n" +
                        "\u{1B}[90m[3/3]\u{1B}[0m Building iosurface_sender.node...\r\n" +
                        "\u{1B}[32m✓ Build complete (0 warnings · 120Hz Metal ready)\u{1B}[0m\r\n" +
                        "\r\n" +
                        "\u{1B}[1;36m❯\u{1B}[0m "
                    v.terminalPTY.feedRemoteOutput(Data(sampleANSI.utf8))
                }

                state.companionSlots = [.diffs, .terminal]
                state.snapSpaceSlotTransitions()
                state.activeFullscreenSlotIndex = 0
                state.sceneMode = .nativeSurface
                state.terminalFocused = true
                state.setLightMode(false, immediate: true)
                state.setFullscreen(false, immediate: true)
                state.elapsedTime = 1.0
                isReady = true
            }

            // Pause frame counter at boundary 85 until Chromium OSR delivers live GPU IOSurface frames
            if demoFrame == 85 && !osrWarmed {
                if !osrWarmStarted {
                    osrWarmStarted = true
                    osrWarmStartWall = nowWall
                    state.terminalFocused = false
                    state.companionSlots = [.diffs, .web]
                    state.activeFullscreenSlotIndex = 1
                    state.sceneMode = .webOSR
                    v.syncOSRLifecycle()
                    v.osrBridge.updateViewportSize(
                        widthPt: Int(v.bounds.width.rounded()),
                        heightPt: Int(v.bounds.height.rounded()),
                        immediate: true
                    )
                    return nil
                }
                if v.osrBridge.frameCount >= 2 || (nowWall - osrWarmStartWall) >= 4.0 {
                    osrWarmed = true
                } else {
                    return nil
                }
            }

            // Pause briefly at boundary 335 so live `Archive old orders` session & approval card stream cleanly
            if demoFrame == 335 && !archiveReady {
                if !archiveSwitchStarted {
                    archiveSwitchStarted = true
                    archiveSwitchStartWall = nowWall
                    v.renderer.commandPalette.close()
                    state.companionSlots = [.diffs]
                state.snapSpaceSlotTransitions()
                    state.activeFullscreenSlotIndex = 0
                    state.sceneMode = .nativeSurface
                    v.syncOSRLifecycle()
                    let approvalSession = state.sessions.first(where: { $0.title.localizedCaseInsensitiveContains("Archive old orders") })
                        ?? state.sessions.first(where: { $0.pendingCount > 0 || $0.status == "waiting" })
                    archiveTargetId = approvalSession?.id
                    if let sid = archiveTargetId {
                        self.client?.selectSession(sid)
                    }
                    return nil
                }
                let switched = (archiveTargetId == nil || state.activeSessionId == archiveTargetId) && !state.pendingRequests.isEmpty
                if switched || (nowWall - archiveSwitchStartWall) >= 0.45 {
                    if state.pendingRequests.isEmpty {
                        state.pendingRequests = [
                            PendingRequestModel(
                                requestId: "demo-req-archive",
                                kind: "permission",
                                toolName: "Bash",
                                title: "Archive orders older than 2024",
                                description: "Runs the database archival script with explicit review.",
                                blockedPath: nil,
                                decisionReason: "Shell execution requires explicit approval",
                                defaultToNo: true,
                                suppressAlwaysAllowRule: true,
                                canCancelTurn: true,
                                ended: false,
                                revision: "demo-rev-1",
                                plan: nil,
                                sessionRule: nil,
                                alwaysRule: nil,
                                inputSummary: "node scripts/archive-orders.mjs --before 2024-01-01 --apply",
                                questions: []
                            )
                        ]
                        state.livePendingCount = 1
                    }
                    if state.sessionChanges == nil || (state.sessionChanges?.files.isEmpty ?? true) {
                        state.sessionChanges = WorkspaceState.offlineSyntheticChanges
                        state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
                    }
                    archiveReady = true
                } else {
                    return nil
                }
            }

            // Pause briefly at boundary 435 when returning to clean session + Tier-1 Native Surface
            if demoFrame == 435 && !cleanReturnReady {
                if !cleanReturnStarted {
                    cleanReturnStarted = true
                    cleanReturnStartWall = nowWall
                    state.voiceRecording = false
                    state.voiceAudioLevel = 0
                    state.composerStatusNote = nil
                    state.pendingRequests = []
                    state.livePendingCount = 0
                    if let cleanId = initialCleanSessionId {
                        self.client?.selectSession(cleanId)
                    }
                    state.companionSlots = [.diffs, .surface]
                    state.snapSpaceSlotTransitions()
                    state.activeFullscreenSlotIndex = 0
                    state.sceneMode = .nativeSurface
                    if !state.spaceArtifacts.contains(where: { $0.id == WorkspaceState.defaultNativeSurface.id }) {
                        state.spaceArtifacts.insert(WorkspaceState.defaultNativeSurface, at: 0)
                    }
                    state.selectedArtifactId = WorkspaceState.defaultNativeSurface.id
                    if state.sessionChanges == nil || (state.sessionChanges?.files.isEmpty ?? true) {
                        state.sessionChanges = WorkspaceState.offlineSyntheticChanges
                        state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
                    }
                    return nil
                }
                let restored = (initialCleanSessionId == nil || state.activeSessionId == initialCleanSessionId)
                if restored || (nowWall - cleanReturnStartWall) >= 0.35 {
                    state.pendingRequests = []
                    state.livePendingCount = 0
                    cleanReturnReady = true
                } else {
                    return nil
                }
            }

            // === Choreographed 9.0-second (540 frames @ 60fps) Metal Flagship Walkthrough ===
            switch demoFrame {
            // Segment 1 (0–84, 1.4s): Split multi-slot open-canvas stage + expandable tool pill drawer
            case 35:
                if let toolEntry = state.entries.last(where: { $0.kind == "tool" }) ?? state.entries.first(where: { $0.kind == "tool" }) {
                    if (state.toolOutputsById[toolEntry.id] ?? "").isEmpty {
                        state.toolOutputsById[toolEntry.id] =
                            "✓ Checked 4 modified files across checkout flow\n" +
                            "  - Added submission guard in CheckoutForm.tsx (line 48)\n" +
                            "  - Verified idempotency key header on POST /api/orders\n" +
                            "  - 12 / 12 unit tests passing (0 regressions)"
                    }
                    state.expandedToolIds.insert(toolEntry.id)
                }

            // Segment 2 (85–244, 2.7s): Live Chromium IOSurface Preview + spring pinch-to-fullscreen + Wallet Deck fan
            case 95:
                state.activeFullscreenSlotIndex = 1
                state.skyCardsVisible = true
                state.skyCardsSpring.animate(to: 1.0)
                state.expansionSpring.animate(to: 1.0, impulseVelocity: 1.8)

            case 175:
                if !state.skyDeckFanned {
                    state.toggleDeckFan()
                }

            // Segment 3 (245–334, 1.5s): Smooth spring pinch back to split + Liquid Glass `⌘K` Command Palette
            case 245:
                state.skyDeckFanned = false
                state.deckFanSpring.animate(to: 0.0)
                state.expansionSpring.animate(to: 0.0)

            case 280:
                v.renderer.commandPalette.open(state: state)

            case 292:
                v.renderer.commandPalette.updateQuery("d", state: state)
            case 296:
                v.renderer.commandPalette.updateQuery("di", state: state)
            case 300:
                v.renderer.commandPalette.updateQuery("dif", state: state)
            case 304:
                v.renderer.commandPalette.updateQuery("diff", state: state)
            case 315:
                v.renderer.commandPalette.moveSelection(delta: 1)
            case 325:
                v.renderer.commandPalette.moveSelection(delta: 1)

            // Segment 4 (335–434, 1.7s): Floating Liquid Glass Approval Card + Live Voice Pearl Orb pulse
            case 385...434:
                state.voiceRecording = true
                let t = Double(demoFrame - 385) / 60.0
                let wave = 0.28 + 0.56 * abs(sin(t * 7.8)) * (0.68 + 0.32 * sin(t * 19.5))
                state.voiceAudioLevel = Float(min(1.0, max(0.08, wave)))

            // Segment 5 (435–539, 1.75s): Tier-1 Native Surface + smooth Dark Obsidian → Nordic Daylight morph
            case 465:
                state.setLightMode(true)

            default:
                break
            }

            if demoFrame >= totalDemoFrames {
                finished = true
                print("Recorded \(demoFrame) real-time 60fps demo frames to \(framesDir) (window=\(Int(v.bounds.width))x\(Int(v.bounds.height)), scale=\(v.backingScaleOverride ?? v.window?.backingScaleFactor ?? 2.0), osr_frames_received=\(v.osrBridge.frameCount), atlas_reset_count=\(v.renderer.activeAtlasResetCount))")
                DispatchQueue.main.async {
                    NSApp.terminate(nil)
                }
                return nil
            }

            let outPath = String(format: "%@/frame_%04d.png", framesDir, demoFrame)
            demoFrame += 1
            return outPath
        }
    }
}

// MARK: - Process Entry

signal(SIGPIPE, SIG_IGN)
if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "--apply-staged-update" {
    exit(NativeAppUpdater.runStagedSwapHelper(arguments: Array(CommandLine.arguments.dropFirst(2))))
}
if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "--verify-pilot-e2e" {
    exit(PilotE2EVerifier.runCLI(arguments: Array(CommandLine.arguments.dropFirst(2))))
}
if CommandLine.arguments.contains("--agent-inspect") {
    let args = Array(CommandLine.arguments.dropFirst(1))
    exit(MainActor.assumeIsolated { AgentInspectCLI.runCLI(arguments: args) })
}
let launchStart = CFAbsoluteTimeGetCurrent()
let config = LaunchConfig.parse(CommandLine.arguments)
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = SuperspaceAppDelegate(config: config, launchStartTime: launchStart)
app.delegate = delegate
app.run()
