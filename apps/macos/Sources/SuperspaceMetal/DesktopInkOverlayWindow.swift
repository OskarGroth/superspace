import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore
import SuperspaceCore

/// Strictly non-activating full-display floating panel for bidirectional Liquid Desktop Ink.
private final class NonActivatingInkPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Transparent canvas NSView forwarding freehand mouse strokes only while drawing mode is armed.
private final class DesktopInkCanvasView: NSView {
    var onPointerDown: ((CGPoint) -> Void)?
    var onPointerDrag: ((CGPoint) -> Void)?
    var onPointerUp: ((CGPoint) -> Void)?
    var onCancelDrawing: (() -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        onPointerDown?(localPt)
    }

    override func mouseDragged(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        onPointerDrag?(localPt)
    }

    override func mouseUp(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        onPointerUp?(localPt)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancelDrawing?()
    }
}

/// Native full-display bidirectional Liquid Ink overlay & deictic pointer/AX freezer.
///
/// Invariants:
/// - `ignoresMouseEvents = true` whenever NOT actively drawing so the user's desktop stays 100% pass-through.
/// - Non-activating (`canBecomeKey = false`, `hidesOnDeactivate = false`, `.canJoinAllSpaces`).
/// - Captures smooth freehand strokes into pure `DesktopInkState`, renders crisp monochrome strokes,
///   freezes `DesktopDeicticSnapshot` (`windowId`, `AXUIElementCopyElementAtPosition`, role/title) on
///   stroke start or speech onset (respecting `DesktopTargetDenylist` and `IsSecureEventInputEnabled()`),
///   and supports ripple absorption animation toward Ari's orb center.
final class DesktopInkOverlayWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var inkState = DesktopInkState()
    private var deicticFreeze = DesktopDeicticFreeze()
    private var drawingModeActive: Bool = false
    private var suppressPresentation: Bool = false
    private var lightMode: Bool = false

    // Main-thread UI resources
    private var panel: NonActivatingInkPanel?
    private var canvasView: DesktopInkCanvasView?
    private var rootLayer: CALayer?
    private var strokeLayer: CALayer?
    private var absorptionTimer: Timer?
    private var cachedUnionFrame: CGRect = .zero
    private var cachedPrimaryHeight: CGFloat = 0

    /// Optional callback invoked on the main queue whenever a freehand stroke finishes.
    var onStrokeCommitted: ((_ snapshot: DesktopDeicticSnapshot?, _ inkRevision: UInt64) -> Void)?
    /// End-to-end callback invoked on the main queue when a user completes a freehand stroke (>= 3 points).
    var onStrokeCompleted: ((_ snapshot: DesktopDeicticSnapshot, _ strokePointsGlobalPt: [CGPoint], _ boundsGlobalPt: CGRect) -> Void)?
    /// Notifies the host shell on the main queue whenever drawing mode arms or disarms.
    var onDrawingModeChanged: ((Bool) -> Void)?

    init(suppressPresentation: Bool = false) {
        self.suppressPresentation = suppressPresentation
    }

    deinit {
        let panelRef = panel
        let timerRef = absorptionTimer
        DispatchQueue.main.async {
            timerRef?.invalidate()
            panelRef?.orderOut(nil)
            panelRef?.close()
        }
    }

    var isDrawingModeActive: Bool {
        lock.withLock { drawingModeActive }
    }

    var hasInkContent: Bool {
        lock.withLock { !inkState.isEmpty }
    }

    var currentInkRevision: UInt64 {
        lock.withLock { inkState.inkRevision }
    }

    var latestDeicticSnapshot: DesktopDeicticSnapshot? {
        lock.withLock { deicticFreeze.latestSnapshot }
    }

    /// Returns the frozen `deicticContext` wire dictionary ONLY when its target matches the active
    /// grant's posture & scope — never leaking an unrelated app or window's AX title onto a scoped
    /// `App` or `Guide` RPC.
    func deicticContextMatching(
        posture: String,
        pid: Int32,
        windowId: UInt32?,
        bundleId: String?
    ) -> [String: Any]? {
        guard let snap = latestDeicticSnapshot else { return nil }
        if DesktopTargetDenylist.isDenied(bundleId: snap.bundleId, appName: snap.appName) {
            return nil
        }

        let normPosture = posture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normPosture == "desktop" {
            return snap.wireDictionary
        }

        // For window-scoped App/Guide grants, strictly require exact windowId match.
        if let grantedWid = windowId {
            guard snap.windowId == grantedWid else { return nil }
            return snap.wireDictionary
        }

        // For app-scoped grants, strictly require matching bundleId (resolved via explicit bundleId or PID).
        let expectedBundle = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ?? (pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased() : nil)
        guard let expected = expectedBundle, !expected.isEmpty,
              let snapBundle = snap.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              snapBundle == expected else {
            return nil
        }
        return snap.wireDictionary
    }

    func setSuppressPresentation(_ suppress: Bool) {
        lock.withLock {
            suppressPresentation = suppress
            if suppress {
                drawingModeActive = false
            }
        }
        if suppress {
            clear(animated: false)
        }
    }

    func setLightMode(_ light: Bool) {
        let changed: Bool = lock.withLock {
            guard lightMode != light else { return false }
            lightMode = light
            return true
        }
        guard changed else { return }
        DispatchQueue.main.async { [weak self] in
            self?.redrawOnMain()
        }
    }

    /// Arms or disarms freehand ink capture. Whenever disarmed, `ignoresMouseEvents = true` is enforced.
    func setDrawingModeActive(_ active: Bool) {
        let (suppressed, effectiveActive): (Bool, Bool) = lock.withLock {
            drawingModeActive = active && !suppressPresentation
            return (suppressPresentation, drawingModeActive)
        }
        guard !suppressed else { return }
        DispatchQueue.main.async { [weak self] in
            self?.syncPanelInteractivityOnMain()
            self?.onDrawingModeChanged?(effectiveActive)
        }
    }

    @discardableResult
    func toggleDrawingMode() -> Bool {
        let next: Bool = lock.withLock {
            guard !suppressPresentation else {
                drawingModeActive = false
                return false
            }
            drawingModeActive.toggle()
            return drawingModeActive
        }
        DispatchQueue.main.async { [weak self] in
            self?.syncPanelInteractivityOnMain()
            self?.onDrawingModeChanged?(next)
        }
        return next
    }

    /// Captures and freezes a `DesktopDeicticSnapshot` at the exact current pointer position
    /// (called on speech onset, voice barge-in, or freehand stroke start).
    @discardableResult
    func freezeDeicticSnapshotNow(explicitPointerGlobalPt: CGPoint? = nil) -> DesktopDeicticSnapshot {
        let pointerPt = explicitPointerGlobalPt ?? Self.currentGlobalQuartzPointer()
        let (inkRev, strokeBounds): (UInt64, CGRect?) = lock.withLock {
            (inkState.inkRevision, inkState.combinedBoundsGlobalPt)
        }
        let snapshot = Self.captureDeicticSnapshot(
            at: pointerPt,
            inkRevision: inkRev,
            strokeBoundsGlobalPt: strokeBounds
        )
        lock.withLock {
            _ = deicticFreeze.freeze(snapshot)
        }
        return snapshot
    }

    /// Animates existing ink strokes rippling into Ari's orb center and clears them cleanly on completion.
    func absorbIntoOrb(targetOrbCenterGlobalPt: CGPoint, completion: (() -> Void)? = nil) {
        let hasStrokes: Bool = lock.withLock { !inkState.isEmpty && !suppressPresentation }
        guard hasStrokes else {
            clear(animated: false)
            completion?()
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.absorptionTimer?.invalidate()
            self.absorptionTimer = nil
            self.lock.withLock {
                self.drawingModeActive = false
                self.inkState.setAbsorption(progress: 0.0, targetOrbCenter: targetOrbCenterGlobalPt)
            }
            self.onDrawingModeChanged?(false)
            self.panel?.ignoresMouseEvents = true

            let startTime = ProcessInfo.processInfo.systemUptime
            let duration: TimeInterval = 0.28
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
                guard let self else {
                    t.invalidate()
                    return
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - startTime
                let progress = min(1.0, max(0.0, elapsed / duration))
                self.lock.withLock {
                    self.inkState.setAbsorption(progress: progress, targetOrbCenter: targetOrbCenterGlobalPt)
                }
                self.redrawOnMain()
                if progress >= 1.0 {
                    t.invalidate()
                    self.absorptionTimer = nil
                    self.clear(animated: false, preserveDeicticSnapshot: true)
                    completion?()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.absorptionTimer = timer
        }
    }

    /// Immediately clears all strokes, disarms mouse capture, and hides the ink panel.
    /// Pass `preserveDeicticSnapshot: true` after absorption so the frozen AX context stays
    /// available for the upcoming prompt turn.
    func clear(animated: Bool = false, preserveDeicticSnapshot: Bool = false) {
        lock.withLock {
            drawingModeActive = false
            inkState.clear()
            if !preserveDeicticSnapshot {
                deicticFreeze.clear()
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onDrawingModeChanged?(false)
            self.absorptionTimer?.invalidate()
            self.absorptionTimer = nil
            guard let panel = self.panel else { return }
            panel.ignoresMouseEvents = true
            if animated && panel.isVisible {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.16
                    panel.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    guard let self else { return }
                    let stillEmpty = self.lock.withLock { self.inkState.isEmpty && !self.drawingModeActive }
                    if stillEmpty {
                        self.strokeLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
                        panel.orderOut(nil)
                        panel.alphaValue = 1.0
                    }
                })
            } else {
                self.strokeLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
                panel.orderOut(nil)
                panel.alphaValue = 1.0
            }
        }
    }

    // MARK: - Main-Thread Panel & Drawing

    private func ensurePanelOnMain() -> (NonActivatingInkPanel, CALayer)? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        let primaryScreen = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        cachedPrimaryHeight = primaryScreen.frame.height

        var unionRect = screens[0].frame
        for screen in screens.dropFirst() {
            unionRect = unionRect.union(screen.frame)
        }
        cachedUnionFrame = unionRect

        if let existingPanel = panel, let existingStrokeLayer = strokeLayer {
            if existingPanel.frame != unionRect {
                existingPanel.setFrame(unionRect, display: false)
                canvasView?.frame = CGRect(origin: .zero, size: unionRect.size)
                rootLayer?.frame = CGRect(origin: .zero, size: unionRect.size)
                existingStrokeLayer.frame = CGRect(origin: .zero, size: unionRect.size)
            }
            return (existingPanel, existingStrokeLayer)
        }

        let p = NonActivatingInkPanel(
            contentRect: unionRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false

        let view = DesktopInkCanvasView(frame: CGRect(origin: .zero, size: unionRect.size))
        view.wantsLayer = true
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: unionRect.size)
        root.isGeometryFlipped = true
        root.backgroundColor = NSColor.clear.cgColor

        let strokesContainer = CALayer()
        strokesContainer.frame = root.bounds
        strokesContainer.isGeometryFlipped = false
        root.addSublayer(strokesContainer)
        view.layer = root
        p.contentView = view

        view.onPointerDown = { [weak self] localPt in
            self?.handleCanvasDownOnMain(localPt: localPt)
        }
        view.onPointerDrag = { [weak self] localPt in
            self?.handleCanvasDragOnMain(localPt: localPt)
        }
        view.onPointerUp = { [weak self] localPt in
            self?.handleCanvasUpOnMain(localPt: localPt)
        }
        view.onCancelDrawing = { [weak self] in
            self?.clear(animated: true)
        }

        self.panel = p
        self.canvasView = view
        self.rootLayer = root
        self.strokeLayer = strokesContainer
        return (p, strokesContainer)
    }

    private func syncPanelInteractivityOnMain() {
        let (isDrawing, hasStrokes, suppressed): (Bool, Bool, Bool) = lock.withLock {
            (drawingModeActive, !inkState.isEmpty, suppressPresentation)
        }
        guard !suppressed else {
            panel?.ignoresMouseEvents = true
            panel?.orderOut(nil)
            return
        }
        if !isDrawing && !hasStrokes {
            panel?.ignoresMouseEvents = true
            panel?.orderOut(nil)
            return
        }
        guard let (panel, _) = ensurePanelOnMain() else { return }
        panel.ignoresMouseEvents = !isDrawing
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
        redrawOnMain()
    }

    private func overlayLocalToQuartz(_ localPt: CGPoint) -> CGPoint {
        let qX = localPt.x + cachedUnionFrame.minX
        let qY = cachedPrimaryHeight - (cachedUnionFrame.maxY - localPt.y)
        return CGPoint(x: qX, y: qY)
    }

    private func quartzToOverlayLocal(_ qPt: CGPoint) -> CGPoint {
        let localX = qPt.x - cachedUnionFrame.minX
        let localY = cachedUnionFrame.maxY - (cachedPrimaryHeight - qPt.y)
        return CGPoint(x: localX, y: localY)
    }

    private func handleCanvasDownOnMain(localPt: CGPoint) {
        guard lock.withLock({ drawingModeActive && !suppressPresentation }) else { return }
        let globalPt = overlayLocalToQuartz(localPt)
        let tsMs = Date().timeIntervalSince1970 * 1000.0
        lock.withLock {
            _ = inkState.beginStroke(at: globalPt, timestampMs: tsMs)
        }
        // Freeze exact deictic AX target at the millisecond the user touches ink to screen!
        _ = freezeDeicticSnapshotNow(explicitPointerGlobalPt: globalPt)
        redrawOnMain()
    }

    private func handleCanvasDragOnMain(localPt: CGPoint) {
        guard lock.withLock({ drawingModeActive && !suppressPresentation }) else { return }
        let globalPt = overlayLocalToQuartz(localPt)
        let tsMs = Date().timeIntervalSince1970 * 1000.0
        lock.withLock {
            inkState.appendPoint(globalPt, timestampMs: tsMs)
        }
        redrawOnMain()
    }

    private func handleCanvasUpOnMain(localPt: CGPoint) {
        guard lock.withLock({ !suppressPresentation }) else { return }
        let globalPt = overlayLocalToQuartz(localPt)
        let tsMs = Date().timeIntervalSince1970 * 1000.0
        let (finishedStroke, rev, bounds): (DesktopInkStroke?, UInt64, CGRect?) = lock.withLock {
            inkState.appendPoint(globalPt, timestampMs: tsMs)
            // Discard stray clicks (< 3 raw points) before committing so they never expand
            // the screenshot bounding box of a subsequent intentional stroke.
            if let active = inkState.activeStroke, active.rawPoints.count < 3 {
                inkState.discardActiveStroke()
                return (nil, inkState.inkRevision, inkState.combinedBoundsGlobalPt)
            }
            let finished = inkState.endStroke()
            return (finished, inkState.inkRevision, finished?.boundingRectPt ?? inkState.combinedBoundsGlobalPt)
        }
        guard let finishedStroke else {
            redrawOnMain()
            return
        }
        // Update frozen snapshot with finalized stroke bounds + bumped inkRevision
        let updatedSnapshot: DesktopDeicticSnapshot = lock.withLock {
            if let prev = deicticFreeze.latestSnapshot {
                let merged = DesktopDeicticSnapshot(
                    capturedAtMs: prev.capturedAtMs,
                    pointerGlobalPt: prev.pointerGlobalPt,
                    windowId: prev.windowId,
                    appName: prev.appName,
                    bundleId: prev.bundleId,
                    elementRole: prev.elementRole,
                    elementTitle: prev.elementTitle,
                    inkRevision: rev,
                    strokeBoundsGlobalPt: bounds
                )
                return deicticFreeze.freeze(merged)
            }
            let fresh = Self.captureDeicticSnapshot(at: globalPt, inkRevision: rev, strokeBoundsGlobalPt: bounds)
            return deicticFreeze.freeze(fresh)
        }
        redrawOnMain()
        onStrokeCommitted?(updatedSnapshot, rev)
        let pts = (finishedStroke.smoothedPoints.isEmpty ? finishedStroke.rawPoints : finishedStroke.smoothedPoints).map(\.cgPoint)
        let globalBounds = finishedStroke.boundingRectPt
        onStrokeCompleted?(updatedSnapshot, pts, globalBounds)
    }

    private func redrawOnMain() {
        let (strokes, progress, targetOrb, isLight, isDrawing, suppressed): ([DesktopInkStroke], Double, CGPoint?, Bool, Bool, Bool) = lock.withLock {
            (
                inkState.allRenderableStrokes,
                inkState.absorptionProgress,
                inkState.absorptionTargetPt,
                lightMode,
                drawingModeActive,
                suppressPresentation
            )
        }

        guard !suppressed else {
            panel?.ignoresMouseEvents = true
            panel?.orderOut(nil)
            return
        }
        if strokes.isEmpty && !isDrawing {
            strokeLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            panel?.ignoresMouseEvents = true
            panel?.orderOut(nil)
            return
        }

        guard let (panel, container) = ensurePanelOnMain() else { return }
        panel.ignoresMouseEvents = !isDrawing
        let scale = panel.backingScaleFactor > 0 ? panel.backingScaleFactor : 2.0

        let eased = DesktopClickPacing.cubicEaseInOut(progress)
        let localOrbPt = targetOrb.map(quartzToOverlayLocal)

        let primaryStrokeColor = (isLight
            ? NSColor(calibratedWhite: 0.08, alpha: CGFloat(0.90 * (1.0 - eased * 0.85)))
            : NSColor(calibratedWhite: 0.96, alpha: CGFloat(0.92 * (1.0 - eased * 0.85)))).cgColor
        let haloStrokeColor = (isLight
            ? NSColor(calibratedWhite: 1.0, alpha: CGFloat(0.55 * (1.0 - eased)))
            : NSColor(calibratedWhite: 0.04, alpha: CGFloat(0.55 * (1.0 - eased)))).cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.sublayers?.forEach { $0.removeFromSuperlayer() }

        for stroke in strokes {
            let pts = stroke.smoothedPoints.isEmpty ? stroke.rawPoints : stroke.smoothedPoints
            guard !pts.isEmpty else { continue }

            let path = CGMutablePath()
            for (idx, p) in pts.enumerated() {
                var lp = quartzToOverlayLocal(p.cgPoint)
                if let orb = localOrbPt, eased > 0 {
                    lp = CGPoint(
                        x: lp.x + (orb.x - lp.x) * CGFloat(eased),
                        y: lp.y + (orb.y - lp.y) * CGFloat(eased)
                    )
                }
                if idx == 0 {
                    path.move(to: lp)
                } else {
                    path.addLine(to: lp)
                }
            }
            if pts.count == 1 {
                let lp = quartzToOverlayLocal(pts[0].cgPoint)
                path.addEllipse(in: CGRect(x: lp.x - 2.0, y: lp.y - 2.0, width: 4.0, height: 4.0))
            }

            let halo = CAShapeLayer()
            halo.path = path
            halo.fillColor = nil
            halo.strokeColor = haloStrokeColor
            halo.lineWidth = CGFloat(max(1.5, 6.2 * (1.0 - eased * 0.55)))
            halo.lineCap = .round
            halo.lineJoin = .round
            halo.contentsScale = scale
            container.addSublayer(halo)

            let main = CAShapeLayer()
            main.path = path
            main.fillColor = nil
            main.strokeColor = primaryStrokeColor
            main.lineWidth = CGFloat(max(1.0, 2.8 * (1.0 - eased * 0.55)))
            main.lineCap = .round
            main.lineJoin = .round
            main.contentsScale = scale
            container.addSublayer(main)
        }

        // Subtle monochrome ripple ring around Ari's orb during absorption
        if let orb = localOrbPt, eased > 0.02 && eased < 0.98 {
            let radius = CGFloat(14.0 + 36.0 * (1.0 - eased))
            let rippleRect = CGRect(x: orb.x - radius, y: orb.y - radius, width: radius * 2.0, height: radius * 2.0)
            let ring = CAShapeLayer()
            ring.path = CGPath(ellipseIn: rippleRect, transform: nil)
            ring.fillColor = nil
            ring.strokeColor = primaryStrokeColor
            ring.lineWidth = 1.6
            ring.contentsScale = scale
            container.addSublayer(ring)
        }

        CATransaction.commit()
    }

    // MARK: - Deictic AX Hit-Test Snapshot (Safe, Non-Interfering, Redacted)

    static func currentGlobalQuartzPointer() -> CGPoint {
        if let ev = CGEvent(source: nil) {
            return ev.location
        }
        return .zero
    }

    static func captureDeicticSnapshot(
        at pointerGlobalPt: CGPoint,
        inkRevision: UInt64,
        strokeBoundsGlobalPt: CGRect?
    ) -> DesktopDeicticSnapshot {
        let nowMs = Date().timeIntervalSince1970 * 1000.0

        // Fail-closed privacy: never probe AX while Secure Event Input is active or Accessibility is absent.
        guard !DesktopAXInspector.isSecureEventInputActive(),
              AXIsProcessTrusted() else {
            return DesktopDeicticSnapshot(
                capturedAtMs: nowMs,
                pointerGlobalPt: pointerGlobalPt,
                inkRevision: inkRevision,
                strokeBoundsGlobalPt: strokeBoundsGlobalPt
            )
        }

        let sysWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(sysWide, Float(pointerGlobalPt.x), Float(pointerGlobalPt.y), &hitRef)
        guard err == .success, let hitEl = hitRef else {
            return DesktopDeicticSnapshot(
                capturedAtMs: nowMs,
                pointerGlobalPt: pointerGlobalPt,
                inkRevision: inkRevision,
                strokeBoundsGlobalPt: strokeBoundsGlobalPt
            )
        }

        var pid: pid_t = 0
        AXUIElementGetPid(hitEl, &pid)
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let runningApp = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
        let bundleId = runningApp?.bundleIdentifier
        let appName = runningApp?.localizedName

        // Honor permanent non-interference denylist & own PID strictly.
        if pid <= 0 || pid == ownPid || DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) {
            return DesktopDeicticSnapshot(
                capturedAtMs: nowMs,
                pointerGlobalPt: pointerGlobalPt,
                inkRevision: inkRevision,
                strokeBoundsGlobalPt: strokeBoundsGlobalPt
            )
        }

        let role = copyAXStringAttribute(hitEl, kAXRoleAttribute)
        let subrole = copyAXStringAttribute(hitEl, kAXSubroleAttribute)
        let isSecure = DesktopTargetDenylist.isSecureRole(role, subrole: subrole)

        let title: String?
        if isSecure {
            title = "[redacted]"
        } else {
            title = copyAXStringAttribute(hitEl, kAXTitleAttribute)
                ?? copyAXStringAttribute(hitEl, kAXDescriptionAttribute)
                ?? copyAXStringAttribute(hitEl, kAXHelpAttribute)
        }

        let windowId = resolveWindowID(for: hitEl)

        return DesktopDeicticSnapshot(
            capturedAtMs: nowMs,
            pointerGlobalPt: pointerGlobalPt,
            windowId: windowId,
            appName: appName,
            bundleId: bundleId,
            elementRole: role,
            elementTitle: title,
            inkRevision: inkRevision,
            strokeBoundsGlobalPt: strokeBoundsGlobalPt
        )
    }

    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let axUIElementGetWindow: AXUIElementGetWindowFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
    }()

    private static func resolveWindowID(for element: AXUIElement) -> UInt32? {
        guard let fn = axUIElementGetWindow else { return nil }
        var wid: CGWindowID = 0
        if fn(element, &wid) == .success, wid > 0 {
            return wid
        }
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &winRef) == .success,
           let winRef,
           CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            let winEl = unsafeBitCast(winRef, to: AXUIElement.self)
            var parentWid: CGWindowID = 0
            if fn(winEl, &parentWid) == .success, parentWid > 0 {
                return parentWid
            }
        }
        return nil
    }

    private static func copyAXStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let str = value as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
