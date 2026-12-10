import AppKit
import Metal
import QuartzCore
import Darwin
import SuperspaceCore

/// Transparent multi-line AppKit `NSTextView` hosted inside Metal's 120Hz morphing Sky Capsule.
/// Gives native macOS text input: IME / dead keys / Swedish `åäö`, selection, arrow keys,
/// `Shift+Return` newline, `Return` send, `⌘Z` Undo, and `⌘A/C/X/V`.
final class SkyComposerTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onEscape: (() -> Void)?
    var onGlobalKeyShortcut: ((NSEvent) -> Bool)?
    var onFocusChanged: ((Bool) -> Void)?
    var onActivity: (() -> Void)?
    var onMarkedTextChanged: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChanged?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChanged?(false) }
        return ok
    }

    override func keyDown(with event: NSEvent) {
        onActivity?()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if flags.contains(.command) {
            let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
            // Preserve standard AppKit text editing shortcuts inside the composer
            let standardEdit = ["a", "c", "x", "v", "z"].contains(chars)
            if !standardEdit, onGlobalKeyShortcut?(event) == true {
                return
            }
        }

        if !hasMarkedText() {
            // Return / Numpad Enter: Shift+Return or Option+Return inserts newline; plain Return submits
            if event.keyCode == 36 || event.keyCode == 76 {
                if flags.contains(.shift) || flags.contains(.option) {
                    insertNewlineIgnoringFieldEditor(nil)
                    return
                }
                if !flags.contains(.command) {
                    onSubmit?()
                    return
                }
            }
            // Escape blurs composer or exits fullscreen
            if event.keyCode == 53 {
                onEscape?()
                return
            }
        }

        super.keyDown(with: event)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChanged?()
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChanged?()
    }
}

/// Native AppKit + Metal view implementing:
/// - 120Hz ProMotion `CADisplayLink` frame loop with true damage-driven **0Hz idle suspension**
/// - Strictly on-demand Zero-Copy Chromium GPU `IOSurface -> MTLTexture` lifecycle (0 MB when no `.web` slot is open)
/// - Strictly on-demand Native `forkpty` Terminal PTY with full VT100 keyboard & paste forwarding
/// - Native cross-block text selection & `⌘F` find-in-thread across Chat and Diffs
/// - `NSMagnificationGestureRecognizer` continuous 1:1 trackpad pinch-to-fullscreen
/// - Native transparent multi-line AppKit `NSTextView` overlay tracking the 120Hz Sky Capsule
/// - Native `NSAlert` sheets for 6-digit Tailscale pairing (`⌘P`) and New Session (`⌘N`)
final class MetalWorkspaceView: NSView, NSTextViewDelegate {
    let metalLayer = CAMetalLayer()
    let osrBridge: ChromiumOSRBridge
    let terminalPTY = LocalTerminalPTY()
    let renderer: MetalRenderer
    let state: WorkspaceState
    let client: SuperspaceClient

    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var justWokeFromIdle: Bool = false
    private var lastMagnification: CGFloat = 0
    private var pinchActive: Bool = false
    private var osrMouseDownActive: Bool = false
    private var textSelectionDragging: Bool = false
    private var activeResizeDivider: String? = nil
    private var webSlotFocused: Bool = false
    private var trackingAreaRef: NSTrackingArea?
    private var windowCloseObserver: NSObjectProtocol?
    private var remoteTerminal: RemoteTerminalClient?
    private var remoteTerminalSessionId: String?
    private let voiceRecorder = NativeVoiceRecorder()

    // Native transparent multi-line AppKit composer overlay
    private let composerScrollView = NSScrollView()
    private let composerTextView = SkyComposerTextView()
    private var lastAppliedComposerFrame: CGRect = .zero
    private var lastAppliedLightTone: CGFloat = -1

    // Harness & lifecycle flags
    var inHarnessMode: Bool = false
    var suppressOverlayComposer: Bool = false
    var isRecordingDemo: Bool = false
    var backingScaleOverride: CGFloat? = nil
    var launchStartTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    var firstFrameReported: Bool = false
    var onFirstFrame: ((Double) -> Void)?
    var onTick: ((MetalWorkspaceView, Int) -> String?)?
    private var frameIndex: Int = 0

    init(frame: NSRect, device: MTLDevice, state: WorkspaceState, client: SuperspaceClient) throws {
        guard let queue = device.makeCommandQueue() else {
            throw NSError(domain: "MetalWorkspaceView", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create MTLCommandQueue"])
        }
        let osr = ChromiumOSRBridge(device: device, commandQueue: queue)
        self.osrBridge = osr
        self.renderer = try MetalRenderer(
            device: device,
            commandQueue: queue,
            webProvider: osr,
            terminalProvider: self.terminalPTY
        )
        self.state = state
        self.client = client
        super.init(frame: frame)

        wantsLayer = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        layer = metalLayer

        // Continuous trackpad pinch gesture (1:1 tracking with preserved spring momentum)
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)

        setupComposerOverlay()

        // Wire reactive damage-driven wake hooks
        state.onNeedsDisplay = { [weak self] in
            self?.requestRender()
        }
        state.onWebContentChanged = { [weak self] in
            self?.syncOSRLifecycle()
        }
        client.onPreviewOriginActivated = { [weak self] _ in
            self?.syncOSRLifecycle()
        }
        osrBridge.onNewFrame = { [weak self] in
            guard let self else { return }
            if self.state.hasWebSlotOpen {
                self.requestRender()
            }
        }
        terminalPTY.onOutput = { [weak self] in
            self?.requestRender()
        }
        renderer.onTerminalResize = { [weak self] cols, rows in
            guard let self, self.client.isTailnetHost else { return }
            self.remoteTerminal?.resize(cols: cols, rows: rows)
        }
        renderer.onWebViewportSizeChanged = { [weak self] widthPt, heightPt in
            self?.osrBridge.updateViewportSize(widthPt: widthPt, heightPt: heightPt)
        }
        voiceRecorder.onAudioLevel = { [weak self] level in
            guard let self else { return }
            self.state.voiceAudioLevel = level
            self.requestRender()
        }
        voiceRecorder.onStateChange = { [weak self] recording, note in
            guard let self else { return }
            self.state.voiceRecording = recording
            if !recording {
                self.state.voiceAudioLevel = 0
            }
            if let note, !note.isEmpty {
                self.state.composerStatusNote = note
                self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
            } else if !recording && self.state.composerStatusNote == "Listening…" {
                self.state.composerStatusNote = nil
            }
            self.state.markDirty()
            self.requestRender()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        shutdown()
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    // MARK: - Native Transparent Multi-Line AppKit Composer Setup

    private func setupComposerOverlay() {
        composerScrollView.drawsBackground = false
        composerScrollView.borderType = .noBorder
        composerScrollView.hasVerticalScroller = false
        composerScrollView.hasHorizontalScroller = false
        composerScrollView.autohidesScrollers = true
        composerScrollView.isHidden = true

        composerTextView.delegate = self
        composerTextView.drawsBackground = false
        composerTextView.backgroundColor = .clear
        composerTextView.isRichText = false
        composerTextView.importsGraphics = false
        composerTextView.allowsUndo = true
        composerTextView.isEditable = true
        composerTextView.isSelectable = true
        composerTextView.isAutomaticQuoteSubstitutionEnabled = false
        composerTextView.isAutomaticDashSubstitutionEnabled = false
        composerTextView.isAutomaticTextReplacementEnabled = false
        composerTextView.isVerticallyResizable = true
        composerTextView.isHorizontallyResizable = false
        composerTextView.minSize = NSSize(width: 40, height: 22)
        composerTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        composerTextView.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        composerTextView.textContainerInset = NSSize(width: 0, height: 2)
        composerTextView.textContainer?.lineFragmentPadding = 0
        composerTextView.textContainer?.widthTracksTextView = true
        composerTextView.textContainer?.containerSize = NSSize(width: 360, height: CGFloat.greatestFiniteMagnitude)

        composerTextView.onSubmit = { [weak self] in
            self?.submitComposer()
        }
        composerTextView.onEscape = { [weak self] in
            self?.handleEscapeAction()
        }
        composerTextView.onGlobalKeyShortcut = { [weak self] event in
            self?.handleGlobalCommandShortcut(event) ?? false
        }
        composerTextView.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            self.state.composerFocused = focused
            if focused {
                self.state.terminalFocused = false
                self.webSlotFocused = false
            }
            self.state.markDirty()
        }
        composerTextView.onActivity = { [weak self] in
            self?.state.markDirty()
        }
        composerTextView.onMarkedTextChanged = { [weak self] in
            self?.syncComposerStateFromTextView()
        }

        composerScrollView.documentView = composerTextView
        addSubview(composerScrollView)
    }

    private func focusComposer() {
        state.terminalFocused = false
        webSlotFocused = false
        guard !inHarnessMode && !suppressOverlayComposer else {
            state.composerFocused = true
            state.markDirty()
            return
        }
        if composerScrollView.isHidden && state.currentComposerInputRectPt.width >= 20 {
            syncComposerOverlayGeometry()
        }
        window?.makeFirstResponder(composerTextView)
        state.composerFocused = true
        state.markDirty()
    }

    private func blurComposer() {
        if window?.firstResponder === composerTextView {
            window?.makeFirstResponder(self)
        }
        state.composerFocused = false
        state.markDirty()
    }

    private func submitComposer() {
        let payload = composerTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return }
        composerTextView.string = ""
        state.composerText = ""
        state.markedText = ""
        state.composerHeightPt = 44
        composerTextView.undoManager?.removeAllActions()
        client.sendMessage(text: payload)
        state.markDirty()
    }

