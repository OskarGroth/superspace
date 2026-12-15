import Foundation
import AppKit
import QuartzCore
import SuperspaceCore

/// Strictly non-activating, click-through floating panel hosting Ari's sculpted `Desktop` posture cursor.
private final class NonActivatingAriCursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Sculpted floating monochrome Obsidian/Opal Ari cursor with a warm-amber active ring and
/// expanding click-arrival ripple for `Desktop` posture (`ClickPacing` trajectories).
///
/// Safety & visual invariants:
/// - Always `ignoresMouseEvents = true`, `hidesOnDeactivate = false`, `.canJoinAllSpaces`.
/// - Never activates Superspace or steals keyboard focus.
/// - Instantly hides on emergency stop, physical human yield, idle timeout, or harness mode.
final class DesktopAriCursorWindow: @unchecked Sendable {
    private static let panelSizePt: CGFloat = 96.0
    private static let idleHideDelaySec: TimeInterval = 1.6

    private let lock = NSLock()
    private var suppressPresentation: Bool = false
    private var lightMode: Bool = false
    private var isVisibleRequested: Bool = false
    private var lastGlobalQuartzPt: CGPoint = .zero

    // Main-thread AppKit/CALayer resources
    private var panel: NonActivatingAriCursorPanel?
    private var rootLayer: CALayer?
    private var cursorContainerLayer: CALayer?
    private var activeRingLayer: CAShapeLayer?
    private var pointerBodyLayer: CAShapeLayer?
    private var coreDotLayer: CAShapeLayer?
    private var idleHideTimer: Timer?

    init(suppressPresentation: Bool = false) {
        self.suppressPresentation = suppressPresentation
    }

    deinit {
        let panelRef = panel
        let timerRef = idleHideTimer
        DispatchQueue.main.async {
            timerRef?.invalidate()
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
            self.positionPanelOnMain(globalQuartzPt: globalQuartzPt, autoHideAfterIdle: autoHideAfterIdle)
        }
    }

