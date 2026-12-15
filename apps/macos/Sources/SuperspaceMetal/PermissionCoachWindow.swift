import Foundation
import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import IOKit.hid
import SuperspaceCore

/// Safe draggable `Superspace.app` icon tile providing a verified `.app` bundle URL as
/// `NSPasteboard.PasteboardType.fileURL` so users can drag Superspace directly into macOS System Settings
/// Privacy & Security lists — never dragging `.build/debug` when launched via `swift run`.
private final class DraggableAppIconView: NSView, NSDraggingSource {
    private let iconImageView = NSImageView()
    private var mouseDownPoint: NSPoint?
    private(set) var dragResolution: DesktopAppBundleResolution

    init(frame frameRect: NSRect, resolution: DesktopAppBundleResolution) {
        self.dragResolution = resolution
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0

        iconImageView.imageScaling = .scaleProportionallyUpOrDown
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconImageView)

        NSLayoutConstraint.activate([
            iconImageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 38),
            iconImageView.heightAnchor.constraint(equalToConstant: 38)
        ])

        updateResolution(resolution)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateResolution(_ resolution: DesktopAppBundleResolution) {
        self.dragResolution = resolution
        if let appURL = resolution.bundleURL {
            iconImageView.image = NSWorkspace.shared.icon(forFile: appURL.path)
            iconImageView.alphaValue = 1.0
        } else {
            iconImageView.image = NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName)
            iconImageView.alphaValue = 0.45
        }
    }

    func applyTheme(lightMode: Bool) {
        layer?.backgroundColor = (lightMode
            ? NSColor(calibratedWhite: 0.08, alpha: 0.055)
            : NSColor(calibratedWhite: 1.0, alpha: 0.075)).cgColor
    }

    override func mouseDown(with event: NSEvent) {
        guard dragResolution.isDraggable else {
            mouseDownPoint = nil
            return
        }
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let appURL = dragResolution.bundleURL, let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        let dist = hypot(current.x - start.x, current.y - start.y)
        guard dist >= 3.0 else { return }
        mouseDownPoint = nil

        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(appURL.absoluteString, forType: .fileURL)

        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        let iconImg = iconImageView.image ?? NSWorkspace.shared.icon(forFile: appURL.path)
        let dragRect = NSRect(x: bounds.midX - 24, y: bounds.midY - 24, width: 48, height: 48)
        draggingItem.setDraggingFrame(dragRect, contents: iconImg)

        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : .generic
    }
}

/// Calm, floating Liquid Glass macOS Guided TCC Permission Coach window matching Dark Obsidian / Light Opal craft.
///
/// Features:
/// - True `NSVisualEffectView` Liquid Glass backdrop (`.hudWindow`, `.behindWindow`) with gossamer specular inner rim.
/// - Automatic System Settings sidecar docking beside `com.apple.systempreferences` (right side preferred,
///   left fallback, clamped cleanly inside that screen's `visibleFrame`, centered fallback when closed).
/// - Live-polls Screen Recording, Accessibility, Microphone, Input Monitoring, and Automation (AppleEvents)
///   ONLY while open (strictly 0Hz when closed).
/// - Safe `.app` bundle resolution for the draggable `Superspace.app` icon tile (never drags `.build/debug`).
/// - Clean PID-wait post-TCC relaunch trampoline (`--after-tcc-restart`).
final class PermissionCoachWindow: NSObject, NSWindowDelegate {
    private static let panelSize = CGSize(width: 520, height: 584)
    private static let automationButtonTag = 1_000

    private var panel: NSPanel?
    private var pollTimer: Timer?
    private var lightMode: Bool = false
    private var lastSnapshot: PermissionCoachStatusSnapshot?
    private var lastAutomationStatus: DesktopAutomationPermissionStatus = .promptOnUse

    // Sidecar docking state (off-main 60Hz CGWindowList + live AXObserver when Accessibility is granted)
    private let sidecarQueue = DispatchQueue(label: "dev.superspace.coach.sidecar", qos: .userInteractive)
    private var sidecarTrackTimer: DispatchSourceTimer?
    private var sidecarTrackFast: Bool = false
    private var sidecarPollInFlight: Bool = false
    private var isProgrammaticReposition: Bool = false
    private var userManuallyPositioned: Bool = false
    private var wasDockedToSettings: Bool = false
    private var lastDockedFrame: CGRect?
    private var lastSettingsQuartzFrame: CGRect?
    private var screenObserver: NSObjectProtocol?
    private var settingsAXObserver: AXObserver?
    private var settingsAXObservedPid: pid_t = 0
    private var registeredWindowNumber: Int = 0