    private func syncComposerStateFromTextView() {
        let text = composerTextView.string
        state.composerText = text
        if composerTextView.hasMarkedText() {
            let mr = composerTextView.markedRange()
            let ns = text as NSString
            if mr.location != NSNotFound && mr.location + mr.length <= ns.length {
                state.markedText = ns.substring(with: mr)
            } else {
                state.markedText = " "
            }
        } else {
            state.markedText = ""
        }

        if text.isEmpty && !composerTextView.hasMarkedText() {
            state.composerHeightPt = 44
        } else if let lm = composerTextView.layoutManager, let tc = composerTextView.textContainer {
            lm.ensureLayout(for: tc)
            let usedH = lm.usedRect(for: tc).height
            state.composerHeightPt = max(44, min(112, ceil(usedH) + 24))
        }
        state.markDirty()
    }

    private func syncComposerTextToOverlay() {
        if composerTextView.string != state.composerText {
            composerTextView.string = state.composerText
            composerTextView.setSelectedRange(NSRange(location: (state.composerText as NSString).length, length: 0))
        }
        if state.composerText.isEmpty && !composerTextView.hasMarkedText() {
            state.composerHeightPt = 44
        } else if let lm = composerTextView.layoutManager, let tc = composerTextView.textContainer {
            lm.ensureLayout(for: tc)
            let usedH = lm.usedRect(for: tc).height
            state.composerHeightPt = max(44, min(112, ceil(usedH) + 24))
        }
        state.markDirty()
    }

    private func syncComposerOverlayGeometry() {
        let shouldShow = !inHarnessMode && !suppressOverlayComposer && !renderer.commandPalette.isOpen && !state.settingsOpen && state.currentComposerInputRectPt.width >= 24 && state.currentComposerInputRectPt.height >= 18
        if composerScrollView.isHidden != !shouldShow {
            composerScrollView.isHidden = !shouldShow
        }
        guard shouldShow else { return }

        let targetRect = state.currentComposerInputRectPt
        let frameMoved =
            abs(targetRect.origin.x - lastAppliedComposerFrame.origin.x) > 0.1 ||
            abs(targetRect.origin.y - lastAppliedComposerFrame.origin.y) > 0.1 ||
            abs(targetRect.size.width - lastAppliedComposerFrame.size.width) > 0.1 ||
            abs(targetRect.size.height - lastAppliedComposerFrame.size.height) > 0.1

        if frameMoved {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            composerScrollView.frame = targetRect
            if abs(composerTextView.frame.width - targetRect.width) > 0.25 {
                composerTextView.frame = NSRect(x: 0, y: 0, width: targetRect.width, height: max(targetRect.height, composerTextView.frame.height))
                composerTextView.textContainer?.containerSize = NSSize(width: targetRect.width, height: CGFloat.greatestFiniteMagnitude)
            }
            CATransaction.commit()
            lastAppliedComposerFrame = targetRect
        }

        let light = CGFloat(max(0.0, min(1.0, state.themeSpring.position)))
        if abs(light - lastAppliedLightTone) > 0.02 {
            let r = 0.97 + (0.07 - 0.97) * light
            let g = 0.98 + (0.10 - 0.98) * light
            let b = 1.00 + (0.16 - 1.00) * light
            let col = NSColor(calibratedRed: r, green: g, blue: b, alpha: 0.96)
            composerTextView.textColor = col
            composerTextView.insertionPointColor = col
            lastAppliedLightTone = light
        }
    }

    func textDidChange(_ notification: Notification) {
        syncComposerStateFromTextView()
    }

