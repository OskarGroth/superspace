import Foundation
import AppKit
import QuartzCore
import SuperspaceCore

/// Lightweight, strictly non-activating borderless floating panel used exclusively for
/// Embodied Desktop `guide` posture visual callouts.
private final class NonActivatingCalloutPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Native macOS floating overlay rendering crisp monochrome + warm-amber Liquid Glass callouts
/// (target rings, directional guide arrows, frosted pill labels, and quiet Ari ghost cursors)
/// directly over screen coordinates without EVER stealing focus or blocking mouse clicks.
final class DesktopCalloutOverlayWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var calloutState = DesktopCalloutState()
    private var suppressPresentation: Bool = false
    private var lightMode: Bool = false

    // Main-thread UI resources
    private var panel: NonActivatingCalloutPanel?
    private var rootLayer: CALayer?
    private var pruneTimer: Timer?
    private var cachedUnionFrame: CGRect = .zero
    private var cachedPrimaryHeight: CGFloat = 0

    init(suppressPresentation: Bool = false) {
        self.suppressPresentation = suppressPresentation
    }

    deinit {
        let panelRef = panel
        let timerRef = pruneTimer
        DispatchQueue.main.async {
            timerRef?.invalidate()
            panelRef?.orderOut(nil)
            panelRef?.close()
        }
    }

    func setSuppressPresentation(_ suppress: Bool) {
        lock.withLock {
            suppressPresentation = suppress
        }
        if suppress {
            dismissAll(animated: false)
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

    var activeItems: [DesktopCalloutItem] {
        lock.withLock { calloutState.items }
    }

    var hasActiveCallouts: Bool {
        lock.withLock { !calloutState.isEmpty }
    }

    /// Adds a canonical global Quartz callout validated against `boundingFrame` (supporting negative
    /// secondary-display Quartz coordinates) and renders it on screen.
    @discardableResult
    func showGlobalCallout(
        id: String = "callout-\(UUID().uuidString.lowercased().prefix(8))",
        kind: DesktopCalloutKind,
        x: Double,
        y: Double,
        w: Double?,
        h: Double?,
        boundingFrame: CGRect,
        label: String?,
        ttlSec: Double = DesktopCalloutState.defaultTTLSec
    ) -> DesktopCalloutItem? {
        let now = ProcessInfo.processInfo.systemUptime
        let created: DesktopCalloutItem? = lock.withLock {
            calloutState.addGlobalCallout(
                id: id,
                kind: kind,
                x: x,
                y: y,
                w: w,
                h: h,
                boundingFrame: boundingFrame,
                label: label,
                nowSec: now,
                ttlSec: ttlSec
            )
        }
        guard let created else { return nil }
        let suppressed = lock.withLock { suppressPresentation }
        if !suppressed {
            DispatchQueue.main.async { [weak self] in
                self?.redrawOnMain()
            }
        }
        return created
    }

    /// Adds a window-local callout converted via `DesktopScrollGeometry` and renders it on screen.
    @discardableResult
    func showWindowLocalCallout(
        id: String = "callout-\(UUID().uuidString.lowercased().prefix(8))",
        kind: DesktopCalloutKind,
        x: Double,
        y: Double,
        w: Double?,
        h: Double?,
        windowFrame: CGRect,
        label: String?,
        ttlSec: Double = DesktopCalloutState.defaultTTLSec
    ) -> DesktopCalloutItem? {
        let now = ProcessInfo.processInfo.systemUptime
        let created: DesktopCalloutItem? = lock.withLock {
            calloutState.addWindowLocalCallout(
                id: id,
                kind: kind,
                x: x,
                y: y,
                w: w,
                h: h,
                windowFrame: windowFrame,
                label: label,
                nowSec: now,
                ttlSec: ttlSec
            )
        }
        guard let created else { return nil }
        let suppressed = lock.withLock { suppressPresentation }
        if !suppressed {
            DispatchQueue.main.async { [weak self] in
                self?.redrawOnMain()
            }
        }
        return created
    }

    /// Smoothly fades out and clears all active callouts (1-click, `Esc`, Double-Esc, or teardown).
    func dismissAll(animated: Bool = true) {
        let hadItems: Bool = lock.withLock {
            let nonEmpty = !calloutState.isEmpty
            calloutState.dismissAll()
            return nonEmpty
        }
        let suppressed = lock.withLock { suppressPresentation }
        guard !suppressed else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pruneTimer?.invalidate()
            self.pruneTimer = nil
            guard let panel = self.panel else { return }
            if animated && hadItems && panel.isVisible {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    guard let self else { return }
                    let stillEmpty = self.lock.withLock { self.calloutState.isEmpty }
                    if stillEmpty {
                        self.rootLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
                        panel.orderOut(nil)
                        panel.alphaValue = 1.0
                    }
                })
            } else {
                self.rootLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
                panel.orderOut(nil)
                panel.alphaValue = 1.0
            }
        }
    }

    // MARK: - Main-Thread Overlay Construction & Rendering

    private func ensurePanelOnMain() -> (NonActivatingCalloutPanel, CALayer)? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        let primaryScreen = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        cachedPrimaryHeight = primaryScreen.frame.height

        var unionRect = screens[0].frame
        for screen in screens.dropFirst() {
            unionRect = unionRect.union(screen.frame)
        }
        cachedUnionFrame = unionRect

        if let existingPanel = panel, let existingRoot = rootLayer {
            if existingPanel.frame != unionRect {
                existingPanel.setFrame(unionRect, display: false)
                existingPanel.contentView?.frame = CGRect(origin: .zero, size: unionRect.size)
                existingRoot.frame = CGRect(origin: .zero, size: unionRect.size)
            }
            return (existingPanel, existingRoot)
        }

        let p = NonActivatingCalloutPanel(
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

        let contentView = NSView(frame: CGRect(origin: .zero, size: unionRect.size))
        contentView.wantsLayer = true
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: unionRect.size)
        root.isGeometryFlipped = true
        root.backgroundColor = NSColor.clear.cgColor
        contentView.layer = root
        p.contentView = contentView

        self.panel = p
        self.rootLayer = root
        return (p, root)
    }

    private func quartzRectToOverlayLocal(_ qRect: CGRect) -> CGRect {
        let localX = qRect.origin.x - cachedUnionFrame.minX
        let localY = cachedUnionFrame.maxY - (cachedPrimaryHeight - qRect.origin.y)
        return CGRect(x: localX, y: localY, width: qRect.width, height: qRect.height)
    }

    private func redrawOnMain() {
        let now = ProcessInfo.processInfo.systemUptime
        let (items, isLight, suppressed): ([DesktopCalloutItem], Bool, Bool) = lock.withLock {
            _ = calloutState.pruneExpired(at: now)
            return (calloutState.items, lightMode, suppressPresentation)
        }

        guard !suppressed else {
            pruneTimer?.invalidate()
            pruneTimer = nil
            panel?.orderOut(nil)
            return
        }

        if items.isEmpty {
            pruneTimer?.invalidate()
            pruneTimer = nil
            if let panel = self.panel, panel.isVisible {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.18
                    panel.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    guard let self else { return }
                    let stillEmpty = self.lock.withLock { self.calloutState.isEmpty }
                    if stillEmpty {
                        self.rootLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
                        panel.orderOut(nil)
                        panel.alphaValue = 1.0
                    }
                })
            }
            return
        }

        guard let (panel, root) = ensurePanelOnMain() else { return }
        let backingScale = panel.backingScaleFactor > 0 ? panel.backingScaleFactor : 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        for item in items {
            let localRect = quartzRectToOverlayLocal(item.globalRectPt)
            let layer = buildCalloutLayer(
                item: item,
                localRect: localRect,
                bounds: root.bounds,
                scale: backingScale,
                lightMode: isLight
            )
            root.addSublayer(layer)
        }
        CATransaction.commit()

        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
        ensurePruneTimerOnMain()
    }

    private func ensurePruneTimerOnMain() {
        guard pruneTimer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let changed: Bool = self.lock.withLock {
                self.calloutState.pruneExpired(at: now)
            }
            if changed {
                self.redrawOnMain()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pruneTimer = timer
    }

    // MARK: - Monochrome + Warm-Amber CALayer Primitives

    private func buildCalloutLayer(
        item: DesktopCalloutItem,
        localRect: CGRect,
        bounds: CGRect,
        scale: CGFloat,
        lightMode: Bool
    ) -> CALayer {
        let container = CALayer()
        container.frame = bounds
        container.contentsScale = scale

        let amberStroke = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: 0.94).cgColor
        let amberFill = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: 0.12).cgColor
        let haloStroke = (lightMode
            ? NSColor(calibratedWhite: 1.0, alpha: 0.72)
            : NSColor(calibratedWhite: 0.04, alpha: 0.68)).cgColor

        switch item.kind {
        case .ring:
            let ringRect = localRect.insetBy(dx: -4, dy: -4)
            let corner = min(14, max(8, min(ringRect.width, ringRect.height) * 0.24))
            let path = CGPath(roundedRect: ringRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

            let halo = CAShapeLayer()
            halo.path = path
            halo.fillColor = amberFill
            halo.strokeColor = haloStroke
            halo.lineWidth = 4.5
            halo.contentsScale = scale
            container.addSublayer(halo)

            let ring = CAShapeLayer()
            ring.path = path
            ring.fillColor = nil
            ring.strokeColor = amberStroke
            ring.lineWidth = 2.0
            ring.shadowColor = amberStroke
            ring.shadowRadius = 6.0
            ring.shadowOpacity = 0.32
            ring.shadowOffset = .zero
            ring.contentsScale = scale
            container.addSublayer(ring)

            if let label = item.label {
                let pill = buildLabelPill(
                    text: label,
                    anchorCenterX: ringRect.midX,
                    anchorTopY: ringRect.minY,
                    anchorBottomY: ringRect.maxY,
                    bounds: bounds,
                    scale: scale,
                    lightMode: lightMode
                )
                container.addSublayer(pill)
            }

        case .arrow:
            let tip = CGPoint(x: localRect.midX, y: localRect.midY)
            let tail = CGPoint(x: tip.x - 28, y: tip.y - 28)

            let arrowPath = CGMutablePath()
            arrowPath.move(to: tail)
            arrowPath.addLine(to: tip)
            // Crisp chevron head pointing toward `tip`
            arrowPath.move(to: CGPoint(x: tip.x - 11, y: tip.y - 2))
            arrowPath.addLine(to: tip)
            arrowPath.addLine(to: CGPoint(x: tip.x - 2, y: tip.y - 11))

            let halo = CAShapeLayer()
            halo.path = arrowPath
            halo.fillColor = nil
            halo.strokeColor = haloStroke
            halo.lineWidth = 5.0
            halo.lineCap = .round
            halo.lineJoin = .round
            halo.contentsScale = scale
            container.addSublayer(halo)

            let arrow = CAShapeLayer()
            arrow.path = arrowPath
            arrow.fillColor = nil
            arrow.strokeColor = amberStroke
            arrow.lineWidth = 2.4
            arrow.lineCap = .round
            arrow.lineJoin = .round
            arrow.shadowColor = amberStroke
            arrow.shadowRadius = 5.0
            arrow.shadowOpacity = 0.28
            arrow.shadowOffset = .zero
            arrow.contentsScale = scale
            container.addSublayer(arrow)

            if let label = item.label {
                let pill = buildLabelPill(
                    text: label,
                    anchorCenterX: tail.x,
                    anchorTopY: tail.y - 4,
                    anchorBottomY: tip.y + 10,
                    bounds: bounds,
                    scale: scale,
                    lightMode: lightMode
                )
                container.addSublayer(pill)
            }

        case .label:
            let text = item.label ?? "Here"
            let pill = buildLabelPill(
                text: text,
                anchorCenterX: localRect.midX,
                anchorTopY: localRect.minY,
                anchorBottomY: localRect.maxY,
                bounds: bounds,
                scale: scale,
                lightMode: lightMode
            )
            container.addSublayer(pill)

        case .ghostCursor:
            let center = CGPoint(x: localRect.midX, y: localRect.midY)
            let outerRadius: CGFloat = 13.0
            let outerRect = CGRect(
                x: center.x - outerRadius,
                y: center.y - outerRadius,
                width: outerRadius * 2,
                height: outerRadius * 2
            )
            let outerRing = CAShapeLayer()
            outerRing.path = CGPath(ellipseIn: outerRect, transform: nil)
            outerRing.fillColor = amberFill
            outerRing.strokeColor = amberStroke
            outerRing.lineWidth = 1.6
            outerRing.contentsScale = scale
            container.addSublayer(outerRing)

            let coreRadius: CGFloat = 4.0
            let coreRect = CGRect(
                x: center.x - coreRadius,
                y: center.y - coreRadius,
                width: coreRadius * 2,
                height: coreRadius * 2
            )
            let core = CAShapeLayer()
            core.path = CGPath(ellipseIn: coreRect, transform: nil)
            core.fillColor = NSColor(calibratedWhite: 0.98, alpha: 0.96).cgColor
            core.strokeColor = haloStroke
            core.lineWidth = 1.2
            core.shadowColor = amberStroke
            core.shadowRadius = 5.0
            core.shadowOpacity = 0.45
            core.shadowOffset = .zero
            core.contentsScale = scale
            container.addSublayer(core)

            if let label = item.label {
                let pill = buildLabelPill(
                    text: label,
                    anchorCenterX: center.x,
                    anchorTopY: outerRect.minY,
                    anchorBottomY: outerRect.maxY,
                    bounds: bounds,
                    scale: scale,
                    lightMode: lightMode
                )
                container.addSublayer(pill)
            }
        }

        return container
    }

    private func buildLabelPill(
        text: String,
        anchorCenterX: CGFloat,
        anchorTopY: CGFloat,
        anchorBottomY: CGFloat,
        bounds: CGRect,
        scale: CGFloat,
        lightMode: Bool
    ) -> CALayer {
        let font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let measured = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 11.0
        let pillH: CGFloat = 26.0
        let pillW = min(320.0, max(44.0, ceil(measured.width) + padX * 2))

        let margin: CGFloat = 12.0
        var pillX = anchorCenterX - pillW * 0.5
        pillX = max(bounds.minX + margin, min(bounds.maxX - pillW - margin, pillX))

        var pillY = anchorTopY - pillH - 8.0
        if pillY < bounds.minY + 34.0 {
            pillY = min(bounds.maxY - pillH - margin, anchorBottomY + 8.0)
        }

        let pill = CALayer()
        pill.frame = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        pill.cornerRadius = pillH * 0.5
        pill.backgroundColor = (lightMode
            ? NSColor(calibratedWhite: 0.97, alpha: 0.92)
            : NSColor(calibratedWhite: 0.09, alpha: 0.88)).cgColor
        pill.borderColor = (lightMode
            ? NSColor(calibratedWhite: 0.10, alpha: 0.12)
            : NSColor(calibratedWhite: 1.0, alpha: 0.16)).cgColor
        pill.borderWidth = 0.75
        pill.shadowColor = NSColor.black.cgColor
        pill.shadowOpacity = lightMode ? 0.16 : 0.36
        pill.shadowRadius = 10.0
        pill.shadowOffset = CGSize(width: 0, height: 4)
        pill.contentsScale = scale

        let textLayer = CATextLayer()
        textLayer.contentsScale = scale
        textLayer.string = text
        textLayer.font = font
        textLayer.fontSize = 12.0
        textLayer.alignmentMode = .center
        textLayer.truncationMode = .end
        textLayer.foregroundColor = (lightMode
            ? NSColor(calibratedWhite: 0.08, alpha: 0.96)
            : NSColor(calibratedWhite: 0.97, alpha: 0.96)).cgColor
        textLayer.frame = CGRect(
            x: padX * 0.5,
            y: (pillH - ceil(measured.height)) * 0.5 - 0.5,
            width: pillW - padX,
            height: ceil(measured.height) + 2
        )
        pill.addSublayer(textLayer)
        return pill
    }
}
