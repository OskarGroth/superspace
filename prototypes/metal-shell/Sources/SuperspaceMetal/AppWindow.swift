import AppKit
import Metal
import QuartzCore
import Darwin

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
/// - Zero-copy Chromium GPU `IOSurface -> MTLTexture` lifecycle & pointer/wheel forwarding
/// - `NSMagnificationGestureRecognizer` continuous 1:1 trackpad pinch-to-fullscreen
/// - Native transparent multi-line AppKit `NSTextView` overlay tracking the 120Hz Sky Capsule
/// - Native `NSAlert` 6-digit Tailscale pairing prompt (`⌘P`)
final class MetalWorkspaceView: NSView, NSTextViewDelegate {
    let metalLayer = CAMetalLayer()
    let renderer: MetalRenderer
    let state: WorkspaceState
    let client: SuperspaceClient

    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var justWokeFromIdle: Bool = false
    private var lastMagnification: CGFloat = 0
    private var pinchActive: Bool = false
    private var osrMouseDownActive: Bool = false
    private var trackingAreaRef: NSTrackingArea?
    private var windowCloseObserver: NSObjectProtocol?

    // Native transparent multi-line AppKit composer overlay
    private let composerScrollView = NSScrollView()
    private let composerTextView = SkyComposerTextView()
    private var lastAppliedComposerFrame: CGRect = .zero
    private var lastAppliedLightTone: CGFloat = -1

    // Harness & lifecycle flags
    var inHarnessMode: Bool = false
    var suppressOverlayComposer: Bool = false
    var launchStartTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    var firstFrameReported: Bool = false
    var onFirstFrame: ((Double) -> Void)?
    var onTick: ((MetalWorkspaceView, Int) -> String?)?
    private var frameIndex: Int = 0

    init(frame: NSRect, device: MTLDevice, state: WorkspaceState, client: SuperspaceClient) throws {
        self.renderer = try MetalRenderer(device: device)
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
            self?.syncWebContent()
        }
        renderer.osrBridge.onNewFrame = { [weak self] in
            guard let self else { return }
            if self.state.sceneMode == .webOSR {
                self.requestRender()
            }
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

    private func syncComposerOverlayGeometry() {
        let shouldShow = !inHarnessMode && !suppressOverlayComposer && state.currentComposerInputRectPt.width >= 24 && state.currentComposerInputRectPt.height >= 18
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

    // MARK: - View Lifecycle & Zero-Copy Chromium OSR Attachment

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            windowCloseObserver = nil
        }

        guard let win = window else {
            stopDisplayLink()
            renderer.osrBridge.stop()
            return
        }

        metalLayer.contentsScale = win.backingScaleFactor
        win.makeFirstResponder(self)

        let initW = max(400, Int((bounds.width * 0.52).rounded()))
        let initH = max(360, Int((bounds.height - 60).rounded()))
        renderer.osrBridge.start(initialWidthPt: initW, initialHeightPt: initH)
        syncWebContent()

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
        renderer.osrBridge.stop()
    }

    func syncWebContent() {
        let light = state.lightModeTarget
        if let art = state.selectedArtifact, art.kind == "visual" {
            let html = ChromiumOSRBridge.wrapVisualFragment(
                title: art.title,
                bodyHTML: art.content,
                lightMode: light
            )
            renderer.osrBridge.loadHTML(html, contentKey: "artifact:\(art.id):\(light ? 1 : 0)")
        } else if let vis = state.inlineVisualHTML {
            let html = ChromiumOSRBridge.wrapVisualFragment(
                title: vis.title,
                bodyHTML: vis.html,
                lightMode: light
            )
            renderer.osrBridge.loadHTML(html, contentKey: "inline:\(vis.title):\(vis.html.count):\(light ? 1 : 0)")
        } else {
            renderer.osrBridge.loadHTML(
                ChromiumOSRBridge.builtInInteractiveHTML,
                contentKey: "builtin-live-web-stress"
            )
        }
    }

