import Foundation
import AppKit
import QuartzCore
import SuperspaceCore

/// Strictly non-activating, click-through floating panel hosting Ari's sculpted `Desktop` posture cursor.
private final class NonActivatingAriCursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Breaks `CADisplayLink`'s strong target retention so `DesktopAriCursorWindow.deinit` always runs cleanly.
private final class WeakAriCursorDisplayLinkProxy: NSObject {
    weak var owner: DesktopAriCursorWindow?

    init(owner: DesktopAriCursorWindow) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        owner?.stepFrameOnMain(link)
    }
}

/// Sculpted floating monochrome Obsidian/Opal Ari cursor driven by a 120Hz ProMotion `CADisplayLink`
/// with strict 0Hz idle suspension when hidden or settled.
///
/// Visual & safety invariants:
/// - Smooth critically-damped 120Hz spring position, subtle velocity-driven tilt, soft breathing Ari halo
///   (monochrome specular rim + warm-amber `Desktop` posture ring), and crisp expanding click ripples.
/// - Dynamically adapts `contentsScale` whenever crossing between Retina (`2.0`) and non-Retina (`1.0`) displays.
/// - Always `ignoresMouseEvents = true`, `hidesOnDeactivate = false`, `.canJoinAllSpaces`, `.fullScreenAuxiliary`.
/// - Never activates Superspace or steals keyboard focus.
/// - Instantly hides and pauses `CADisplayLink` (0Hz) on emergency stop, physical human yield, or idle timeout.
final class DesktopAriCursorWindow: @unchecked Sendable {
    private static let panelSizePt: CGFloat = 112.0
    private static let idleHideDelaySec: TimeInterval = 1.6

    private let lock = NSLock()
    private var suppressPresentation: Bool = false
    private var lightMode: Bool = false
    private var isVisibleRequested: Bool = false
    private var lastGlobalQuartzPt: CGPoint = .zero

    // Main-thread AppKit / CoreAnimation / 120Hz CADisplayLink resources
    private var panel: NonActivatingAriCursorPanel?
    private var contentHostView: NSView?
    private var rootLayer: CALayer?
    private var haloContainerLayer: CALayer?
    private var specularHaloLayer: CAShapeLayer?
    private var activeRingLayer: CAShapeLayer?
    private var pointerPivotLayer: CALayer?
    private var pointerBodyLayer: CAShapeLayer?
    private var pointerRimLayer: CAShapeLayer?
    private var coreDotLayer: CAShapeLayer?
    private var rippleLayerPool: [CAShapeLayer] = []

    private var physics = DesktopAriCursorPhysics()
    private var hasPresentedOnce: Bool = false
    private var currentBackingScale: CGFloat = 2.0
    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var idleHideTimer: Timer?
    private var screenObserver: NSObjectProtocol?

    init(suppressPresentation: Bool = false) {
        self.suppressPresentation = suppressPresentation
    }

    deinit {
        let panelRef = panel
        let timerRef = idleHideTimer
        let linkRef = displayLink
        let obsRef = screenObserver
        DispatchQueue.main.async {
            linkRef?.invalidate()
            timerRef?.invalidate()
            if let obsRef {
                NotificationCenter.default.removeObserver(obsRef)
            }
            panelRef?.orderOut(nil)
            panelRef?.close()
        }
    }

    var isVisible: Bool {
        lock.withLock { isVisibleRequested && !suppressPresentation }
    }

    func setSuppressPresentation(_ suppress: Bool) {
        lock.withLock {
            suppressPresentation = suppress
        }
        if suppress {
            hide(animated: false)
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
            self?.applyThemeOnMain()
        }
    }

