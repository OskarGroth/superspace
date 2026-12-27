import Foundation
import AppKit
import QuartzCore
import SuperspaceCore
import ZeroKitMac

/// Lightweight, strictly non-activating borderless floating panel used exclusively for
/// Embodied Desktop `guide` posture visual callouts (one panel per `NSScreen`).
private final class NonActivatingCalloutPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Top-left flipped content view hosting both 120Hz vector `CALayer`s and `ZeroKitBackdropBlurView` pills.
private final class FlippedCalloutContentView: NSView {
    override var isFlipped: Bool { true }
}

/// Breaks `CADisplayLink`'s strong target retention so `DesktopCalloutOverlayWindow.deinit` always runs cleanly.
private final class WeakCalloutDisplayLinkProxy: NSObject {
    weak var owner: DesktopCalloutOverlayWindow?

    init(owner: DesktopCalloutOverlayWindow) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        owner?.stepFrameOnMain(link)
    }
}

/// Behind-window Liquid Glass vibrancy pill powered by `ZeroKitBackdropBlurView` (`CABackdropLayer` +
/// `SuperspaceMaterials.calloutPill` + live `tracksLuma` adaptive polarity with hysteresis/deadband,
/// zero Screen Recording permissions, and automatic Reduce Transparency fallback to preferred theme).
private final class LiquidGlassCalloutPillView: NSView {
    private let backdropView = ZeroKitBackdropBlurView()
    private let labelField = NSTextField(labelWithString: "")
    private var preferredLightMode: Bool
    private var liveBackdropIsLight: Bool?
    private var lastAppliedEffectiveLight: Bool?
    private var lastAppliedCornerRadius: CGFloat = -1
    private var accessibilityObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }

    init(frame: CGRect, text: String, lightMode: Bool) {
        self.preferredLightMode = lightMode
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        backdropView.frame = bounds
        backdropView.autoresizingMask = [.width, .height]
        backdropView.windowServerAware = true
        backdropView.onLumaChanged = { [weak self] _, isLightBackdrop in
            guard let self, !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency else { return }
            if self.liveBackdropIsLight != isLightBackdrop {
                self.liveBackdropIsLight = isLightBackdrop
                self.applyEffectiveAppearance()
            }
        }
        addSubview(backdropView)

        let font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        labelField.font = font
        labelField.stringValue = text
        labelField.alignment = .center
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        labelField.isEditable = false
        labelField.isSelectable = false
        labelField.drawsBackground = false
        labelField.isBezeled = false
        addSubview(labelField)

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncLumaTrackingForWindowAndAccessibility(hasWindow: self?.window != nil)
            }
        }

        layoutLabel()
        applyEffectiveAppearance(force: true)
    }

    deinit {
        if let obs = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        syncLumaTrackingForWindowAndAccessibility(hasWindow: newWindow != nil)
    }

    private func syncLumaTrackingForWindowAndAccessibility(hasWindow: Bool) {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let shouldTrack = hasWindow && !reduceTransparency
        backdropView.tracksLuma = shouldTrack
        if !shouldTrack {
            liveBackdropIsLight = nil
            applyEffectiveAppearance()
        }
    }

    override func layout() {
        super.layout()
        backdropView.frame = bounds
        let radius = bounds.height * 0.5
        if abs(radius - lastAppliedCornerRadius) > 0.25 {
            lastAppliedCornerRadius = radius
            backdropView.cornerRadius = radius
        }
        layoutLabel()
    }

    func update(text: String, frame: CGRect, lightMode: Bool) {
        self.frame = frame
        labelField.stringValue = text
        preferredLightMode = lightMode
        backdropView.frame = bounds
        layoutLabel()
        applyEffectiveAppearance()
    }

    func applyTheme(lightMode: Bool) {
        preferredLightMode = lightMode
        applyEffectiveAppearance()
    }

    private func applyEffectiveAppearance(force: Bool = false) {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let effectiveLight = SuperspaceMaterials.resolveEffectiveLightMode(
            themeIsLight: preferredLightMode,
            backdropIsLight: liveBackdropIsLight,
            respectsBackdropLuma: !reduceTransparency
        )
        let radius = bounds.height * 0.5
        let radiusChanged = abs(radius - lastAppliedCornerRadius) > 0.25
        guard force || effectiveLight != lastAppliedEffectiveLight || radiusChanged else { return }

        lastAppliedEffectiveLight = effectiveLight
        lastAppliedCornerRadius = radius

        backdropView.apply(
            SuperspaceMaterials.calloutPill(isLight: effectiveLight),
            cornerRadius: radius,
            isWindowActive: true
        )

        labelField.textColor = effectiveLight
            ? NSColor(calibratedWhite: 0.08, alpha: 0.96)
            : NSColor(calibratedWhite: 0.97, alpha: 0.96)

        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = effectiveLight ? 0.16 : 0.34
        layer?.shadowRadius = 11.0
        layer?.shadowOffset = CGSize(width: 0, height: -3)
    }

    private func layoutLabel() {
        let padX: CGFloat = 11.0
        let textH: CGFloat = 16.0
        labelField.frame = CGRect(
            x: padX * 0.65,
            y: (bounds.height - textH) * 0.5 - 0.5,
            width: max(1, bounds.width - padX * 1.3),
            height: textH
        )
    }
}