    /// Fired on main queue whenever live TCC permissions change while the coach is open.
    var onPermissionsChanged: ((PermissionCoachStatusSnapshot) -> Void)?
    /// Fired on main queue when the panel shows (`true`) or closes (`false`) with its `windowNumber`,
    /// allowing `SpaceSurfaceController` to attach it into Superspace's active SkyLight `SLSSpace`.
    var onPanelVisibilityChanged: ((Int, Bool) -> Void)?
    /// Fired on main queue right before launching System Settings so OS Space can collapse cleanly to Ambient Sky.
    var onWillOpenSystemSettings: (() -> Void)?

    // UI references updated on live poll & theme change
    private var glassEffectView: NSVisualEffectView?
    private var glassTintView: NSView?
    private var specularRimView: NSView?
    private var titleLabel: NSTextField?
    private var summaryLabel: NSTextField?
    private var dragWellView: NSView?
    private var dragIconView: DraggableAppIconView?
    private var dragTitleLabel: NSTextField?
    private var dragHintLabel: NSTextField?
    private var relaunchButton: NSButton?
    private var closeButton: NSButton?
    private var rowViews: [TCCPermissionKind: RowWidgets] = [:]
    private var automationRow: RowWidgets?

    private struct RowWidgets {
        let card: NSView
        let dot: NSView
        let titleLabel: NSTextField
        let statusLabel: NSTextField
        let whyLabel: NSTextField
        let openButton: NSButton
        let settingsURLString: String
    }

    deinit {
        close()
    }

    func show(lightMode: Bool) {
        self.lightMode = lightMode
        self.userManuallyPositioned = false
        self.wasDockedToSettings = false
        self.lastDockedFrame = nil
        self.lastSettingsQuartzFrame = nil
        if panel == nil {
            buildPanel()
        }
        applyTheme()
        refreshDragBundleTarget()
        refreshNow()

        // Position centered initially, then immediately dock beside System Settings if open
        if let panel {
            panel.level = Self.elevatedPanelLevel
            let initialPlacement = DesktopSettingsSidecarLayout.computeSettingsSidecarFrame(
                coachSize: Self.panelSize,
                settingsWindowQuartzFrame: nil,
                screens: Self.currentScreenDescriptors()
            )
            applyPanelFrame(initialPlacement.appKitFrame, animated: false)
            panel.orderFrontRegardless()
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            let winNum = panel.windowNumber
            if winNum > 0 {
                registeredWindowNumber = winNum
                onPanelVisibilityChanged?(winNum, true)
            }
        }

        pollSidecarDockingAsync(animated: false)
        startPolling()
        startSidecarTracking()
    }

    func setLightMode(_ light: Bool) {
        guard lightMode != light else { return }
        lightMode = light
        applyTheme()
        refreshNow()
    }

    func close() {
        stopPolling()
        stopSidecarTracking()
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        if registeredWindowNumber > 0 {
            let winNum = registeredWindowNumber
            registeredWindowNumber = 0
            onPanelVisibilityChanged?(winNum, false)
        }
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        glassEffectView = nil
        glassTintView = nil
        specularRimView = nil
        rowViews.removeAll()
        automationRow = nil
        lastDockedFrame = nil
        lastSettingsQuartzFrame = nil
        wasDockedToSettings = false
        userManuallyPositioned = false
    }

    // MARK: - Live Independent TCC Polling (0Hz When Closed)

    static func liveSnapshot() -> PermissionCoachStatusSnapshot {
        PermissionCoachStatusSnapshot(
            screenRecording: CGPreflightScreenCaptureAccess(),
            accessibility: AXIsProcessTrusted(),
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            inputMonitoring: IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        )
    }

