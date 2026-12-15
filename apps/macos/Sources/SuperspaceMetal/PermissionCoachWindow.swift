import Foundation
import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import IOKit.hid
import SuperspaceCore

/// Draggable `Superspace.app` icon tile providing `Bundle.main.bundleURL` as `NSPasteboard.PasteboardType.fileURL`
/// so users can drag Superspace directly into macOS System Settings Privacy & Security lists.
private final class DraggableAppIconView: NSView, NSDraggingSource {
    private let iconImageView = NSImageView()
    private var mouseDownPoint: NSPoint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0

        iconImageView.imageScaling = .scaleProportionallyUpOrDown
        iconImageView.image = NSWorkspace.shared.icon(forFile: Bundle.main.bundleURL.path)
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconImageView)

        NSLayoutConstraint.activate([
            iconImageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 40),
            iconImageView.heightAnchor.constraint(equalToConstant: 40)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(lightMode: Bool) {
        layer?.backgroundColor = (lightMode
            ? NSColor(calibratedWhite: 0.08, alpha: 0.055)
            : NSColor(calibratedWhite: 1.0, alpha: 0.065)).cgColor
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        let dist = hypot(current.x - start.x, current.y - start.y)
        guard dist >= 3.0 else { return }
        mouseDownPoint = nil

        let appURL = Bundle.main.bundleURL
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

/// Calm, floating macOS Guided TCC Permission Coach window matching Dark Obsidian / Light Opal craft.
///
/// Features:
/// - Live-polls Screen Recording, Accessibility, Microphone, and Input Monitoring ONLY while open (0Hz when closed).
/// - 1-click "Open Settings" buttons deep-linking into the exact System Settings Privacy pane.
/// - Draggable `Superspace.app` icon view (`NSDraggingSource` with `.fileURL`) for effortless drop into Privacy lists.
/// - Clean PID-wait post-TCC relaunch trampoline (`--after-tcc-restart`).
final class PermissionCoachWindow: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var pollTimer: Timer?
    private var lightMode: Bool = false
    private var lastSnapshot: PermissionCoachStatusSnapshot?

    // UI references updated on live poll & theme change
    private var rootView: NSView?
    private var titleLabel: NSTextField?
    private var summaryLabel: NSTextField?
    private var dragWellView: NSView?
    private var dragIconView: DraggableAppIconView?
    private var dragTitleLabel: NSTextField?
    private var dragHintLabel: NSTextField?
    private var relaunchButton: NSButton?
    private var closeButton: NSButton?
    private var rowViews: [TCCPermissionKind: RowWidgets] = [:]

    /// Fired on main queue whenever live TCC permissions change while the coach is open.
    var onPermissionsChanged: ((PermissionCoachStatusSnapshot) -> Void)?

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
        if panel == nil {
            buildPanel()
        }
        applyTheme()
        refreshNow()
        panel?.center()
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPolling()
    }

    func setLightMode(_ light: Bool) {
        guard lightMode != light else { return }
        lightMode = light
        applyTheme()
    }

    func close() {
        stopPolling()
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        rowViews.removeAll()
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

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in
            self?.refreshNow()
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
    }

    private func refreshNow() {
        let snapshot = Self.liveSnapshot()
        let report = PermissionCoachModel.diagnose(snapshot)
        summaryLabel?.stringValue = report.summary

        let grantedColor = NSColor(calibratedRed: 0.30, green: 0.78, blue: 0.52, alpha: 0.95)
        let pendingColor = lightMode
            ? NSColor(calibratedWhite: 0.45, alpha: 0.65)
            : NSColor(calibratedWhite: 0.62, alpha: 0.55)

        for item in report.items {
            guard let widgets = rowViews[item.kind] else { continue }
            widgets.dot.layer?.backgroundColor = (item.granted ? grantedColor : pendingColor).cgColor
            widgets.statusLabel.stringValue = item.granted ? "Granted" : "Not granted"
            widgets.statusLabel.textColor = item.granted
                ? grantedColor
                : (lightMode ? NSColor(calibratedWhite: 0.36, alpha: 0.88) : NSColor(calibratedWhite: 0.72, alpha: 0.78))
        }

        if snapshot != lastSnapshot {
            lastSnapshot = snapshot
            onPermissionsChanged?(snapshot)
        }
    }

    // MARK: - Panel Construction (Calm Monochrome Dark Obsidian / Light Opal Craft)

    private func buildPanel() {
        let width: CGFloat = 520
        let height: CGFloat = 528
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.title = "Desktop Permissions"
        p.titlebarAppearsTransparent = true
        p.titleVisibility = .hidden
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.level = .floating
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        p.delegate = self

        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.wantsLayer = true
        p.contentView = root
        self.rootView = root

        let padX: CGFloat = 22
        let contentW = width - padX * 2

        let title = makeLabel(
            text: "Desktop permissions",
            font: NSFont.systemFont(ofSize: 16, weight: .semibold),
            frame: NSRect(x: padX, y: height - 52, width: contentW - 40, height: 22)
        )
        root.addSubview(title)
        self.titleLabel = title

        let summary = makeLabel(
            text: "Checking macOS permissions…",
            font: NSFont.systemFont(ofSize: 12.2, weight: .regular),
            frame: NSRect(x: padX, y: height - 76, width: contentW, height: 18)
        )
        summary.lineBreakMode = .byTruncatingTail
        root.addSubview(summary)
        self.summaryLabel = summary

        // 4 Permission Rows
        let initialReport = PermissionCoachModel.diagnose(Self.liveSnapshot())
        var cursorY = height - 92
        let rowH: CGFloat = 68
        let rowGap: CGFloat = 8

        for (index, item) in initialReport.items.enumerated() {
            cursorY -= rowH
            let card = NSView(frame: NSRect(x: padX, y: cursorY, width: contentW, height: rowH))
            card.wantsLayer = true
            card.layer?.cornerRadius = 11
            card.layer?.borderWidth = 0
            root.addSubview(card)

            let dot = NSView(frame: NSRect(x: 14, y: rowH - 22, width: 7, height: 7))
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3.5
            card.addSubview(dot)

            let rowTitle = makeLabel(
                text: item.title,
                font: NSFont.systemFont(ofSize: 13, weight: .medium),
                frame: NSRect(x: 28, y: rowH - 27, width: 170, height: 18)
            )
            card.addSubview(rowTitle)

            let status = makeLabel(
                text: item.granted ? "Granted" : "Not granted",
                font: NSFont.systemFont(ofSize: 11.2, weight: .medium),
                frame: NSRect(x: 202, y: rowH - 26, width: 110, height: 16)
            )
            card.addSubview(status)

            let why = makeLabel(
                text: item.why,
                font: NSFont.systemFont(ofSize: 11.3, weight: .regular),
                frame: NSRect(x: 28, y: 9, width: contentW - 156, height: 30)
            )
            why.maximumNumberOfLines = 2
            why.lineBreakMode = .byWordWrapping
            card.addSubview(why)

            let openBtn = NSButton(frame: NSRect(x: contentW - 118, y: (rowH - 28) * 0.5, width: 104, height: 28))
            openBtn.title = "Open Settings"
            openBtn.bezelStyle = .rounded
            openBtn.isBordered = false
            openBtn.wantsLayer = true
            openBtn.layer?.cornerRadius = 8
            openBtn.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            openBtn.tag = index
            openBtn.target = self
            openBtn.action = #selector(openSettingsClicked(_:))
            card.addSubview(openBtn)

            rowViews[item.kind] = RowWidgets(
                card: card,
                dot: dot,
                titleLabel: rowTitle,
                statusLabel: status,
                whyLabel: why,
                openButton: openBtn,
                settingsURLString: item.settingsURLString
            )

            cursorY -= rowGap
        }

        // Draggable Superspace.app Icon Tile
        let dragH: CGFloat = 72
        let dragY = cursorY - dragH - 4
        let dragWell = NSView(frame: NSRect(x: padX, y: dragY, width: contentW, height: dragH))
        dragWell.wantsLayer = true
        dragWell.layer?.cornerRadius = 11
        dragWell.layer?.borderWidth = 0
        root.addSubview(dragWell)
        self.dragWellView = dragWell

        let iconTile = DraggableAppIconView(frame: NSRect(x: 12, y: 10, width: 52, height: 52))
        dragWell.addSubview(iconTile)
        self.dragIconView = iconTile

        let dragTitle = makeLabel(
            text: "Drag Superspace.app into System Settings",
            font: NSFont.systemFont(ofSize: 12.6, weight: .medium),
            frame: NSRect(x: 76, y: 38, width: contentW - 90, height: 18)
        )
        dragWell.addSubview(dragTitle)
        self.dragTitleLabel = dragTitle

        let dragHint = makeLabel(
            text: "If Superspace isn’t listed in Privacy & Security, drag the icon on the left directly into the list.",
            font: NSFont.systemFont(ofSize: 11.2, weight: .regular),
            frame: NSRect(x: 76, y: 10, width: contentW - 90, height: 28)
        )
        dragHint.maximumNumberOfLines = 2
        dragHint.lineBreakMode = .byWordWrapping
        dragWell.addSubview(dragHint)
        self.dragHintLabel = dragHint

        // Footer buttons: Relaunch Superspace (PID-wait post-TCC trampoline) + Done
        let footerY: CGFloat = 18
        let relaunchBtn = NSButton(frame: NSRect(x: padX, y: footerY, width: 158, height: 30))
        relaunchBtn.title = "Relaunch Superspace"
        relaunchBtn.bezelStyle = .rounded
        relaunchBtn.isBordered = false
        relaunchBtn.wantsLayer = true
        relaunchBtn.layer?.cornerRadius = 8
        relaunchBtn.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        relaunchBtn.target = self
        relaunchBtn.action = #selector(relaunchClicked(_:))
        root.addSubview(relaunchBtn)
        self.relaunchButton = relaunchBtn

        let doneBtn = NSButton(frame: NSRect(x: width - padX - 74, y: footerY, width: 74, height: 30))
        doneBtn.title = "Done"
        doneBtn.bezelStyle = .rounded
        doneBtn.isBordered = false
        doneBtn.wantsLayer = true
        doneBtn.layer?.cornerRadius = 8
        doneBtn.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        doneBtn.target = self
        doneBtn.action = #selector(doneClicked(_:))
        root.addSubview(doneBtn)
        self.closeButton = doneBtn

        self.panel = p
    }

    private func applyTheme() {
        guard let panel else { return }
        panel.appearance = NSAppearance(named: lightMode ? .aqua : .darkAqua)

        let bg = lightMode
            ? NSColor(calibratedWhite: 0.97, alpha: 1.0)
            : NSColor(calibratedWhite: 0.08, alpha: 1.0)
        let cardBg = lightMode
            ? NSColor(calibratedWhite: 0.07, alpha: 0.045)
            : NSColor(calibratedWhite: 1.0, alpha: 0.055)
        let btnBg = lightMode
            ? NSColor(calibratedWhite: 0.07, alpha: 0.07)
            : NSColor(calibratedWhite: 1.0, alpha: 0.085)
        let primaryBg = lightMode
            ? NSColor(calibratedWhite: 0.09, alpha: 0.95)
            : NSColor(calibratedWhite: 0.96, alpha: 0.96)
        let primaryFg = lightMode
            ? NSColor(calibratedWhite: 0.98, alpha: 0.98)
            : NSColor(calibratedWhite: 0.06, alpha: 0.98)
        let textPrimary = lightMode
            ? NSColor(calibratedWhite: 0.08, alpha: 0.96)
            : NSColor(calibratedWhite: 0.96, alpha: 0.96)
        let textMuted = lightMode
            ? NSColor(calibratedWhite: 0.32, alpha: 0.88)
            : NSColor(calibratedWhite: 0.70, alpha: 0.80)

        rootView?.layer?.backgroundColor = bg.cgColor
        titleLabel?.textColor = textPrimary
        summaryLabel?.textColor = textMuted
        dragWellView?.layer?.backgroundColor = cardBg.cgColor
        dragIconView?.applyTheme(lightMode: lightMode)
        dragTitleLabel?.textColor = textPrimary
        dragHintLabel?.textColor = textMuted

        for widgets in rowViews.values {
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
        let kinds = TCCPermissionKind.allCases
        guard sender.tag >= 0 && sender.tag < kinds.count else { return }
        let kind = kinds[sender.tag]
        let urlStr = PermissionCoachModel.settingsURLString(for: kind)
        if let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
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