/// Per-screen `NSPanel` overlay hosting callouts intersecting that single display without
/// macOS Separate Spaces clipping or mixed-DPI scaling issues.
private final class ScreenCalloutSlot {
    var descriptor: DesktopScreenDescriptor
    let panel: NonActivatingCalloutPanel
    let contentView: FlippedCalloutContentView
    let graphicsRootLayer: CALayer
    var entries: [String: RenderedCalloutEntry] = [:]

    struct RenderedCalloutEntry {
        let item: DesktopCalloutItem
        let anchorLayer: CALayer
        let pulseLayer: CALayer?
        let glowLayer: CAShapeLayer?
        let pillView: LiquidGlassCalloutPillView?
    }

    init(descriptor: DesktopScreenDescriptor) {
        self.descriptor = descriptor
        let p = NonActivatingCalloutPanel(
            contentRect: descriptor.appKitFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false

        let localBounds = CGRect(origin: .zero, size: descriptor.appKitFrame.size)
        let view = FlippedCalloutContentView(frame: localBounds)
        view.wantsLayer = true
        let root = CALayer()
        root.frame = localBounds
        root.isGeometryFlipped = true
        root.contentsScale = descriptor.backingScaleFactor
        root.backgroundColor = NSColor.clear.cgColor
        view.layer = root

        let graphics = CALayer()
        graphics.frame = localBounds
        graphics.contentsScale = descriptor.backingScaleFactor
        root.addSublayer(graphics)

        p.contentView = view

        self.panel = p
        self.contentView = view
        self.graphicsRootLayer = graphics
    }

    func updateGeometry(_ newDescriptor: DesktopScreenDescriptor) {
        descriptor = newDescriptor
        if panel.frame != newDescriptor.appKitFrame {
            panel.setFrame(newDescriptor.appKitFrame, display: false)
        }
        let localBounds = CGRect(origin: .zero, size: newDescriptor.appKitFrame.size)
        contentView.frame = localBounds
        contentView.layer?.frame = localBounds
        contentView.layer?.contentsScale = newDescriptor.backingScaleFactor
        graphicsRootLayer.frame = localBounds
        graphicsRootLayer.contentsScale = newDescriptor.backingScaleFactor
    }

    func clearAllEntries() {
        for entry in entries.values {
            entry.anchorLayer.removeFromSuperlayer()
            entry.pillView?.removeFromSuperview()
        }
        entries.removeAll()
    }

    func teardown() {
        clearAllEntries()
        panel.orderOut(nil)
        panel.close()
    }
}

/// Native macOS per-screen floating overlay rendering 120Hz `CADisplayLink`-animated monochrome + warm-amber
/// guide callouts and real `NSVisualEffectView` Liquid Glass vibrancy pills across ALL displays (including
/// negative secondary displays and mixed Retina/non-Retina DPI) with strict 0Hz idle suspension.
final class DesktopCalloutOverlayWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var calloutState = DesktopCalloutState()
    private var suppressPresentation: Bool = false
    private var lightMode: Bool = false

