import Foundation
import AppKit
import Metal
import IOSurface
import CoreVideo
import CoreMedia
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit
import ApplicationServices
import SuperspaceCore

/// Zero-copy macOS 14+ `ScreenCaptureKit` (`SCStream` -> `IOSurface` -> `MTLTexture`) bridge
/// with window discovery, automatic app launching, smooth throttled resize updates, and
/// privacy-safe interactive focus / click / scroll forwarding.
///
/// Strictly local-first: frames stay in Apple Unified Memory (`IOSurface` -> `MTLTexture` with
/// zero CPU readback) and never leave the user's Mac. Never mutates another app's files or settings.
final class ScreenCaptureWindowBridge: NSObject, AppWindowTextureProvider, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    private static let obsidianBackgroundColor = CGColor(red: 0.031, green: 0.032, blue: 0.036, alpha: 1.0)

    private static let excludedAppNames: Set<String> = [
        "superspace",
        "superspacemetal",
        "superspace-metal",
        "window server",
        "windowserver",
        "control center",
        "dock",
        "notification center",
        "spotlight",
        "wallpaper",
        "systemuiserver",
        "windowmanager",
        "loginwindow",
        "screensaverengine"
    ]

    private static let commonAppBundleAliases: [String: String] = [
        "signal": "org.whispersystems.signal-desktop",
        "slack": "com.tinyspeck.slackmacgap",
        "notes": "com.apple.Notes",
        "messages": "com.apple.MobileSMS",
        "imessage": "com.apple.MobileSMS",
        "mail": "com.apple.mail",
        "safari": "com.apple.Safari",
        "finder": "com.apple.finder",
        "calendar": "com.apple.iCal",
        "reminders": "com.apple.reminders",
        "music": "com.apple.Music",
        "spotify": "com.spotify.client",
        "chrome": "com.google.Chrome",
        "google chrome": "com.google.Chrome",
        "arc": "company.thebrowser.Browser",
        "firefox": "org.mozilla.firefox",
        "brave": "com.brave.Browser",
        "linear": "com.linear",
        "figma": "com.figma.Desktop",
        "notion": "notion.id",
        "whatsapp": "net.whatsapp.WhatsApp",
        "telegram": "ru.keepcoder.Telegram",
        "discord": "com.hnc.Discord",
        "vscode": "com.microsoft.VSCode",
        "vs code": "com.microsoft.VSCode",
        "visual studio code": "com.microsoft.VSCode",
        "cursor": "com.todesktop.230313mzl4w4u92",
        "xcode": "com.apple.dt.Xcode",
        "terminal": "com.apple.Terminal",
        "iterm": "com.googlecode.iterm2",
        "iterm2": "com.googlecode.iterm2",
        "ghostty": "com.mitchellh.ghostty",
        "warp": "dev.warp.Warp-Stable",
        "obsidian": "md.obsidian"
    ]

    private let device: MTLDevice
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "dev.superspace.screencapture.sample", qos: .userInteractive)
    private let resizeQueue = DispatchQueue(label: "dev.superspace.screencapture.resize", qos: .userInitiated)

    // Protected by `lock`
    private var _latestTexture: MTLTexture?
    private var _retainedPixelBuffer: CVPixelBuffer?
    private var _isCapturing: Bool = false
    private var _permissionGranted: Bool
    private var _capturedWindow: CapturedAppWindowInfo?
    private var _frameCount: UInt64 = 0
    private var _statusNote: String
    private var _stream: SCStream?
    private var _activeSCWindow: SCWindow?
    private var _cachedWindowsByID: [UInt32: SCWindow] = [:]
    private var _cachedWindowInfos: [CapturedAppWindowInfo] = []
    private var _captureGeneration: UInt64 = 0
    private var _lastTargetSizePt: CGSize = CGSize(width: 800, height: 600)
    private var _lastScale: CGFloat = 2.0
    private var _lastConfigSizePx: (width: Int, height: Int) = (0, 0)
    private var _pendingResizeWorkItem: DispatchWorkItem?
    private var _lastResizeDispatchTime: CFAbsoluteTime = 0

    /// Invoked on the main queue whenever a new zero-copy `MTLTexture` frame arrives.
    var onFrameAvailable: (() -> Void)?
    /// Invoked on the main queue when capture state, permission, or status note changes.
    var onStateChanged: (() -> Void)?

    init(device: MTLDevice) {
        self.device = device
        let preflight = CGPreflightScreenCaptureAccess()
        self._permissionGranted = preflight
        self._statusNote = preflight
            ? "Select an app window to stream"
            : "Allow Screen Recording to stream live macOS apps"
        super.init()
    }

    deinit {
        stopCapture()
    }

    // MARK: - AppWindowTextureProvider

    var latestTexture: MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        return _latestTexture
    }

    var isCapturing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCapturing
    }

    var permissionGranted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _permissionGranted
    }

    var capturedWindow: CapturedAppWindowInfo? {
        lock.lock()
        defer { lock.unlock() }
        return _capturedWindow
    }

    var frameCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _frameCount
    }

    var statusNote: String {
        lock.lock()
        defer { lock.unlock() }
        return _statusNote
    }

    var availableWindowsSnapshot: [CapturedAppWindowInfo] {
        lock.lock()
        defer { lock.unlock() }
        return _cachedWindowInfos
    }

    // MARK: - Permission Check & Request

    @discardableResult
    func refreshPermissionState() -> Bool {
        let granted = CGPreflightScreenCaptureAccess()
        lock.lock()
        _permissionGranted = granted
        if !granted && !_isCapturing {
            _statusNote = "Allow Screen Recording to stream live macOS apps"
        } else if granted && !_isCapturing && _capturedWindow == nil {
            _statusNote = "Select an app window to stream"
        }
        lock.unlock()
        return granted
    }

    func requestPermission() {
        let requested = CGRequestScreenCaptureAccess()
        let granted = requested || CGPreflightScreenCaptureAccess()
        lock.lock()
        _permissionGranted = granted
        _statusNote = granted
            ? "Screen Recording enabled — select a window"
            : "Enable Superspace in System Settings -> Privacy -> Screen Recording"
        lock.unlock()

        if !granted,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
            }
        }
        notifyStateChangedOnMain()
    }

    // MARK: - Window Discovery

    func refreshAvailableWindows(completion: (([CapturedAppWindowInfo], Bool) -> Void)? = nil) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let (infos, byID) = try await self.fetchShareableWindows()
                self.lock.withLock {
                    self._cachedWindowsByID = byID
                    self._cachedWindowInfos = infos
                    self._permissionGranted = true
                    if !self._isCapturing && self._capturedWindow == nil {
                        self._statusNote = infos.isEmpty
                            ? "No capturable app windows found"
                            : "Select an app window to stream"
                    }
                }

                DispatchQueue.main.async {
                    completion?(infos, true)
                    self.onStateChanged?()
                }
            } catch {
                let granted = CGPreflightScreenCaptureAccess()
                let fallbackInfos: [CapturedAppWindowInfo] = self.lock.withLock {
                    self._permissionGranted = granted
                    if !granted {
                        self._cachedWindowsByID = [:]
                        self._cachedWindowInfos = []
                        self._statusNote = "Screen Recording permission required"
                    } else {
                        self._statusNote = "Unable to enumerate windows (\(error.localizedDescription))"
                    }
                    return self._cachedWindowInfos
                }

                DispatchQueue.main.async {
                    completion?(fallbackInfos, granted)
                    self.onStateChanged?()
                }
            }
        }
    }

    private func fetchShareableWindows() async throws -> ([CapturedAppWindowInfo], [UInt32: SCWindow]) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundleID = Bundle.main.bundleIdentifier?.lowercased()

        struct Candidate {
            let scWindow: SCWindow
            let info: CapturedAppWindowInfo
            let onScreen: Bool
            let area: CGFloat
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(content.windows.count)

        for win in content.windows {
            // Only normal application windows (exclude menu bar items, status icons, overlays)
            guard win.windowLayer == 0 else { continue }
            guard let app = win.owningApplication else { continue }
            guard app.processID != ownPID else { continue }

            let appName = app.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !appName.isEmpty else { continue }

            let lowerName = appName.lowercased()
            if Self.excludedAppNames.contains(lowerName) { continue }

            let bundleID = app.bundleIdentifier
            let lowerBundle = bundleID.lowercased()
            if let ownBundleID, !ownBundleID.isEmpty, lowerBundle == ownBundleID { continue }
            if lowerBundle == "sh.superspace.app" || lowerBundle == "dev.superspace.app" || lowerBundle == "dev.superspace.metal" { continue }

            let frame = win.frame
            guard frame.width >= 160, frame.height >= 120 else { continue }

            let rawTitle = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let info = CapturedAppWindowInfo(
                windowID: win.windowID,
                pid: app.processID,
                appName: appName,
                bundleID: bundleID,
                windowTitle: rawTitle,
                widthPt: Double(frame.width),
                heightPt: Double(frame.height)
            )
            candidates.append(Candidate(
                scWindow: win,
                info: info,
                onScreen: win.isOnScreen,
                area: frame.width * frame.height
            ))
        }

        candidates.sort { lhs, rhs in
            if lhs.onScreen != rhs.onScreen {
                return lhs.onScreen && !rhs.onScreen
            }
            if abs(lhs.area - rhs.area) > 1.0 {
                return lhs.area > rhs.area
            }
            return lhs.info.windowID < rhs.info.windowID
        }

        var infos: [CapturedAppWindowInfo] = []
        var byID: [UInt32: SCWindow] = [:]
        infos.reserveCapacity(candidates.count)
        byID.reserveCapacity(candidates.count)
        for item in candidates {
            infos.append(item.info)
            byID[item.info.windowID] = item.scWindow
        }
        return (infos, byID)
    }

    // MARK: - Zero-Copy 120Hz SCStream Capture Lifecycle

    /// Encodes the currently captured live `CVPixelBuffer` to in-memory PNG bytes (thread-safe, zero disk I/O).
    func captureCurrentFramePNG() -> Data? {
        let pixelBuffer: CVPixelBuffer? = lock.withLock {
            _retainedPixelBuffer
        }
        guard let pixelBuffer else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        guard let cgImage = ciContext.createCGImage(ciImage, from: extent) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Enumerates `SCShareableContent` and attaches strictly to a window whose
    /// `owningApplication?.processID == pid` (NEVER falls back to fuzzy app-name or bundle matching).
    func startCaptureForPID(
        _ pid: pid_t,
        targetSizePt: CGSize = CGSize(width: 800, height: 600),
        scale: CGFloat = 2.0,
        retries: Int = 20,
        completion: ((CapturedAppWindowInfo?) -> Void)? = nil
    ) {
        guard pid > 0 else {
            DispatchQueue.main.async { completion?(nil) }
            return
        }
        let maxAttempts = max(1, retries)
        let safeTarget = CGSize(width: max(200, targetSizePt.width), height: max(160, targetSizePt.height))
        let safeScale = max(1.0, min(3.0, scale))

        let (generation, previousStream) = lock.withLock { () -> (UInt64, SCStream?) in
            _captureGeneration &+= 1
            let prev = _stream
            _stream = nil
            _activeSCWindow = nil
            _isCapturing = false
            _capturedWindow = nil
            _latestTexture = nil
            _retainedPixelBuffer = nil
            _lastTargetSizePt = safeTarget
            _lastScale = safeScale
            _statusNote = "Waiting for window (PID \(pid))…"
            return (_captureGeneration, prev)
        }
        notifyStateChangedOnMain()

        Task { [weak self] in
            guard let self else { return }
            if let old = previousStream {
                try? await old.stopCapture()
            }

            for attempt in 0..<maxAttempts {
                let stillCurrent = self.lock.withLock { self._captureGeneration == generation }
                guard stillCurrent else {
                    DispatchQueue.main.async { completion?(nil) }
                    return
                }
                // Stop retrying immediately if the launched child process already exited.
                if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                    self.lock.withLock {
                        if self._captureGeneration == generation {
                            self._statusNote = "Process (PID \(pid)) exited before opening a window"
                        }
                    }
                    self.notifyStateChangedOnMain()
                    DispatchQueue.main.async { completion?(nil) }
                    return
                }

                if let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) {
                    // STRICT PID-EXACT FILTER: ONLY windows whose `owningApplication?.processID == pid`!
                    let exactMatches = content.windows.filter { win in
                        win.windowLayer == 0 &&
                        win.owningApplication?.processID == pid &&
                        win.frame.width >= 60 &&
                        win.frame.height >= 60
                    }
                    if let best = exactMatches.max(by: { lhs, rhs in
                        if lhs.isOnScreen != rhs.isOnScreen {
                            return !lhs.isOnScreen && rhs.isOnScreen
                        }
                        return (lhs.frame.width * lhs.frame.height) < (rhs.frame.width * rhs.frame.height)
                    }) {
                        let app = best.owningApplication
                        let info = CapturedAppWindowInfo(
                            windowID: best.windowID,
                            pid: pid,
                            appName: app?.applicationName ?? "Mac App",
                            bundleID: app?.bundleIdentifier ?? "",
                            windowTitle: (best.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                            widthPt: Double(best.frame.width),
                            heightPt: Double(best.frame.height)
                        )
                        let canStart = self.lock.withLock { () -> Bool in
                            guard self._captureGeneration == generation else { return false }
                            self._cachedWindowsByID[best.windowID] = best
                            if !self._cachedWindowInfos.contains(where: { $0.windowID == best.windowID }) {
                                self._cachedWindowInfos.insert(info, at: 0)
                            }
                            self._permissionGranted = true
                            return true
                        }
                        guard canStart else {
                            DispatchQueue.main.async { completion?(nil) }
                            return
                        }
                        self.startCapture(
                            windowID: best.windowID,
                            targetSizePt: safeTarget,
                            scale: safeScale,
                            completion: completion
                        )
                        return
                    }
                }

                if attempt + 1 < maxAttempts {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }

            let granted = CGPreflightScreenCaptureAccess()
            self.lock.withLock {
                if self._captureGeneration == generation {
                    self._permissionGranted = granted
                    self._statusNote = granted
                        ? "No capturable window opened for PID \(pid)"
                        : "Screen Recording permission required"
                }
            }
            self.notifyStateChangedOnMain()
            DispatchQueue.main.async { completion?(nil) }
        }
    }

    func startCapture(
        windowID: UInt32,
        targetSizePt: CGSize,
        scale: CGFloat,
        completion: ((CapturedAppWindowInfo?) -> Void)? = nil
    ) {
        let safeTarget = CGSize(
            width: max(200, targetSizePt.width),
            height: max(160, targetSizePt.height)
        )
        let safeScale = max(1.0, min(3.0, scale))

        lock.lock()
        _captureGeneration &+= 1
        let generation = _captureGeneration
        _lastTargetSizePt = safeTarget
        _lastScale = safeScale
        _pendingResizeWorkItem?.cancel()
        _pendingResizeWorkItem = nil
        let previousStream = _stream
        _stream = nil
        _activeSCWindow = nil
        _isCapturing = false
        let cachedWindow = _cachedWindowsByID[windowID]
        let cachedInfo = _cachedWindowInfos.first(where: { $0.windowID == windowID })
        _statusNote = cachedInfo.map { "Connecting to \($0.appName)…" } ?? "Connecting to window…"
        lock.unlock()

        notifyStateChangedOnMain()

        Task { [weak self] in
            guard let self else { return }
            if let old = previousStream {
                try? await old.stopCapture()
            }

            // Look up fresh SCWindow (prefer cached, fallback to fresh shareable content fetch)
            var targetWindow = cachedWindow
            var targetInfo = cachedInfo

            if targetWindow == nil || targetInfo == nil {
                do {
                    let (infos, byID) = try await self.fetchShareableWindows()
                    self.lock.withLock {
                        self._cachedWindowsByID = byID
                        self._cachedWindowInfos = infos
                        self._permissionGranted = true
                    }
                    targetWindow = byID[windowID]
                    targetInfo = infos.first(where: { $0.windowID == windowID })
                } catch {
                    let granted = CGPreflightScreenCaptureAccess()
                    self.lock.withLock {
                        if self._captureGeneration == generation {
                            self._permissionGranted = granted
                            self._isCapturing = false
                            self._statusNote = granted
                                ? "Could not access window (\(error.localizedDescription))"
                                : "Screen Recording permission required"
                        }
                    }
                    DispatchQueue.main.async {
                        completion?(nil)
                        self.onStateChanged?()
                    }
                    return
                }
            }

            guard let scWindow = targetWindow else {
                self.lock.withLock {
                    if self._captureGeneration == generation {
                        self._isCapturing = false
                        self._capturedWindow = nil
                        self._statusNote = "Window closed or unavailable"
                    }
                }
                DispatchQueue.main.async {
                    completion?(nil)
                    self.onStateChanged?()
                }
                return
            }

            let resolvedInfo: CapturedAppWindowInfo
            if let targetInfo {
                resolvedInfo = targetInfo
            } else {
                let app = scWindow.owningApplication
                resolvedInfo = CapturedAppWindowInfo(
                    windowID: scWindow.windowID,
                    pid: app?.processID ?? 0,
                    appName: app?.applicationName ?? "App",
                    bundleID: app?.bundleIdentifier ?? "",
                    windowTitle: (scWindow.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    widthPt: Double(scWindow.frame.width),
                    heightPt: Double(scWindow.frame.height)
                )
            }

            // Guard against superseded capture request
            let stillCurrent = self.lock.withLock { self._captureGeneration == generation }
            guard stillCurrent else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }

            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let pxSize = Self.computeCapturePixelSize(
                windowFramePt: scWindow.frame,
                targetSizePt: safeTarget,
                scale: safeScale
            )
            let config = Self.makeStreamConfiguration(widthPx: pxSize.width, heightPx: pxSize.height)
            let stream = SCStream(filter: filter, configuration: config, delegate: self)

            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)

                let installed: Bool = self.lock.withLock {
                    guard self._captureGeneration == generation else {
                        return false
                    }
                    self._stream = stream
                    self._activeSCWindow = scWindow
                    self._capturedWindow = resolvedInfo
                    self._isCapturing = true
                    self._permissionGranted = true
                    self._lastConfigSizePx = pxSize
                    self._latestTexture = nil
                    self._retainedPixelBuffer = nil
                    self._statusNote = "Live · \(resolvedInfo.appName)"
                    return true
                }
                guard installed else {
                    DispatchQueue.main.async { completion?(nil) }
                    return
                }

                try await stream.startCapture()

                // Verify we weren't stopped while `startCapture()` awaited
                let stillActive = self.lock.withLock {
                    self._captureGeneration == generation && self._stream === stream
                }
                if !stillActive {
                    try? await stream.stopCapture()
                    DispatchQueue.main.async { completion?(nil) }
                    return
                }

                DispatchQueue.main.async {
                    completion?(resolvedInfo)
                    self.onStateChanged?()
                }
            } catch {
                let granted = CGPreflightScreenCaptureAccess()
                self.lock.withLock {
                    if self._captureGeneration == generation {
                        self._stream = nil
                        self._activeSCWindow = nil
                        self._isCapturing = false
                        self._permissionGranted = granted
                        self._statusNote = granted
                            ? "Stream failed: \(error.localizedDescription)"
                            : "Screen Recording permission required"
                    }
                }
                DispatchQueue.main.async {
                    completion?(nil)
                    self.onStateChanged?()
                }
            }
        }
    }

    func stopCapture() {
        lock.lock()
        _captureGeneration &+= 1
        let streamToStop = _stream
        _stream = nil
        _activeSCWindow = nil
        _isCapturing = false
        _capturedWindow = nil
        _latestTexture = nil
        _retainedPixelBuffer = nil
        _lastConfigSizePx = (0, 0)
        _pendingResizeWorkItem?.cancel()
        _pendingResizeWorkItem = nil
        _statusNote = _permissionGranted
            ? "Select an app window to stream"
            : "Allow Screen Recording to stream live macOS apps"
        lock.unlock()

        if let streamToStop {
            Task {
                try? await streamToStop.stopCapture()
            }
        }
        notifyStateChangedOnMain()
    }

    func updateTargetSize(widthPt: CGFloat, heightPt: CGFloat, scale: CGFloat) {
        let safeTarget = CGSize(width: max(200, widthPt), height: max(160, heightPt))
        let safeScale = max(1.0, min(3.0, scale))

        lock.lock()
        _lastTargetSizePt = safeTarget
        _lastScale = safeScale
        guard _isCapturing, _stream != nil, let scWindow = _activeSCWindow else {
            lock.unlock()
            return
        }
        let nextPx = Self.computeCapturePixelSize(
            windowFramePt: scWindow.frame,
            targetSizePt: safeTarget,
            scale: safeScale
        )
        let dw = abs(nextPx.width - _lastConfigSizePx.width)
        let dh = abs(nextPx.height - _lastConfigSizePx.height)
        guard dw >= 16 || dh >= 16 else {
            lock.unlock()
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        let throttleSec: CFAbsoluteTime = 0.12
        let elapsed = now - _lastResizeDispatchTime
        _pendingResizeWorkItem?.cancel()

        let work = DispatchWorkItem { [weak self] in
            self?.applyPendingStreamResize()
        }
        _pendingResizeWorkItem = work
        if elapsed >= throttleSec {
            _lastResizeDispatchTime = now
            lock.unlock()
            resizeQueue.async(execute: work)
        } else {
            let delay = throttleSec - elapsed
            lock.unlock()
            resizeQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func applyPendingStreamResize() {
        lock.lock()
        guard _isCapturing,
              let stream = _stream,
              let scWindow = _activeSCWindow else {
            lock.unlock()
            return
        }
        let targetPt = _lastTargetSizePt
        let scale = _lastScale
        let generation = _captureGeneration
        let nextPx = Self.computeCapturePixelSize(
            windowFramePt: scWindow.frame,
            targetSizePt: targetPt,
            scale: scale
        )
        if abs(nextPx.width - _lastConfigSizePx.width) < 16 &&
           abs(nextPx.height - _lastConfigSizePx.height) < 16 {
            lock.unlock()
            return
        }
        _lastConfigSizePx = nextPx
        _lastResizeDispatchTime = CFAbsoluteTimeGetCurrent()
        lock.unlock()

        let config = Self.makeStreamConfiguration(widthPx: nextPx.width, heightPx: nextPx.height)
        Task { [weak self] in
            guard let self else { return }
            let valid = self.lock.withLock {
                self._captureGeneration == generation && self._stream === stream && self._isCapturing
            }
            guard valid else { return }
            try? await stream.updateConfiguration(config)
        }
    }

    // MARK: - SCStreamOutput (Zero-Copy IOSurface -> MTLTexture)

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusNum = attachments[.status] as? NSNumber,
              let status = SCFrameStatus(rawValue: statusNum.intValue),
              status == .complete else {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let ioSurfaceRef = CVPixelBufferGetIOSurface(pixelBuffer) else {
            return
        }

        let ioSurface = ioSurfaceRef.takeUnretainedValue()
        let width = IOSurfaceGetWidth(ioSurface)
        let height = IOSurfaceGetHeight(ioSurface)
        guard width > 0, height > 0 else { return }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        // Strictly zero-copy GPU binding directly onto ScreenCaptureKit's IOSurface
        guard let texture = device.makeTexture(descriptor: desc, iosurface: ioSurface, plane: 0) else {
            return
        }

        var shouldNotify = false
        lock.lock()
        if _stream === stream && _isCapturing {
            _latestTexture = texture
            _retainedPixelBuffer = pixelBuffer
            _frameCount &+= 1
            _permissionGranted = true
            if let info = _capturedWindow {
                _statusNote = "Live · \(info.appName)"
            }
            shouldNotify = true
        }
        lock.unlock()

        if shouldNotify {
            DispatchQueue.main.async { [weak self] in
                self?.onFrameAvailable?()
            }
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        var didChange = false
        lock.lock()
        if _stream === stream {
            _stream = nil
            _activeSCWindow = nil
            _isCapturing = false
            _statusNote = "Stream stopped: \(error.localizedDescription)"
            didChange = true
        }
        lock.unlock()

        if didChange {
            notifyStateChangedOnMain()
        }
    }

    // MARK: - Interactive Bridge (Focus, Launch-and-Capture, Click & Scroll Forwarding)

    func focusCapturedApp() {
        lock.lock()
        let captured = _capturedWindow
        lock.unlock()
        guard let captured else { return }

        DispatchQueue.main.async {
            if let runningApp = NSRunningApplication(processIdentifier: captured.pid) {
                runningApp.activate()
            }
            if AXIsProcessTrusted() {
                Self.raiseAccessibilityWindow(pid: captured.pid, preferredTitle: captured.windowTitle)
            }
        }
    }

    /// Finds an already-open window for `appName`, or launches the installed macOS app and
    /// automatically starts streaming its main window once it appears.
    func openAppByName(
        _ appName: String,
        targetSizePt: CGSize = CGSize(width: 800, height: 600),
        scale: CGFloat = 2.0,
        completion: ((CapturedAppWindowInfo?) -> Void)? = nil
    ) {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async { completion?(nil) }
            return
        }

        // Fast path: already in cached window list
        lock.lock()
        let cached = _cachedWindowInfos
        lock.unlock()
        if let existing = Self.findMatchingWindow(for: trimmed, in: cached) {
            startCapture(windowID: existing.windowID, targetSizePt: targetSizePt, scale: scale, completion: completion)
            return
        }

        guard refreshPermissionState() else {
            lock.lock()
            _statusNote = "Allow Screen Recording to stream \(trimmed)"
            lock.unlock()
            notifyStateChangedOnMain()
            DispatchQueue.main.async { completion?(nil) }
            return
        }

        Task { [weak self] in
            guard let self else { return }

            // Refresh shareable content first in case the app is already running
            if let (infos, byID) = try? await self.fetchShareableWindows() {
                self.lock.withLock {
                    self._cachedWindowsByID = byID
                    self._cachedWindowInfos = infos
                    self._permissionGranted = true
                }

                if let existing = Self.findMatchingWindow(for: trimmed, in: infos) {
                    self.startCapture(windowID: existing.windowID, targetSizePt: targetSizePt, scale: scale, completion: completion)
                    return
                }
            }

            // Locate installed .app bundle and launch cleanly
            guard let appURL = Self.resolveInstalledAppURL(named: trimmed) else {
                self.lock.withLock {
                    self._statusNote = "Could not find \(trimmed).app on this Mac"
                }
                self.notifyStateChangedOnMain()
                DispatchQueue.main.async { completion?(nil) }
                return
            }

            self.lock.withLock {
                self._statusNote = "Launching \(trimmed)…"
            }
            self.notifyStateChangedOnMain()

            let launchedApp: NSRunningApplication? = await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    let openConfig = NSWorkspace.OpenConfiguration()
                    openConfig.activates = false
                    openConfig.hides = false
                    NSWorkspace.shared.openApplication(at: appURL, configuration: openConfig) { app, _ in
                        continuation.resume(returning: app)
                    }
                }
            }

            let launchedPID = launchedApp?.processIdentifier
            let launchedBundle = launchedApp?.bundleIdentifier?.lowercased()

            // Poll shareable content gently until the launched app creates a capturable window (~3.5s max)
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard let (infos, byID) = try? await self.fetchShareableWindows() else { continue }
                self.lock.withLock {
                    self._cachedWindowsByID = byID
                    self._cachedWindowInfos = infos
                    self._permissionGranted = true
                }

                if let pid = launchedPID,
                   let match = infos.first(where: { $0.pid == pid }) {
                    self.startCapture(windowID: match.windowID, targetSizePt: targetSizePt, scale: scale, completion: completion)
                    return
                }
                if let bid = launchedBundle, !bid.isEmpty,
                   let match = infos.first(where: { $0.bundleID.lowercased() == bid }) {
                    self.startCapture(windowID: match.windowID, targetSizePt: targetSizePt, scale: scale, completion: completion)
                    return
                }
                if let match = Self.findMatchingWindow(for: trimmed, in: infos) {
                    self.startCapture(windowID: match.windowID, targetSizePt: targetSizePt, scale: scale, completion: completion)
                    return
                }
            }

            self.lock.withLock {
                self._statusNote = "\(trimmed) launched — select its window once open"
            }
            self.notifyStateChangedOnMain()
            DispatchQueue.main.async { completion?(nil) }
        }
    }

    func forwardClick(normalizedX: CGFloat, normalizedY: CGFloat, doubleClick: Bool) {
        let nx = max(0.0, min(1.0, normalizedX))
        let ny = max(0.0, min(1.0, normalizedY))

        if doubleClick {
            focusCapturedApp()
            return
        }

        lock.lock()
        let captured = _capturedWindow
        let scWin = _activeSCWindow
        lock.unlock()
        guard let captured else { return }

        guard AXIsProcessTrusted() else {
            return
        }

        let screenPt = unobscuredOnScreenPoint(
            windowID: captured.windowID,
            fallbackWindow: scWin,
            slotNormalizedX: nx,
            slotNormalizedY: ny
        )
        guard let screenPt else {
            // Never hijack cursor when the target window is off-screen or behind Superspace — raise/focus it cleanly instead.
            focusCapturedApp()
            return
        }

        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: screenPt, mouseButton: .left),
           let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: screenPt, mouseButton: .left) {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    func forwardScroll(normalizedX: CGFloat, normalizedY: CGFloat, deltaY: CGFloat) {
        let nx = max(0.0, min(1.0, normalizedX))
        let ny = max(0.0, min(1.0, normalizedY))
        guard abs(deltaY) > 0.01 else { return }
        guard AXIsProcessTrusted() else { return }

        lock.lock()
        let captured = _capturedWindow
        let scWin = _activeSCWindow
        lock.unlock()
        guard let captured else { return }

        guard let screenPt = unobscuredOnScreenPoint(
            windowID: captured.windowID,
            fallbackWindow: scWin,
            slotNormalizedX: nx,
            slotNormalizedY: ny
        ) else {
            return
        }

        let pixelDelta = Int32(max(-240, min(240, Int(deltaY.rounded()))))
        if let scroll = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: pixelDelta,
            wheel2: 0,
            wheel3: 0
        ) {
            scroll.location = screenPt
            scroll.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Private Helpers

    private func notifyStateChangedOnMain() {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?()
        }
    }

    private static func makeStreamConfiguration(widthPx: Int, heightPx: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.capturesAudio = false
        config.showsCursor = false
        config.scalesToFit = true
        config.backgroundColor = obsidianBackgroundColor
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.width = widthPx
        config.height = heightPx
        return config
    }

    private static func computeCapturePixelSize(
        windowFramePt: CGRect,
        targetSizePt: CGSize,
        scale: CGFloat
    ) -> (width: Int, height: Int) {
        let safeScale = max(1.0, min(3.0, Double(scale)))
        let slotW = max(160.0, Double(targetSizePt.width))
        let slotH = max(120.0, Double(targetSizePt.height))

        // Match the `.appWindow` slot's exact aspect ratio at Retina pixel density (clamped to 320...3840)
        // so `scalesToFit = true` shows 100% of the window cleanly without cropping in `artifactTextureFragment`.
        var desiredW = slotW * safeScale
        var desiredH = slotH * safeScale

        if desiredW > 3840.0 {
            let factor = 3840.0 / desiredW
            desiredW *= factor
            desiredH *= factor
        }
        if desiredH > 3840.0 {
            let factor = 3840.0 / desiredH
            desiredW *= factor
            desiredH *= factor
        }

        let clampEven: (Double) -> Int = { val in
            let clamped = max(320, min(3840, Int(val.rounded())))
            return clamped & ~1
        }
        return (clampEven(desiredW), clampEven(desiredH))
    }

    private func unobscuredOnScreenPoint(
        windowID: UInt32,
        fallbackWindow: SCWindow?,
        slotNormalizedX: CGFloat,
        slotNormalizedY: CGFloat
    ) -> CGPoint? {
        var liveFrame: CGRect?
        var isOnScreen = false

        if let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
           let entry = list.first {
            isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
            if let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary {
                var rect = CGRect.zero
                if CGRectMakeWithDictionaryRepresentation(boundsDict, &rect) {
                    liveFrame = rect
                }
            }
        } else if let fallbackWindow, fallbackWindow.isOnScreen {
            isOnScreen = true
            liveFrame = fallbackWindow.frame
        }

        guard isOnScreen, let frame = liveFrame, frame.width >= 40, frame.height >= 40 else {
            return nil
        }

        // Unmap `scalesToFit = true` letterbox inside the captured IOSurface back to window-local [0, 1]
        lock.lock()
        let configPx = _lastConfigSizePx
        lock.unlock()
        var winNX = slotNormalizedX
        var winNY = slotNormalizedY
        if configPx.width > 0 && configPx.height > 0 {
            let slotAspect = CGFloat(configPx.width) / CGFloat(configPx.height)
            let winAspect = frame.width / frame.height
            if slotAspect > winAspect + 0.002 {
                let fittedNormW = winAspect / slotAspect
                let padX = (1.0 - fittedNormW) * 0.5
                winNX = max(0.0, min(1.0, (slotNormalizedX - padX) / max(0.001, fittedNormW)))
            } else if winAspect > slotAspect + 0.002 {
                let fittedNormH = slotAspect / winAspect
                let padY = (1.0 - fittedNormH) * 0.5
                winNY = max(0.0, min(1.0, (slotNormalizedY - padY) / max(0.001, fittedNormH)))
            }
        }

        let screenPt = CGPoint(
            x: frame.origin.x + winNX * frame.width,
            y: frame.origin.y + winNY * frame.height
        )

        // Never post a global click/scroll into Superspace's own window frame (avoids self-click feedback loops)
        if let primaryScreenHeight = NSScreen.screens.first?.frame.height {
            for win in NSApp.windows where win.isVisible && win.alphaValue > 0.05 {
                let f = win.frame
                let quartzRect = CGRect(
                    x: f.origin.x,
                    y: primaryScreenHeight - (f.origin.y + f.height),
                    width: f.width,
                    height: f.height
                )
                if quartzRect.contains(screenPt) {
                    return nil
                }
            }
        }

        return screenPt
    }

    private static func raiseAccessibilityWindow(pid: pid_t, preferredTitle: String) {
        let axApp = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let axWindows = windowsValue as? [AXUIElement],
              !axWindows.isEmpty else {
            return
        }

        var chosen: AXUIElement = axWindows[0]
        let trimmedTarget = preferredTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTarget.isEmpty {
            for win in axWindows {
                var titleValue: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleValue) == .success,
                   let title = titleValue as? String,
                   title.localizedCaseInsensitiveContains(trimmedTarget) || trimmedTarget.localizedCaseInsensitiveContains(title) {
                    chosen = win
                    break
                }
            }
        }

        AXUIElementPerformAction(chosen, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(chosen, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    private static func findMatchingWindow(for query: String, in windows: [CapturedAppWindowInfo]) -> CapturedAppWindowInfo? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }

        if let aliasBundle = commonAppBundleAliases[needle],
           let match = windows.first(where: { $0.bundleID.lowercased() == aliasBundle.lowercased() }) {
            return match
        }
        if let exact = windows.first(where: { $0.appName.lowercased() == needle }) {
            return exact
        }
        if let prefix = windows.first(where: { $0.appName.lowercased().hasPrefix(needle) }) {
            return prefix
        }
        return windows.first(where: { $0.appName.lowercased().contains(needle) })
    }

    static func resolveInstalledAppURL(named appName: String) -> URL? {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        if let bundleID = commonAppBundleAliases[lower],
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return url
        }
        if trimmed.contains("."),
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            return url
        }

        let fm = FileManager.default
        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
        ]

        // Direct path probe first
        for dir in searchDirs {
            let direct = (dir as NSString).appendingPathComponent("\(trimmed).app")
            if fm.fileExists(atPath: direct) {
                return URL(fileURLWithPath: direct)
            }
        }

        // Case-insensitive directory scan
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.lowercased().hasSuffix(".app") {
                let stem = String(item.dropLast(4)).lowercased()
                if stem == lower {
                    return URL(fileURLWithPath: (dir as NSString).appendingPathComponent(item))
                }
            }
        }
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.lowercased().hasSuffix(".app") {
                let stem = String(item.dropLast(4)).lowercased()
                if stem.hasPrefix(lower) || stem.contains(lower) {
                    return URL(fileURLWithPath: (dir as NSString).appendingPathComponent(item))
                }
            }
        }

        return nil
    }

    /// Scans standard macOS Applications directories for installed `.app` bundle names (names only).
    static func listInstalledAppNames() -> [String] {
        let fm = FileManager.default
        let roots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
        ]
        var seen = Set<String>()
        var names: [String] = []
        for dir in roots {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let name = String(entry.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let lower = name.lowercased()
                if lower == "superspace" || lower == "superspacemetal" || seen.contains(lower) {
                    continue
                }
                seen.insert(lower)
                names.append(name)
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Lists names of currently running regular macOS GUI apps (names only — zero window titles,
    /// zero Screen Recording permission required).
    static func listRunningRegularAppNames() -> [String] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var seen = Set<String>()
        var names: [String] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  app.processIdentifier != ownPID,
                  !app.isTerminated,
                  let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            let lower = name.lowercased()
            if lower == "superspace" || lower == "superspacemetal" || seen.contains(lower) {
                continue
            }
            seen.insert(lower)
            names.append(name)
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    // MARK: - Explicit 1-Click Single-Shot External App Window Snapshot (Zero Background Capture)

    enum SnapExternalWindowError: Error, LocalizedError {
        case permissionDenied
        case noExternalWindow
        case captureFailed(String)

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "Allow Screen Recording in System Settings to snap apps"
            case .noExternalWindow:
                return "No external app window found on screen"
            case .captureFailed(let reason):
                return reason.isEmpty ? "Could not snap app window" : reason
            }
        }
    }

    /// Captures a single still PNG of the frontmost non-Superspace macOS app window on explicit user click.
    /// Never runs in the background, excludes Superspace and system overlays, and never crashes if Screen Recording is denied.
    func captureFrontmostExternalWindowPNG(
        preferredPID: pid_t? = nil,
        completion: @escaping (Result<(appName: String, pngData: Data), SnapExternalWindowError>) -> Void
    ) {
        guard CGPreflightScreenCaptureAccess() else {
            DispatchQueue.main.async {
                completion(.failure(.permissionDenied))
            }
            return
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundleID = Bundle.main.bundleIdentifier?.lowercased()
        let activeExternalPID: pid_t? = {
            if let front = NSWorkspace.shared.frontmostApplication,
               front.processIdentifier != ownPID,
               front.bundleIdentifier?.lowercased() != ownBundleID {
                return front.processIdentifier
            }
            if let preferredPID, preferredPID != ownPID {
                return preferredPID
            }
            return nil
        }()

        // Determine exact front-to-back on-screen z-order of external normal windows (`layer == 0`)
        var zOrderedWindowIDs: [UInt32] = []
        if let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in rawList {
                let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
                guard layer == 0 else { continue }
                let pid = pid_t((entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0)
                guard pid > 0, pid != ownPID else { continue }
                let ownerName = ((entry[kCGWindowOwnerName as String] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if Self.excludedAppNames.contains(ownerName) { continue }
                if let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                   let bounds = CGRect(dictionaryRepresentation: boundsDict),
                   bounds.width >= 120, bounds.height >= 80,
                   let wid = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                    zOrderedWindowIDs.append(wid)
                }
            }
        }

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                var validByID: [UInt32: SCWindow] = [:]
                var validList: [SCWindow] = []

                for win in content.windows {
                    guard win.windowLayer == 0, win.isOnScreen else { continue }
                    guard let app = win.owningApplication else { continue }
                    guard app.processID != ownPID else { continue }
                    let appName = app.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !appName.isEmpty else { continue }
                    if Self.excludedAppNames.contains(appName.lowercased()) { continue }
                    let lowerBundle = app.bundleIdentifier.lowercased()
                    if let ownBundleID, !ownBundleID.isEmpty, lowerBundle == ownBundleID { continue }
                    if lowerBundle == "sh.superspace.app" || lowerBundle == "dev.superspace.app" || lowerBundle == "dev.superspace.metal" { continue }
                    guard win.frame.width >= 120, win.frame.height >= 80 else { continue }
                    validByID[win.windowID] = win
                    validList.append(win)
                }

                // Pick frontmost external window:
                // 1) Frontmost z-ordered window matching `activeExternalPID`
                // 2) Highest z-ordered valid external window overall
                // 3) Largest valid window for `activeExternalPID` (fallback)
                // 4) Largest valid external window
                var chosen: SCWindow? = nil
                if let targetPID = activeExternalPID {
                    for wid in zOrderedWindowIDs {
                        if let win = validByID[wid], win.owningApplication?.processID == targetPID {
                            chosen = win
                            break
                        }
                    }
                }
                if chosen == nil {
                    for wid in zOrderedWindowIDs {
                        if let win = validByID[wid] {
                            chosen = win
                            break
                        }
                    }
                }
                if chosen == nil, let targetPID = activeExternalPID {
                    chosen = validList
                        .filter { $0.owningApplication?.processID == targetPID }
                        .max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
                }
                if chosen == nil {
                    chosen = validList.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
                }

                guard let targetWindow = chosen else {
                    DispatchQueue.main.async {
                        completion(.failure(.noExternalWindow))
                    }
                    return
                }

                let appName = targetWindow.owningApplication?.applicationName
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "App"
                let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
                let config = SCStreamConfiguration()
                let maxDim: CGFloat = 1920
                let scale: CGFloat = 2.0
                var pxW = max(2, targetWindow.frame.width * scale)
                var pxH = max(2, targetWindow.frame.height * scale)
                let longest = max(pxW, pxH)
                if longest > maxDim {
                    let ratio = maxDim / longest
                    pxW *= ratio
                    pxH *= ratio
                }
                config.width = max(2, Int(pxW.rounded()) & ~1)
                config.height = max(2, Int(pxH.rounded()) & ~1)
                config.showsCursor = false
                config.scalesToFit = true

                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let pngBuf = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(pngBuf, UTType.png.identifier as CFString, 1, nil) else {
                    DispatchQueue.main.async {
                        completion(.failure(.captureFailed("Could not encode snapshot PNG")))
                    }
                    return
                }
                CGImageDestinationAddImage(dest, cgImage, nil)
                guard CGImageDestinationFinalize(dest) else {
                    DispatchQueue.main.async {
                        completion(.failure(.captureFailed("Could not finalize snapshot PNG")))
                    }
                    return
                }
                let pngData = pngBuf as Data
                DispatchQueue.main.async {
                    completion(.success((appName: appName, pngData: pngData)))
                }
            } catch {
                let granted = CGPreflightScreenCaptureAccess()
                DispatchQueue.main.async {
                    if !granted {
                        completion(.failure(.permissionDenied))
                    } else {
                        completion(.failure(.captureFailed("Could not snap app window")))
                    }
                }
            }
        }
    }
}
