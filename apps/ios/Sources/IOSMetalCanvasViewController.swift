import UIKit
import Metal
import QuartzCore
import SuperspaceCore

/// Lightweight iOS stub for `WebTextureProvider` (desktop Chromium OSR is macOS-only).
private final class IOSWebTextureStub: WebTextureProvider {
    var latestTexture: MTLTexture? { nil }
    var isAvailable: Bool { false }
    var isRunning: Bool { false }
    var frameCount: UInt64 { 0 }
    var statusNote: String { "Web preview runs on Mac host" }
}

/// Lightweight iOS terminal snapshot provider (ready for remote Tailscale PTY streaming).
private final class IOSTerminalProviderStub: TerminalSurfaceProvider {
    var isRunning: Bool { false }
    var title: String { "Terminal" }
    private var cols: Int = 80
    private var rows: Int = 24

    func snapshot() -> TerminalSnapshot {
        TerminalSnapshot(
            cols: cols,
            rows: rows,
            lines: [],
            cursorRow: 0,
            cursorCol: 0,
            cursorVisible: false,
            title: title,
            scrollbackCount: 0
        )
    }

    func resize(cols: Int, rows: Int) {
        self.cols = max(20, cols)
        self.rows = max(8, rows)
    }
}

/// Breaks `CADisplayLink` strong target retention so the view controller always deallocates cleanly.
private final class WeakIOSDisplayLinkProxy: NSObject {
    weak var target: IOSMetalCanvasViewController?

    init(target: IOSMetalCanvasViewController) {
        self.target = target
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let target else {
            link.invalidate()
            return
        }
        target.drawFrame(link)
    }
}

/// Parsed launch configuration supporting Simulator QA flags (`--demo-host`, `--demo-token`, `--light-mode`, `--surface`, `--work-id`).
struct IOSLaunchOptions {
    var demoHostURL: URL?
    var demoToken: String?
    var forceLightMode: Bool = false
    var initialSurface: String?
    var initialWorkId: String?

    static func parse(arguments: [String] = ProcessInfo.processInfo.arguments) -> IOSLaunchOptions {
        var opts = IOSLaunchOptions()
        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--demo-host":
                if i + 1 < arguments.count, let url = URL(string: arguments[i + 1]) {
                    opts.demoHostURL = url
                    i += 1
                }
            case "--demo-token":
                if i + 1 < arguments.count {
                    opts.demoToken = arguments[i + 1]
                    i += 1
                }
            case "--light-mode":
                opts.forceLightMode = true
            case "--surface":
                if i + 1 < arguments.count {
                    opts.initialSurface = arguments[i + 1].lowercased()
                    i += 1
                }
            case "--work-id":
                if i + 1 < arguments.count {
                    opts.initialWorkId = arguments[i + 1]
                    i += 1
                }
            default:
                break
            }
            i += 1
        }
        return opts
    }
}

/// Primary Pure-Metal UIKit ViewController hosting `SuperspaceCore.MetalRenderer` directly at 120Hz ProMotion
/// with damage-driven 0Hz idle suspension, safe-area & keyboard sync, touch + momentum scroll, edge-swipe drawer,
/// Face ID high-risk approval gate, camera QR pairing, and Pocket Ari Voice Mode.
final class IOSMetalCanvasViewController: UIViewController, WorkspaceHostDelegate, UIGestureRecognizerDelegate {
    private let device: MTLDevice
    private let canvasView: IOSMetalCanvasView
    private let webStub = IOSWebTextureStub()
    private let terminalStub = IOSTerminalProviderStub()
    private let renderer: MetalRenderer
    let state: WorkspaceState
    let client: SuperspaceClient
    let controller: WorkspaceController

    private let keychainStore = IOSKeychainStore()
    private let biometricGate = IOSBiometricGate()
    private lazy var textInputBridge = IOSTextInputBridge(state: state, controller: controller)
    private lazy var voiceEngine = IOSVoiceEngine(state: state, client: client)

    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var isSceneActive: Bool = false
    private var isBackgroundSuspended: Bool = false
    private let gpuErrorRecoveryTracker = LiveGPUErrorRecoveryTracker()
    private var lastReportedLightMode: Bool = false
    private var caretBlinkTimer: Timer?
    private var caretBlinkStartTime: CFTimeInterval = CACurrentMediaTime()
    private let caretBlinkSettleSeconds: CFTimeInterval = 10.6
    private var lastCaretActiveTarget: IOSTextInputBridge.Target = .none
    private var idleReclaimWorkItem: DispatchWorkItem?
    private var axSceneGeneration: UInt64 = 0
    private var longPressGesture: UILongPressGestureRecognizer?

    // 120Hz touch scroll + exponential momentum physics
    private enum ScrollTarget {
        case none
        case drawer
        case chat
        case mentionPopup
        case flow
        case diffs
        case orchestration
        case settings
        case surface
        case fileViewer
        case reviewForwardChecklist
        case newSessionFolderList
    }
    private var activeScrollTarget: ScrollTarget = .none
    private var momentumTarget: ScrollTarget = .none
    private var momentumVelocityY: Double = 0
    private var lastPanTranslationY: CGFloat = 0

    // Interactive left-edge drawer / WorkDetail unwind swipe state
    private var edgeDrawerDragActive = false
    private var edgeBackSwipeActive = false
    private var lastForegroundRefreshWallTime: CFAbsoluteTime = 0
    private var pendingLandPreviewRefreshOnNextFlow = false

    private let impactLight = UIImpactFeedbackGenerator(style: .light)
    private let impactMedium = UIImpactFeedbackGenerator(style: .medium)
    private let launchOptions: IOSLaunchOptions
    private var didApplyInitialSurface = false
    private var lastSpokenAssistantId: String?

    override var preferredStatusBarStyle: UIStatusBarStyle {
        state.lightModeTarget ? .darkContent : .lightContent
    }