    /// Fires a subtle warm-amber expanding click-arrival ripple at `globalQuartzPt`.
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
            self.positionPanelOnMain(globalQuartzPt: globalQuartzPt, autoHideAfterIdle: true)
            self.animateClickRippleOnMain()
        }
    }

    /// Immediately (or gently) hides Ari's floating cursor — called on emergency stop, physical yield, or idle.
    func hide(animated: Bool = false) {
        lock.withLock {
            isVisibleRequested = false
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.idleHideTimer?.invalidate()
            self.idleHideTimer = nil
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
        p.level = .statusBar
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
        let center = CGPoint(x: size * 0.5, y: size * 0.5)

        let container = CALayer()
        container.frame = root.bounds
        container.contentsScale = scale
        root.addSublayer(container)

        // Warm-amber active presence halo ring centered on the pointer hotspot
        let ringRadius: CGFloat = 15.0
        let ringRect = CGRect(
            x: center.x - ringRadius,
            y: center.y - ringRadius,
            width: ringRadius * 2.0,
            height: ringRadius * 2.0
        )
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: ringRect, transform: nil)
        ring.lineWidth = 1.8
        ring.contentsScale = scale
        ring.shadowRadius = 7.0
        ring.shadowOpacity = 0.36
        ring.shadowOffset = .zero
        container.addSublayer(ring)

        // Sculpted monochrome Ari pointer silhouette anchored at `center` (exact click tip)
        let pointerPath = CGMutablePath()
        pointerPath.move(to: center)
        pointerPath.addLine(to: CGPoint(x: center.x + 2.5, y: center.y + 18.5))
        pointerPath.addLine(to: CGPoint(x: center.x + 7.2, y: center.y + 13.8))
        pointerPath.addLine(to: CGPoint(x: center.x + 14.5, y: center.y + 13.2))
        pointerPath.closeSubpath()

        let pointerBody = CAShapeLayer()
        pointerBody.path = pointerPath
        pointerBody.lineWidth = 1.4
        pointerBody.lineJoin = .round
        pointerBody.contentsScale = scale
        pointerBody.shadowColor = NSColor.black.cgColor
        pointerBody.shadowRadius = 6.0
        pointerBody.shadowOpacity = 0.42
        pointerBody.shadowOffset = CGSize(width: 0, height: 2)
        container.addSublayer(pointerBody)

        // Subtle luminous Ari core dot nestled at the hotspot
        let coreRadius: CGFloat = 2.6
        let coreRect = CGRect(
            x: center.x - coreRadius,
            y: center.y - coreRadius,
            width: coreRadius * 2.0,
            height: coreRadius * 2.0
        )
        let coreDot = CAShapeLayer()
        coreDot.path = CGPath(ellipseIn: coreRect, transform: nil)
        coreDot.contentsScale = scale
        container.addSublayer(coreDot)

        self.panel = p
        self.rootLayer = root
        self.cursorContainerLayer = container
        self.activeRingLayer = ring
        self.pointerBodyLayer = pointerBody
        self.coreDotLayer = coreDot

        applyThemeOnMain()
        return p
    }

    private func applyThemeOnMain() {
        let isLight = lock.withLock { lightMode }
        let amberStroke = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: 0.95).cgColor
        let amberFill = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: 0.14).cgColor

        activeRingLayer?.strokeColor = amberStroke
        activeRingLayer?.fillColor = amberFill
        activeRingLayer?.shadowColor = amberStroke

        if isLight {
            // Light Opal sculpted pointer
            pointerBodyLayer?.fillColor = NSColor(calibratedWhite: 0.98, alpha: 0.96).cgColor
            pointerBodyLayer?.strokeColor = NSColor(calibratedWhite: 0.10, alpha: 0.88).cgColor
            coreDotLayer?.fillColor = NSColor(calibratedWhite: 0.10, alpha: 0.92).cgColor
        } else {
            // Dark Obsidian sculpted pointer
            pointerBodyLayer?.fillColor = NSColor(calibratedWhite: 0.08, alpha: 0.94).cgColor
            pointerBodyLayer?.strokeColor = NSColor(calibratedWhite: 0.96, alpha: 0.92).cgColor
            coreDotLayer?.fillColor = NSColor(calibratedWhite: 0.98, alpha: 0.96).cgColor
        }
    }

    private func positionPanelOnMain(globalQuartzPt: CGPoint, autoHideAfterIdle: Bool) {
        guard let panel = ensurePanelOnMain() else { return }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let primaryScreen = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        let primaryHeight = primaryScreen.frame.height

        // Convert global Quartz top-left point to AppKit bottom-left screen coordinates
        let appKitX = globalQuartzPt.x - Self.panelSizePt * 0.5
        let appKitY = (primaryHeight - globalQuartzPt.y) - Self.panelSizePt * 0.5
        let targetOrigin = CGPoint(x: appKitX, y: appKitY)

        panel.setFrameOrigin(targetOrigin)
        panel.alphaValue = 1.0
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }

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

    private func animateClickRippleOnMain() {
        guard let root = rootLayer else { return }
        let scale = panel?.backingScaleFactor ?? 2.0
        let center = CGPoint(x: Self.panelSizePt * 0.5, y: Self.panelSizePt * 0.5)
        let baseRadius: CGFloat = 12.0

        let ripple = CAShapeLayer()
        ripple.bounds = CGRect(x: 0, y: 0, width: baseRadius * 2.0, height: baseRadius * 2.0)
        ripple.position = center
        ripple.path = CGPath(ellipseIn: ripple.bounds, transform: nil)
        ripple.fillColor = nil
        ripple.strokeColor = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: 0.92).cgColor
        ripple.lineWidth = 2.0
        ripple.contentsScale = scale
        root.addSublayer(ripple)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.75
        scaleAnim.toValue = 2.45

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.92
        opacityAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, opacityAnim]
        group.duration = 0.30
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            ripple.removeFromSuperlayer()
        }
        ripple.add(group, forKey: "ari-click-ripple")
        CATransaction.commit()
    }
}