    // Main-thread per-screen panel pool & 120Hz CADisplayLink
    private var screenSlots: [String: ScreenCalloutSlot] = [:]
    private var cachedScreenSpace = DesktopScreenSpace(screens: [])
    private var displayLink: CADisplayLink?
    private var screenObserver: NSObjectProtocol?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var isFadingOut: Bool = false
    private var fadeStartSec: Double = 0
    private let fadeDurationSec: Double = 0.16

    init(suppressPresentation: Bool = false) {
        self.suppressPresentation = suppressPresentation
    }

    deinit {
        let slotsRef = screenSlots
        let linkRef = displayLink
        let obsRef = screenObserver
        let globalMon = globalClickMonitor
        let localMon = localClickMonitor
        DispatchQueue.main.async {
            linkRef?.invalidate()
            if let obsRef {
                NotificationCenter.default.removeObserver(obsRef)
            }
            if let globalMon {
                NSEvent.removeMonitor(globalMon)
            }
            if let localMon {
                NSEvent.removeMonitor(localMon)
            }
            for slot in slotsRef.values {
                slot.teardown()
            }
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
            self?.syncScreensAndContentOnMain(forceRebuildEntries: true)
        }
    }

    var activeItems: [DesktopCalloutItem] {
        lock.withLock { calloutState.items }
    }

    var hasActiveCallouts: Bool {
        lock.withLock { !calloutState.isEmpty }
    }