    init(launchOptions: IOSLaunchOptions = .parse()) {
        guard let gpu = MTLCreateSystemDefaultDevice() else {
            fatalError("Superspace iOS requires a Metal-capable device")
        }
        self.launchOptions = launchOptions
        self.device = gpu
        self.canvasView = IOSMetalCanvasView(device: gpu)

        let savedCreds = keychainStore.loadCredentials()
        let initialURL = launchOptions.demoHostURL
            ?? savedCreds?.hostURL
            ?? URL(string: "http://127.0.0.1:4317")!

        self.state = WorkspaceState(hostURL: initialURL, demoMode: false)
        self.state.supportsQRScanner = true
        self.state.supportsLocalDesktopPreviews = false
        self.state.presentationMode = .window

        // Load persisted preferences and honor Simulator QA `--light-mode` override
        let prefs = AppPreferences.load()
        self.state.applyPreferences(prefs, immediate: true)
        if launchOptions.forceLightMode {
            self.state.setLightMode(true, immediate: true)
        } else if launchOptions.demoHostURL != nil {
            self.state.setLightMode(false, immediate: true)
        }
        self.lastReportedLightMode = self.state.lightModeTarget

        let appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SuperspaceIOS", isDirectory: true).path

        do {
            self.client = try SuperspaceClient(
                baseURL: initialURL,
                stateDir: appSupportDir,
                state: self.state,
                offlineOnly: false
            )
            self.renderer = try MetalRenderer(
                device: gpu,
                webProvider: self.webStub,
                terminalProvider: self.terminalStub
            )
        } catch {
            fatalError("Failed to initialize Superspace Metal engine: \(error)")
        }

        self.controller = WorkspaceController(
            state: self.state,
            client: self.client,
            selection: self.renderer.selection,
            commandPalette: self.renderer.commandPalette,
            chatVirtualizer: self.renderer.chatVirtualizer,
            terminalProvider: self.terminalStub
        )

        super.init(nibName: nil, bundle: nil)
        self.controller.hostDelegate = self
        // Strictly persist secrets exclusively in iOS Keychain (never plaintext hosts.json on disk!)
        self.client.persistSecretsToDisk = false
        self.client.secretStoreLoad = { [weak self] origin in
            self?.keychainStore.loadToken(forOrigin: origin)
        }
        self.client.secretStoreSave = { [weak self] origin, token in
            self?.keychainStore.saveToken(token, forOrigin: origin)
        }
        wireCallbacks(initialToken: launchOptions.demoToken ?? savedCreds?.token)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        view = canvasView
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        textInputBridge.attach(to: canvasView, renderer: renderer)
        textInputBridge.updateThemeAppearance(isLightMode: state.lightModeTarget)
        textInputBridge.onSubmitComposer = { [weak self] in
            self?.submitComposer()
        }
        textInputBridge.onSubmitSecondaryField = { [weak self] fieldID in
            self?.handleSecondaryFieldReturn(fieldID)
        }
        textInputBridge.onDidChange = { [weak self] in
            guard let self else { return }
            self.caretBlinkStartTime = CACurrentMediaTime()
            self.state.caretBlinkVisible = true
            self.requestRender()
        }
        state.onVoiceOverAnnouncement = { msg in
            UIAccessibility.post(notification: .announcement, argument: msg)
        }

        canvasView.onAccessibilityActivate = { [weak self] action in
            self?.handleAccessibilityActivation(action)
        }
        canvasView.onAccessibilityFocusComposer = { [weak self] in
            guard let self else { return }
            self.controller.setFocus(.composer)
            self.textInputBridge.focus(target: .composer)
            self.state.markDirty()
            self.requestRender()
        }
        canvasView.onAccessibilityFocusSecondaryField = { [weak self] fieldID in
            guard let self else { return }
            self.controller.focusSecondaryTextField(fieldID, fromKeyboard: false)
            self.textInputBridge.focus(target: .secondary(fieldID))
            self.state.markDirty()
            self.requestRender()
        }
        canvasView.onAccessibilityScroll = { [weak self] direction in
            self?.handleAccessibilityScroll(direction) ?? false
        }

        voiceEngine.onSubmitUtterance = { [weak self] text in
            guard let self else { return }
            _ = self.client.sendMessage(text: text, voicePrompt: true, voiceMode: true, clearComposer: false)
            self.state.markDirty()
            self.requestRender()
        }

        setupGestureRecognizers()
        setupSystemObservers()
        setupDisplayLink()

        canvasView.onGeometryChanged = { [weak self] in
            self?.syncSafeAreaInsets()
            self?.state.markDirty()
            self?.requestRender()
        }

        applyInitialSurfaceIfRequested()
        startClientConnection()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        syncSafeAreaInsets()
        state.markDirty()
        requestRender()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncSafeAreaInsets()
        setNeedsStatusBarAppearanceUpdate()
        if view.window?.windowScene?.activationState == .foregroundActive {
            handleDidBecomeActive()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        caretBlinkTimer?.invalidate()
        idleReclaimWorkItem?.cancel()
        displayLink?.invalidate()
        client.stop()
    }

    // MARK: - Scene Lifecycle (Apple Metal Backgrounding & 0Hz Suspension)

    /// Stops new Metal drawable acquisition immediately on deactivation (`sceneWillResignActive`)
    /// per Apple's Metal backgrounding contract while keeping foreground resources resident.
    func handleWillResignActive() {
        isSceneActive = false
        displayLink?.isPaused = true
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
    }

    /// Drains all in-flight Metal command buffers (`suspendGPUWork`), blocks background submissions,
    /// and reclaims volatile GPU VRAM on `sceneDidEnterBackground`.
    func suspendMetalLoop() {
        isSceneActive = false
        isBackgroundSuspended = true
        displayLink?.isPaused = true
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
        idleReclaimWorkItem?.cancel()
        idleReclaimWorkItem = nil
        canvasView.clearAccessibilityCache()
        renderer.suspendGPUWork()
        renderer.enterIdleMemoryReclaim()
        // Stop Voice Mode & release audio hardware cleanly when entering background
        if state.voiceModeActive {
            controller.handle(action: .exitVoiceMode)
        } else {
            voiceEngine.stopVoiceMode()
        }
    }

    /// Unblocks ZeroKit GPU resources and refreshes host data on `sceneWillEnterForeground`
    /// without starting live drawable acquisition until `handleDidBecomeActive()`.
    func handleWillEnterForeground() {
        isBackgroundSuspended = false
        renderer.resumeGPUWork()
        idleReclaimWorkItem?.cancel()
        idleReclaimWorkItem = nil
        syncSafeAreaInsets()
        refreshFlowAndWorkOnForeground()
        state.markDirty()
    }

    /// Enables live 120Hz Metal rendering once foreground-active (`sceneDidBecomeActive`).
    func handleDidBecomeActive() {
        let wasSuspended = isBackgroundSuspended || !isSceneActive
        isSceneActive = true
        isBackgroundSuspended = false
        gpuErrorRecoveryTracker.resetRetryBudgetForRecovery()
        renderer.resumeGPUWork()
        idleReclaimWorkItem?.cancel()
        idleReclaimWorkItem = nil
        lastFrameTimestamp = 0
        caretBlinkStartTime = CACurrentMediaTime()
        syncSafeAreaInsets()
        if wasSuspended {
            refreshFlowAndWorkOnForeground()
        }
        state.markDirty()
        requestRender()
    }

    private func refreshFlowAndWorkOnForeground() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastForegroundRefreshWallTime >= 0.5 else { return }
        lastForegroundRefreshWallTime = now
        controller.refreshFlowAndWorkSnapshot()
    }

    // MARK: - Deep-Link Pairing (`superspace://pair?...`)

    func handleIncomingURL(_ url: URL) {
        let raw = url.absoluteString
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Support `superspace://pair?host=<url>&code=<code>` or `superspace://pair?host=<url>&token=<tok>`
        if url.scheme?.lowercased() == "superspace",
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let items = comps.queryItems ?? []
            let host = items.first(where: { $0.name == "host" || $0.name == "url" })?.value ?? ""
            let secret = items.first(where: { $0.name == "code" || $0.name == "token" || $0.name == "pair" || $0.name == "key" })?.value ?? ""
            if !host.isEmpty && !secret.isEmpty {
                controller.openPairHostSheet()
                state.pairHostSheet.applyHostURLValue(host)
                state.pairHostSheet.codeDigits = secret
                submitPairHostSheet()
                return
            }
        }