    /// Shows or smoothly moves the sculpted Ari cursor to `globalQuartzPt` (CG top-left screen points).
    func moveTo(globalQuartzPt: CGPoint, autoHideAfterIdle: Bool = true) {
        guard globalQuartzPt.x.isFinite && globalQuartzPt.y.isFinite else { return }
        let suppressed: Bool = lock.withLock {
            lastGlobalQuartzPt = globalQuartzPt
            isVisibleRequested = !suppressPresentation
            return suppressPresentation
        }
        guard !suppressed else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let stillAllowed = self.lock.withLock { !self.suppressPresentation && self.isVisibleRequested }
            guard stillAllowed else { return }
            self.targetPositionOnMain(globalQuartzPt: globalQuartzPt, autoHideAfterIdle: autoHideAfterIdle)
        }
    }

    /// Fires a crisp 120Hz warm-amber expanding click-arrival ripple at the cursor's last known position.
    func pulseClick() {
        let pt = lock.withLock { lastGlobalQuartzPt }
        triggerClickRipple(at: pt)
    }

    /// Fires a crisp 120Hz warm-amber expanding click-arrival ripple at `globalQuartzPt`.
    func triggerClickRipple(at globalQuartzPt: CGPoint) {
        guard globalQuartzPt.x.isFinite && globalQuartzPt.y.isFinite else { return }
        let suppressed: Bool = lock.withLock {
            lastGlobalQuartzPt = globalQuartzPt
            isVisibleRequested = !suppressPresentation
            return suppressPresentation
        }
        guard !suppressed else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let stillAllowed = self.lock.withLock { !self.suppressPresentation && self.isVisibleRequested }
            guard stillAllowed else { return }
            let current = self.physics.currentGlobalQuartzPt
            let dist = hypot(Double(globalQuartzPt.x - current.x), Double(globalQuartzPt.y - current.y))
            if dist > 24.0 {
                // Snap immediately to the exact clicked control so unpaced click ripples never fire far away
                self.physics.posX.snap(to: Double(globalQuartzPt.x))
                self.physics.posY.snap(to: Double(globalQuartzPt.y))
            }
            self.targetPositionOnMain(globalQuartzPt: globalQuartzPt, autoHideAfterIdle: true)
            self.physics.triggerClickRipple()
            self.renderCurrentPhysicsStateOnMain()
            self.wakeDisplayLinkOnMain()
        }
    }

    /// Immediately (or gently) hides Ari's floating cursor and suspends `CADisplayLink` strictly to 0Hz.
    func hide(animated: Bool = false) {
        lock.withLock {
            isVisibleRequested = false
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.idleHideTimer?.invalidate()
            self.idleHideTimer = nil
            self.pauseDisplayLinkOnMain()
            self.physics.resetForHide()
            self.hasPresentedOnce = false
            self.hideRippleLayersOnMain()

            guard let panel = self.panel else { return }
            if animated && panel.isVisible {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    guard let self else { return }
                    let shouldStayHidden = self.lock.withLock { !self.isVisibleRequested }
                    if shouldStayHidden {
                        panel.orderOut(nil)
                        panel.alphaValue = 1.0
                    }
                })
            } else {
                panel.orderOut(nil)
                panel.alphaValue = 1.0
            }
        }
    }

    // MARK: - Main-Thread Panel & Layer Construction

    private static func currentScreenSpace() -> DesktopScreenSpace {
        let descriptors: [DesktopScreenDescriptor] = NSScreen.screens.enumerated().map { idx, screen in
            let num = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            let id = num.map(String.init) ?? "screen-\(idx)"
            return DesktopScreenDescriptor(
                id: id,
                appKitFrame: screen.frame,
                appKitVisibleFrame: screen.visibleFrame,
                backingScaleFactor: screen.backingScaleFactor
            )
        }
        return DesktopScreenSpace(screens: descriptors)
    }

    private func ensurePanelOnMain() -> NonActivatingAriCursorPanel? {
        if let existing = panel {
            return existing
        }

        let size = Self.panelSizePt
        let frame = CGRect(x: 0, y: 0, width: size, height: size)
        let p = NonActivatingAriCursorPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 4)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false

        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: frame.size)
        root.isGeometryFlipped = true
        root.backgroundColor = NSColor.clear.cgColor
        view.layer = root
        p.contentView = view

        let scale = p.backingScaleFactor > 0 ? p.backingScaleFactor : 2.0
        currentBackingScale = scale
        let center = CGPoint(x: size * 0.5, y: size * 0.5)

        // 1. Halo container centered at exact click hotspot so breathing scale radiates symmetrically
        let haloContainer = CALayer()
        haloContainer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        haloContainer.position = center
        haloContainer.contentsScale = scale
        root.addSublayer(haloContainer)

        // Subtle monochrome specular outer rim halo
        let outerHaloRadius: CGFloat = 19.5
        let outerHaloRect = CGRect(
            x: center.x - outerHaloRadius,
            y: center.y - outerHaloRadius,
            width: outerHaloRadius * 2.0,
            height: outerHaloRadius * 2.0
        )
        let specularHalo = CAShapeLayer()
        specularHalo.path = CGPath(ellipseIn: outerHaloRect, transform: nil)
        specularHalo.fillColor = nil
        specularHalo.lineWidth = 0.9
        specularHalo.contentsScale = scale
        haloContainer.addSublayer(specularHalo)

        // Warm-amber active Desktop presence ring centered on the pointer hotspot
        let ringRadius: CGFloat = 15.0
        let ringRect = CGRect(
            x: center.x - ringRadius,
            y: center.y - ringRadius,
            width: ringRadius * 2.0,
            height: ringRadius * 2.0
        )
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: ringRect, transform: nil)
        ring.lineWidth = 1.75
        ring.contentsScale = scale
        ring.shadowRadius = 8.0
        ring.shadowOpacity = 0.36
        ring.shadowOffset = .zero
        haloContainer.addSublayer(ring)

        // 2. Pre-allocated click ripple layer pool (zero per-click layer churn)
        var pool: [CAShapeLayer] = []
        for _ in 0..<4 {
            let ripple = CAShapeLayer()
            ripple.fillColor = nil
            ripple.contentsScale = scale
            ripple.isHidden = true
            root.addSublayer(ripple)
            pool.append(ripple)
        }

        // 3. Pointer pivot anchored strictly at `center` so velocity tilt rotates cleanly around the click tip
        let pivot = CALayer()
        pivot.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        pivot.position = center
        pivot.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        pivot.contentsScale = scale
        root.addSublayer(pivot)

        // Sculpted Ari pointer silhouette with crisp tip at `center`
        let pointerPath = CGMutablePath()
        pointerPath.move(to: center)
        pointerPath.addLine(to: CGPoint(x: center.x + 2.4, y: center.y + 19.2))
        pointerPath.addLine(to: CGPoint(x: center.x + 7.4, y: center.y + 14.2))
        pointerPath.addLine(to: CGPoint(x: center.x + 15.0, y: center.y + 13.5))
        pointerPath.closeSubpath()

        let pointerBody = CAShapeLayer()
        pointerBody.path = pointerPath
        pointerBody.lineWidth = 1.35
        pointerBody.lineJoin = .round
        pointerBody.contentsScale = scale
        pointerBody.shadowColor = NSColor.black.cgColor
        pointerBody.shadowRadius = 7.0
        pointerBody.shadowOpacity = 0.40
        pointerBody.shadowOffset = CGSize(width: 0, height: 2.5)
        pivot.addSublayer(pointerBody)

        // Gossamer diagonal specular highlight along the pointer's leading edge
        let rimPath = CGMutablePath()
        rimPath.move(to: CGPoint(x: center.x + 1.0, y: center.y + 1.6))
        rimPath.addLine(to: CGPoint(x: center.x + 13.4, y: center.y + 12.7))
        let pointerRim = CAShapeLayer()
        pointerRim.path = rimPath
        pointerRim.fillColor = nil
        pointerRim.lineWidth = 0.85
        pointerRim.lineCap = .round
        pointerRim.contentsScale = scale
        pivot.addSublayer(pointerRim)

        // Luminous Ari pinpoint dot nestled at the exact click hotspot
        let coreRadius: CGFloat = 2.5
        let coreRect = CGRect(
            x: center.x - coreRadius,
            y: center.y - coreRadius,
            width: coreRadius * 2.0,
            height: coreRadius * 2.0
        )
        let coreDot = CAShapeLayer()
        coreDot.path = CGPath(ellipseIn: coreRect, transform: nil)
        coreDot.contentsScale = scale
        pivot.addSublayer(coreDot)

        self.panel = p
        self.contentHostView = view
        self.rootLayer = root
        self.haloContainerLayer = haloContainer
        self.specularHaloLayer = specularHalo
        self.activeRingLayer = ring
        self.pointerPivotLayer = pivot
        self.pointerBodyLayer = pointerBody
        self.pointerRimLayer = pointerRim
        self.coreDotLayer = coreDot
        self.rippleLayerPool = pool

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.refreshScaleForCurrentPositionOnMain()
            let wasRunning = (self.displayLink != nil && self.displayLink?.isPaused == false)
            self.displayLink?.invalidate()
            self.displayLink = nil
            if wasRunning {
                self.wakeDisplayLinkOnMain()
            }
        }

        applyThemeOnMain()
        return p
    }

    private func applyThemeOnMain() {
        let isLight = lock.withLock { lightMode }
        let amberStroke = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: 0.94).cgColor
        let amberFill = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: isLight ? 0.12 : 0.15).cgColor

        activeRingLayer?.strokeColor = amberStroke
        activeRingLayer?.fillColor = amberFill
        activeRingLayer?.shadowColor = amberStroke

        if isLight {
            // Light Opal sculpted pointer
            specularHaloLayer?.strokeColor = NSColor(calibratedWhite: 0.08, alpha: 0.16).cgColor
            pointerBodyLayer?.fillColor = NSColor(calibratedWhite: 0.98, alpha: 0.96).cgColor
            pointerBodyLayer?.strokeColor = NSColor(calibratedWhite: 0.10, alpha: 0.88).cgColor
            pointerRimLayer?.strokeColor = NSColor(calibratedWhite: 1.0, alpha: 0.85).cgColor
            coreDotLayer?.fillColor = NSColor(calibratedWhite: 0.10, alpha: 0.94).cgColor
        } else {
            // Dark Obsidian sculpted pointer
            specularHaloLayer?.strokeColor = NSColor(calibratedWhite: 1.0, alpha: 0.24).cgColor
            pointerBodyLayer?.fillColor = NSColor(calibratedWhite: 0.08, alpha: 0.95).cgColor
            pointerBodyLayer?.strokeColor = NSColor(calibratedWhite: 0.96, alpha: 0.92).cgColor
            pointerRimLayer?.strokeColor = NSColor(calibratedWhite: 1.0, alpha: 0.62).cgColor
            coreDotLayer?.fillColor = NSColor(calibratedWhite: 0.98, alpha: 0.98).cgColor
        }

        for ripple in rippleLayerPool {
            ripple.strokeColor = amberStroke
        }
    }

    private func updateContentsScaleIfNeededOnMain(_ targetScale: CGFloat) {
        let resolved = (targetScale.isFinite && targetScale > 0) ? targetScale : 2.0
        guard abs(resolved - currentBackingScale) > 0.01 else { return }
        currentBackingScale = resolved

        rootLayer?.contentsScale = resolved
        haloContainerLayer?.contentsScale = resolved
        specularHaloLayer?.contentsScale = resolved
        activeRingLayer?.contentsScale = resolved
        pointerPivotLayer?.contentsScale = resolved
        pointerBodyLayer?.contentsScale = resolved
        pointerRimLayer?.contentsScale = resolved
        coreDotLayer?.contentsScale = resolved
        for ripple in rippleLayerPool {
            ripple.contentsScale = resolved
        }
    }

    private func refreshScaleForCurrentPositionOnMain() {
        let space = Self.currentScreenSpace()
        let scale = space.backingScale(at: physics.currentGlobalQuartzPt)
        updateContentsScaleIfNeededOnMain(scale)
    }

    private func targetPositionOnMain(globalQuartzPt: CGPoint, autoHideAfterIdle: Bool) {
        guard let panel = ensurePanelOnMain() else { return }
        guard !NSScreen.screens.isEmpty else { return }

        let wasHidden = !panel.isVisible || !hasPresentedOnce
        if wasHidden {
            physics.snapAndReveal(at: globalQuartzPt)
            hasPresentedOnce = true
        } else {
            physics.moveTo(globalQuartzPt)
        }

        // Apply immediate frame synchronization before first display link tick so there is zero frame lag
        renderCurrentPhysicsStateOnMain()

        panel.alphaValue = 1.0
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }

        wakeDisplayLinkOnMain()

        idleHideTimer?.invalidate()
        idleHideTimer = nil
        if autoHideAfterIdle {
            let timer = Timer(timeInterval: Self.idleHideDelaySec, repeats: false) { [weak self] _ in
                self?.hide(animated: true)
            }
            RunLoop.main.add(timer, forMode: .common)
            idleHideTimer = timer
        }
    }

    // MARK: - 120Hz ProMotion CADisplayLink Loop (Strictly 0Hz When Hidden/Settled)

    private func wakeDisplayLinkOnMain() {
        if let link = displayLink {
            if link.isPaused {
                lastFrameTimestamp = CACurrentMediaTime()
                link.isPaused = false
            }
            return
        }
        // Attach to NSScreen (not panel's view) so crossing gaps between offset displays NEVER pauses callbacks
        let proxy = WeakAriCursorDisplayLinkProxy(owner: self)
        let link: CADisplayLink?
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            link = screen.displayLink(target: proxy, selector: #selector(WeakAriCursorDisplayLinkProxy.tick(_:)))
        } else if let view = contentHostView {
            link = view.displayLink(target: proxy, selector: #selector(WeakAriCursorDisplayLinkProxy.tick(_:)))
        } else {
            link = nil
        }
        guard let link else { return }
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
        self.lastFrameTimestamp = CACurrentMediaTime()
    }

    private func pauseDisplayLinkOnMain() {
        displayLink?.isPaused = true
    }

    fileprivate func stepFrameOnMain(_ link: CADisplayLink) {
        let stillVisible = lock.withLock { !suppressPresentation && isVisibleRequested }
        guard stillVisible, let panel, panel.isVisible else {
            pauseDisplayLinkOnMain()
            return
        }

        let now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime()
        let rawDt = lastFrameTimestamp > 0 ? (now - lastFrameTimestamp) : (1.0 / 120.0)
        lastFrameTimestamp = now
        let dt = max(1.0 / 240.0, min(0.05, rawDt))

        physics.step(dt: dt)
        renderCurrentPhysicsStateOnMain()

        if physics.isSettled {
            pauseDisplayLinkOnMain()
        }
    }

    private func renderCurrentPhysicsStateOnMain() {
        guard let panel else { return }
        let space = Self.currentScreenSpace()
        guard !space.screens.isEmpty else { return }

        let currentPt = physics.currentGlobalQuartzPt
        let scale = space.backingScale(at: currentPt)
        updateContentsScaleIfNeededOnMain(scale)

        let panelSize = CGSize(width: Self.panelSizePt, height: Self.panelSizePt)
        let origin = space.panelOriginAppKit(centeringAt: currentPt, panelSize: panelSize)
        panel.setFrameOrigin(origin)

        let center = CGPoint(x: Self.panelSizePt * 0.5, y: Self.panelSizePt * 0.5)
        let entrance = CGFloat(physics.entranceScale.position)
        let breathScale = physics.haloBreathScale
        let glowMult = physics.haloGlowMultiplier
        let tilt = CGFloat(physics.tiltRadians.position)
        let lag = physics.trailingLagOffsetPt

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Halo breathing + entrance scale
        var haloTransform = CATransform3DIdentity
        let totalHaloScale = max(0.2, entrance * breathScale)
        haloTransform = CATransform3DScale(haloTransform, totalHaloScale, totalHaloScale, 1.0)
        haloContainerLayer?.transform = haloTransform
        activeRingLayer?.opacity = Float(glowMult)
        specularHaloLayer?.opacity = Float(0.75 * glowMult)

        // Pointer body: subtle velocity tilt + micro trailing lag around hotspot
        var pointerTransform = CATransform3DMakeTranslation(lag.x * 0.45, lag.y * 0.45, 0)
        pointerTransform = CATransform3DRotate(pointerTransform, tilt, 0, 0, 1)
        pointerTransform = CATransform3DScale(pointerTransform, max(0.2, entrance), max(0.2, entrance), 1.0)
        pointerPivotLayer?.transform = pointerTransform

        // Active 120Hz click-arrival ripples
        for (idx, layer) in rippleLayerPool.enumerated() {
            if idx < physics.ripples.count {
                let r = physics.ripples[idx]
                let rad = r.radiusPt
                let rect = CGRect(x: center.x - rad, y: center.y - rad, width: rad * 2.0, height: rad * 2.0)
                layer.path = CGPath(ellipseIn: rect, transform: nil)
                layer.lineWidth = r.lineWidthPt
                layer.opacity = Float(r.opacity)
                layer.isHidden = false
            } else {
                layer.isHidden = true
            }
        }

        CATransaction.commit()
    }

    private func hideRippleLayersOnMain() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in rippleLayerPool {
            layer.isHidden = true
        }
        CATransaction.commit()
    }
}