    // MARK: - 120Hz ProMotion DisplayLink & True Damage-Driven 0Hz Idle Suspension

    func startDisplayLink() {
        stopDisplayLink()
        let link = self.displayLink(target: self, selector: #selector(displayLinkTick(_:)))
        // Lock preferred range to ProMotion 120Hz (falls back gracefully to 60Hz on 60Hz displays)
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
    /// resize, or a new Chromium `IOSurface` frame arrives.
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

        let clampedDt = max(0.001, min(0.05, dt))
        if frameIndex > 2 && !justWokeFromIdle {
            state.recordTelemetry(frameIntervalMs: dt * 1000.0, gpuMs: state.lastGpuTimeMs)
        }
        justWokeFromIdle = false

        state.stepSprings(dt: clampedDt)

        let capturePath = onTick?(self, frameIndex)
        let scale = window?.backingScaleFactor ?? metalLayer.contentsScale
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
            let overArtifact = state.currentArtifactRectPt.contains(loc) || state.expansionSpring.position > 0.15
            if overArtifact {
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

    // MARK: - Pointer, Chromium OSR Forwarding & Scroll Input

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

        if state.sceneMode == .webOSR && state.currentArtifactRectPt.contains(pt) {
            if let hit = topHitRegion(at: pt), case .artifactArea = hit.action {
                let relX = Double(pt.x - state.currentArtifactRectPt.origin.x)
                let relY = Double(pt.y - state.currentArtifactRectPt.origin.y)
                renderer.osrBridge.sendMouseMove(xPt: relX, yPt: relY)
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if state.sceneMode == .webOSR && osrMouseDownActive && state.currentArtifactRectPt.contains(pt) {
            let relX = Double(pt.x - state.currentArtifactRectPt.origin.x)
            let relY = Double(pt.y - state.currentArtifactRectPt.origin.y)
            renderer.osrBridge.sendMouseMove(xPt: relX, yPt: relY)
        }
    }

    override func mouseDown(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)

        // Hit test in reverse painter order (topmost interactive surfaces first)
        if let region = topHitRegion(at: pt) {
            switch region.action {
            case .selectSession(let sid):
                blurComposer()
                client.selectSession(sid)
                return
            case .selectArtifact(let aid):
                blurComposer()
                state.selectArtifact(aid)
                return
            case .focusComposer:
                focusComposer()
                return
            case .selectScene(let mode):
                blurComposer()
                state.selectScene(mode)
                return
            case .toggleFullscreen:
                state.toggleFullscreen()
                return
            case .toggleTheme:
                state.toggleTheme()
                if state.sceneMode == .webOSR {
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
            case .artifactArea:
                blurComposer()
                // Allow dragging frameless window from top titlebar strip while fullscreen
                if pt.y < 36 && state.expansionSpring.position > 0.5 && event.clickCount == 1 {
                    window?.performDrag(with: event)
                    return
                }
                if state.sceneMode == .webOSR {
                    osrMouseDownActive = true
                    let relX = Double(pt.x - state.currentArtifactRectPt.origin.x)
                    let relY = Double(pt.y - state.currentArtifactRectPt.origin.y)
                    renderer.osrBridge.sendMouseDown(xPt: relX, yPt: relY, clickCount: event.clickCount)
                    return
                }
                if event.clickCount == 2 {
                    state.toggleFullscreen()
                    return
                }
                if pt.y < 40 {
                    window?.performDrag(with: event)
                    return
                }
                return
            }
        }

        blurComposer()
        // Frameless titlebar drag zone
        if pt.y < 42 {
            window?.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if state.sceneMode == .webOSR && (osrMouseDownActive || state.currentArtifactRectPt.contains(pt)) {
            osrMouseDownActive = false
            let relX = Double(pt.x - state.currentArtifactRectPt.origin.x)
            let relY = Double(pt.y - state.currentArtifactRectPt.origin.y)
            renderer.osrBridge.sendMouseUp(xPt: relX, yPt: relY, clickCount: event.clickCount)
        } else {
            osrMouseDownActive = false
        }
    }

    override func scrollWheel(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)

        // Cmd + vertical scroll acts as an accessible continuous pinch-zoom fallback for non-trackpad mice
        if event.modifierFlags.contains(.command) && state.currentArtifactRectPt.contains(pt) {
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

        // Scroll inside artifact pane (Chromium OSR or Native Tier-1 Surface)
        if state.currentArtifactRectPt.contains(pt) {
            if state.sceneMode == .webOSR {
                let relX = Double(pt.x - state.currentArtifactRectPt.origin.x)
                let relY = Double(pt.y - state.currentArtifactRectPt.origin.y)
                let mult = event.hasPreciseScrollingDeltas ? 1.0 : 14.0
                renderer.osrBridge.sendMouseWheel(
                    xPt: relX,
                    yPt: relY,
                    deltaX: Double(event.scrollingDeltaX) * mult,
                    deltaY: Double(event.scrollingDeltaY) * mult
                )
                return
            } else if state.sceneMode == .nativeSurface {
                let delta = -Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1.0 : 14.0)
                let nextTarget = max(0, min(state.artifactMaxScrollY, state.artifactScrollSpring.target + delta))
                state.artifactScrollSpring.animate(to: nextTarget)
                return
            }
        }

        // Smooth spring-damped chat thread scroll
        if state.expansionSpring.position < 0.5 {
            let delta = Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1.0 : 14.0)
            let nextTarget = max(0, min(state.threadMaxScrollY, state.scrollSpring.target + delta))
            state.scrollSpring.animate(to: nextTarget)
        }
    }

    // MARK: - Keyboard Shortcuts & Native 6-Digit Pairing Sheet

    @discardableResult
    private func handleGlobalCommandShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) else { return false }
        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()

        switch chars {
        case "\r", "f":
            state.toggleFullscreen()
            return true
        case "l" where flags.contains(.shift):
            state.toggleTheme()
            if state.sceneMode == .webOSR {
                syncWebContent()
            }
            return true
        case "i":
            state.showHud.toggle()
            state.markDirty()
            return true
        case "p":
            presentPairingAlert()
            return true
        case "q":
            NSApp.terminate(nil)
            return true
        default:
            return false
        }
    }

    private func handleEscapeAction() {
        if state.composerFocused {
            if !composerTextView.string.isEmpty {
                composerTextView.string = ""
                syncComposerStateFromTextView()
            } else {
                blurComposer()
            }
        } else if state.expansionSpring.target > 0.5 {
            state.setFullscreen(false)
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

    override func keyDown(with event: NSEvent) {
        state.markDirty()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers ?? ""

        if flags.contains(.command) {
            if handleGlobalCommandShortcut(event) {
                return
            }
            if chars.lowercased() == "c" {
                let toCopy = state.composerText.isEmpty ? (state.entries.last?.text ?? "") : state.composerText
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(toCopy, forType: .string)
                return
            }
            if chars.lowercased() == "v" {
                focusComposer()
                composerTextView.paste(nil)
                syncComposerStateFromTextView()
                return
            }
        }

        // Escape exits fullscreen or clears/blurs composer
        if event.keyCode == 53 {
            handleEscapeAction()
            return
        }

        // Quick 1-6 scene switchers & Space fullscreen toggle when composer is not focused
        if !state.composerFocused && flags.isEmpty {
            switch chars {
            case "1": state.selectScene(.vivid); return
            case "2": state.selectScene(.white); return
            case "3": state.selectScene(.dark); return
            case "4": state.selectScene(.quad); return
            case "5": state.selectScene(.webOSR); return
            case "6": state.selectScene(.nativeSurface); return
            case " ":
                state.toggleFullscreen()
                return
            default:
                break
            }
        }

        // Printable typing focuses the native AppKit multi-line composer seamlessly
        if !flags.contains(.command) && !flags.contains(.control) {
            focusComposer()
            composerTextView.keyDown(with: event)
        }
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