    /// Non-intrusive AppleEvents Automation permission probe (`askUserIfNeeded: false`) across core
    /// scriptable macOS targets so polling never triggers unsolicited consent alerts.
    static func probeAutomationStatus() -> DesktopAutomationPermissionStatus {
        let targetBundleIds = ["com.apple.systemevents", "com.apple.finder"]
        var sawDenied = false
        for targetBundleId in targetBundleIds {
            var addressDesc = AEAddressDesc()
            let createStatus: OSErr = Data(targetBundleId.utf8).withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return OSErr(paramErr) }
                return AECreateDesc(DescType(typeApplicationBundleID), base, rawBuf.count, &addressDesc)
            }
            guard createStatus == noErr else { continue }
            defer { AEDisposeDesc(&addressDesc) }
            let status = AEDeterminePermissionToAutomateTarget(
                &addressDesc,
                AEEventClass(typeWildCard),
                AEEventID(typeWildCard),
                false
            )
            let mapped = DesktopAutomationPermissionStatus.fromAEStatus(status)
            if mapped == .granted {
                return .granted
            }
            if mapped == .denied {
                sawDenied = true
            }
        }
        return sawDenied ? .denied : .promptOnUse
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshNow()
            self.syncSettingsAXObserverIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func windowWillClose(_ notification: Notification) {
        stopPolling()
        stopSidecarTracking()
        if registeredWindowNumber > 0 {
            let winNum = registeredWindowNumber
            registeredWindowNumber = 0
            onPanelVisibilityChanged?(winNum, false)
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticReposition, let panel else { return }
        if let docked = lastDockedFrame {
            let movedDist = hypot(panel.frame.origin.x - docked.origin.x, panel.frame.origin.y - docked.origin.y)
            if movedDist > 6.0 {
                userManuallyPositioned = true
            }
        }
    }

    private func refreshNow() {
        let snapshot = Self.liveSnapshot()
        let report = PermissionCoachModel.diagnose(snapshot)
        summaryLabel?.stringValue = report.summary

        let grantedColor = NSColor(calibratedRed: 0.28, green: 0.78, blue: 0.52, alpha: 0.96)
        let pendingDotColor = lightMode
            ? NSColor(calibratedWhite: 0.42, alpha: 0.58)
            : NSColor(calibratedWhite: 0.66, alpha: 0.52)
        let mutedTextColor = lightMode
            ? NSColor(calibratedWhite: 0.34, alpha: 0.90)
            : NSColor(calibratedWhite: 0.74, alpha: 0.82)

        for item in report.items {
            guard let widgets = rowViews[item.kind] else { continue }
            widgets.dot.layer?.backgroundColor = (item.granted ? grantedColor : pendingDotColor).cgColor
            widgets.statusLabel.stringValue = item.granted ? "Granted" : "Not granted"
            widgets.statusLabel.textColor = item.granted ? grantedColor : mutedTextColor
        }

        // Probe Automation status off-main so AppleEvents IPC never blocks the UI thread
        sidecarQueue.async { [weak self] in
            let autoStatus = Self.probeAutomationStatus()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lastAutomationStatus = autoStatus
                self.updateAutomationRowAppearance()
            }
        }

        if snapshot != lastSnapshot {
            lastSnapshot = snapshot
            onPermissionsChanged?(snapshot)
        }
    }

    private func updateAutomationRowAppearance() {
        guard let widgets = automationRow else { return }
        let grantedColor = NSColor(calibratedRed: 0.28, green: 0.78, blue: 0.52, alpha: 0.96)
        let pendingDotColor = lightMode
            ? NSColor(calibratedWhite: 0.42, alpha: 0.58)
            : NSColor(calibratedWhite: 0.66, alpha: 0.52)
        let mutedTextColor = lightMode
            ? NSColor(calibratedWhite: 0.34, alpha: 0.90)
            : NSColor(calibratedWhite: 0.74, alpha: 0.82)

        widgets.dot.layer?.backgroundColor = (lastAutomationStatus.isGranted ? grantedColor : pendingDotColor).cgColor
        widgets.statusLabel.stringValue = lastAutomationStatus.displayLabel
        widgets.statusLabel.textColor = lastAutomationStatus.isGranted ? grantedColor : mutedTextColor
    }

    private static func resolveVerifiedDragTarget() -> DesktopAppBundleResolution {
        DesktopAppBundleResolver.resolveDragTarget(
            mainBundleURL: Bundle.main.bundleURL,
            userHomeDirectoryPath: NSHomeDirectory(),
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            bundleIdentifierForPath: { path in Bundle(path: path)?.bundleIdentifier }
        )
    }

    private func refreshDragBundleTarget() {
        let resolution = Self.resolveVerifiedDragTarget()
        dragIconView?.updateResolution(resolution)
        if resolution.isDraggable {
            dragTitleLabel?.stringValue = "Drag Superspace.app into System Settings"
            dragHintLabel?.stringValue = "If Superspace isn’t listed in Privacy & Security, drag the icon on the left directly into the list."
        } else {
            dragTitleLabel?.stringValue = "Superspace.app not installed"
            dragHintLabel?.stringValue = DesktopAppBundleResolver.unavailableHint
        }
    }

    // MARK: - Automatic System Settings Sidecar Docking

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

    private static func detectSystemSettingsQuartzFrame() -> CGRect? {
        let settingsApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
        let settingsPids = Set(settingsApps.map(\.processIdentifier))
        guard !settingsPids.isEmpty else { return nil }

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for entry in list {
            guard let ownerPid = entry[kCGWindowOwnerPID as String] as? Int32,
                  settingsPids.contains(ownerPid) else {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width >= 300, rect.height >= 200 else {
                continue
            }
            return rect
        }
        return nil
    }

    private static var elevatedPanelLevel: NSWindow.Level {
        // Strictly above Superspace's summoned OS Space (`mainMenuWindow + 1`), keeping the coach
        // visible both above OS Space and sidecar-docked beside System Settings when OS Space collapses.
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
    }

    private func startSidecarTracking() {
        stopSidecarTracking()
        syncSettingsAXObserverIfNeeded()
        scheduleSidecarTrackTimer(fast: !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").isEmpty)
    }

    private func stopSidecarTracking() {
        sidecarTrackTimer?.cancel()
        sidecarTrackTimer = nil
        sidecarTrackFast = false
        detachSettingsAXObserver()
    }

    private func scheduleSidecarTrackTimer(fast: Bool) {
        if sidecarTrackTimer != nil && sidecarTrackFast == fast { return }
        sidecarTrackTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: sidecarQueue)
        // 60Hz (~16ms) magnetic tracking while System Settings is open; slow 500ms idle check when closed; 0Hz when panel is closed.
        let intervalMs = fast ? 16 : 500
        let leewayMs = fast ? 4 : 100
        timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs), leeway: .milliseconds(leewayMs))
        timer.setEventHandler { [weak self] in
            self?.tickSidecarOnBackgroundQueue()
        }
        sidecarTrackTimer = timer
        sidecarTrackFast = fast
        timer.resume()
    }

    private func tickSidecarOnBackgroundQueue() {
        let settingsRect = Self.detectSystemSettingsQuartzFrame()
        let isSettingsRunning = (settingsRect != nil)
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            if self.sidecarTrackFast != isSettingsRunning {
                self.scheduleSidecarTrackTimer(fast: isSettingsRunning)
                self.syncSettingsAXObserverIfNeeded()
            }
            guard !self.userManuallyPositioned else { return }
            self.applyDetectedSettingsFrameOnMain(settingsRect)
        }
    }

    private func syncSettingsAXObserverIfNeeded() {
        guard AXIsProcessTrusted() else {
            detachSettingsAXObserver()
            return
        }
        guard let settingsApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first else {
            detachSettingsAXObserver()
            return
        }
        let pid = settingsApp.processIdentifier
        if settingsAXObserver != nil && settingsAXObservedPid == pid {
            return
        }
        detachSettingsAXObserver()
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let coach = Unmanaged<PermissionCoachWindow>.fromOpaque(refcon).takeUnretainedValue()
            coach.handleSystemSettingsAXNotification()
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let obs = observer else { return }
        let appEl = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications: [String] = [
            kAXMovedNotification,
            kAXResizedNotification,
            kAXWindowMovedNotification,
            kAXWindowResizedNotification,
            kAXFocusedWindowChangedNotification,
            kAXUIElementDestroyedNotification
        ]
        for notif in notifications {
            _ = AXObserverAddNotification(obs, appEl, notif as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        settingsAXObserver = obs
        settingsAXObservedPid = pid
    }

    private func detachSettingsAXObserver() {
        if let obs = settingsAXObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        }
        settingsAXObserver = nil
        settingsAXObservedPid = 0
    }

    private func handleSystemSettingsAXNotification() {
        guard !userManuallyPositioned, let panel, panel.isVisible else { return }
        let settingsRect = Self.detectSystemSettingsQuartzFrame()
        applyDetectedSettingsFrameOnMain(settingsRect)
    }

    private func applyDetectedSettingsFrameOnMain(_ settingsRect: CGRect?) {
        guard !userManuallyPositioned, let panel, panel.isVisible else { return }
        if let prev = lastSettingsQuartzFrame, let cur = settingsRect,
           abs(prev.origin.x - cur.origin.x) < 0.5,
           abs(prev.origin.y - cur.origin.y) < 0.5,
           abs(prev.size.width - cur.size.width) < 0.5,
           abs(prev.size.height - cur.size.height) < 0.5 {
            return
        }
        lastSettingsQuartzFrame = settingsRect
        let screens = Self.currentScreenDescriptors()
        let placement = DesktopSettingsSidecarLayout.computeSettingsSidecarFrame(
            coachSize: Self.panelSize,
            settingsWindowQuartzFrame: settingsRect,
            screens: screens
        )
        let liveFrame = panel.frame
        let shouldAnimate = (!wasDockedToSettings && settingsRect != nil)
        wasDockedToSettings = (settingsRect != nil)
        if abs(liveFrame.origin.x - placement.appKitFrame.origin.x) < 0.5 &&
           abs(liveFrame.origin.y - placement.appKitFrame.origin.y) < 0.5 {
            self.lastDockedFrame = placement.appKitFrame
            return
        }
        applyPanelFrame(placement.appKitFrame, animated: shouldAnimate)
    }

    private func pollSidecarDockingAsync(animated: Bool) {
        guard panel != nil, !userManuallyPositioned, !sidecarPollInFlight else { return }
        sidecarPollInFlight = true
        let screens = Self.currentScreenDescriptors()

        sidecarQueue.async { [weak self] in
            let settingsRect = Self.detectSystemSettingsQuartzFrame()
            let placement = DesktopSettingsSidecarLayout.computeSettingsSidecarFrame(
                coachSize: Self.panelSize,
                settingsWindowQuartzFrame: settingsRect,
                screens: screens
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.sidecarPollInFlight = false
                guard !self.userManuallyPositioned, let panel = self.panel, panel.isVisible else { return }
                self.lastSettingsQuartzFrame = settingsRect
                let liveFrame = panel.frame
                let snapAnimated = animated && (!self.wasDockedToSettings && settingsRect != nil)
                self.wasDockedToSettings = (settingsRect != nil)
                if abs(liveFrame.origin.x - placement.appKitFrame.origin.x) < 0.5 &&
                   abs(liveFrame.origin.y - placement.appKitFrame.origin.y) < 0.5 {
                    self.lastDockedFrame = placement.appKitFrame
                    return
                }
                self.applyPanelFrame(placement.appKitFrame, animated: snapAnimated)
            }
        }
    }

    private func applyPanelFrame(_ frame: CGRect, animated: Bool) {
        guard let panel else { return }
        lastDockedFrame = frame
        isProgrammaticReposition = true
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak self] in
                self?.isProgrammaticReposition = false
            })
        } else {
            panel.setFrame(frame, display: true)
            isProgrammaticReposition = false
        }
    }

    // MARK: - Panel Construction (Liquid Glass Dark Obsidian / Light Opal Craft)

    private func buildPanel() {
        let width = Self.panelSize.width
        let height = Self.panelSize.height
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.title = "Desktop permissions"
        p.titlebarAppearsTransparent = true
        p.titleVisibility = .hidden
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.level = Self.elevatedPanelLevel
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        p.delegate = self

        // True Liquid Glass vibrancy backdrop (`.hudWindow`, `.behindWindow`)
        let glass = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 16
        glass.layer?.masksToBounds = true
        p.contentView = glass
        self.glassEffectView = glass

        // Subtle optical glass tint layer (gives calm depth without opaque flat fill)
        let tint = NSView(frame: glass.bounds)
        tint.wantsLayer = true
        glass.addSubview(tint)
        self.glassTintView = tint

        // Gossamer neutral specular inner rim (never colored)
        let rim = NSView(frame: glass.bounds.insetBy(dx: 0.5, dy: 0.5))
        rim.wantsLayer = true
        rim.layer?.cornerRadius = 15.5
        rim.layer?.borderWidth = 0.75
        rim.layer?.backgroundColor = NSColor.clear.cgColor
        glass.addSubview(rim)
        self.specularRimView = rim

        let padX: CGFloat = 22
        let contentW = width - padX * 2

        let title = makeLabel(
            text: "Desktop permissions",
            font: NSFont.systemFont(ofSize: 16, weight: .semibold),
            frame: NSRect(x: padX, y: height - 54, width: contentW - 40, height: 22)
        )
        glass.addSubview(title)
        self.titleLabel = title

        let summary = makeLabel(
            text: "Checking macOS permissions…",
            font: NSFont.systemFont(ofSize: 12.1, weight: .regular),
            frame: NSRect(x: padX, y: height - 78, width: contentW, height: 18)
        )
        summary.lineBreakMode = .byTruncatingTail
        glass.addSubview(summary)
        self.summaryLabel = summary

        // 4 Core TCC Permission Rows + 5th Automation (AppleEvents) Row
        let initialReport = PermissionCoachModel.diagnose(Self.liveSnapshot())
        var cursorY: CGFloat = height - 92
        let rowH: CGFloat = 64
        let rowGap: CGFloat = 8

        for (index, item) in initialReport.items.enumerated() {
            cursorY -= rowH
            let widgets = buildPermissionRow(
                in: glass,
                frame: NSRect(x: padX, y: cursorY, width: contentW, height: rowH),
                title: item.title,
                statusText: item.granted ? "Granted" : "Not granted",
                why: item.why,
                buttonTag: index,
                settingsURLString: item.settingsURLString
            )
            rowViews[item.kind] = widgets
            cursorY -= rowGap
        }

        // 5th Row: Automation (AppleEvents)
        cursorY -= rowH
        automationRow = buildPermissionRow(
            in: glass,
            frame: NSRect(x: padX, y: cursorY, width: contentW, height: rowH),
            title: DesktopAutomationPermissionStatus.title,
            statusText: lastAutomationStatus.displayLabel,
            why: DesktopAutomationPermissionStatus.why,
            buttonTag: Self.automationButtonTag,
            settingsURLString: DesktopAutomationPermissionStatus.settingsURLString
        )
        cursorY -= rowGap

        // Draggable Superspace.app Icon Tile (Safe `.app` bundle resolution)
        let dragH: CGFloat = 68
        let dragY = cursorY - dragH - 4
        let dragWell = NSView(frame: NSRect(x: padX, y: dragY, width: contentW, height: dragH))
        dragWell.wantsLayer = true
        dragWell.layer?.cornerRadius = 11
        dragWell.layer?.borderWidth = 0
        glass.addSubview(dragWell)
        self.dragWellView = dragWell

        let resolution = Self.resolveVerifiedDragTarget()
        let iconTile = DraggableAppIconView(frame: NSRect(x: 12, y: 9, width: 50, height: 50), resolution: resolution)
        dragWell.addSubview(iconTile)
        self.dragIconView = iconTile

        let dragTitle = makeLabel(
            text: resolution.isDraggable ? "Drag Superspace.app into System Settings" : "Superspace.app not installed",
            font: NSFont.systemFont(ofSize: 12.4, weight: .medium),
            frame: NSRect(x: 74, y: 37, width: contentW - 88, height: 18)
        )
        dragWell.addSubview(dragTitle)
        self.dragTitleLabel = dragTitle

        let dragHint = makeLabel(
            text: resolution.isDraggable
                ? "If Superspace isn’t listed in Privacy & Security, drag the icon on the left directly into the list."
                : DesktopAppBundleResolver.unavailableHint,
            font: NSFont.systemFont(ofSize: 11.1, weight: .regular),
            frame: NSRect(x: 74, y: 8, width: contentW - 88, height: 28)
        )
        dragHint.maximumNumberOfLines = 2
        dragHint.lineBreakMode = .byWordWrapping
        dragWell.addSubview(dragHint)
        self.dragHintLabel = dragHint

        // Footer buttons: Inverted monochrome Primary CTA (`Relaunch Superspace`) + borderless quiet `Done`
        let footerY: CGFloat = 18
        let relaunchBtn = NSButton(frame: NSRect(x: padX, y: footerY, width: 158, height: 30))
        relaunchBtn.title = "Relaunch Superspace"
        relaunchBtn.bezelStyle = .rounded
        relaunchBtn.isBordered = false
        relaunchBtn.wantsLayer = true
        relaunchBtn.layer?.cornerRadius = 8
        relaunchBtn.layer?.borderWidth = 0
        relaunchBtn.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        relaunchBtn.target = self
        relaunchBtn.action = #selector(relaunchClicked(_:))
        glass.addSubview(relaunchBtn)
        self.relaunchButton = relaunchBtn

        let doneBtn = NSButton(frame: NSRect(x: width - padX - 74, y: footerY, width: 74, height: 30))
        doneBtn.title = "Done"
        doneBtn.bezelStyle = .rounded
        doneBtn.isBordered = false
        doneBtn.wantsLayer = true
        doneBtn.layer?.cornerRadius = 8
        doneBtn.layer?.borderWidth = 0
        doneBtn.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        doneBtn.target = self
        doneBtn.action = #selector(doneClicked(_:))
        glass.addSubview(doneBtn)
        self.closeButton = doneBtn

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.pollSidecarDockingAsync(animated: true)
        }

        self.panel = p
    }

    private func buildPermissionRow(
        in container: NSView,
        frame: NSRect,
        title: String,
        statusText: String,
        why: String,
        buttonTag: Int,
        settingsURLString: String
    ) -> RowWidgets {
        let rowH = frame.height
        let contentW = frame.width

        let card = NSView(frame: frame)
        card.wantsLayer = true
        card.layer?.cornerRadius = 11
        card.layer?.borderWidth = 0
        container.addSubview(card)

        let dot = NSView(frame: NSRect(x: 14, y: rowH - 21, width: 7, height: 7))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        card.addSubview(dot)

        let rowTitle = makeLabel(
            text: title,
            font: NSFont.systemFont(ofSize: 12.8, weight: .medium),
            frame: NSRect(x: 28, y: rowH - 26, width: 162, height: 18)
        )
        card.addSubview(rowTitle)

        let status = makeLabel(
            text: statusText,
            font: NSFont.systemFont(ofSize: 11.2, weight: .medium),
            frame: NSRect(x: 194, y: rowH - 25, width: 120, height: 16)
        )
        card.addSubview(status)

        let whyLabel = makeLabel(
            text: why,
            font: NSFont.systemFont(ofSize: 11.2, weight: .regular),
            frame: NSRect(x: 28, y: 7, width: contentW - 154, height: 30)
        )
        whyLabel.maximumNumberOfLines = 2
        whyLabel.lineBreakMode = .byWordWrapping
        card.addSubview(whyLabel)

        let openBtn = NSButton(frame: NSRect(x: contentW - 116, y: (rowH - 28) * 0.5, width: 102, height: 28))
        openBtn.title = "Open Settings"
        openBtn.bezelStyle = .rounded
        openBtn.isBordered = false
        openBtn.wantsLayer = true
        openBtn.layer?.cornerRadius = 8
        openBtn.layer?.borderWidth = 0
        openBtn.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        openBtn.tag = buttonTag
        openBtn.target = self
        openBtn.action = #selector(openSettingsClicked(_:))
        card.addSubview(openBtn)

        return RowWidgets(
            card: card,
            dot: dot,
            titleLabel: rowTitle,
            statusLabel: status,
            whyLabel: whyLabel,
            openButton: openBtn,
            settingsURLString: settingsURLString
        )
    }

    private func applyTheme() {
        guard let panel else { return }
        let appearance = NSAppearance(named: lightMode ? .aqua : .darkAqua)
        panel.appearance = appearance
        glassEffectView?.appearance = appearance
        glassEffectView?.material = .hudWindow

        // Calm optical glass wash (never harsh flat opaque fill)
        let tintBg = lightMode
            ? NSColor(calibratedWhite: 0.99, alpha: 0.36)
            : NSColor(calibratedWhite: 0.06, alpha: 0.32)
        let rimColor = lightMode
            ? NSColor(calibratedWhite: 0.08, alpha: 0.12)
            : NSColor(calibratedWhite: 1.0, alpha: 0.16)
        let cardBg = lightMode
            ? NSColor(calibratedWhite: 0.07, alpha: 0.048)
            : NSColor(calibratedWhite: 1.0, alpha: 0.062)
        let btnBg = lightMode
            ? NSColor(calibratedWhite: 0.07, alpha: 0.075)
            : NSColor(calibratedWhite: 1.0, alpha: 0.095)
        let primaryBg = lightMode
            ? NSColor(calibratedWhite: 0.09, alpha: 0.96)
            : NSColor(calibratedWhite: 0.96, alpha: 0.96)
        let primaryFg = lightMode
            ? NSColor(calibratedWhite: 0.98, alpha: 0.98)
            : NSColor(calibratedWhite: 0.06, alpha: 0.98)
        let textPrimary = lightMode
            ? NSColor(calibratedWhite: 0.08, alpha: 0.96)
            : NSColor(calibratedWhite: 0.96, alpha: 0.96)
        let textMuted = lightMode
            ? NSColor(calibratedWhite: 0.30, alpha: 0.88)
            : NSColor(calibratedWhite: 0.72, alpha: 0.82)

        glassTintView?.layer?.backgroundColor = tintBg.cgColor
        specularRimView?.layer?.borderColor = rimColor.cgColor
        titleLabel?.textColor = textPrimary
        summaryLabel?.textColor = textMuted
        dragWellView?.layer?.backgroundColor = cardBg.cgColor
        dragIconView?.applyTheme(lightMode: lightMode)
        dragTitleLabel?.textColor = textPrimary
        dragHintLabel?.textColor = textMuted

        var allRows = Array(rowViews.values)
        if let autoRow = automationRow {
            allRows.append(autoRow)
        }
        for widgets in allRows {
            widgets.card.layer?.backgroundColor = cardBg.cgColor
            widgets.titleLabel.textColor = textPrimary
            widgets.whyLabel.textColor = textMuted
            widgets.openButton.layer?.backgroundColor = btnBg.cgColor
            widgets.openButton.contentTintColor = textPrimary
            widgets.openButton.attributedTitle = NSAttributedString(
                string: "Open Settings",
                attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: textPrimary]
            )
        }

        relaunchButton?.layer?.backgroundColor = primaryBg.cgColor
        relaunchButton?.attributedTitle = NSAttributedString(
            string: "Relaunch Superspace",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: primaryFg]
        )

        closeButton?.layer?.backgroundColor = btnBg.cgColor
        closeButton?.attributedTitle = NSAttributedString(
            string: "Done",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: textPrimary]
        )

        updateAutomationRowAppearance()
    }

    private func makeLabel(text: String, font: NSFont, frame: NSRect) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.frame = frame
        field.isEditable = false
        field.isSelectable = false
        field.drawsBackground = false
        field.isBezeled = false
        return field
    }

    // MARK: - Actions & PID-Wait Post-TCC Relaunch Trampoline

    @objc private func openSettingsClicked(_ sender: NSButton) {
        let urlStr: String
        if sender.tag == Self.automationButtonTag {
            urlStr = DesktopAutomationPermissionStatus.settingsURLString
        } else {
            let kinds = TCCPermissionKind.allCases
            guard sender.tag >= 0 && sender.tag < kinds.count else { return }
            let kind = kinds[sender.tag]
            // Trigger native macOS TCC registration so Superspace.app appears directly in System Settings
            // (zero manual dragging required — the user just flips the toggle!).
            Self.registerAppInTCCIfNeeded(for: kind)
            urlStr = PermissionCoachModel.settingsURLString(for: kind)
        }
        onWillOpenSystemSettings?()
        if let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
            // Re-arm magnetic sidecar docking at 60Hz so opening System Settings snaps the coach right beside it
            userManuallyPositioned = false
            wasDockedToSettings = false
            scheduleSidecarTrackTimer(fast: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.pollSidecarDockingAsync(animated: true)
                self?.syncSettingsAXObserverIfNeeded()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.90) { [weak self] in
                self?.pollSidecarDockingAsync(animated: false)
                self?.syncSettingsAXObserverIfNeeded()
            }
        }
    }

    /// Calls Apple's public per-service TCC registration API when not yet granted so macOS inserts
    /// `Superspace.app` directly into the corresponding System Settings Privacy & Security list.
    private static func registerAppInTCCIfNeeded(for kind: TCCPermissionKind) {
        switch kind {
        case .screenRecording:
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
            }
        case .accessibility:
            if !AXIsProcessTrusted() {
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            }
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            }
        case .inputMonitoring:
            if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
                // `IOHIDRequestAccess` registers the app bundle in System Settings -> Privacy & Security -> Input Monitoring.
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
                }
            }
        }
    }

    @objc private func doneClicked(_ sender: Any?) {
        close()
    }

    @objc private func relaunchClicked(_ sender: Any?) {
        Self.relaunchAfterTCCChange()
    }

    /// Spawns a shell-injection-safe detached PID-wait trampoline that waits for the current
    /// Superspace process to exit cleanly, then relaunches the app with `--after-tcc-restart`.
    static func relaunchAfterTCCChange() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let relaunchArgs = PermissionCoachModel.relaunchArguments(from: CommandLine.arguments)
        let bundleURL = Bundle.main.bundleURL
        let isAppBundle = bundleURL.pathExtension.lowercased() == "app"

        let script: String
        var procArgs: [String]
        if isAppBundle {
            script = """
                pid="$1"
                app_path="$2"
                shift 2
                i=0
                while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
                    sleep 0.1
                    i=$((i + 1))
                done
                open -n "$app_path" --args "$@"
                """
            procArgs = ["-c", script, "superspace-relaunch", "\(currentPID)", bundleURL.path] + relaunchArgs
        } else {
            let execPath = Bundle.main.executableURL?.path ?? CommandLine.arguments.first ?? ""
            guard !execPath.isEmpty else { return }
            script = """
                pid="$1"
                exec_path="$2"
                shift 2
                i=0
                while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
                    sleep 0.1
                    i=$((i + 1))
                done
                "$exec_path" "$@" >/dev/null 2>&1 &
                """
            procArgs = ["-c", script, "superspace-relaunch", "\(currentPID)", execPath] + relaunchArgs
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = procArgs
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()

        NSApp.terminate(nil)
    }
}