    // MARK: - View Lifecycle & Strictly On-Demand OSR / Terminal PTY

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            windowCloseObserver = nil
        }

        guard let win = window else {
            stopDisplayLink()
            voiceRecorder.cancel()
            osrBridge.stop()
            terminalPTY.stop()
            remoteTerminal?.stop()
            remoteTerminal = nil
            remoteTerminalSessionId = nil
            renderer.isRemoteTerminalConnected = false
            renderer.remoteTerminalStatusLabel = nil
            return
        }

        metalLayer.contentsScale = win.backingScaleFactor
        win.makeFirstResponder(self)

        // Strictly on-demand: do NOT eagerly boot Chromium OSR or PTY unless those slots are open!
        syncOSRLifecycle()
        syncTerminalLifecycle()

        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            self?.shutdown()
        }

        startDisplayLink()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor {
            metalLayer.contentsScale = scale
            state.markDirty()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        state.markDirty()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    func shutdown() {
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            windowCloseObserver = nil
        }
        stopDisplayLink()
        voiceRecorder.cancel()
        osrBridge.stop()
        terminalPTY.stop()
        remoteTerminal?.stop()
        remoteTerminal = nil
        remoteTerminalSessionId = nil
        renderer.isRemoteTerminalConnected = false
        renderer.remoteTerminalStatusLabel = nil
    }

    /// Starts Chromium OSR lazily ONLY when a `.web` companion slot is open; schedules 20s idle teardown otherwise.
    func syncOSRLifecycle() {
        if state.hasWebSlotOpen {
            let rect = webSlotRectPt()
            let initW = max(320, Int((rect?.width ?? bounds.width * 0.50).rounded()))
            let initH = max(280, Int((rect?.height ?? (bounds.height - 60)).rounded()))
            osrBridge.ensureStarted(widthPt: initW, heightPt: initH)
            syncWebContent()
        } else {
            webSlotFocused = false
            osrBridge.scheduleIdleShutdown(afterSeconds: 20.0)
        }
    }

    /// Starts either the zero-latency local `forkpty` shell (localhost) or a host-owned remote
    /// Tailscale PTY (`RemoteTerminalClient` over `https://*.ts.net`) lazily ONLY when `.terminal` is open.
    func syncTerminalLifecycle() {
        if state.companionSlots.contains(.terminal) {
            if client.isTailnetHost {
                if terminalPTY.isRunning {
                    terminalPTY.stop()
                }
                if remoteTerminal == nil {
                    let apiClient = self.client
                    if let remote = try? RemoteTerminalClient(
                        baseURL: apiClient.baseURL,
                        keyProvider: { [weak apiClient] in apiClient?.currentVerifiedSecret() }
                    ) {
                        remote.onOutput = { [weak self] data in
                            self?.terminalPTY.feedRemoteOutput(data)
                        }
                        remote.onStateChange = { [weak self] label in
                            guard let self else { return }
                            self.renderer.isRemoteTerminalConnected = self.remoteTerminal?.isConnected ?? false
                            self.renderer.remoteTerminalStatusLabel = label
                            self.state.markDirty()
                        }
                        self.remoteTerminal = remote
                    }
                }
                let desiredSid = state.activeSessionId
                if remoteTerminalSessionId != desiredSid || remoteTerminal?.activeTerminalId == nil {
                    let grid = renderer.currentTerminalGridSize
                    remoteTerminalSessionId = desiredSid
                    remoteTerminal?.open(sessionId: desiredSid, cols: grid.cols, rows: grid.rows)
                }
            } else {
                if let remote = remoteTerminal {
                    remote.stop()
                    remoteTerminal = nil
                    remoteTerminalSessionId = nil
                    renderer.isRemoteTerminalConnected = false
                    renderer.remoteTerminalStatusLabel = nil
                }
                if !terminalPTY.isRunning {
                    let cwd = state.activeSessionCwd ?? NSHomeDirectory()
                    terminalPTY.start(cwd: cwd)
                }
            }
        } else {
            state.terminalFocused = false
            if let remote = remoteTerminal {
                remote.close()
                remoteTerminalSessionId = nil
                renderer.isRemoteTerminalConnected = false
                renderer.remoteTerminalStatusLabel = nil
            }
        }
    }

    func syncWebContent() {
        guard osrBridge.isRunning else { return }
        let light = state.lightModeTarget
        if let origin = state.previewStatus.origin, !origin.isEmpty, state.previewStatus.activePort != nil {
            osrBridge.loadURL(origin, contentKey: "preview:\(origin)")
        } else if let art = state.selectedArtifact, art.kind == "visual" {
            let html = ChromiumOSRBridge.wrapVisualFragment(
                title: art.title,
                bodyHTML: art.content,
                lightMode: light
            )
            osrBridge.loadHTML(html, contentKey: "artifact:\(art.id):\(light ? 1 : 0)")
        } else if let vis = state.inlineVisualHTML {
            let html = ChromiumOSRBridge.wrapVisualFragment(
                title: vis.title,
                bodyHTML: vis.html,
                lightMode: light
            )
            osrBridge.loadHTML(html, contentKey: "inline:\(vis.title):\(vis.html.count):\(light ? 1 : 0)")
        } else {
            osrBridge.loadHTML(
                ChromiumOSRBridge.builtInInteractiveHTML,
                contentKey: "builtin-live-web-stress"
            )
        }
    }

    private func webSlotRectPt() -> CGRect? {
        guard let idx = state.companionSlots.firstIndex(of: .web),
              idx < state.currentSlotRectsPt.count else { return nil }
        return state.currentSlotRectsPt[idx]
    }

    private func slotKindAndRect(at pt: CGPoint) -> (index: Int, kind: CompanionSlotKind, rect: CGRect)? {
        let count = min(state.companionSlots.count, state.currentSlotRectsPt.count)
        let fsIdx = max(0, min(state.activeFullscreenSlotIndex, max(0, count - 1)))
        // Check active fullscreen slot first so it wins during expansion morph
        if fsIdx < count && state.currentSlotRectsPt[fsIdx].contains(pt) {
            return (fsIdx, state.companionSlots[fsIdx], state.currentSlotRectsPt[fsIdx])
        }
        for i in 0..<count where i != fsIdx {
            if state.currentSlotRectsPt[i].contains(pt) {
                return (i, state.companionSlots[i], state.currentSlotRectsPt[i])
            }
        }
        return nil
    }

    // MARK: - 120Hz ProMotion DisplayLink & True Damage-Driven 0Hz Idle Suspension

    func startDisplayLink() {
        stopDisplayLink()
        let link = self.displayLink(target: self, selector: #selector(displayLinkTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
        state.isDisplaySuspended = false
        lastFrameTimestamp = CACurrentMediaTime()
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    /// Wakes the 120Hz ProMotion `CADisplayLink` in `<1ms` whenever user input, SSE state,
    /// PTY output, resize, or a new Chromium `IOSurface` frame arrives.
    func requestRender() {
        let wake = { [weak self] in
            guard let self else { return }
            guard let link = self.displayLink else {
                if self.window != nil {
                    self.startDisplayLink()
                }
                return
            }
            if link.isPaused {
                link.isPaused = false
                self.state.isDisplaySuspended = false
                self.lastFrameTimestamp = CACurrentMediaTime()
                self.justWokeFromIdle = true
            }
        }
        if Thread.isMainThread {
            wake()
        } else {
            DispatchQueue.main.async(execute: wake)
        }
    }

    @objc private func displayLinkTick(_ link: CADisplayLink) {
        let now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime()
        let dt = lastFrameTimestamp > 0 ? (now - lastFrameTimestamp) : (1.0 / 120.0)
        lastFrameTimestamp = now

        let clampedDt = isRecordingDemo ? (1.0 / 60.0) : max(0.001, min(0.05, dt))
        if frameIndex > 2 && !justWokeFromIdle {
            state.recordTelemetry(frameIntervalMs: dt * 1000.0, gpuMs: state.lastGpuTimeMs)
        }
        justWokeFromIdle = false

        state.stepSprings(dt: clampedDt)

        let capturePath = onTick?(self, frameIndex)
        let scale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
        let useOverlay = !inHarnessMode && !suppressOverlayComposer

        let presented = autoreleasepool {
            renderer.render(
                to: metalLayer,
                state: state,
                sizePt: bounds.size,
                backingScale: scale,
                useNativeOverlayComposer: useOverlay,
                captureToPNGPath: capturePath
            )
        }

        syncComposerOverlayGeometry()

        if presented && !firstFrameReported {
            firstFrameReported = true
            let coldMs = (CFAbsoluteTimeGetCurrent() - launchStartTime) * 1000.0
            onFirstFrame?(coldMs)
        }
        frameIndex += 1

        // True damage-driven 0Hz idle suspension when settled and calm
        if !inHarnessMode && !pinchActive && state.canSuspendTo0Hz {
            displayLink?.isPaused = true
            state.isDisplaySuspended = true
            state.idleSuspensionCount += 1
        }
    }

    // MARK: - Continuous Trackpad Pinch Gesture (`NSMagnificationGestureRecognizer`)

    @objc private func handlePinch(_ rec: NSMagnificationGestureRecognizer) {
        state.markDirty()
        let loc = rec.location(in: self)
        let now = CACurrentMediaTime()

        switch rec.state {
        case .began:
            if let hitSlot = slotKindAndRect(at: loc), state.expansionSpring.position < 0.15 {
                state.activeFullscreenSlotIndex = hitSlot.index
                pinchActive = true
                lastMagnification = rec.magnification
                state.expansionSpring.beginGesture(timestamp: now)
            } else if state.currentArtifactRectPt.contains(loc) || state.expansionSpring.position > 0.15 {
                pinchActive = true
                lastMagnification = rec.magnification
                state.expansionSpring.beginGesture(timestamp: now)
            } else {
                pinchActive = false
            }
        case .changed:
            guard pinchActive else { return }
            let delta = Double(rec.magnification - lastMagnification) * 1.65
            lastMagnification = rec.magnification
            state.expansionSpring.trackGesture(delta: delta, timestamp: now)
        case .ended, .cancelled:
            guard pinchActive else { return }
            pinchActive = false
            let chosen = state.expansionSpring.endGesture(snapTargets: (0.0, 1.0), velocityProjectionSec: 0.14)
            if chosen > 0.5 {
                state.skyCardsVisible = true
                state.skyCardsSpring.animate(to: 1.0)
            } else {
                state.skyDeckFanned = false
                state.deckFanSpring.animate(to: 0.0)
            }
        default:
            break
        }
    }

    // MARK: - Pointer, Text Selection, Terminal & Chromium OSR Forwarding

    private func topHitRegion(at pt: CGPoint) -> HitRegion? {
        for region in state.hitRegions.reversed() {
            if region.rectPt.contains(pt) {
                return region
            }
        }
        return nil
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        requestRender()

        if activeResizeDivider == nil {
            if let hit = topHitRegion(at: pt), case .startResizeDivider = hit.action {
                NSCursor.resizeLeftRight.set()
            } else {
                NSCursor.arrow.set()
            }
        }

        if let webRect = webSlotRectPt(), webRect.contains(pt) {
            if let hit = topHitRegion(at: pt) {
                switch hit.action {
                case .artifactArea, .focusSlot:
                    let relX = Double(pt.x - webRect.origin.x)
                    let relY = Double(pt.y - webRect.origin.y)
                    osrBridge.sendMouseMove(xPt: relX, yPt: relY)
                default:
                    break
                }
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if let divider = activeResizeDivider {
            NSCursor.resizeLeftRight.set()
            let W = Float(max(400, bounds.width))
            if divider == "sidebar" {
                state.sidebarWidthPt = max(168, min(Float(pt.x), W * 0.28))
            } else if divider == "chat" {
                let sidebarW = max(168, min(state.sidebarWidthPt, W * 0.28))
                let remainingW = max(520, W - sidebarW)
                let desiredChatW = Float(pt.x) - sidebarW
                state.chatSplitRatio = max(0.26, min(0.62, desiredChatW / remainingW))
            }
            return
        }
        if textSelectionDragging {
            renderer.selection.updateSelection(at: pt, atlas: renderer.atlas)
            return
        }
        if osrMouseDownActive, let webRect = webSlotRectPt(), webRect.contains(pt) {
            let relX = Double(pt.x - webRect.origin.x)
            let relY = Double(pt.y - webRect.origin.y)
            osrBridge.sendMouseMove(xPt: relX, yPt: relY)
        }
    }

    override func mouseDown(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        let activeSid = state.activeSessionId ?? state.sessions.first?.id ?? "offline-1"

        // Hit test in reverse painter order (topmost interactive controls first)
        if let region = topHitRegion(at: pt) {
            // While `⌘K` Command Palette is open, only allow executing a palette item or clicking inside the card
            if renderer.commandPalette.isOpen {
                if case .executePaletteItem(let action) = region.action {
                    renderer.commandPalette.close()
                    executePaletteAction(action)
                    state.markDirty()
                    return
                }
                if !renderer.lastCommandPaletteRectPt.contains(pt) {
                    renderer.commandPalette.close()
                    state.markDirty()
                }
                return
            }

            // While `⌘,` Settings Sheet is open, clicks outside dismiss it cleanly
            if state.settingsOpen && !renderer.lastSettingsSheetRectPt.contains(pt) {
                state.settingsOpen = false
                state.markDirty()
                return
            }

            switch region.action {
            case .selectSession(let sid):
                blurComposer()
                state.terminalFocused = false
                webSlotFocused = false
                renderer.selection.clearSelection()
                client.selectSession(sid)
                if client.isTailnetHost && state.companionSlots.contains(.terminal) {
                    DispatchQueue.main.async { [weak self] in
                        self?.syncTerminalLifecycle()
                    }
                }
                return

            case .selectArtifact(let aid):
                blurComposer()
                state.terminalFocused = false
                state.selectArtifact(aid)
                syncOSRLifecycle()
                return

            case .focusComposer:
                renderer.selection.clearSelection()
                focusComposer()
                return

            case .selectScene(let mode):
                blurComposer()
                state.selectScene(mode)
                syncOSRLifecycle()
                return

            case .toggleFullscreen:
                state.toggleFullscreen()
                return

            case .toggleTheme:
                state.toggleTheme()
                if state.hasWebSlotOpen {
                    syncWebContent()
                }
                return

            case .toggleDeckFan:
                state.toggleDeckFan()
                return

            case .toggleSkyCards:
                state.toggleSkyCards()
                return

            case .promptPairing:
                blurComposer()
                presentPairingAlert()
                return

            case .sendPrompt:
                submitComposer()
                return

            case .toggleSlot(let kind):
                blurComposer()
                state.toggleCompanionSlot(kind)
                if kind == .diffs {
                    client.fetchChanges(sessionId: activeSid)
                }
                syncOSRLifecycle()
                syncTerminalLifecycle()
                return

            case .approveRequest(let reqId, let remember, let mode, let revision, let ended):
                let isEnded = ended || (state.pendingRequests.first(where: { $0.requestId == reqId })?.ended ?? false)
                guard !isEnded else {
                    state.composerStatusNote = "Request ended — can only dismiss"
                    state.composerStatusExpiry = state.elapsedTime + 3.0
                    state.markDirty()
                    return
                }
                client.answerRequest(
                    sessionId: activeSid,
                    requestId: reqId,
                    behavior: "allow",
                    remember: remember,
                    mode: mode,
                    expectedRevision: revision,
                    ended: ended
                )
                return

            case .denyRequest(let reqId, let cancel, let revision, let ended):
                client.answerRequest(
                    sessionId: activeSid,
                    requestId: reqId,
                    behavior: "deny",
                    cancel: cancel,
                    expectedRevision: revision,
                    ended: ended
                )
                return

            case .selectQuestionOption(let reqId, let question, let option):
                if state.pendingRequests.first(where: { $0.requestId == reqId })?.ended == true {
                    return
                }
                state.selectQuestionOption(requestId: reqId, question: question, option: option)
                return

            case .submitQuestionAnswers(let reqId, let revision, let ended):
                let isEnded = ended || (state.pendingRequests.first(where: { $0.requestId == reqId })?.ended ?? false)
                guard !isEnded else {
                    state.composerStatusNote = "Request ended — can only dismiss"
                    state.composerStatusExpiry = state.elapsedTime + 3.0
                    state.markDirty()
                    return
                }
                let answers = state.questionDraftAnswers[reqId] ?? [:]
                client.answerRequest(
                    sessionId: activeSid,
                    requestId: reqId,
                    behavior: "answer",
                    answers: answers,
                    expectedRevision: revision,
                    ended: ended
                )
                return

            case .selectDiffFile(let path):
                state.selectedDiffFilePath = path
                state.diffScrollSpring.snap(to: 0)
                state.diffScrollY = 0
                if let file = state.sessionChanges?.files.first(where: { $0.path == path }),
                   file.hunks.isEmpty && !file.binary {
                    client.fetchChanges(sessionId: activeSid, file: path)
                }
                state.markDirty()
                return

            case .refreshDiffs:
                client.fetchChanges(sessionId: activeSid)
                return

            case .cyclePermissionMode:
                let order = ["default", "auto", "plan", "super"]
                let normalized = state.activePermissionMode == "bypassPermissions" ? "super" : state.activePermissionMode
                let nextIdx = ((order.firstIndex(of: normalized) ?? -1) + 1) % order.count
                client.setPermissionMode(sessionId: activeSid, mode: order[nextIdx])
                return

            case .interruptTurn:
                client.interruptSession(sessionId: activeSid)
                return

            case .promptNewSession:
                blurComposer()
                presentNewSessionAlert()
                return

            case .archiveActiveSession:
                client.archiveSession(sessionId: activeSid)
                return

            case .activatePreviewPort(let port):
                client.activatePreview(port: port)
                return

            case .triggerSurfaceAction(let action, let label):
                client.sendSurfaceIntent(action: action, label: label)
                return

            case .focusTerminal:
                blurComposer()
                renderer.selection.clearSelection()
                webSlotFocused = false
                state.terminalFocused = true
                if let tIdx = state.companionSlots.firstIndex(of: .terminal) {
                    state.activeFullscreenSlotIndex = tIdx
                }
                syncTerminalLifecycle()
                window?.makeFirstResponder(self)
                state.markDirty()
                return

            case .copyText(let str):
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(str, forType: .string)
                state.composerStatusNote = "Copied to clipboard"
                state.composerStatusExpiry = state.elapsedTime + 2.5
                state.markDirty()
                return

            case .openURL(let urlStr):
                if let url = URL(string: urlStr),
                   let scheme = url.scheme?.lowercased(),
                   (scheme == "http" || scheme == "https") {
                    NSWorkspace.shared.open(url)
                } else {
                    state.composerStatusNote = "Blocked non-HTTP URL"
                    state.composerStatusExpiry = state.elapsedTime + 2.5
                    state.markDirty()
                }
                return

            case .executePaletteItem(let action):
                renderer.commandPalette.close()
                executePaletteAction(action)
                state.markDirty()
                return

            case .toggleToolExpand(let entryId):
                if state.expandedToolIds.contains(entryId) {
                    state.expandedToolIds.remove(entryId)
                } else {
                    state.expandedToolIds.insert(entryId)
                }
                state.markDirty()
                return

            case .toggleVoice:
                toggleVoiceDictation()
                return

            case .toggleSettings:
                toggleSettingsSheet()
                return

            case .closeSettings:
                state.settingsOpen = false
                state.markDirty()
                return

            case .shutdownOSR:
                osrBridge.stop()
                state.composerStatusNote = "Chromium OSR shut down (0 MB)"
                state.composerStatusExpiry = state.elapsedTime + 3.0
                state.markDirty()
                return

            case .startResizeDivider(let which):
                blurComposer()
                activeResizeDivider = which
                NSCursor.resizeLeftRight.set()
                return

            case .focusSlot(let idx):
                if idx < state.companionSlots.count {
                    state.activeFullscreenSlotIndex = idx
                    let kind = state.companionSlots[idx]
                    if kind == .web, let webRect = webSlotRectPt() {
                        blurComposer()
                        state.terminalFocused = false
                        webSlotFocused = true
                        renderer.selection.clearSelection()
                        if pt.y < 36 && state.expansionSpring.position > 0.5 && event.clickCount == 1 {
                            window?.performDrag(with: event)
                            return
                        }
                        osrMouseDownActive = true
                        let relX = Double(pt.x - webRect.origin.x)
                        let relY = Double(pt.y - webRect.origin.y)
                        osrBridge.sendMouseDown(xPt: relX, yPt: relY, clickCount: event.clickCount)
                        window?.makeFirstResponder(self)
                        return
                    }
                    if kind == .diffs {
                        if renderer.selection.beginSelection(at: pt, clickCount: event.clickCount, atlas: renderer.atlas) {
                            blurComposer()
                            state.terminalFocused = false
                            webSlotFocused = false
                            textSelectionDragging = true
                            window?.makeFirstResponder(self)
                            return
                        }
                    }
                }
                blurComposer()
                state.terminalFocused = false
                webSlotFocused = false
                if event.clickCount == 2 {
                    state.toggleFullscreen()
                    return
                }
                if pt.y < 40 {
                    window?.performDrag(with: event)
                }
                return

            case .artifactArea:
                blurComposer()
                // Allow dragging frameless window from top titlebar strip while fullscreen
                if pt.y < 36 && state.expansionSpring.position > 0.5 && event.clickCount == 1 {
                    window?.performDrag(with: event)
                    return
                }
                if let hitSlot = slotKindAndRect(at: pt) {
                    state.activeFullscreenSlotIndex = hitSlot.index
                    if hitSlot.kind == .web {
                        state.terminalFocused = false
                        webSlotFocused = true
                        renderer.selection.clearSelection()
                        osrMouseDownActive = true
                        let relX = Double(pt.x - hitSlot.rect.origin.x)
                        let relY = Double(pt.y - hitSlot.rect.origin.y)
                        osrBridge.sendMouseDown(xPt: relX, yPt: relY, clickCount: event.clickCount)
                        window?.makeFirstResponder(self)
                        return
                    }
                    if hitSlot.kind == .diffs {
                        if renderer.selection.beginSelection(at: pt, clickCount: event.clickCount, atlas: renderer.atlas) {
                            state.terminalFocused = false
                            webSlotFocused = false
                            textSelectionDragging = true
                            window?.makeFirstResponder(self)
                            return
                        }
                    }
                }
                if event.clickCount == 2 {
                    state.toggleFullscreen()
                    return
                }
                if pt.y < 40 {
                    window?.performDrag(with: event)
                }
                return
            }
        }

        if renderer.commandPalette.isOpen {
            if !renderer.lastCommandPaletteRectPt.contains(pt) {
                renderer.commandPalette.close()
                state.markDirty()
            }
            return
        }

        if state.settingsOpen {
            if !renderer.lastSettingsSheetRectPt.contains(pt) {
                state.settingsOpen = false
                state.markDirty()
            }
            return
        }

        // Check native text selection in Chat / Diffs
        if renderer.selection.beginSelection(at: pt, clickCount: event.clickCount, atlas: renderer.atlas) {
            blurComposer()
            state.terminalFocused = false
            webSlotFocused = false
            textSelectionDragging = true
            window?.makeFirstResponder(self)
            return
        }

        blurComposer()
        state.terminalFocused = false
        webSlotFocused = false
        renderer.selection.clearSelection()
        if pt.y < 42 {
            window?.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if activeResizeDivider != nil {
            activeResizeDivider = nil
            NSCursor.arrow.set()
        }
        if textSelectionDragging {
            renderer.selection.endSelection()
            textSelectionDragging = false
        }
        if osrMouseDownActive, let webRect = webSlotRectPt() {
            osrMouseDownActive = false
            let relX = Double(pt.x - webRect.origin.x)
            let relY = Double(pt.y - webRect.origin.y)
            osrBridge.sendMouseUp(xPt: relX, yPt: relY, clickCount: event.clickCount)
        } else {
            osrMouseDownActive = false
        }
    }

    override func scrollWheel(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)

        // Cmd + vertical scroll acts as an accessible continuous pinch-zoom fallback
        if event.modifierFlags.contains(.command) && (slotKindAndRect(at: pt) != nil || state.currentArtifactRectPt.contains(pt)) {
            let now = CACurrentMediaTime()
            if event.phase == .began {
                state.expansionSpring.beginGesture(timestamp: now)
            }
            let dy = Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04)
            state.expansionSpring.trackGesture(delta: dy, timestamp: now)
            if event.phase == .ended || event.phase == .cancelled || event.phase == [] {
                _ = state.expansionSpring.endGesture()
            }
            return
        }

        // Route scroll wheel to the exact hovered companion slot
        if let hit = slotKindAndRect(at: pt) {
            switch hit.kind {
            case .web:
                let relX = Double(pt.x - hit.rect.origin.x)
                let relY = Double(pt.y - hit.rect.origin.y)
                let mult = event.hasPreciseScrollingDeltas ? 1.0 : 14.0
                osrBridge.sendMouseWheel(
                    xPt: relX,
                    yPt: relY,
                    deltaX: Double(event.scrollingDeltaX) * mult,
                    deltaY: Double(event.scrollingDeltaY) * mult
                )
                return

            case .diffs:
                let delta = -Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1.0 : 14.0)
                let nextTarget = max(0, min(state.diffMaxScrollY, state.diffScrollSpring.target + delta))
                state.diffScrollSpring.animate(to: nextTarget)
                return

            case .surface:
                let delta = -Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1.0 : 14.0)
                let nextTarget = max(0, min(state.artifactMaxScrollY, state.artifactScrollSpring.target + delta))
                state.artifactScrollSpring.animate(to: nextTarget)
                return

            case .terminal:
                let linesDelta = Int((event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.25 : 2.0)).rounded())
                if linesDelta != 0 {
                    let maxScroll = terminalPTY.snapshot().scrollbackCount
                    state.terminalScrollLines = max(0, min(maxScroll, state.terminalScrollLines + linesDelta))
                }
                return

            case .shader:
                return
            }
        }

        // Smooth spring-damped chat thread scroll + lazy `/api/sessions/:id/earlier` pagination
        if state.expansionSpring.position < 0.5 {
            let delta = Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1.0 : 14.0)
            let nextTarget = max(0, min(state.threadMaxScrollY, state.scrollSpring.target + delta))
            state.scrollSpring.animate(to: nextTarget)
            if state.threadMaxScrollY > 0 &&
                state.scrollSpring.target >= state.threadMaxScrollY - 120 &&
                state.earlierCursor != nil &&
                !state.loadingEarlier {
                client.loadEarlierEntries()
            }
        }
    }

    // MARK: - Keyboard Shortcuts & Native Sheets

    @discardableResult
    private func handleGlobalCommandShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) else { return false }
        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()

        switch chars {
        case "\r":
            state.toggleFullscreen()
            return true
        case ",":
            toggleSettingsSheet()
            return true
        case "v" where flags.contains(.shift):
            toggleVoiceDictation()
            return true
        case "k":
            state.settingsOpen = false
            renderer.commandPalette.toggle(state: state)
            if renderer.commandPalette.isOpen {
                blurComposer()
                state.terminalFocused = false
                webSlotFocused = false
                renderer.selection.searchOpen = false
                window?.makeFirstResponder(self)
            }
            state.markDirty()
            return true
        case "f":
            renderer.commandPalette.close()
            renderer.selection.searchOpen.toggle()
            if renderer.selection.searchOpen {
                blurComposer()
                state.terminalFocused = false
                webSlotFocused = false
                window?.makeFirstResponder(self)
            } else {
                renderer.selection.searchQuery = ""
                renderer.selection.searchMatches = []
            }
            state.markDirty()
            return true
        case "n":
            renderer.commandPalette.close()
            blurComposer()
            presentNewSessionAlert()
            return true
        case "r":
            if let sid = state.activeSessionId ?? state.sessions.first?.id {
                client.fetchChanges(sessionId: sid)
            }
            return true
        case "t":
            state.toggleCompanionSlot(.terminal)
            syncTerminalLifecycle()
            if state.companionSlots.contains(.terminal) {
                blurComposer()
                state.terminalFocused = true
                webSlotFocused = false
                window?.makeFirstResponder(self)
            }
            return true
        case "d":
            state.toggleCompanionSlot(.diffs)
            if let sid = state.activeSessionId ?? state.sessions.first?.id {
                client.fetchChanges(sessionId: sid)
            }
            return true
        case "l" where flags.contains(.shift):
            state.toggleTheme()
            if state.hasWebSlotOpen {
                syncWebContent()
            }
            return true
        case "h" where flags.contains(.shift), "i":
            state.showHud.toggle()
            state.markDirty()
            return true
        case "p":
            renderer.commandPalette.close()
            blurComposer()
            presentPairingAlert()
            return true
        case "q":
            NSApp.terminate(nil)
            return true
        default:
            return false
        }
    }

    private func toggleSettingsSheet() {
        state.settingsOpen.toggle()
        if state.settingsOpen {
            renderer.commandPalette.close()
            renderer.selection.searchOpen = false
            blurComposer()
            state.terminalFocused = false
            webSlotFocused = false
            window?.makeFirstResponder(self)
        }
        state.markDirty()
    }

    private func toggleVoiceDictation() {
        let apiClient = self.client
        let hint = state.activeSession?.title
        voiceRecorder.toggleRecording(
            baseURL: apiClient.baseURL,
            keyProvider: { [weak apiClient] in apiClient?.currentVerifiedSecret() },
            hint: hint
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        self.state.composerStatusNote = "No speech detected"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                        self.state.markDirty()
                        return
                    }
                    let existing = self.state.composerText
                    if existing.isEmpty {
                        self.state.composerText = trimmed
                    } else if existing.hasSuffix(" ") || existing.hasSuffix("\n") {
                        self.state.composerText = existing + trimmed
                    } else {
                        self.state.composerText = existing + " " + trimmed
                    }
                    self.syncComposerTextToOverlay()
                    self.focusComposer()
                    self.state.composerStatusNote = "Transcribed voice"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 2.5
                    self.state.markDirty()

                case .failure(let err):
                    let msg = err.localizedDescription.isEmpty ? "Voice dictation unavailable" : err.localizedDescription
                    self.state.composerStatusNote = msg
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.5
                    self.state.markDirty()
                }
            }
        }
    }

    private func executePaletteAction(_ action: PaletteAction) {
        let activeSid = state.activeSessionId ?? state.sessions.first?.id ?? "offline-1"
        switch action {
        case .selectSession(let sid):
            blurComposer()
            state.terminalFocused = false
            webSlotFocused = false
            renderer.selection.clearSelection()
            client.selectSession(sid)
            if client.isTailnetHost && state.companionSlots.contains(.terminal) {
                DispatchQueue.main.async { [weak self] in
                    self?.syncTerminalLifecycle()
                }
            }
        case .selectArtifact(let aid):
            blurComposer()
            state.terminalFocused = false
            state.selectArtifact(aid)
            syncOSRLifecycle()
        case .toggleSlot(let kind):
            blurComposer()
            state.toggleCompanionSlot(kind)
            if kind == .diffs {
                client.fetchChanges(sessionId: activeSid)
            }
            syncOSRLifecycle()
            syncTerminalLifecycle()
        case .newSession:
            blurComposer()
            presentNewSessionAlert()
        case .toggleFullscreen:
            state.toggleFullscreen()
        case .toggleTheme:
            state.toggleTheme()
            if state.hasWebSlotOpen {
                syncWebContent()
            }
        case .toggleHud:
            state.showHud.toggle()
        case .openSearch:
            renderer.selection.searchOpen = true
            blurComposer()
            state.terminalFocused = false
            webSlotFocused = false
            window?.makeFirstResponder(self)
        case .promptPairing:
            blurComposer()
            presentPairingAlert()
        case .cyclePermissionMode:
            let order = ["default", "auto", "plan", "super"]
            let normalized = state.activePermissionMode == "bypassPermissions" ? "super" : state.activePermissionMode
            let nextIdx = ((order.firstIndex(of: normalized) ?? -1) + 1) % order.count
            client.setPermissionMode(sessionId: activeSid, mode: order[nextIdx])
        case .interruptTurn:
            client.interruptSession(sessionId: activeSid)
        case .archiveActiveSession:
            client.archiveSession(sessionId: activeSid)
        case .refreshDiffs:
            client.fetchChanges(sessionId: activeSid)
        case .activatePreviewPort(let port):
            client.activatePreview(port: port)
        case .openSettings:
            if !state.settingsOpen {
                toggleSettingsSheet()
            }
        case .toggleVoice:
            toggleVoiceDictation()
        }
        state.markDirty()
    }

    private func handleEscapeAction() {
        if renderer.commandPalette.isOpen {
            renderer.commandPalette.close()
            state.markDirty()
            return
        }
        if state.settingsOpen {
            state.settingsOpen = false
            state.markDirty()
            return
        }
        if renderer.selection.searchOpen {
            renderer.selection.searchOpen = false
            renderer.selection.searchQuery = ""
            renderer.selection.searchMatches = []
            state.markDirty()
            return
        }
        if state.composerFocused {
            if !composerTextView.string.isEmpty {
                composerTextView.string = ""
                syncComposerStateFromTextView()
            } else {
                blurComposer()
            }
        } else if state.expansionSpring.target > 0.5 {
            state.setFullscreen(false)
        } else if renderer.selection.hasSelection {
            renderer.selection.clearSelection()
            state.markDirty()
        }
    }

    func presentPairingAlert() {
        state.markDirty()
        let alert = NSAlert()
        alert.messageText = "Pair with Superspace Host"
        alert.informativeText = "Enter the 6-digit pairing code shown on \(state.hostURL.absoluteString):"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
        field.placeholderString = "000000"
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        field.alignment = .center
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn else { return }
            let code = field.stringValue
            Task { [weak self] in
                guard let self else { return }
                let result = await self.client.pairWithCode(code)
                DispatchQueue.main.async {
                    self.state.composerStatusNote = result.ok ? "Paired with \(self.state.hostURL.host ?? "host")" : "Pairing failed: \(result.message)"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 4.0
                    self.state.markDirty()
                }
            }
        }

        if let win = window {
            alert.beginSheetModal(for: win, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    func presentNewSessionAlert() {
        state.markDirty()
        client.fetchStartOptions()

        let alert = NSAlert()
        alert.messageText = "New Superspace Session"
        alert.informativeText = "Start an isolated agent session on \(state.hostURL.host ?? "localhost"):"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Start Session")
        alert.addButton(withTitle: "Cancel")

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 150))

        func makeLabel(_ text: String, y: CGFloat) -> NSTextField {
            let lbl = NSTextField(labelWithString: text)
            lbl.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            lbl.frame = NSRect(x: 0, y: y, width: 76, height: 22)
            return lbl
        }

        // Folder popup
        accessory.addSubview(makeLabel("Folder:", y: 122))
        let folderPopup = NSPopUpButton(frame: NSRect(x: 82, y: 120, width: 278, height: 26), pullsDown: false)
        var folders = state.startOptions.folders
        if let cwd = state.activeSessionCwd, !cwd.isEmpty, !folders.contains(cwd) {
            folders.insert(cwd, at: 0)
        }
        if folders.isEmpty {
            folders = [FileManager.default.currentDirectoryPath, NSHomeDirectory()]
        }
        for f in folders { folderPopup.addItem(withTitle: f) }
        accessory.addSubview(folderPopup)

        // Backend popup
        accessory.addSubview(makeLabel("Backend:", y: 88))
        let backendPopup = NSPopUpButton(frame: NSRect(x: 82, y: 86, width: 278, height: 26), pullsDown: false)
        let backendChoices: [(label: String, id: String)] = [
            ("Claude", "claude"),
            ("Codex", "codex"),
            ("Gemini (Antigravity)", "antigravity")
        ]
        for b in backendChoices { backendPopup.addItem(withTitle: b.label) }
        accessory.addSubview(backendPopup)

        // Permission Mode popup
        accessory.addSubview(makeLabel("Mode:", y: 54))
        let modePopup = NSPopUpButton(frame: NSRect(x: 82, y: 52, width: 278, height: 26), pullsDown: false)
        let modeChoices: [(label: String, id: String)] = [
            ("Ask (default)", "default"),
            ("Accept edits", "acceptEdits"),
            ("Auto", "auto"),
            ("Plan", "plan")
        ]
        for m in modeChoices { modePopup.addItem(withTitle: m.label) }
        accessory.addSubview(modePopup)

        // Prompt text field
        accessory.addSubview(makeLabel("Prompt:", y: 12))
        let promptField = NSTextField(frame: NSRect(x: 82, y: 8, width: 278, height: 28))
        promptField.placeholderString = "What should the agent work on?"
        accessory.addSubview(promptField)

        alert.accessoryView = accessory
        alert.window.initialFirstResponder = promptField

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn else { return }
            let cwd = folderPopup.selectedItem?.title ?? FileManager.default.currentDirectoryPath
            let bIdx = max(0, min(backendChoices.count - 1, backendPopup.indexOfSelectedItem))
            let mIdx = max(0, min(modeChoices.count - 1, modePopup.indexOfSelectedItem))
            let prompt = promptField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else { return }
            self.client.createSession(
                cwd: cwd,
                backend: backendChoices[bIdx].id,
                prompt: prompt,
                permissionMode: modeChoices[mIdx].id
            )
        }

        if let win = window {
            alert.beginSheetModal(for: win, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    // MARK: - Keyboard Dispatch (Search, Selection, Terminal PTY, Web OSR, Composer)

    override func keyDown(with event: NSEvent) {
        state.markDirty()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers ?? ""

        if flags.contains(.command) {
            if handleGlobalCommandShortcut(event) {
                return
            }
            let lower = chars.lowercased()
            if lower == "c" {
                let toCopy: String
                if renderer.selection.hasSelection {
                    toCopy = renderer.selection.selectedText()
                } else if state.terminalFocused {
                    let snap = terminalPTY.snapshot()
                    let startR = max(0, snap.lines.count - snap.rows)
                    toCopy = terminalPTY.plainText(startRow: startR, endRow: max(startR, snap.lines.count - 1))
                } else {
                    toCopy = state.composerText.isEmpty ? (state.entries.last?.text ?? "") : state.composerText
                }
                if !toCopy.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(toCopy, forType: .string)
                }
                return
            }
            if lower == "v" {
                let pasteStr = NSPasteboard.general.string(forType: .string) ?? ""
                if renderer.commandPalette.isOpen {
                    if !pasteStr.isEmpty {
                        let singleLine = pasteStr.replacingOccurrences(of: "\n", with: " ")
                        renderer.commandPalette.updateQuery(renderer.commandPalette.query + singleLine, state: state)
                        state.markDirty()
                    }
                    return
                }
                if state.terminalFocused {
                    if !pasteStr.isEmpty {
                        if client.isTailnetHost {
                            if let data = pasteStr.data(using: .utf8) {
                                remoteTerminal?.sendInput(data)
                            }
                        } else {
                            terminalPTY.write(pasteStr)
                        }
                        state.terminalScrollLines = 0
                    }
                    return
                }
                if webSlotFocused && osrBridge.isRunning {
                    if !pasteStr.isEmpty {
                        osrBridge.sendPaste(pasteStr)
                    }
                    return
                }
                focusComposer()
                composerTextView.paste(nil)
                syncComposerStateFromTextView()
                return
            }
            if lower == "a" && !state.composerFocused && !state.terminalFocused && !renderer.selection.searchOpen {
                let surface = renderer.selection.activeSurface ?? "chat"
                renderer.selection.selectAll(inSurface: surface)
                state.markDirty()
                return
            }
        }

        // 0. Active Liquid Glass `⌘K` Command Palette typing & navigation
        if renderer.commandPalette.isOpen {
            if event.keyCode == 53 { // Escape
                renderer.commandPalette.close()
                state.markDirty()
                return
            }
            if event.keyCode == 126 { // Up Arrow
                renderer.commandPalette.moveSelection(delta: -1)
                state.markDirty()
                return
            }
            if event.keyCode == 125 { // Down Arrow
                renderer.commandPalette.moveSelection(delta: 1)
                state.markDirty()
                return
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                if let item = renderer.commandPalette.selectedItem() {
                    renderer.commandPalette.close()
                    executePaletteAction(item.action)
                } else {
                    renderer.commandPalette.close()
                }
                state.markDirty()
                return
            }
            if event.keyCode == 51 { // Backspace
                var q = renderer.commandPalette.query
                if !q.isEmpty {
                    q.removeLast()
                    renderer.commandPalette.updateQuery(q, state: state)
                    state.markDirty()
                }
                return
            }
            if !flags.contains(.command) && !flags.contains(.control),
               let typed = event.characters, !typed.isEmpty,
               typed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && ($0.value < 0xF700 || $0.value > 0xF8FF) }) {
                renderer.commandPalette.updateQuery(renderer.commandPalette.query + typed, state: state)
                state.markDirty()
                return
            }
            return
        }

        // 1. Active `⌘F` Find-in-Thread search bar typing
        if renderer.selection.searchOpen && !state.composerFocused {
            if event.keyCode == 53 { // Escape closes search
                handleEscapeAction()
                return
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Enter / Shift+Enter cycles matches
                if flags.contains(.shift) {
                    renderer.selection.prevSearchMatch()
                } else {
                    renderer.selection.nextSearchMatch()
                }
                state.markDirty()
                return
            }
            if event.keyCode == 51 { // Backspace
                if !renderer.selection.searchQuery.isEmpty {
                    renderer.selection.searchQuery.removeLast()
                    state.markDirty()
                }
                return
            }
            if !flags.contains(.command) && !flags.contains(.control),
               let typed = event.characters, !typed.isEmpty,
               typed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && ($0.value < 0xF700 || $0.value > 0xF8FF) }) {
                renderer.selection.searchQuery.append(typed)
                state.markDirty()
                return
            }
            return
        }

        // 2. Native / Remote Tailscale Terminal PTY focused keyboard forwarding (including Escape, arrows, Ctrl+C/D/Z!)
        if state.terminalFocused && state.companionSlots.contains(.terminal) {
            if let data = LocalTerminalPTY.encodeKeyEvent(
                keyCode: event.keyCode,
                characters: event.characters,
                modifiers: event.modifierFlags
            ) {
                state.terminalScrollLines = 0
                if client.isTailnetHost {
                    remoteTerminal?.sendInput(data)
                } else {
                    terminalPTY.writeBytes(data)
                }
            }
            return
        }

        // 3. Chromium OSR `.web` slot focused keyboard forwarding
        if webSlotFocused && state.hasWebSlotOpen && osrBridge.isRunning {
            if event.keyCode == 53 {
                webSlotFocused = false
                handleEscapeAction()
                return
            }
            forwardKeyEventToOSR(event)
            return
        }

        // 4. Escape exits fullscreen or clears selection/composer
        if event.keyCode == 53 {
            handleEscapeAction()
            return
        }

        // 5. Safety: never allow stray keypresses to auto-approve a pending request (explicit clicks only!)
        // Printable typing focuses the native AppKit multi-line composer seamlessly
        if !flags.contains(.command) && !flags.contains(.control) {
            focusComposer()
            composerTextView.keyDown(with: event)
        }
    }

    private func forwardKeyEventToOSR(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: [String] = []
        if flags.contains(.shift) { mods.append("shift") }
        if flags.contains(.control) { mods.append("control") }
        if flags.contains(.option) { mods.append("alt") }
        if flags.contains(.command) { mods.append("meta") }

        let keyCodeStr: String
        switch event.keyCode {
        case 36, 76: keyCodeStr = "Return"
        case 48: keyCodeStr = "Tab"
        case 51: keyCodeStr = "Backspace"
        case 117: keyCodeStr = "Delete"
        case 123: keyCodeStr = "Left"
        case 124: keyCodeStr = "Right"
        case 125: keyCodeStr = "Down"
        case 126: keyCodeStr = "Up"
        case 115: keyCodeStr = "Home"
        case 119: keyCodeStr = "End"
        case 116: keyCodeStr = "PageUp"
        case 121: keyCodeStr = "PageDown"
        default:
            keyCodeStr = event.characters ?? ""
        }
        guard !keyCodeStr.isEmpty else { return }

        osrBridge.sendKeyEvent(type: "keyDown", keyCode: keyCodeStr, modifiers: mods)
        if let chars = event.characters, !chars.isEmpty,
           chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && ($0.value < 0xF700 || $0.value > 0xF8FF) }),
           !flags.contains(.control) && !flags.contains(.command) {
            osrBridge.sendKeyEvent(type: "char", keyCode: chars, modifiers: mods)
        }
        osrBridge.sendKeyEvent(type: "keyUp", keyCode: keyCodeStr, modifiers: mods)
    }
}

/// Frameless macOS `NSWindow` with native `hiddenInset` traffic lights and zero HTML/Electron chrome.
final class FramelessSuperspaceWindow: NSWindow {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = "Superspace Metal"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isOpaque = true
        acceptsMouseMovedEvents = true
        backgroundColor = NSColor(calibratedRed: 0.024, green: 0.031, blue: 0.052, alpha: 1.0)
        minSize = NSSize(width: 860, height: 540)
        tabbingMode = .disallowed
        isReleasedWhenClosed = false
        center()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Live macOS Mach Memory Introspection

struct MemoryStatsMB {
    let rssMB: Double
    let physFootprintMB: Double
}

func currentProcessMemoryMB() -> MemoryStatsMB {
    var vmInfo = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
    let kerr = withUnsafeMutablePointer(to: &vmInfo) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    if kerr == KERN_SUCCESS {
        let rss = Double(vmInfo.resident_size) / (1024.0 * 1024.0)
        let phys = Double(vmInfo.phys_footprint) / (1024.0 * 1024.0)
        return MemoryStatsMB(rssMB: rss, physFootprintMB: phys)
    }
    return MemoryStatsMB(rssMB: 0, physFootprintMB: 0)
}