    /// Adds a canonical global Quartz callout validated against `boundingFrame` (supporting negative
    /// secondary-display Quartz coordinates) and renders it on every intersecting screen.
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
                guard let self else { return }
                self.isFadingOut = false
                self.syncScreensAndContentOnMain(forceRebuildEntries: false)
            }
        }
        return created
    }

    /// Adds a window-local callout converted via `DesktopScrollGeometry` and renders it on every intersecting screen.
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
                guard let self else { return }
                self.isFadingOut = false
                self.syncScreensAndContentOnMain(forceRebuildEntries: false)
            }
        }
        return created
    }

    /// Smoothly fades out and clears all active callouts (click-to-dismiss, `Esc`, Double-Esc, or teardown)
    /// and immediately suspends `CADisplayLink` to 0Hz once clear.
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
            self.removeClickMonitorsOnMain()
            let anyVisible = self.screenSlots.values.contains(where: { $0.panel.isVisible })
            if animated && hadItems && anyVisible {
                self.isFadingOut = true
                self.fadeStartSec = ProcessInfo.processInfo.systemUptime
                self.ensureDisplayLinkRunningOnMain()
            } else {
                self.finishHideAllOnMain()
            }
        }
    }

    // MARK: - Per-Screen Panel Pool & Display Topology Observer

    private static func currentScreenDescriptors() -> [DesktopScreenDescriptor] {
        NSScreen.screens.enumerated().map { idx, screen in
            let num = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            let id = num.map(String.init) ?? "screen-\(idx)"
            return DesktopScreenDescriptor(
                id: id,
                appKitFrame: screen.frame,
                appKitVisibleFrame: screen.visibleFrame,
                backingScaleFactor: screen.backingScaleFactor
            )
        }
    }

    private func ensureScreenObserverOnMain() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenParametersChangedOnMain()
        }
    }

    private func handleScreenParametersChangedOnMain() {
        // Complete any active fade-out immediately so screen topology changes never stall dismissal
        if isFadingOut {
            finishHideAllOnMain()
            rebuildScreenSlotsOnMain()
            return
        }
        rebuildScreenSlotsOnMain()
        syncScreensAndContentOnMain(forceRebuildEntries: true)
    }

    private func rebuildScreenSlotsOnMain() {
        let descriptors = Self.currentScreenDescriptors()
        cachedScreenSpace = DesktopScreenSpace(screens: descriptors)
        let activeIds = Set(descriptors.map(\.id))

        // Remove disconnected displays
        for (id, slot) in screenSlots where !activeIds.contains(id) {
            slot.teardown()
            screenSlots.removeValue(forKey: id)
        }

        // Create or update one NSPanel per active display
        for desc in descriptors {
            if let existing = screenSlots[desc.id] {
                existing.updateGeometry(desc)
            } else {
                screenSlots[desc.id] = ScreenCalloutSlot(descriptor: desc)
            }
        }

        // If display link was attached to a removed screen, recreate it on a live slot when active
        if displayLink != nil && !descriptors.isEmpty {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    private func syncScreensAndContentOnMain(forceRebuildEntries: Bool) {
        ensureScreenObserverOnMain()

        let now = ProcessInfo.processInfo.systemUptime
        let (items, isLight, suppressed): ([DesktopCalloutItem], Bool, Bool) = lock.withLock {
            _ = calloutState.pruneExpired(at: now)
            return (calloutState.items, lightMode, suppressPresentation)
        }

        guard !suppressed else {
            finishHideAllOnMain()
            return
        }

        if items.isEmpty {
            if !isFadingOut {
                finishHideAllOnMain()
            }
            return
        }

        let descriptors = Self.currentScreenDescriptors()
        if descriptors.isEmpty {
            finishHideAllOnMain()
            return
        }

        // Sync slot pool whenever screen count/ids/geometry change
        let currentSpace = DesktopScreenSpace(screens: descriptors)
        if currentSpace != cachedScreenSpace || screenSlots.count != descriptors.count {
            rebuildScreenSlotsOnMain()
        }

        // Distribute vector geometry to intersecting screens (tight 28pt halo padding),
        // while anchoring each Liquid Glass label pill ONLY on the single primary owning screen
        // so neighboring displays never show duplicate clamped labels.
        var itemsByScreenId: [String: [(item: DesktopCalloutItem, ownsLabelPill: Bool)]] = [:]
        for item in items {
            let centerPt = CGPoint(x: item.globalRectPt.midX, y: item.globalRectPt.midY)
            let ownerScreenId = cachedScreenSpace.screenContaining(globalQuartzPt: centerPt)?.id
                ?? cachedScreenSpace.primaryScreen?.id
            let intersecting = cachedScreenSpace.screensIntersecting(
                globalQuartzRect: item.globalRectPt,
                paddingPt: 28.0
            )
            var targets = intersecting
            if let ownerId = ownerScreenId,
               !targets.contains(where: { $0.id == ownerId }),
               let ownerDesc = cachedScreenSpace.screens.first(where: { $0.id == ownerId }) {
                targets.append(ownerDesc)
            }
            if targets.isEmpty, let primary = cachedScreenSpace.primaryScreen {
                targets = [primary]
            }
            for screen in targets {
                itemsByScreenId[screen.id, default: []].append((item, screen.id == ownerScreenId))
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for (screenId, slot) in screenSlots {
            let screenItems = itemsByScreenId[screenId] ?? []
            if screenItems.isEmpty {
                slot.clearAllEntries()
                slot.panel.orderOut(nil)
                slot.panel.alphaValue = 1.0
                continue
            }

            if forceRebuildEntries {
                slot.clearAllEntries()
            }

            let desiredIds = Set(screenItems.map { $0.item.id })
            for (existingId, entry) in slot.entries where !desiredIds.contains(existingId) {
                entry.anchorLayer.removeFromSuperlayer()
                entry.pillView?.removeFromSuperview()
                slot.entries.removeValue(forKey: existingId)
            }

            for pair in screenItems {
                let item = pair.item
                if let existing = slot.entries[item.id], existing.item == item {
                    let hasPill = existing.pillView != nil
                    let wantsPill = pair.ownsLabelPill && (item.label != nil || item.kind == .label)
                    if hasPill == wantsPill {
                        continue
                    }
                }
                if let old = slot.entries.removeValue(forKey: item.id) {
                    old.anchorLayer.removeFromSuperlayer()
                    old.pillView?.removeFromSuperview()
                }
                let built = buildEntryOnMain(item: item, ownsLabelPill: pair.ownsLabelPill, slot: slot, lightMode: isLight)
                slot.entries[item.id] = built
            }

            slot.panel.alphaValue = 1.0
            if !slot.panel.isVisible {
                slot.panel.orderFrontRegardless()
            }
        }

        CATransaction.commit()

        installClickMonitorsIfNeededOnMain()
        applyAnimationFrameOnMain(nowSec: now)
        ensureDisplayLinkRunningOnMain()
    }

    // MARK: - 120Hz CADisplayLink Animation Loop (Strictly 0Hz When Hidden)

    private func ensureDisplayLinkRunningOnMain() {
        if let link = displayLink {
            if link.isPaused {
                link.isPaused = false
            }
            return
        }
        // Attach to NSScreen (not a single panel's NSView) so ordering out one display's panel
        // NEVER freezes animations, expiry pruning, or dismissal on other displays!
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return
        }
        let proxy = WeakCalloutDisplayLinkProxy(owner: self)
        let link = screen.displayLink(target: proxy, selector: #selector(WeakCalloutDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    private func stopDisplayLinkOnMain() {
        displayLink?.invalidate()
        displayLink = nil
    }

    fileprivate func stepFrameOnMain(_ link: CADisplayLink) {
        let now = ProcessInfo.processInfo.systemUptime

        if isFadingOut {
            let progress = min(1.0, max(0.0, (now - fadeStartSec) / fadeDurationSec))
            let alpha = CGFloat(1.0 - DesktopClickPacing.cubicEaseInOut(progress))
            for slot in screenSlots.values where slot.panel.isVisible {
                slot.panel.alphaValue = alpha
            }
            if progress >= 1.0 {
                finishHideAllOnMain()
            }
            return
        }

        let (pruned, remainingEmpty): (Bool, Bool) = lock.withLock {
            let changed = calloutState.pruneExpired(at: now)
            return (changed, calloutState.isEmpty)
        }

        if remainingEmpty {
            isFadingOut = true
            fadeStartSec = now
            return
        }

        if pruned {
            syncScreensAndContentOnMain(forceRebuildEntries: false)
            return
        }

        applyAnimationFrameOnMain(nowSec: now)
    }

    private func applyAnimationFrameOnMain(nowSec: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for slot in screenSlots.values where slot.panel.isVisible {
            for entry in slot.entries.values {
                let age = max(0.0, nowSec - entry.item.createdAtSec)
                let (entranceScale, entranceAlpha) = DesktopCalloutCraft.entranceMetrics(ageSec: age)
                let (breathScale, glowOpacity) = DesktopCalloutCraft.breathingPulse(elapsedSec: age)

                entry.anchorLayer.transform = CATransform3DMakeScale(entranceScale, entranceScale, 1.0)
                entry.anchorLayer.opacity = Float(entranceAlpha)

                if let pulse = entry.pulseLayer {
                    pulse.transform = CATransform3DMakeScale(breathScale, breathScale, 1.0)
                }
                if let glow = entry.glowLayer {
                    glow.shadowOpacity = glowOpacity
                }
                if let pill = entry.pillView {
                    pill.alphaValue = entranceAlpha
                }
            }
        }

        CATransaction.commit()
    }

    private func finishHideAllOnMain() {
        isFadingOut = false
        stopDisplayLinkOnMain()
        removeClickMonitorsOnMain()
        for slot in screenSlots.values {
            slot.clearAllEntries()
            slot.panel.orderOut(nil)
            slot.panel.alphaValue = 1.0
        }
    }

    // MARK: - Passive Click-to-Dismiss Monitors (Installed ONLY While Callouts Are Visible)

    private func installClickMonitorsIfNeededOnMain() {
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                guard let self, self.hasActiveCallouts else { return }
                self.dismissAll(animated: true)
            }
        }
        if localClickMonitor == nil {
            localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                if let self, self.hasActiveCallouts {
                    self.dismissAll(animated: true)
                }
                return event
            }
        }
    }

    private func removeClickMonitorsOnMain() {
        if let mon = globalClickMonitor {
            NSEvent.removeMonitor(mon)
            globalClickMonitor = nil
        }
        if let mon = localClickMonitor {
            NSEvent.removeMonitor(mon)
            localClickMonitor = nil
        }
    }

    // MARK: - Vector Primitives + Liquid Glass Vibrancy Pills

    private func buildEntryOnMain(
        item: DesktopCalloutItem,
        ownsLabelPill: Bool,
        slot: ScreenCalloutSlot,
        lightMode: Bool
    ) -> ScreenCalloutSlot.RenderedCalloutEntry {
        let localRect = cachedScreenSpace.quartzRectToScreenLocalFlipped(item.globalRectPt, on: slot.descriptor)
        let bounds = CGRect(origin: .zero, size: slot.descriptor.appKitFrame.size)
        let scale = slot.descriptor.backingScaleFactor

        let anchorPt = CGPoint(x: localRect.midX, y: localRect.midY)
        let anchorLayer = CALayer()
        anchorLayer.bounds = bounds
        anchorLayer.position = anchorPt
        anchorLayer.anchorPoint = CGPoint(
            x: bounds.width > 0 ? anchorPt.x / bounds.width : 0.5,
            y: bounds.height > 0 ? anchorPt.y / bounds.height : 0.5
        )
        anchorLayer.contentsScale = scale
        slot.graphicsRootLayer.addSublayer(anchorLayer)

        let amberStroke = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: 0.94).cgColor
        let amberFill = NSColor(calibratedRed: 0.96, green: 0.67, blue: 0.24, alpha: lightMode ? 0.10 : 0.13).cgColor
        let haloStroke = (lightMode
            ? NSColor(calibratedWhite: 1.0, alpha: 0.72)
            : NSColor(calibratedWhite: 0.04, alpha: 0.68)).cgColor

        var pulseLayer: CALayer? = nil
        var glowLayer: CAShapeLayer? = nil
        var pillView: LiquidGlassCalloutPillView? = nil

        switch item.kind {
        case .ring:
            let ringRect = localRect.insetBy(dx: -4, dy: -4)
            let corner = min(14, max(8, min(ringRect.width, ringRect.height) * 0.24))
            let ringCenter = CGPoint(x: ringRect.midX, y: ringRect.midY)
            let centeredRect = CGRect(
                x: -ringRect.width * 0.5,
                y: -ringRect.height * 0.5,
                width: ringRect.width,
                height: ringRect.height
            )
            let path = CGPath(roundedRect: centeredRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

            let pulse = CALayer()
            pulse.position = ringCenter
            pulse.contentsScale = scale
            anchorLayer.addSublayer(pulse)
            pulseLayer = pulse

            let halo = CAShapeLayer()
            halo.path = path
            halo.fillColor = amberFill
            halo.strokeColor = haloStroke
            halo.lineWidth = 4.4
            halo.contentsScale = scale
            pulse.addSublayer(halo)

            let ring = CAShapeLayer()
            ring.path = path
            ring.fillColor = nil
            ring.strokeColor = amberStroke
            ring.lineWidth = 2.0
            ring.shadowColor = amberStroke
            ring.shadowRadius = 7.0
            ring.shadowOpacity = 0.34
            ring.shadowOffset = .zero
            ring.contentsScale = scale
            pulse.addSublayer(ring)
            glowLayer = ring

            if ownsLabelPill, let label = item.label {
                pillView = addLiquidGlassPill(
                    text: label,
                    anchorCenterX: ringRect.midX,
                    anchorTopY: ringRect.minY,
                    anchorBottomY: ringRect.maxY,
                    slot: slot,
                    lightMode: lightMode
                )
            }

        case .arrow:
            let tip = CGPoint(x: localRect.midX, y: localRect.midY)
            let tail = CGPoint(x: tip.x - 30, y: tip.y - 30)

            let pulse = CALayer()
            pulse.position = tip
            pulse.contentsScale = scale
            anchorLayer.addSublayer(pulse)
            pulseLayer = pulse

            let arrowPath = CGMutablePath()
            arrowPath.move(to: CGPoint(x: -30, y: -30))
            arrowPath.addLine(to: .zero)
            arrowPath.move(to: CGPoint(x: -11.5, y: -2.0))
            arrowPath.addLine(to: .zero)
            arrowPath.addLine(to: CGPoint(x: -2.0, y: -11.5))

            let halo = CAShapeLayer()
            halo.path = arrowPath
            halo.fillColor = nil
            halo.strokeColor = haloStroke
            halo.lineWidth = 5.0
            halo.lineCap = .round
            halo.lineJoin = .round
            halo.contentsScale = scale
            pulse.addSublayer(halo)

            let arrow = CAShapeLayer()
            arrow.path = arrowPath
            arrow.fillColor = nil
            arrow.strokeColor = amberStroke
            arrow.lineWidth = 2.4
            arrow.lineCap = .round
            arrow.lineJoin = .round
            arrow.shadowColor = amberStroke
            arrow.shadowRadius = 6.0
            arrow.shadowOpacity = 0.30
            arrow.shadowOffset = .zero
            arrow.contentsScale = scale
            pulse.addSublayer(arrow)
            glowLayer = arrow

            if ownsLabelPill, let label = item.label {
                pillView = addLiquidGlassPill(
                    text: label,
                    anchorCenterX: tail.x,
                    anchorTopY: tail.y - 4,
                    anchorBottomY: tip.y + 10,
                    slot: slot,
                    lightMode: lightMode
                )
            }

        case .label:
            if ownsLabelPill {
                let text = item.label ?? "Here"
                pillView = addLiquidGlassPill(
                    text: text,
                    anchorCenterX: localRect.midX,
                    anchorTopY: localRect.minY,
                    anchorBottomY: localRect.maxY,
                    slot: slot,
                    lightMode: lightMode
                )
            }

        case .ghostCursor:
            let center = CGPoint(x: localRect.midX, y: localRect.midY)
            let outerRadius: CGFloat = 13.5
            let pulse = CALayer()
            pulse.position = center
            pulse.contentsScale = scale
            anchorLayer.addSublayer(pulse)
            pulseLayer = pulse

            let outerRect = CGRect(
                x: -outerRadius,
                y: -outerRadius,
                width: outerRadius * 2,
                height: outerRadius * 2
            )
            let outerRing = CAShapeLayer()
            outerRing.path = CGPath(ellipseIn: outerRect, transform: nil)
            outerRing.fillColor = amberFill
            outerRing.strokeColor = amberStroke
            outerRing.lineWidth = 1.65
            outerRing.shadowColor = amberStroke
            outerRing.shadowRadius = 6.0
            outerRing.shadowOpacity = 0.36
            outerRing.shadowOffset = .zero
            outerRing.contentsScale = scale
            pulse.addSublayer(outerRing)
            glowLayer = outerRing

            let coreRadius: CGFloat = 4.0
            let coreRect = CGRect(
                x: -coreRadius,
                y: -coreRadius,
                width: coreRadius * 2,
                height: coreRadius * 2
            )
            let core = CAShapeLayer()
            core.path = CGPath(ellipseIn: coreRect, transform: nil)
            core.fillColor = NSColor(calibratedWhite: 0.98, alpha: 0.96).cgColor
            core.strokeColor = haloStroke
            core.lineWidth = 1.2
            core.contentsScale = scale
            anchorLayer.addSublayer(core)
            core.position = center

            if ownsLabelPill, let label = item.label {
                pillView = addLiquidGlassPill(
                    text: label,
                    anchorCenterX: center.x,
                    anchorTopY: center.y - outerRadius,
                    anchorBottomY: center.y + outerRadius,
                    slot: slot,
                    lightMode: lightMode
                )
            }
        }

        return ScreenCalloutSlot.RenderedCalloutEntry(
            item: item,
            anchorLayer: anchorLayer,
            pulseLayer: pulseLayer,
            glowLayer: glowLayer,
            pillView: pillView
        )
    }

    private func addLiquidGlassPill(
        text: String,
        anchorCenterX: CGFloat,
        anchorTopY: CGFloat,
        anchorBottomY: CGFloat,
        slot: ScreenCalloutSlot,
        lightMode: Bool
    ) -> LiquidGlassCalloutPillView {
        let font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        let measured = (text as NSString).size(withAttributes: [.font: font])
        let padX: CGFloat = 12.0
        let pillH: CGFloat = 28.0
        let pillW = min(320.0, max(48.0, ceil(measured.width) + padX * 2))

        let screenBounds = CGRect(origin: .zero, size: slot.descriptor.appKitFrame.size)
        let pillFrame = DesktopCalloutCraft.computeLabelPillFrame(
            pillSize: CGSize(width: pillW, height: pillH),
            anchorCenterX: anchorCenterX,
            anchorTopY: anchorTopY,
            anchorBottomY: anchorBottomY,
            screenBounds: screenBounds
        )
        let pill = LiquidGlassCalloutPillView(frame: pillFrame, text: text, lightMode: lightMode)
        slot.contentView.addSubview(pill)
        return pill
    }
}