        // Standard Pair Host parser (`https://...ts.net/#pair-code=...`, `#pair=...`, etc.)
        controller.openPairHostSheet()
        state.pairHostSheet.applyHostURLValue(trimmed)
        if state.pairHostSheet.canSubmit {
            submitPairHostSheet()
        } else {
            textInputBridge.focus(target: .secondary(.pairHostCode))
            state.markDirty()
            requestRender()
        }
    }

    // MARK: - Connection & Callbacks

    private func wireCallbacks(initialToken: String?) {
        client.clientDeviceId = {
            let key = "sh.superspace.ios.clientDeviceId"
            if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
                return existing
            }
            let generated = "ios-\(UUID().uuidString.lowercased().prefix(16))"
            UserDefaults.standard.set(generated, forKey: key)
            return generated
        }()

        state.onNeedsDisplay = { [weak self] in
            self?.requestRender()
        }
        state.onFlowSnapshotApplied = { [weak self] in
            guard let self else { return }
            self.applyInitialSurfaceIfRequested()
            let shouldRefreshLand = self.pendingLandPreviewRefreshOnNextFlow
                || (self.state.workDetailFinishConfirmOpen && self.state.workDetailFinishPreview == nil)
            if shouldRefreshLand && self.state.workDetailFinishConfirmOpen && !self.state.workDetailFinishLoading {
                self.pendingLandPreviewRefreshOnNextFlow = false
                self.controller.refreshOpenLandPreviewFromCurrentSnapshot()
            } else {
                self.pendingLandPreviewRefreshOnNextFlow = false
            }
        }

        // Presentation & GPU telemetry are recorded in `renderer.timingRing` and drained on the main thread in `drawFrame`.
        renderer.atlas.symbolRasterizer = { name, pointSize, role, scale in
            let weight: UIImage.SymbolWeight = {
                switch role {
                case .regular, .italic, .mono: return .regular
                case .medium, .monoMedium: return .medium
                case .semibold: return .semibold
                case .bold: return .bold
                }
            }()
            let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            guard let img = UIImage(systemName: name, withConfiguration: cfg) else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            let uiRenderer = UIGraphicsImageRenderer(size: img.size, format: format)
            let rendered = uiRenderer.image { _ in
                img.withTintColor(.white, renderingMode: .alwaysOriginal).draw(in: CGRect(origin: .zero, size: img.size))
            }
            return rendered.cgImage
        }
        renderer.onLiveSubmissionCompleted = { [weak self] submissionID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let completion = self.gpuErrorRecoveryTracker.recordCompleted(
                    submissionID: submissionID,
                    currentSessionId: self.state.activeSessionId,
                    currentModalEpoch: self.state.modalInstanceEpoch
                )
                if completion.shouldPublishConfirmedScene, let confirmed = completion.confirmedScene {
                    self.renderer.commitPresentedScene(confirmed)
                    self.axSceneGeneration &+= 1
                    self.canvasView.updateAccessibilityScene(
                        confirmed,
                        state: self.state,
                        selection: self.renderer.selection,
                        generation: self.axSceneGeneration
                    )
                }
            }
        }
        renderer.onCommandBufferError = { [weak self] submissionID, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let decision = self.gpuErrorRecoveryTracker.recordError(
                    submissionID: submissionID,
                    currentSessionId: self.state.activeSessionId,
                    currentModalEpoch: self.state.modalInstanceEpoch
                )
                if decision.isRetryExhausted {
                    self.displayLink?.isPaused = true
                }
                if decision.shouldRollbackPublishedScene {
                    if let rollback = decision.rollbackScene {
                        self.renderer.commitPresentedScene(rollback)
                        self.axSceneGeneration &+= 1
                        self.canvasView.updateAccessibilityScene(
                            rollback,
                            state: self.state,
                            selection: self.renderer.selection,
                            generation: self.axSceneGeneration
                        )
                    } else {
                        self.renderer.clearPresentedScene()
                        self.canvasView.clearAccessibilityCache()
                    }
                }
                if decision.shouldRetry && self.isSceneActive && !self.isBackgroundSuspended {
                    self.requestRender()
                }
            }
        }

        renderer.onRequestSessionImage = { [weak self] sessionId, imageKey in
            guard let self, !sessionId.isEmpty, !imageKey.isEmpty else { return }
            let cacheKey = "\(sessionId)/\(imageKey)"
            guard self.renderer.imageCache.markFetchInFlight(cacheKey) else { return }
            Task { [weak self] in
                guard let self else { return }
                defer { self.renderer.imageCache.finishFetch(cacheKey) }
                if let data = await self.client.fetchSessionImage(sessionId: sessionId, imageKey: imageKey) {
                    self.renderer.imageCache.insertImageData(data, forKey: cacheKey, maxDimension: 1024)
                    DispatchQueue.main.async {
                        self.state.markDirty()
                    }
                }
            }
        }

        client.onHostURLChanged = { [weak self] newURL in
            guard let self else { return }
            let token = self.client.currentVerifiedSecret()
            self.keychainStore.saveCredentials(hostURL: newURL, token: token)
        }

        client.onSessionsConnected = { [weak self] in
            guard let self else { return }
            if let token = self.client.currentVerifiedSecret() {
                self.keychainStore.saveCredentials(hostURL: self.client.baseURL, token: token)
            }
            // SuperspaceClient's SSE connect loop already fires a single authoritative `fetchFlowSnapshot()`
            // (which triggers `state.onFlowSnapshotApplied` and chains `fetchWorkItems(includeDone: true)`).
            // Avoid launching duplicate overlapping Flow fetches during reconnect!
            if self.state.workDetailFinishConfirmOpen {
                self.pendingLandPreviewRefreshOnNextFlow = true
            }
            self.applyInitialSurfaceIfRequested()
            self.state.markDirty()
            self.requestRender()
        }

        client.onAssistantEntriesAppended = { [weak self] _, entries in
            guard let self, self.state.voiceModeActive else { return }
            guard let latest = entries.last(where: { $0.kind == "assistant" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  latest.id != self.lastSpokenAssistantId else { return }
            self.lastSpokenAssistantId = latest.id
            if self.state.voiceReplyMode != .off {
                self.voiceEngine.speakReply(latest.text, persona: self.state.voiceReplyPersona)
            }
        }

        if let initialToken, !initialToken.isEmpty {
            // Pair/authenticate immediately on start if token was supplied via Keychain or `--demo-token`
            Task { [weak self] in
                guard let self else { return }
                _ = await self.client.switchHostAndPair(
                    hostURLString: self.client.baseURL.absoluteString,
                    secretInput: initialToken
                )
                DispatchQueue.main.async {
                    self.applyInitialSurfaceIfRequested()
                    self.state.markDirty()
                    self.requestRender()
                }
            }
        }
    }

    private func startClientConnection() {
        let initialSecret = launchOptions.demoToken ?? keychainStore.loadCredentials()?.token
        client.start(initialPairCode: initialSecret)
    }

    private func applyInitialSurfaceIfRequested() {
        guard !didApplyInitialSurface, let surface = launchOptions.initialSurface else { return }
        didApplyInitialSurface = true
        switch surface {
        case "flow", "tasks", "now":
            state.setPrimarySlot(.flow)
            state.flowDisplayMode = .now
            state.activeWorkDetailId = nil
            state.activeNowTriageFlowItemId = nil
            state.snapSpaceSlotTransitions()
            Task { _ = await client.fetchFlowSnapshot() }
        case "work", "milestones":
            state.setPrimarySlot(.flow)
            state.flowDisplayMode = .milestones
            state.activeWorkDetailId = nil
            state.activeNowTriageFlowItemId = nil
            state.snapSpaceSlotTransitions()
            controller.refreshFlowAndWorkSnapshot()
        case "routines":
            state.setPrimarySlot(.flow)
            state.flowDisplayMode = .routines
            state.activeWorkDetailId = nil
            state.activeNowTriageFlowItemId = nil
            state.snapSpaceSlotTransitions()
            Task { _ = await client.fetchRoutines() }
        case "work-detail", "workdetail":
            state.setPrimarySlot(.flow)
            state.flowDisplayMode = .work
            state.snapSpaceSlotTransitions()
            guard let snap = state.effectiveFlowSnapshot, !snap.workItems.isEmpty else {
                didApplyInitialSurface = false
                return
            }
            let targetId: String? = {
                if let explicit = launchOptions.initialWorkId, !explicit.isEmpty,
                   state.findWorkItem(id: explicit, in: snap) != nil {
                    return explicit
                }
                if let verifiedReady = snap.workItems.first(where: { $0.verified == true || $0.hasUnlandedWorktree == true || !$0.proofs.isEmpty }) {
                    return verifiedReady.id
                }
                return snap.workItems.first?.id
            }()
            if let wid = targetId {
                controller.openWorkDetail(workId: wid)
            }
        case "chat":
            state.companionSlots = []
            state.activeFullscreenSlotIndex = 0
            state.snapSpaceSlotTransitions()
        case "diffs", "changes":
            state.setPrimarySlot(.diffs)
            state.snapSpaceSlotTransitions()
            if let sid = state.activeSessionId ?? state.sessions.first?.id {
                client.fetchChanges(sessionId: sid)
            }
        case "constellation", "orbit":
            state.setPrimarySlot(.orchestration)
            state.snapSpaceSlotTransitions()
            if let sid = state.activeSessionId ?? state.sessions.first?.id {
                client.fetchOrchestration(sessionId: sid)
            }
        case "settings":
            state.setPrimarySlot(.settings)
            state.snapSpaceSlotTransitions()
        case "voice":
            state.voiceModeActive = true
            state.voiceModeSpring.snap(to: 1.0)
            state.voiceModeShowCaptions = true
            state.voiceModeLastSpokenText = "All clear — 2 agents working quietly while you're on the go."
            voiceEngine.startVoiceMode()
        case "goal":
            // Wait until sessions arrive before opening Goal Launcher so it targets an active thread cleanly
            guard !state.sessions.isEmpty else {
                didApplyInitialSurface = false
                return
            }
            controller.openGoalLauncherSheet()
        case "drawer":
            state.setCompactDrawerOpen(true, immediate: true)
        default:
            break
        }
        state.markDirty()
        requestRender()
    }

    // MARK: - Safe Area & Software Keyboard Sync

    private func syncSafeAreaInsets() {
        let insets = view.safeAreaInsets
        let next = SafeAreaInsets(
            top: Float(max(0, insets.top)),
            left: Float(max(0, insets.left)),
            bottom: Float(max(0, insets.bottom)),
            right: Float(max(0, insets.right))
        )
        if state.safeArea != next {
            state.safeArea = next
            state.markDirty()
        }
    }

    private func setupSystemObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleKeyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleKeyboardWillHide(_:)),
            name: UIResponder.keyboardWillHideNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleDidReceiveMemoryWarningNotification(_:)),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        state.reduceMotionEnabled = UIAccessibility.isReduceMotionEnabled
        state.reduceTransparencyEnabled = UIAccessibility.isReduceTransparencyEnabled
        state.increaseContrastEnabled = UIAccessibility.isDarkerSystemColorsEnabled
        nc.addObserver(
            self,
            selector: #selector(handleAccessibilityDisplayOptionChanged(_:)),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleAccessibilityDisplayOptionChanged(_:)),
            name: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleAccessibilityDisplayOptionChanged(_:)),
            name: UIAccessibility.darkerSystemColorsStatusDidChangeNotification,
            object: nil
        )
    }

    @objc private func handleDidReceiveMemoryWarningNotification(_ note: Notification) {
        // Drop cached UIAccessibilityElement instances while keeping `latestAXScene` intact so a paused 0 Hz
        // canvas can still lazily serve VoiceOver on demand without going blank.
        canvasView.clearAccessibilityCache(preserveScene: true)
        renderer.enterIdleMemoryReclaim()
    }

    @objc private func handleAccessibilityDisplayOptionChanged(_ note: Notification) {
        state.reduceMotionEnabled = UIAccessibility.isReduceMotionEnabled
        state.reduceTransparencyEnabled = UIAccessibility.isReduceTransparencyEnabled
        state.increaseContrastEnabled = UIAccessibility.isDarkerSystemColorsEnabled
        state.markDirty()
        requestRender()
    }

    @objc private func handleKeyboardWillChangeFrame(_ note: Notification) {
        guard let frameValue = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
        let screenFrame = frameValue.cgRectValue
        let localFrame = view.convert(screenFrame, from: nil)
        let overlap = max(0, view.bounds.maxY - localFrame.minY)
        let nextHeight = Float(overlap)
        if abs(state.keyboardHeightPt - nextHeight) > 0.5 {
            state.keyboardHeightPt = nextHeight
            state.markDirty()
            requestRender()
            if state.workQuickCaptureFocused && nextHeight > 0 {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.state.workQuickCaptureFocused else { return }
                    self.controller.revealQuickCaptureInViewport()
                    self.requestRender()
                }
            }
        }
    }

    @objc private func handleKeyboardWillHide(_ note: Notification) {
        if state.keyboardHeightPt != 0 {
            state.keyboardHeightPt = 0
            state.markDirty()
            requestRender()
        }
    }

    // MARK: - 120Hz ProMotion DisplayLink & 0Hz Idle Suspension

    private func setupDisplayLink() {
        let proxy = WeakIOSDisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(WeakIOSDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        // Start paused until `sceneDidBecomeActive` confirms foreground activation.
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    @MainActor
    private func wakeDisplayLinkOnMain() {
        guard !isBackgroundSuspended && isSceneActive && !gpuErrorRecoveryTracker.isRetryExhausted else { return }
        idleReclaimWorkItem?.cancel()
        idleReclaimWorkItem = nil
        if displayLink?.isPaused == true {
            lastFrameTimestamp = 0
            displayLink?.isPaused = false
        }
    }

    nonisolated func requestRender() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                wakeDisplayLinkOnMain()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.wakeDisplayLinkOnMain()
            }
        }
    }

    private func scheduleIdleMemoryReclaim() {
        idleReclaimWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.displayLink?.isPaused == true else { return }
            self.renderer.enterIdleMemoryReclaim()
        }
        idleReclaimWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    func drawFrame(_ link: CADisplayLink) {
        guard !isBackgroundSuspended && isSceneActive && !gpuErrorRecoveryTracker.isRetryExhausted else {
            link.isPaused = true
            return
        }
        let now = link.timestamp
        let dt: Double = (lastFrameTimestamp > 0 && now > lastFrameTimestamp)
            ? min(0.05, now - lastFrameTimestamp)
            : (1.0 / 120.0)
        lastFrameTimestamp = now

        // Apply 120Hz exponential scroll momentum when active
        if momentumTarget != .none && abs(momentumVelocityY) > 12.0 {
            let deltaY = momentumVelocityY * dt
            applyScrollDelta(deltaY, to: momentumTarget)
            momentumVelocityY *= exp(-dt * 4.8)
            if abs(momentumVelocityY) <= 12.0 {
                momentumVelocityY = 0
                momentumTarget = .none
            }
            state.markDirty()
        }

        state.stepSprings(dt: dt)

        // Sync iOS status bar & keyboard appearance whenever theme toggles
        if state.lightModeTarget != lastReportedLightMode {
            lastReportedLightMode = state.lightModeTarget
            setNeedsStatusBarAppearanceUpdate()
            textInputBridge.updateThemeAppearance(isLightMode: state.lightModeTarget)
        }

        let geom = canvasView.syncScaleAndDrawableSize()
        guard geom.windowW >= 1, geom.windowH >= 1 else { return }
        // Settle caret visibility BEFORE building scene geometry so a settling frame never pauses
        // to 0 Hz with a hidden caret stuck on screen.
        syncCaretBlinkTimer()
        renderer.beginFrame()
        renderer.timingRing.drainPendingMetrics(
            onInterval: { state.recordPresentedInterval($0) },
            onGpuTime: { state.recordGpuTime($0) }
        )

        let scene = renderer.prepareScene(
            state: state,
            windowW: geom.windowW,
            windowH: geom.windowH,
            scale: geom.scale,
            useNativeOverlayComposer: false,
            publishScene: false
        )
        state.applyScrollMetrics(from: scene)

        let tDrawable0 = CACurrentMediaTime()
        guard let drawable = canvasView.metalLayer.nextDrawable() else {
            // Keep CADisplayLink active so we retry cleanly on the next vsync without publishing stale geometry
            return
        }
        let drawableWaitMs = (CACurrentMediaTime() - tDrawable0) * 1000.0
        let maxFps = max(60, view.window?.screen.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond)
        let expectedVsyncMs = 1000.0 / Double(maxFps)
        let encoded = renderer.encode(
            scene: scene,
            state: state,
            drawable: drawable,
            drawableWaitMs: drawableWaitMs,
            expectedVsyncMs: expectedVsyncMs
        )
        guard encoded else {
            return
        }
        let deferPublish = gpuErrorRecoveryTracker.shouldDeferUnconfirmedScenePublication
        gpuErrorRecoveryTracker.recordSubmitted(
            submissionID: renderer.lastSubmittedZeroKitSubmissionID,
            scene: scene,
            modalEpoch: state.modalInstanceEpoch,
            deferredPublication: deferPublish
        )
        if !deferPublish {
            renderer.commitPresentedScene(scene)
            axSceneGeneration &+= 1
            canvasView.updateAccessibilityScene(scene, state: state, selection: renderer.selection, generation: axSceneGeneration)
        }

        let hasMomentum = (momentumTarget != .none && abs(momentumVelocityY) > 12.0)
        let wantsContinuous = !state.allSpringsSettled
            || hasMomentum
            || state.voiceModeActive
            || state.voiceRecording
            || state.isSpeakingReply
            || state.livePhase == "working"
            || state.livePhase == "starting"
            || state.backdropConfig.style != .void
            || state.sceneMode.isContinuouslyAnimatedShader
            || state.orchestrationReplayPlaying
            || state.hasActiveExplicitAgentPresence
            || (state.composerStatusNote != nil && state.elapsedTime < state.composerStatusExpiry)
            || (state.copiedBadgeId != nil && state.elapsedTime < state.copiedBadgeExpiry)

        if !wantsContinuous && (CFAbsoluteTimeGetCurrent() - state.lastActivityWallTime) > 0.45 {
            link.isPaused = true
            scheduleIdleMemoryReclaim()
        }
    }

    private func syncCaretBlinkTimer() {
        let target = textInputBridge.activeTarget
        if target != lastCaretActiveTarget {
            lastCaretActiveTarget = target
            caretBlinkStartTime = CACurrentMediaTime()
            state.caretBlinkVisible = true
        }
        let sinceEdit = CACurrentMediaTime() - caretBlinkStartTime
        let isSettled = sinceEdit >= caretBlinkSettleSeconds
        let needsBlink = (target != .none) && !isSettled
        if needsBlink && caretBlinkTimer == nil {
            caretBlinkTimer = Timer.scheduledTimer(withTimeInterval: 0.54, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.textInputBridge.activeTarget != .none else { return }
                    let elapsed = CACurrentMediaTime() - self.caretBlinkStartTime
                    if elapsed >= self.caretBlinkSettleSeconds {
                        // Settle solid-visible so Metal reaches true 0 Hz and releases GPU driver idle heap.
                        self.caretBlinkTimer?.invalidate()
                        self.caretBlinkTimer = nil
                        if !self.state.caretBlinkVisible {
                            self.state.caretBlinkVisible = true
                            self.requestRender()
                        }
                        return
                    }
                    if elapsed < 0.50 {
                        if !self.state.caretBlinkVisible {
                            self.state.caretBlinkVisible = true
                            self.requestRender()
                        }
                        return
                    }
                    self.state.caretBlinkVisible.toggle()
                    self.requestRender()
                }
            }
        } else if !needsBlink && caretBlinkTimer != nil {
            caretBlinkTimer?.invalidate()
            caretBlinkTimer = nil
            state.caretBlinkVisible = true
        }
    }

    // MARK: - Touch Gestures (Tap, 120Hz Momentum Pan, Left-Edge Drawer Swipe)

    private func setupGestureRecognizers() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        canvasView.addGestureRecognizer(tap)

        let edgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleLeftEdgePan(_:)))
        edgePan.edges = .left
        edgePan.delegate = self
        canvasView.addGestureRecognizer(edgePan)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.require(toFail: edgePan)
        pan.delegate = self
        canvasView.addGestureRecognizer(pan)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.cancelsTouchesInView = false
        longPress.delegate = self
        canvasView.addGestureRecognizer(longPress)
        self.longPressGesture = longPress
    }

    private func editableLongPressTarget(at pt: CGPoint, in scene: RenderScene) -> IOSTextInputBridge.Target? {
        // Never focus underlying secondary fields or composer while the compact slide-over Sessions drawer covers the canvas!
        if canvasView.bounds.width < 680 && state.compactDrawerSpring.position > 0.35 {
            return nil
        }
        let scope = scene.accessibilitySnapshot.scope
        if let field = scene.secondaryTextFields.last(where: { f in
            guard KeyboardFocusNavigator.isSecondaryFieldAllowed(f.id, in: scope) else { return false }
            guard !textInputBridge.isTargetSubmitting(.secondary(f.id)) else { return false }
            return f.frameRectPt.insetBy(dx: -4, dy: -4).contains(pt)
        }) {
            return .secondary(field.id)
        }
        if scope == .main,
           !scene.composerRectPt.isEmpty,
           scene.composerRectPt.insetBy(dx: -6, dy: -6).contains(pt) {
            if let hit = scene.topHitRegion(at: pt, enabledOnly: true),
               hit.action != .focusComposer && hit.action != .artifactArea {
                return nil
            }
            return .composer
        }
        return nil
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === longPressGesture {
            guard let scene = renderer.lastScene else { return false }
            let pt = gestureRecognizer.location(in: canvasView)
            return editableLongPressTarget(at: pt, in: scene) != nil
        }
        return true
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        momentumVelocityY = 0
        momentumTarget = .none
        let pt = gesture.location(in: canvasView)
        guard let scene = renderer.lastScene,
              let target = editableLongPressTarget(at: pt, in: scene) else {
            return
        }

        switch target {
        case .none:
            return
        case .secondary(let fieldID):
            if textInputBridge.activeTarget != .secondary(fieldID) {
                controller.focusSecondaryTextField(fieldID, fromKeyboard: false)
                textInputBridge.focus(target: .secondary(fieldID))
            }
        case .composer:
            if textInputBridge.activeTarget != .composer {
                controller.setFocus(.composer)
                textInputBridge.focus(target: .composer)
            }
        }
        impactLight.impactOccurred()
        canvasView.presentEditMenu(at: pt)
        requestRender()
    }

    private func handleAccessibilityActivation(_ action: HitAction) {
        state.noteUserInput()
        if action == .sendPrompt
            || action == .workSurfaceAction(.submitQuickCapture)
            || action == .settingsSurfaceAction(.submitSettingsNewProfile)
            || action == .routineSurfaceAction(.submitComposer) {
            textInputBridge.commitMarkedTextIfNeeded()
        } else if case .routineSurfaceAction(.editRoutine) = action {
            textInputBridge.discardMarkedTextWithoutWriteback()
            textInputBridge.blur()
        } else if action == .routineSurfaceAction(.toggleComposerOpen) || action == .routineSurfaceAction(.closeComposer) {
            textInputBridge.discardMarkedTextWithoutWriteback()
        } else if case .modalSheetAction(let modalAction) = action,
                  (modalAction == .submitNewSession || modalAction == .submitPairCode || modalAction == .submitGoalLauncher) {
            textInputBridge.commitMarkedTextIfNeeded()
        }
        if textInputBridge.activeTarget != .none && !actionKeepsCurrentKeyboard(action) {
            textInputBridge.blur()
        }
        impactLight.impactOccurred()
        controller.handle(action: action)
        syncTextInputAfterAction(action)
        state.markDirty()
        requestRender()
    }

    private func currentScrollOffset(for target: ScrollTarget) -> Double {
        switch target {
        case .none: return 0
        case .drawer: return state.sidebarScrollY
        case .mentionPopup: return Double(state.mentionPopupScrollY)
        case .chat: return state.threadScrollY
        case .newSessionFolderList: return Double(state.newSessionSheet.folderScrollY)
        case .reviewForwardChecklist: return Double(state.reviewForwardScrollY)
        case .flow: return state.flowDisplayMode == .routines ? state.routinesScrollY : state.flowScrollY
        case .diffs: return state.diffScrollY
        case .orchestration: return state.orchestrationScrollY
        case .settings: return state.settingsScrollY
        case .surface: return state.artifactScrollY
        case .fileViewer: return state.fileViewerScrollY
        }
    }

    private func accessibilityScrollViewportHeight(for target: ScrollTarget, scene: RenderScene?) -> CGFloat {
        switch target {
        case .none: return 0
        case .drawer:
            if let r = scene?.compactDrawerRectPt, !r.isEmpty { return r.height }
            return canvasView.bounds.height
        case .mentionPopup:
            if let r = scene?.mentionPopupRectPt, !r.isEmpty { return r.height }
            return 220
        case .chat:
            if let r = scene?.chatThreadViewportRectPt, !r.isEmpty { return r.height }
            return canvasView.bounds.height
        case .newSessionFolderList:
            return CGFloat(max(90, state.newSessionSheet.folderListViewportH))
        case .reviewForwardChecklist:
            return max(90, state.reviewForwardChecklistRect.height)
        case .flow:
            return scene?.flowSlotRectPt?.height ?? canvasView.bounds.height
        case .diffs:
            return scene?.diffsSlotRectPt?.height ?? canvasView.bounds.height
        case .orchestration:
            return scene?.orchestrationSlotRectPt?.height ?? canvasView.bounds.height
        case .settings:
            return scene?.settingsSheetRectPt.height ?? canvasView.bounds.height
        case .surface:
            return scene?.surfaceSlotRectPt?.height ?? canvasView.bounds.height
        case .fileViewer:
            return scene?.fileViewerSlotRectPt?.height ?? canvasView.bounds.height
        }
    }

    private func handleAccessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let center = CGPoint(x: canvasView.bounds.midX, y: canvasView.bounds.midY)
        let target = resolveScrollTarget(at: center)
        guard target != .none else { return false }
        let before = currentScrollOffset(for: target)
        let vpH = accessibilityScrollViewportHeight(for: target, scene: renderer.lastScene)
        let pagePt = Double(max(72, vpH * 0.65))
        switch direction {
        case .down:
            applyScrollDelta(pagePt, to: target)
        case .up:
            applyScrollDelta(-pagePt, to: target)
        default:
            return false
        }
        let after = currentScrollOffset(for: target)
        guard abs(after - before) > 0.5 else { return false }
        state.markDirty()
        requestRender()
        return true
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        momentumVelocityY = 0
        momentumTarget = .none
        state.noteUserInput()

        let pt = gesture.location(in: canvasView)
        guard let scene = renderer.lastScene else { return }

        // Dismiss live `@` mention autocomplete popup cleanly when tapping outside both popup and composer.
        if state.isMentionPopupEffectivelyVisible {
            let inPopup = scene.mentionPopupRectPt?.contains(pt) ?? false
            let inComposer = scene.capsuleRectPt.contains(pt) || scene.composerRectPt.contains(pt)
            if !inPopup && !inComposer {
                controller.dismissMentionPopup()
            }
        }

        // 1. Always evaluate top-most HitRegion via shared clip/z-order winner resolver FIRST so overlay buttons
        // (`Scan QR`, `Cancel`, `×`, Settings search clear button) win over underlying text field rects!
        if let hit = scene.topHitRegion(at: pt, enabledOnly: true) {
            // If the top-most hit is just a passive background area AND the tap landed inside a secondary text field, focus that field.
            // Routine Composer fields enforce exact >= 44pt clipped frames so off-edge slivers never intercept taps outside the visible well.
            if hit.action == .artifactArea,
               let field = scene.secondaryTextFields.last(where: { f in
                   if f.id == .routinePrompt || f.id == .routineSchedule || f.id == .routineCheckCommand {
                       return f.frameRectPt.height >= 43.9 && f.frameRectPt.width >= 43.9 && f.frameRectPt.contains(pt)
                   }
                   return f.frameRectPt.insetBy(dx: -4, dy: -4).contains(pt)
               }) {
                controller.focusSecondaryTextField(field.id, fromKeyboard: false)
                textInputBridge.focus(target: .secondary(field.id))
                impactLight.impactOccurred()
                requestRender()
                return
            }

            if hit.action == .sendPrompt {
                textInputBridge.commitMarkedTextIfNeeded()
            } else if hit.action == .workSurfaceAction(.submitQuickCapture) || hit.action == .settingsSurfaceAction(.submitSettingsNewProfile) || hit.action == .routineSurfaceAction(.submitComposer) {
                textInputBridge.commitMarkedTextIfNeeded()
            } else if case .routineSurfaceAction(.editRoutine) = hit.action {
                textInputBridge.discardMarkedTextWithoutWriteback()
                textInputBridge.blur()
            } else if hit.action == .routineSurfaceAction(.toggleComposerOpen) || hit.action == .routineSurfaceAction(.closeComposer) {
                textInputBridge.discardMarkedTextWithoutWriteback()
            } else if case .modalSheetAction(let modalAction) = hit.action {
                switch modalAction {
                case .submitNewSession, .submitPairCode, .submitGoalLauncher:
                    textInputBridge.commitMarkedTextIfNeeded()
                default:
                    break
                }
            }
            if textInputBridge.activeTarget != .none && !actionKeepsCurrentKeyboard(hit.action) {
                textInputBridge.blur()
            }
            impactLight.impactOccurred()
            controller.handle(action: hit.action)
            syncTextInputAfterAction(hit.action)
            state.markDirty()
            requestRender()
            return
        }

        // 2. Fallback: direct tap on a secondary Metal text field with no overlying hit region
        if let field = scene.secondaryTextFields.last(where: { $0.frameRectPt.insetBy(dx: -4, dy: -4).contains(pt) }) {
            controller.focusSecondaryTextField(field.id, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(field.id))
            impactLight.impactOccurred()
            requestRender()
            return
        }

        // 3. Tapping empty space blurs active text keyboard cleanly
        if textInputBridge.activeTarget != .none {
            textInputBridge.blur()
            if state.focusTarget == .composer {
                controller.setFocus(.none)
            }
            requestRender()
        }
    }

    private func actionKeepsCurrentKeyboard(_ action: HitAction) -> Bool {
        switch action {
        case .focusComposer, .sendPrompt, .promptPairing, .promptNewSession, .toggleCommandPalette,
             .openDocumentReviewFeedback, .focusDocumentReviewNote:
            return true
        case .executePaletteItem(.openGoalLauncher):
            return true
        case .settingsSurfaceAction(.focusSettingsSearch),
             .settingsSurfaceAction(.focusSettingsNewProfileName),
             .settingsSurfaceAction(.selectSettingsNewProfileBackend),
             .settingsSurfaceAction(.submitSettingsNewProfile):
            return true
        case .workSurfaceAction(let wAct):
            return wAct.isQuickCaptureAction
        case .routineSurfaceAction(let rAct):
            return rAct.isComposerAction
        case .inlineMentionAction(let mAct):
            switch mAct {
            case .selectAutocomplete, .dismissAutocomplete, .consumeBackdrop, .toggleBypass,
                 .retryFailedDraft, .restoreFailedDraft, .dismissFailedDraft:
                return true
            case .forward, .openThread, .dismiss:
                return false
            }
        case .modalSheetAction(let m):
            switch m {
            case .focusNewSessionPrompt, .focusNewSessionFolderSearch, .focusPairHostURL, .focusPairCode,
                 .focusGoalObjective, .focusGoalCheckCommand:
                return true
            default:
                return false
            }
        default:
            return false
        }
    }

    @objc private func handleLeftEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard canvasView.bounds.width < 680 else { return }
        guard !state.voiceModeActive,
              !state.newSessionSheet.isOpen,
              !state.pairHostSheet.isOpen,
              !state.goalLauncherSheet.isOpen,
              !renderer.commandPalette.isOpen else {
            return
        }
        let tx = gesture.translation(in: canvasView).x
        let vx = gesture.velocity(in: canvasView).x

        // Native iOS edge-swipe-back unwinds WorkDetailView -> Work list (or peeked Proof -> Flow)
        // when the compact drawer is closed, instead of opening the Sessions drawer over Detail.
        let canUnwindPeek = !state.compactDrawerOpen
            && state.companionSlots.contains(.flow)
            && state.flowPeekedSlotKind != nil
        let canUnwindWorkDetail = !state.compactDrawerOpen
            && state.companionSlots.contains(.flow)
            && (state.activeWorkDetailId != nil || state.activeNowTriageFlowItemId != nil)

        if edgeBackSwipeActive || (gesture.state == .began && (canUnwindPeek || canUnwindWorkDetail)) {
            switch gesture.state {
            case .began:
                edgeBackSwipeActive = true
                momentumVelocityY = 0
                momentumTarget = .none
                textInputBridge.blur()
            case .ended:
                edgeBackSwipeActive = false
                momentumVelocityY = 0
                momentumTarget = .none
                if tx > 56 || vx > 320 {
                    if controller.unwindWorkOrProofNavigation() {
                        impactLight.impactOccurred()
                    }
                    state.markDirty()
                    requestRender()
                }
            case .cancelled, .failed:
                edgeBackSwipeActive = false
            default:
                break
            }
            return
        }

        let drawerW = CGFloat(min(320, max(264, Float(canvasView.bounds.width) * 0.84)))

        switch gesture.state {
        case .began:
            edgeDrawerDragActive = true
            textInputBridge.blur()
            impactLight.impactOccurred()
        case .changed:
            let progress = max(0.0, min(1.0, Double(tx / drawerW)))
            state.compactDrawerSpring.snap(to: progress)
            state.markDirty()
            requestRender()
        case .ended, .cancelled:
            edgeDrawerDragActive = false
            let open = (tx > drawerW * 0.34) || (vx > 320)
            state.setCompactDrawerOpen(open)
            requestRender()
        default:
            break
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let loc = gesture.location(in: canvasView)
        let trans = gesture.translation(in: canvasView)
        let vel = gesture.velocity(in: canvasView)

        // Allow swiping an open drawer left to close it smoothly
        if state.compactDrawerOpen && !edgeDrawerDragActive {
            let absX = abs(trans.x)
            let absY = abs(trans.y)
            if gesture.state == .changed && trans.x < -28 && absX > absY * 1.4 {
                state.setCompactDrawerOpen(false)
                gesture.isEnabled = false
                gesture.isEnabled = true
                requestRender()
                return
            }
        }

        switch gesture.state {
        case .began:
            momentumVelocityY = 0
            momentumTarget = .none
            lastPanTranslationY = trans.y
            activeScrollTarget = resolveScrollTarget(at: loc)
            state.noteUserInput()
        case .changed:
            let dy = Double(trans.y - lastPanTranslationY)
            lastPanTranslationY = trans.y
            if activeScrollTarget != .none && abs(dy) > 0.01 {
                // Natural touch scroll: dragging finger up (negative dy) advances scroll offset downward
                applyScrollDelta(-dy, to: activeScrollTarget)
                state.markDirty()
                requestRender()
            }
        case .ended:
            let target = activeScrollTarget
            activeScrollTarget = .none
            if target != .none && abs(vel.y) > 45 {
                momentumTarget = target
                momentumVelocityY = Double(-vel.y)
                requestRender()
            }
        case .cancelled, .failed:
            activeScrollTarget = .none
        default:
            break
        }
    }

    private func resolveScrollTarget(at pt: CGPoint) -> ScrollTarget {
        guard let scene = renderer.lastScene else { return .none }
        let isCompactPhone = canvasView.bounds.width < 680
        if isCompactPhone && state.compactDrawerSpring.position > 0.35 {
            return scene.compactDrawerRectPt.contains(pt) ? .drawer : .none
        }
        if state.newSessionSheet.isOpen {
            return state.newSessionSheet.folderBrowserOpen ? .newSessionFolderList : .none
        }
        if state.voiceModeActive
            || state.pairHostSheet.isOpen
            || state.goalLauncherSheet.isOpen
            || renderer.commandPalette.isOpen {
            return .none
        }
        if state.isMentionPopupEffectivelyVisible,
           state.mentionPopupMaxScrollY > 0.5,
           let popRect = scene.mentionPopupRectPt,
           popRect.contains(pt) {
            return .mentionPopup
        }
        if !isCompactPhone && pt.x >= 0 && pt.x < CGFloat(scene.sidebarWidthPt) {
            return .drawer
        }
        if let r = scene.flowSlotRectPt, r.contains(pt) { return .flow }
        if let r = scene.diffsSlotRectPt, r.contains(pt) { return .diffs }
        if let r = scene.orchestrationSlotRectPt, r.contains(pt) { return .orchestration }
        if let r = scene.surfaceSlotRectPt, r.contains(pt) { return .surface }
        if let r = scene.fileViewerSlotRectPt, r.contains(pt) { return .fileViewer }
        if state.companionSlots.contains(.settings) { return .settings }
        if state.isChatVisible
            && state.reviewForwardOpen
            && state.reviewForwardMaxScrollY > 0.5
            && state.reviewForwardChecklistRect.contains(pt) {
            return .reviewForwardChecklist
        }
        if state.isChatVisible { return .chat }
        return .none
    }

    private func applyScrollDelta(_ deltaY: Double, to target: ScrollTarget) {
        switch target {
        case .none:
            break
        case .drawer:
            let next = max(0, min(state.sidebarMaxScrollY, state.sidebarScrollY + deltaY))
            state.sidebarScrollY = next
            state.sidebarScrollSpring.snap(to: next)
            state.sidebarScrollActivityTime = state.elapsedTime
        case .chat:
            // Chat scrollOffset is bottom-anchored (`0` = latest bottom, `max` = older top),
            // so dragging finger down (`deltaY < 0`) increases offset into history.
            let next = max(0, min(state.threadMaxScrollY, state.threadScrollY - deltaY))
            state.threadScrollY = next
            state.scrollSpring.snap(to: next)
            state.chatScrollActivityTime = state.elapsedTime
            if state.threadMaxScrollY > 0 &&
                next >= state.threadMaxScrollY - 120 &&
                state.earlierCursor != nil &&
                !state.loadingEarlier {
                client.loadEarlierEntries()
            }
        case .newSessionFolderList:
            state.newSessionSheet.scrollFolderBrowser(deltaY: Float(deltaY))
        case .reviewForwardChecklist:
            let next = max(0, min(state.reviewForwardMaxScrollY, state.reviewForwardScrollY + Float(deltaY)))
            state.reviewForwardScrollY = next
        case .mentionPopup:
            let next = max(0, min(state.mentionPopupMaxScrollY, state.mentionPopupScrollY + Float(deltaY)))
            state.mentionPopupScrollY = next
        case .flow:
            if state.flowDisplayMode == .routines {
                let next = max(0, min(state.routinesMaxScrollY, state.routinesScrollY + deltaY))
                state.routinesScrollY = next
                state.routinesScrollSpring.snap(to: next)
                state.routinesScrollActivityTime = state.elapsedTime
            } else {
                let next = max(0, min(state.flowMaxScrollY, state.flowScrollY + deltaY))
                state.flowScrollY = next
                state.flowScrollSpring.snap(to: next)
                state.flowScrollActivityTime = state.elapsedTime
            }
        case .diffs:
            let next = max(0, min(state.diffMaxScrollY, state.diffScrollY + deltaY))
            state.diffScrollY = next
            state.diffScrollSpring.snap(to: next)
            state.diffScrollActivityTime = state.elapsedTime
        case .orchestration:
            let next = max(0, min(state.orchestrationMaxScrollY, state.orchestrationScrollY + deltaY))
            state.orchestrationScrollY = next
            state.orchestrationScrollSpring.snap(to: next)
        case .settings:
            let next = max(0, min(state.settingsMaxScrollY, state.settingsScrollY + deltaY))
            state.settingsScrollY = next
            state.settingsScrollSpring.snap(to: next)
            state.settingsScrollActivityTime = state.elapsedTime
        case .surface:
            let next = max(0, min(state.artifactMaxScrollY, state.artifactScrollY + deltaY))
            state.artifactScrollY = next
            state.artifactScrollSpring.snap(to: next)
            state.surfaceScrollActivityTime = state.elapsedTime
        case .fileViewer:
            let next = max(0, min(state.fileViewerMaxScrollY, state.fileViewerScrollY + deltaY))
            state.fileViewerScrollY = next
            state.fileViewerScrollSpring.snap(to: next)
            state.fileViewerScrollActivityTime = state.elapsedTime
        }
    }

    private func syncTextInputAfterAction(_ action: HitAction) {
        switch action {
        case .focusComposer:
            textInputBridge.focus(target: .composer)
        case .promptPairing:
            textInputBridge.focus(target: .secondary(.pairHostCode))
        case .promptNewSession:
            textInputBridge.focus(target: .secondary(.newSessionPrompt))
        case .toggleCommandPalette:
            if renderer.commandPalette.isOpen {
                textInputBridge.focus(target: .secondary(.commandPaletteQuery))
            } else {
                textInputBridge.blur()
            }
        case .executePaletteItem(.openGoalLauncher):
            textInputBridge.focus(target: .secondary(.goalObjective))
        case .settingsSurfaceAction(.focusSettingsSearch):
            textInputBridge.focus(target: .secondary(.settingsSearch))
        case .settingsSurfaceAction(.focusSettingsNewProfileName):
            textInputBridge.focus(target: .secondary(.settingsNewProfileName))
        case .settingsSurfaceAction(.submitSettingsNewProfile):
            textInputBridge.blur()
        case .openDocumentReviewFeedback, .focusDocumentReviewNote:
            textInputBridge.focus(target: .secondary(.documentReviewNote))
        case .workSurfaceAction(.toggleQuickCaptureOpen):
            if state.workQuickCaptureOpen && !state.workQuickCaptureSubmitting {
                textInputBridge.focus(target: .secondary(.workQuickCapture))
            } else {
                textInputBridge.blur()
            }
        case .workSurfaceAction(.closeQuickCapture):
            textInputBridge.blur()
        case .workSurfaceAction(.focusQuickCapture):
            if !state.workQuickCaptureSubmitting {
                textInputBridge.focus(target: .secondary(.workQuickCapture))
            }
        case .workSurfaceAction(.submitQuickCapture):
            if !state.workQuickCaptureExceedsUTF16Limit {
                textInputBridge.blur()
            } else {
                textInputBridge.syncFromCoreToTextView()
            }
        case .routineSurfaceAction(.toggleComposerOpen), .routineSurfaceAction(.editRoutine):
            if state.routineComposer.isOpen && !state.routineComposer.isSubmitting {
                textInputBridge.focus(target: .secondary(.routinePrompt))
            } else {
                textInputBridge.blur()
            }
        case .routineSurfaceAction(.closeComposer):
            textInputBridge.blur()
        case .routineSurfaceAction(.focusComposerField(let field)):
            if !state.routineComposer.isSubmitting {
                textInputBridge.focus(target: .secondary(field.secondaryFieldID))
            }
        case .routineSurfaceAction(.applySchedulePreset):
            if case .secondary(.routineSchedule) = textInputBridge.activeTarget {
                textInputBridge.syncFromCoreToTextView()
            }
        case .routineSurfaceAction(.submitComposer):
            if state.routineComposer.isSubmitting || !state.routineComposer.isOpen {
                textInputBridge.blur()
            }
        case .executePaletteItem(.newRoutine):
            if state.routineComposer.isOpen && !state.routineComposer.isSubmitting {
                textInputBridge.focus(target: .secondary(.routinePrompt))
            }
        case .inlineMentionAction(.selectAutocomplete), .inlineMentionAction(.restoreFailedDraft):
            textInputBridge.syncFromCoreToTextView()
        default:
            break
        }
    }

    private func handleSecondaryFieldReturn(_ fieldID: SecondaryTextFieldID) {
        switch fieldID {
        case .pairHostURL:
            controller.focusSecondaryTextField(.pairHostCode, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(.pairHostCode))
        case .pairHostCode:
            submitPairHostSheet()
        case .newSessionPrompt:
            submitNewSessionSheet()
        case .newSessionFolderSearch:
            state.newSessionSheet.commitHighlightedFolder()
            textInputBridge.focus(target: .secondary(.newSessionPrompt))
            state.markDirty()
        case .goalObjective:
            controller.focusSecondaryTextField(.goalCheckCommand, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(.goalCheckCommand))
        case .goalCheckCommand:
            controller.submitGoalLauncherSheet()
            textInputBridge.blur()
        case .commandPaletteQuery, .commandPaletteSubAction:
            if let selected = renderer.commandPalette.selectedItem() {
                controller.executePaletteCommand(selected.action)
                if state.isRoutinesTabActive && state.routineComposer.isOpen,
                   let rField = state.routineComposer.focusedField {
                    textInputBridge.focus(target: .secondary(rField.secondaryFieldID))
                } else if state.newSessionSheet.isOpen {
                    textInputBridge.focus(target: .secondary(.newSessionPrompt))
                } else if state.goalLauncherSheet.isOpen {
                    textInputBridge.focus(target: .secondary(.goalObjective))
                } else if state.pairHostSheet.isOpen {
                    textInputBridge.focus(target: .secondary(.pairHostCode))
                } else {
                    textInputBridge.blur()
                }
            } else {
                controller.dismissActiveOverlay()
                textInputBridge.blur()
            }
        case .settingsSearch, .findInThread, .appWindowFilter, .documentReviewNote:
            textInputBridge.blur()
        case .settingsNewProfileName:
            textInputBridge.commitMarkedTextIfNeeded()
            controller.handle(action: .settingsSurfaceAction(.submitSettingsNewProfile))
            textInputBridge.blur()
        case .workQuickCapture:
            textInputBridge.commitMarkedTextIfNeeded()
            controller.handle(action: .workSurfaceAction(.submitQuickCapture))
            if !state.workQuickCaptureExceedsUTF16Limit {
                textInputBridge.blur()
            }
        case .routinePrompt:
            textInputBridge.commitMarkedTextIfNeeded()
            if state.routineComposer.canSubmit {
                controller.handle(action: .routineSurfaceAction(.submitComposer))
                textInputBridge.blur()
            } else {
                controller.focusSecondaryTextField(.routineSchedule, fromKeyboard: false)
                textInputBridge.focus(target: .secondary(.routineSchedule))
            }
        case .routineSchedule:
            textInputBridge.commitMarkedTextIfNeeded()
            if state.routineComposer.canSubmit {
                controller.handle(action: .routineSurfaceAction(.submitComposer))
                textInputBridge.blur()
            } else {
                controller.focusSecondaryTextField(.routinePrompt, fromKeyboard: false)
                textInputBridge.focus(target: .secondary(.routinePrompt))
            }
        case .routineCheckCommand:
            textInputBridge.commitMarkedTextIfNeeded()
            if state.routineComposer.canSubmit {
                controller.handle(action: .routineSurfaceAction(.submitComposer))
            }
            textInputBridge.blur()
        }
        requestRender()
    }

    // MARK: - WorkspaceHostDelegate

    func focusComposer() {
        textInputBridge.focus(target: .composer)
        requestRender()
    }

    func blurComposer() {
        if textInputBridge.activeTarget == .composer {
            textInputBridge.blur()
        }
        requestRender()
    }

    func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text
    }

    func openExternalURL(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return
        }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    func discardIMEIfNeeded() {
        textInputBridge.discardMarkedTextWithoutWriteback()
    }

    func toggleVoiceRecording() {
        if state.voiceModeActive {
            voiceEngine.toggleMute()
        } else {
            controller.handle(action: .enterVoiceMode)
        }
    }

    func enterVoiceMode() {
        textInputBridge.blur()
        voiceEngine.startVoiceMode()
        requestRender()
    }

    func exitVoiceMode() {
        voiceEngine.stopVoiceMode()
        requestRender()
    }

    func toggleVoiceModeMute() {
        voiceEngine.toggleMute()
        requestRender()
    }

    func handleVoiceModeOrbTap() {
        voiceEngine.handleOrbTap()
        requestRender()
    }

    func performCompanionHaptic() {
        impactMedium.impactOccurred()
    }

    func syncOSRLifecycle() {}
    func shutdownOSR() {}
    func selectPreviewURL(_ url: URL) {}
    func notifyWebSlotResized(_ size: CGSize) {}
    func notifyTerminalGridResized(cols: Int, rows: Int) {
        terminalStub.resize(cols: cols, rows: rows)
    }
    func resetTerminalSession() {}

    func openPairingSheet() {
        // Called BY `WorkspaceController.openPairHostSheet()` — only handle UIKit keyboard focus (never recurse!)
        textInputBridge.focus(target: .secondary(.pairHostCode))
        requestRender()
    }

    func openNewSessionSheet() {
        // Called BY `WorkspaceController.openNewSessionSheet()` — only handle UIKit keyboard focus (never recurse!)
        textInputBridge.focus(target: .secondary(.newSessionPrompt))
        requestRender()
    }

    func submitComposer() {
        textInputBridge.commitMarkedTextIfNeeded()
        if state.isMentionPopupEffectivelyVisible && controller.acceptSelectedMentionAutocomplete() {
            textInputBridge.syncFromCoreToTextView()
            impactLight.impactOccurred()
            state.markDirty()
            requestRender()
            return
        }
        let draft = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty || !state.pendingAttachments.isEmpty else { return }
        if controller.trySubmitComposerAsInlineMention(fromVoice: false) {
            textInputBridge.syncFromCoreToTextView()
            // Only blur keyboard when the mention was actually dispatched (composer cleared);
            // keep focus if blocked with a notice (e.g. attachments / loading metadata / unsupported host).
            if state.composerEditor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textInputBridge.blur()
                controller.setFocus(.none)
            }
            impactLight.impactOccurred()
            state.markDirty()
            requestRender()
            return
        }
        let attachments = state.pendingAttachments
        if client.sendMessage(text: draft, attachments: attachments, clearComposer: true) {
            state.pendingAttachments.removeAll()
            textInputBridge.syncFromCoreToTextView()
            textInputBridge.blur()
            controller.setFocus(.none)
            impactLight.impactOccurred()
            state.markDirty()
            requestRender()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if state.isMentionPopupEffectivelyVisible && !state.composerEditor.hasMarkedText {
            for press in presses {
                guard let key = press.key else { continue }
                let hasNoCmdCtrlOpt = !key.modifierFlags.contains(.command)
                    && !key.modifierFlags.contains(.control)
                    && !key.modifierFlags.contains(.alternate)
                guard hasNoCmdCtrlOpt else { continue }
                switch key.keyCode {
                case .keyboardUpArrow where !key.modifierFlags.contains(.shift):
                    if controller.stepMentionAutocompleteSelection(delta: -1) {
                        requestRender()
                        return
                    }
                case .keyboardDownArrow where !key.modifierFlags.contains(.shift):
                    if controller.stepMentionAutocompleteSelection(delta: 1) {
                        requestRender()
                        return
                    }
                case .keyboardTab where !key.modifierFlags.contains(.shift):
                    if controller.acceptSelectedMentionAutocomplete() {
                        textInputBridge.syncFromCoreToTextView()
                        requestRender()
                        return
                    }
                case .keyboardReturnOrEnter where !key.modifierFlags.contains(.shift):
                    if controller.acceptSelectedMentionAutocomplete() {
                        textInputBridge.syncFromCoreToTextView()
                        requestRender()
                        return
                    }
                case .keyboardEscape:
                    controller.dismissMentionPopup()
                    requestRender()
                    return
                default:
                    break
                }
            }
        }
        super.pressesBegan(presses, with: event)
    }

    func prefillComposer(_ text: String) {
        state.composerEditor.setText(text, selectEnd: true, recordUndo: true)
        textInputBridge.syncFromCoreToTextView()
        state.markDirty()
        requestRender()
    }

    func openMicrophoneSettings() {
        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(settingsURL, options: [:], completionHandler: nil)
        }
    }

    func openQRScanner() {
        textInputBridge.blur()
        let scanner = IOSQRScannerViewController()
        scanner.modalPresentationStyle = .fullScreen
        scanner.onScannedPayload = { [weak self] payload in
            guard let self else { return }
            if let url = URL(string: payload), url.scheme?.lowercased() == "superspace" {
                self.handleIncomingURL(url)
                return
            }
            self.state.pairHostSheet.applyHostURLValue(payload)
            if self.state.pairHostSheet.canSubmit {
                self.submitPairHostSheet()
            } else {
                self.textInputBridge.focus(target: .secondary(.pairHostCode))
                self.state.markDirty()
                self.requestRender()
            }
        }
        present(scanner, animated: true)
    }

    func confirmBiometricApproval(reason: String, completion: @escaping (Bool) -> Void) {
        biometricGate.confirm(reason: reason) { ok in
            completion(ok)
        }
    }

    func handleModalSheetAction(_ action: ModalSheetHitAction) {
        switch action {
        case .dismissSheet:
            textInputBridge.blur()
            controller.dismissActiveOverlay()
        case .selectNewSessionFolder(let idx):
            state.newSessionSheet.selectFolder(at: idx)
        case .cycleNewSessionFolder(let delta):
            state.newSessionSheet.cycleFolder(delta: delta)
        case .toggleNewSessionFolderBrowser:
            state.newSessionSheet.toggleFolderBrowser()
        case .focusNewSessionFolderSearch:
            controller.focusSecondaryTextField(.newSessionFolderSearch, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(.newSessionFolderSearch))
        case .toggleNewSessionLocalBrowse:
            state.newSessionSheet.browsingLocalDisk.toggle()
        case .navigateLocalDir(let path):
            state.newSessionSheet.navigateLocalDirectory(path)
        case .selectLocalDirAsFolder(let path):
            state.newSessionSheet.selectLocalDirectoryAsFolder(path)
        case .selectNewSessionBackend(let idx):
            state.newSessionSheet.selectBackend(at: idx)
        case .selectNewSessionProfile(let name):
            _ = state.newSessionSheet.selectProfile(named: name)
        case .refreshNewSessionOptions:
            client.fetchStartOptions()
            client.fetchQuota()
        case .openProfileLogin(let name, let backend):
            let pinnedHostGen = client.currentHostSwitchGen
            Task { [weak self] in
                _ = await self?.client.openProfileLogin(name: name, backend: backend, expectedHostGen: pinnedHostGen)
            }
        case .copyProfileLoginCommand(let cmd):
            copyToClipboard(cmd)
        case .selectNewSessionMode(let idx):
            state.newSessionSheet.selectMode(at: idx)
        case .focusNewSessionPrompt:
            state.newSessionSheet.folderBrowserOpen = false
            controller.focusSecondaryTextField(.newSessionPrompt, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(.newSessionPrompt))
        case .submitNewSession:
            submitNewSessionSheet()
        case .focusPairHostURL:
            controller.focusSecondaryTextField(.pairHostURL, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(.pairHostURL))
        case .focusPairCode:
            controller.focusSecondaryTextField(.pairHostCode, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(.pairHostCode))
        case .submitPairCode:
            submitPairHostSheet()
        case .focusGoalObjective:
            controller.focusSecondaryTextField(.goalObjective, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(.goalObjective))
        case .focusGoalCheckCommand:
            controller.focusSecondaryTextField(.goalCheckCommand, fromKeyboard: false)
            textInputBridge.focus(target: .secondary(.goalCheckCommand))
        case .selectGoalTurnBudget(let idx):
            state.goalLauncherSheet.selectTurnBudget(at: idx)
        case .selectGoalVerifyBackend(let idx):
            state.goalLauncherSheet.selectVerifyBackend(at: idx)
        case .submitGoalLauncher:
            textInputBridge.commitMarkedTextIfNeeded()
            textInputBridge.blur()
            controller.submitGoalLauncherSheet()
        case .openNewSessionFromGoalLauncher:
            controller.openNewSessionSheet()
            textInputBridge.focus(target: .secondary(.newSessionPrompt))
        }
        state.markDirty()
        requestRender()
    }

    // MARK: - Modal Submit Helpers

    private func submitNewSessionSheet() {
        textInputBridge.commitMarkedTextIfNeeded()
        textInputBridge.blur()
        guard !state.newSessionSheet.isSubmitting else { return }
        if let validationError = state.newSessionSheet.validateForSubmission() {
            state.newSessionSheet.errorMessage = validationError
            state.markDirty()
            return
        }
        let prompt = state.newSessionSheet.promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = state.newSessionSheet.selectedFolder
        let backend = state.newSessionSheet.selectedBackendId
        let profile = state.newSessionSheet.selectedProfileName
        let mode = state.newSessionSheet.selectedModeId
        let submitEpoch = state.modalInstanceEpoch
        let pinnedHostGen = client.currentHostSwitchGen

        state.newSessionSheet.isSubmitting = true
        state.newSessionSheet.errorMessage = nil
        state.markDirty()

        Task { [weak self] in
            guard let self else { return }
            let result = await self.client.createSessionResult(
                cwd: cwd,
                backend: backend,
                prompt: prompt,
                permissionMode: mode,
                profile: profile,
                expectedHostGen: pinnedHostGen
            )
            DispatchQueue.main.async {
                guard self.state.modalInstanceEpoch == submitEpoch,
                      self.client.currentHostSwitchGen == pinnedHostGen else { return }
                self.state.newSessionSheet.isSubmitting = false
                if result.ok {
                    self.state.newSessionSheet.promptText = ""
                    self.controller.dismissActiveOverlay()
                } else {
                    self.state.newSessionSheet.errorMessage = result.message
                }
                self.state.markDirty()
                self.requestRender()
            }
        }
    }

    private func submitPairHostSheet() {
        textInputBridge.commitMarkedTextIfNeeded()
        textInputBridge.blur()
        guard !state.pairHostSheet.isSubmitting else { return }
        guard state.pairHostSheet.canSubmit else {
            state.pairHostSheet.statusMessage = "Enter a valid Tailscale host URL and 6-digit code"
            state.pairHostSheet.isError = true
            state.markDirty()
            return
        }
        let targetHost = state.pairHostSheet.hostURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = state.pairHostSheet.codeDigits
        let submitEpoch = state.modalInstanceEpoch

        state.pairHostSheet.clearSecretImmediately()
        state.pairHostSheet.isSubmitting = true
        state.pairHostSheet.statusMessage = secret.isEmpty ? "Connecting…" : "Pairing…"
        state.pairHostSheet.isError = false
        state.markDirty()

        Task { [weak self] in
            guard let self else { return }
            let result = await self.client.switchHostAndPair(hostURLString: targetHost, secretInput: secret)
            DispatchQueue.main.async {
                guard self.state.modalInstanceEpoch == submitEpoch else { return }
                self.state.pairHostSheet.isSubmitting = false
                if result.ok {
                    self.keychainStore.saveCredentials(
                        hostURL: self.client.baseURL,
                        token: self.client.currentVerifiedSecret()
                    )
                    self.state.pairHostSheet.reset(hostURL: self.state.hostURL.absoluteString)
                    self.controller.dismissActiveOverlay()
                    self.state.composerStatusNote = result.message
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                } else {
                    self.state.pairHostSheet.statusMessage = result.message
                    self.state.pairHostSheet.isError = true
                }
                self.state.markDirty()
                self.requestRender()
            }
        }
    }
}
