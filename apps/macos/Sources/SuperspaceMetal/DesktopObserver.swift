import Foundation
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit
import Darwin
import SuperspaceCore

/// Ephemeral captured image file handed off atomically to `server/desktopBridge.ts:consumeEphemeralImageFile`.
struct DesktopCapturedImageFile: @unchecked Sendable {
    let imagePath: String
    let mimeType: String
    let width: Int
    let height: Int
    let windowId: UInt32?
    let displayId: UInt32?
    let scaleFactor: Double
    let windowFramePt: CGRect?
    let rawCGImage: CGImage?
    let capturedAtMs: Double
}

/// In-memory masked frame captured for on-device Vision OCR pointing or mobile peek JPEG encoding.
struct DesktopRawCapturedFrame: @unchecked Sendable {
    let cgImage: CGImage
    let targetFramePt: CGRect
    let windowId: UInt32?
    let displayId: UInt32?
    let scaleFactor: Double
    let capturedAtMs: Double
}

/// Ephemeral mobile-bounded (`<= 256 KB` default) peek JPEG file handed off for `"Peek Live"` / mobile approvals.
struct DesktopPeekCapturedFile: Sendable {
    let frameId: String
    let imagePath: String
    let mimeType: String
    let bytes: Int
    let width: Int
    let height: Int
    let windowId: UInt32?
    let displayId: UInt32?
    let scaleFactor: Double
}

/// `LiveMacAppRunner` child snapshot returned by `AppWindow` so `list_targets` highlights the user's running Mac app.
struct DesktopLiveRunnerTarget: Sendable {
    let pid: Int32
    let appName: String
    let windowId: UInt32?
    let windowTitle: String?
}

/// ScreenCaptureKit + `LiveMacAppRunner` target enumerator and window-first screenshot capturer.
///
/// Security & reliability invariants:
/// - Always checks `DesktopTargetDenylist`, own PID, and `IsSecureEventInputEnabled()` (fail-closed).
/// - Enforces encoded image size `<= 1,500,000` bytes (strictly below Host's `1,572,864`-byte cap) via
///   progressive JPEG quality step-down and graceful downscaling so post-action frames never fail with 413.
/// - Writes atomically to owner-only `0600` files inside a `0700` temp directory
///   (`NSTemporaryDirectory()/ss-desktop-frames/`), verifying non-symlink directory & file ownership,
///   and sweeps orphaned frames older than `60s` on startup and periodic capture.
final class DesktopObserver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let maxOverviewWidthPx: Int = 1280
    /// Strictly below Host's `1,572,864` decoded-byte cap (`MAX_TOOL_ANSWER_IMAGE_BASE64_CHARS * 3 / 4`).
    static let maxEncodedImageBytes: Int = 1_500_000
    static let orphanMaxAgeSeconds: TimeInterval = 60.0
    static let streamIdleTeardownSeconds: TimeInterval = 15.0
    static let observedFrameCacheTTLSeconds: TimeInterval = 60.0
    static let maxObservedCachedFrames: Int = 8
    private static let maxObservedFramesPerGrant: Int = 4

    private static let sweepLock = NSLock()
    private static var lastSweepUptime: TimeInterval = 0

    private enum StreamTargetKey: Equatable {
        case window(windowId: UInt32, pid: Int32, widthPx: Int, heightPx: Int)
        case display(displayId: UInt32, excludedPids: Set<Int32>, widthPx: Int, heightPx: Int)
    }

    private struct CachedObservedFrame {
        let key: DesktopElementCacheKey
        let pid: Int32
        let windowId: UInt32?
        let displayId: UInt32?
        let frame: DesktopRawCapturedFrame
        let capturedAt: Date
    }

    private let streamLock = NSLock()
    private let sampleQueue = DispatchQueue(label: "dev.superspace.desktop-observer.stream-sample", qos: .userInitiated)
    private let streamControlQueue = DispatchQueue(label: "dev.superspace.desktop-observer.stream-control", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var activeStream: SCStream?
    private var activeStreamKey: StreamTargetKey?
    private var activeStreamWindowId: UInt32?
    private var activeStreamDisplayId: UInt32?
    private var activeStreamTargetFramePt: CGRect = .zero
    private var activeStreamScaleFactor: Double = 2.0
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestCachedCGImage: CGImage?
    private var latestFrameUptime: TimeInterval = 0
    private var streamGeneration: UInt64 = 0
    private var idleTeardownTimer: DispatchSourceTimer?

    private let observedCacheLock = NSLock()
    private var observedFrameOrder: [DesktopElementCacheKey] = []
    private var observedFramesByKey: [DesktopElementCacheKey: CachedObservedFrame] = [:]

    override init() {
        super.init()
    }

    deinit {
        stopStreamCache()
    }

    /// Immediately stops any active persistent `SCStream`, cancels its idle teardown timer,
    /// releases GPU-backed `CVPixelBuffer` / `CGImage` references, and purges cached observed frames.
    func stopStreamCache() {
        let (streamToStop, timerToCancel): (SCStream?, DispatchSourceTimer?) = streamLock.withLock {
            streamGeneration &+= 1
            let s = activeStream
            activeStream = nil
            activeStreamKey = nil
            activeStreamWindowId = nil
            activeStreamDisplayId = nil
            activeStreamTargetFramePt = .zero
            latestPixelBuffer = nil
            latestCachedCGImage = nil
            latestFrameUptime = 0
            let t = idleTeardownTimer
            idleTeardownTimer = nil
            return (s, t)
        }
        timerToCancel?.cancel()
        if let streamToStop {
            Task.detached(priority: .utility) {
                try? await streamToStop.stopCapture()
            }
        }
        observedCacheLock.withLock {
            observedFrameOrder.removeAll()
            observedFramesByKey.removeAll()
        }
    }

    /// Stores a recently observed `CGImage` frame strictly keyed by `(grantId, frameId)` so
    /// subsequent `point` RPCs with the same `frameId` reuse the exact observed frame in `<1ms`.
    func cacheObservedFrame(
        grantId: String,
        frameId: String,
        pid: Int32,
        frame: DesktopRawCapturedFrame
    ) {
        guard let cacheKey = DesktopElementCacheKey(grantId: grantId, frameId: frameId) else { return }
        observedCacheLock.withLock {
            let existingGrantKeys = observedFrameOrder.filter { $0.grantId == cacheKey.grantId }
            if existingGrantKeys.count >= Self.maxObservedFramesPerGrant {
                let overflow = existingGrantKeys.count - Self.maxObservedFramesPerGrant + 1
                for stale in existingGrantKeys.prefix(overflow) {
                    observedFramesByKey.removeValue(forKey: stale)
                    observedFrameOrder.removeAll(where: { $0 == stale })
                }
            }

            observedFramesByKey[cacheKey] = CachedObservedFrame(
                key: cacheKey,
                pid: pid,
                windowId: frame.windowId,
                displayId: frame.displayId,
                frame: frame,
                capturedAt: Date()
            )
            observedFrameOrder.removeAll(where: { $0 == cacheKey })
            observedFrameOrder.append(cacheKey)
            while observedFrameOrder.count > Self.maxObservedCachedFrames {
                let oldest = observedFrameOrder.removeFirst()
                observedFramesByKey.removeValue(forKey: oldest)
            }
        }
    }

    /// Looks up a previously observed frame strictly matching `(grantId, frameId, pid, optional windowId)`.
    func cachedObservedFrame(
        grantId: String,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?
    ) -> DesktopRawCapturedFrame? {
        guard let cacheKey = DesktopElementCacheKey(grantId: grantId, frameId: frameId) else { return nil }
        let now = Date()
        return observedCacheLock.withLock {
            guard let entry = observedFramesByKey[cacheKey] else { return nil }
            if now.timeIntervalSince(entry.capturedAt) > Self.observedFrameCacheTTLSeconds {
                observedFramesByKey.removeValue(forKey: cacheKey)
                observedFrameOrder.removeAll(where: { $0 == cacheKey })
                return nil
            }
            guard entry.pid == pid else { return nil }
            if let expWin = windowId, entry.windowId != expWin { return nil }
            return entry.frame
        }
    }

    // MARK: - SCStreamOutput & SCStreamDelegate (Change-Gated IOSurface Frame Cache)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        if DesktopAXInspector.isSecureEventInputActive() {
            streamLock.withLock {
                if activeStream === stream {
                    latestPixelBuffer = nil
                    latestCachedCGImage = nil
                }
            }
            return
        }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let statusNum = first[.status] as? NSNumber,
              let status = SCFrameStatus(rawValue: statusNum.intValue),
              status == .complete else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        streamLock.withLock {
            guard activeStream === stream else { return }
            latestPixelBuffer = pixelBuffer
            latestCachedCGImage = nil
            latestFrameUptime = nowUptime
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        _ = error
        let timerToCancel: DispatchSourceTimer? = streamLock.withLock {
            guard activeStream === stream else { return nil }
            activeStream = nil
            activeStreamKey = nil
            latestPixelBuffer = nil
            latestCachedCGImage = nil
            latestFrameUptime = 0
            let t = idleTeardownTimer
            idleTeardownTimer = nil
            return t
        }
        timerToCancel?.cancel()
    }

    private func currentStreamLifecycleGeneration() -> UInt64 {
        streamLock.withLock { streamGeneration }
    }

    private func stopActiveStreamOnly() {
        let (streamToStop, timerToCancel): (SCStream?, DispatchSourceTimer?) = streamLock.withLock {
            streamGeneration &+= 1
            let s = activeStream
            activeStream = nil
            activeStreamKey = nil
            activeStreamWindowId = nil
            activeStreamDisplayId = nil
            activeStreamTargetFramePt = .zero
            latestPixelBuffer = nil
            latestCachedCGImage = nil
            latestFrameUptime = 0
            let t = idleTeardownTimer
            idleTeardownTimer = nil
            return (s, t)
        }
        timerToCancel?.cancel()
        if let streamToStop {
            Task.detached(priority: .utility) {
                try? await streamToStop.stopCapture()
            }
        }
    }

    private func resetIdleTeardownTimer(expectedGeneration: UInt64? = nil) {
        let timer = DispatchSource.makeTimerSource(queue: streamControlQueue)
        timer.schedule(deadline: .now() + Self.streamIdleTeardownSeconds, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.stopActiveStreamOnly()
        }
        let (installed, previous): (Bool, DispatchSourceTimer?) = streamLock.withLock {
            if let expected = expectedGeneration, streamGeneration != expected {
                return (false, nil)
            }
            guard activeStream != nil else { return (false, nil) }
            let old = idleTeardownTimer
            idleTeardownTimer = timer
            return (true, old)
        }
        if installed {
            previous?.cancel()
            timer.resume()
        } else {
            timer.cancel()
        }
    }

    /// When post-action observation requires pixels strictly newer than `minFrameUptime`, waits up to
    /// `maxWaitMs` (60ms) for the active stream to deliver a fresh `.complete` frame before falling back
    /// to a cold `SCScreenshotManager` capture.
    private func waitForFreshStreamSampleIfNeeded(minFrameUptime: TimeInterval?, maxWaitMs: Double = 60.0) async {
        guard let minUptime = minFrameUptime else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + maxWaitMs / 1000.0
        while ProcessInfo.processInfo.systemUptime < deadline && !Task.isCancelled {
            let (hasStream, latestUptime): (Bool, TimeInterval) = streamLock.withLock {
                (activeStream != nil, latestFrameUptime)
            }
            guard hasStream else { return }
            if latestUptime >= minUptime {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func tryReadWarmWindowFrame(
        pid: Int32,
        requestedWindowId: UInt32?,
        minFrameUptime: TimeInterval? = nil
    ) -> DesktopRawCapturedFrame? {
        let snapshot: (
            key: StreamTargetKey?,
            windowId: UInt32?,
            displayId: UInt32?,
            targetFramePt: CGRect,
            scaleFactor: Double,
            pixelBuffer: CVPixelBuffer?,
            cachedCG: CGImage?,
            frameUptime: TimeInterval,
            hasStream: Bool
        ) = streamLock.withLock {
            (
                activeStreamKey,
                activeStreamWindowId,
                activeStreamDisplayId,
                activeStreamTargetFramePt,
                activeStreamScaleFactor,
                latestPixelBuffer,
                latestCachedCGImage,
                latestFrameUptime,
                activeStream != nil
            )
        }
        guard snapshot.hasStream,
              case .window(let streamWid, let streamPid, _, _)? = snapshot.key,
              streamPid == pid else {
            return nil
        }
        if let reqWid = requestedWindowId, reqWid != streamWid {
            return nil
        }
        if let minUptime = minFrameUptime, snapshot.frameUptime < minUptime {
            return nil
        }
        // Verify live window bounds via lightweight CGWindowList query; invalidate if window disappeared or resized.
        guard let liveBounds = Self.liveCGWindowBounds(windowId: streamWid, pid: pid),
              liveBounds.width >= 32, liveBounds.height >= 32 else {
            stopActiveStreamOnly()
            return nil
        }
        if abs(liveBounds.width - snapshot.targetFramePt.width) > 2.0
            || abs(liveBounds.height - snapshot.targetFramePt.height) > 2.0 {
            stopActiveStreamOnly()
            return nil
        }
        guard let cgImage = materializeCGImage(cachedCG: snapshot.cachedCG, pixelBuffer: snapshot.pixelBuffer) else {
            return nil
        }
        resetIdleTeardownTimer()
        let liveScale = Double(Self.backingScaleForRect(liveBounds))
        let liveDisplayId = Self.activeDisplayID(containing: liveBounds) ?? snapshot.displayId
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let ageSec = snapshot.frameUptime > 0 ? max(0.0, nowUptime - snapshot.frameUptime) : 0.0
        let sampleWallMs = (Date().timeIntervalSince1970 - ageSec) * 1000.0
        return DesktopRawCapturedFrame(
            cgImage: cgImage,
            targetFramePt: liveBounds,
            windowId: streamWid,
            displayId: liveDisplayId,
            scaleFactor: liveScale,
            capturedAtMs: sampleWallMs
        )
    }

    private func tryReadWarmDisplayFrame(
        requestedDisplayId: UInt32?,
        excludedPids: Set<Int32>,
        minFrameUptime: TimeInterval? = nil
    ) -> DesktopRawCapturedFrame? {
        let activeDisplays = Self.activeDisplayBoundsList()
        let cursorPt = CGEvent(source: nil)?.location
        guard let targetDisplay = DesktopDisplayResolver.selectDisplay(
            displays: activeDisplays,
            requestedDisplayId: requestedDisplayId,
            preferredRectPt: nil,
            cursorGlobalPt: cursorPt,
            mainDisplayId: CGMainDisplayID()
        ) else {
            return nil
        }

        let snapshot: (
            key: StreamTargetKey?,
            displayId: UInt32?,
            targetFramePt: CGRect,
            scaleFactor: Double,
            pixelBuffer: CVPixelBuffer?,
            cachedCG: CGImage?,
            frameUptime: TimeInterval,
            hasStream: Bool
        ) = streamLock.withLock {
            (
                activeStreamKey,
                activeStreamDisplayId,
                activeStreamTargetFramePt,
                activeStreamScaleFactor,
                latestPixelBuffer,
                latestCachedCGImage,
                latestFrameUptime,
                activeStream != nil
            )
        }
        guard snapshot.hasStream,
              case .display(let streamDisplayId, let streamExcluded, _, _)? = snapshot.key,
              streamDisplayId == targetDisplay.displayId,
              streamExcluded == excludedPids else {
            return nil
        }
        if let minUptime = minFrameUptime, snapshot.frameUptime < minUptime {
            return nil
        }
        guard abs(targetDisplay.framePt.width - snapshot.targetFramePt.width) <= 2.0,
              abs(targetDisplay.framePt.height - snapshot.targetFramePt.height) <= 2.0 else {
            stopActiveStreamOnly()
            return nil
        }
        guard let cgImage = materializeCGImage(cachedCG: snapshot.cachedCG, pixelBuffer: snapshot.pixelBuffer) else {
            return nil
        }
        resetIdleTeardownTimer()
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let ageSec = snapshot.frameUptime > 0 ? max(0.0, nowUptime - snapshot.frameUptime) : 0.0
        let sampleWallMs = (Date().timeIntervalSince1970 - ageSec) * 1000.0
        return DesktopRawCapturedFrame(
            cgImage: cgImage,
            targetFramePt: targetDisplay.framePt,
            windowId: nil,
            displayId: targetDisplay.displayId,
            scaleFactor: snapshot.scaleFactor,
            capturedAtMs: sampleWallMs
        )
    }

    private func materializeCGImage(cachedCG: CGImage?, pixelBuffer: CVPixelBuffer?) -> CGImage? {
        if let cachedCG {
            return cachedCG
        }
        guard let pixelBuffer else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = CGRect(
            x: 0,
            y: 0,
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer)
        )
        guard extent.width > 0, extent.height > 0,
              let cg = ciContext.createCGImage(ciImage, from: extent) else {
            return nil
        }
        streamLock.withLock {
            if latestPixelBuffer === pixelBuffer {
                latestCachedCGImage = cg
            }
        }
        return cg
    }

    private func ensurePersistentStream(
        key: StreamTargetKey,
        filter: SCContentFilter,
        widthPx: Int,
        heightPx: Int,
        windowId: UInt32?,
        displayId: UInt32?,
        targetFramePt: CGRect,
        scaleFactor: Double,
        expectedLifecycleGen: UInt64
    ) {
        guard !Task.isCancelled else { return }

        enum StreamAction {
            case alreadyActive(UInt64)
            case superseded
            case startNew(oldStream: SCStream?, newGen: UInt64)
        }

        let action: StreamAction = streamLock.withLock {
            guard streamGeneration == expectedLifecycleGen else {
                return .superseded
            }
            if activeStream != nil && activeStreamKey == key {
                return .alreadyActive(streamGeneration)
            }
            streamGeneration &+= 1
            let prev = activeStream
            activeStream = nil
            activeStreamKey = nil
            latestPixelBuffer = nil
            latestCachedCGImage = nil
            latestFrameUptime = 0
            return .startNew(oldStream: prev, newGen: streamGeneration)
        }

        switch action {
        case .superseded:
            return
        case .alreadyActive(let activeGen):
            resetIdleTeardownTimer(expectedGeneration: activeGen)
            return
        case .startNew(let oldStream, let expectedGen):
            Task.detached(priority: .utility) { [weak self] in
                if let oldStream {
                    try? await oldStream.stopCapture()
                }
                guard let self else { return }
                let stillCurrent: Bool = self.streamLock.withLock { self.streamGeneration == expectedGen }
                guard stillCurrent else { return }

                let cfg = SCStreamConfiguration()
                cfg.showsCursor = false
                cfg.scalesToFit = true
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.width = max(2, widthPx)
                cfg.height = max(2, heightPx)
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                cfg.queueDepth = 2

                let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
                do {
                    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
                    let installed: Bool = self.streamLock.withLock {
                        guard self.streamGeneration == expectedGen else { return false }
                        self.activeStream = stream
                        self.activeStreamKey = key
                        self.activeStreamWindowId = windowId
                        self.activeStreamDisplayId = displayId
                        self.activeStreamTargetFramePt = targetFramePt
                        self.activeStreamScaleFactor = scaleFactor
                        return true
                    }
                    guard installed else { return }
                    try await stream.startCapture()

                    // Re-check lifecycle generation AFTER startCapture() completes: if torn down or superseded
                    // mid-startup, stop this orphan stream immediately and NEVER reset the shared idle timer!
                    let postStartCurrent: Bool = self.streamLock.withLock {
                        self.streamGeneration == expectedGen && self.activeStream === stream
                    }
                    if postStartCurrent {
                        self.resetIdleTeardownTimer(expectedGeneration: expectedGen)
                    } else {
                        try? await stream.stopCapture()
                    }
                } catch {
                    self.streamLock.withLock {
                        if self.activeStream === stream {
                            self.activeStream = nil
                            self.activeStreamKey = nil
                        }
                    }
                }
            }
        }
    }

    private static func currentExcludedDisplayPIDs() -> Set<Int32> {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        var out: Set<Int32> = [ownPid]
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid > 0 else { continue }
            if pid == ownPid {
                out.insert(pid)
                continue
            }
            if let ownBundle, !ownBundle.isEmpty, app.bundleIdentifier?.lowercased() == ownBundle {
                out.insert(pid)
                continue
            }
            if DesktopTargetDenylist.isDenied(bundleId: app.bundleIdentifier, appName: app.localizedName) {
                out.insert(pid)
            }
        }
        return out
    }

    private static func activeDisplayBoundsList() -> [DesktopDisplayBoundsInfo] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            let mainId = CGMainDisplayID()
            return [DesktopDisplayBoundsInfo(displayId: mainId, framePt: CGDisplayBounds(mainId))]
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &ids, &displayCount) == .success else {
            let mainId = CGMainDisplayID()
            return [DesktopDisplayBoundsInfo(displayId: mainId, framePt: CGDisplayBounds(mainId))]
        }
        return ids.prefix(Int(displayCount)).map { id in
            DesktopDisplayBoundsInfo(displayId: id, framePt: CGDisplayBounds(id))
        }
    }

    private static func activeDisplayID(containing rect: CGRect) -> UInt32? {
        let displays = activeDisplayBoundsList()
        return DesktopDisplayResolver.selectDisplay(
            displays: displays,
            requestedDisplayId: nil,
            preferredRectPt: rect,
            cursorGlobalPt: nil,
            mainDisplayId: CGMainDisplayID()
        )?.displayId
    }

    private static func resolveSCDisplay(
        from displays: [SCDisplay],
        requestedDisplayId: UInt32?,
        preferredRectPt: CGRect?
    ) -> SCDisplay? {
        let descriptors = displays.map { DesktopDisplayBoundsInfo(displayId: $0.displayID, framePt: $0.frame) }
        let cursorPt = CGEvent(source: nil)?.location
        guard let selected = DesktopDisplayResolver.selectDisplay(
            displays: descriptors,
            requestedDisplayId: requestedDisplayId,
            preferredRectPt: preferredRectPt,
            cursorGlobalPt: cursorPt,
            mainDisplayId: CGMainDisplayID()
        ) else {
            return nil
        }
        return displays.first(where: { $0.displayID == selected.displayId })
    }

    private static func liveCGWindowBounds(windowId: UInt32, pid: Int32) -> CGRect? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]] else {
            return nil
        }
        for info in infoList {
            guard let ownerPid = DesktopIntegerParsing.parsePID(info[kCGWindowOwnerPID as String]),
                  ownerPid == pid else {
                continue
            }
            if let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                return rect
            }
        }
        return nil
    }

    private static let systemExcludedAppNames: Set<String> = [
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

    static var tempFramesDirectoryURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-desktop-frames", isDirectory: true)
    }

    /// Lists non-denied target windows/apps on this Mac, flagging any active human-launched
    /// `LiveMacAppRunner` child process with `isLiveRunnerChild: true`.
    func listTargets(
        deviceId: String,
        liveRunnerTarget: DesktopLiveRunnerTarget?
    ) async -> [[String: Any]] {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        var out: [[String: Any]] = []
        var seenLiveRunnerPid = false

        if CGPreflightScreenCaptureAccess(),
           let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) {
            var candidates: [(entry: [String: Any], isLiveRunner: Bool, onScreen: Bool, area: CGFloat)] = []
            candidates.reserveCapacity(content.windows.count)

            for win in content.windows {
                guard win.windowLayer == 0 else { continue }
                guard let app = win.owningApplication else { continue }
                let pid = app.processID
                guard pid > 0, pid != ownPid else { continue }

                let appName = app.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !appName.isEmpty else { continue }
                if Self.systemExcludedAppNames.contains(appName.lowercased()) { continue }

                let bundleId = app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                if let ownBundle, !ownBundle.isEmpty, bundleId.lowercased() == ownBundle { continue }
                if DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) { continue }

                let frame = win.frame
                guard frame.width >= 100, frame.height >= 80 else { continue }

                let isLiveChild = (liveRunnerTarget?.pid == pid)
                if isLiveChild { seenLiveRunnerPid = true }

                var dict: [String: Any] = [
                    "deviceId": deviceId,
                    "appName": appName,
                    "pid": Int(pid),
                    "windowId": Int(win.windowID)
                ]
                if !bundleId.isEmpty {
                    dict["bundleId"] = bundleId
                }
                let trimmedTitle = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedTitle.isEmpty {
                    dict["windowTitle"] = String(trimmedTitle.prefix(200))
                }
                if isLiveChild {
                    dict["isLiveRunnerChild"] = true
                }
                candidates.append((dict, isLiveChild, win.isOnScreen, frame.width * frame.height))
            }

            candidates.sort { lhs, rhs in
                if lhs.isLiveRunner != rhs.isLiveRunner { return lhs.isLiveRunner }
                if lhs.onScreen != rhs.onScreen { return lhs.onScreen }
                return lhs.area > rhs.area
            }
            out = candidates.map { $0.entry }
        } else {
            // Fallback when Screen Recording isn't granted yet: expose non-denied regular GUI apps.
            for app in NSWorkspace.shared.runningApplications {
                guard app.activationPolicy == .regular else { continue }
                let pid = app.processIdentifier
                guard pid > 0, pid != ownPid else { continue }
                let appName = (app.localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !appName.isEmpty else { continue }
                let bundleId = (app.bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let ownBundle, !ownBundle.isEmpty, bundleId.lowercased() == ownBundle { continue }
                if DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) { continue }

                let isLiveChild = (liveRunnerTarget?.pid == pid)
                if isLiveChild { seenLiveRunnerPid = true }

                var dict: [String: Any] = [
                    "deviceId": deviceId,
                    "appName": appName,
                    "pid": Int(pid)
                ]
                if !bundleId.isEmpty {
                    dict["bundleId"] = bundleId
                }
                if isLiveChild {
                    dict["isLiveRunnerChild"] = true
                }
                out.append(dict)
            }
        }

        // Always surface an active human-launched LiveMacAppRunner child if not already enumerated.
        if let runner = liveRunnerTarget,
           runner.pid > 0,
           runner.pid != ownPid,
           !seenLiveRunnerPid {
            let running = NSRunningApplication(processIdentifier: runner.pid)
            let bundleId = running?.bundleIdentifier
            let appName = (running?.localizedName ?? runner.appName).trimmingCharacters(in: .whitespacesAndNewlines)
            if !appName.isEmpty && !DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) {
                var dict: [String: Any] = [
                    "deviceId": deviceId,
                    "appName": appName,
                    "pid": Int(runner.pid),
                    "isLiveRunnerChild": true
                ]
                if let bundleId, !bundleId.isEmpty {
                    dict["bundleId"] = bundleId
                }
                if let wid = runner.windowId, wid > 0 {
                    dict["windowId"] = Int(wid)
                }
                if let title = runner.windowTitle, !title.isEmpty {
                    dict["windowTitle"] = title
                }
                out.insert(dict, at: 0)
            }
        }

        return out
    }

    /// Captures a bounded overview JPEG (<= 1280px wide) or a cropped lossless 1:1 Retina PNG for
    /// the granted `(pid, optional windowId)` and writes it atomically to an owner-only `0600` temp file
    /// strictly `<= 1,500,000` bytes. Reuses the persistent change-gated `SCStream` cache on warm
    /// non-cropped captures (`<15ms`) and falls back gracefully to `SCScreenshotManager` on cold/cropped frames.
    func captureImage(
        pid: Int32,
        windowId: UInt32?,
        bundleId: String?,
        appName: String?,
        cropRectPt: CGRect? = nil,
        displayId: UInt32? = nil,
        minFrameUptime: TimeInterval? = nil
    ) async throws -> DesktopCapturedImageFile {
        _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)
        try DesktopAXInspector.assertNotSecureInput()

        guard CGPreflightScreenCaptureAccess() else {
            throw DesktopAXError(
                status: 403,
                code: "screen_recording_denied",
                message: "Screen Recording permission is required to capture macOS app windows."
            )
        }

        let startLifecycleGen = currentStreamLifecycleGeneration()

        // Fast path (<15ms): reuse warm GPU-backed SCStream frame when no cropRect zoom is requested.
        if cropRectPt == nil {
            await waitForFreshStreamSampleIfNeeded(minFrameUptime: minFrameUptime)
            if let warm = tryReadWarmWindowFrame(pid: pid, requestedWindowId: windowId, minFrameUptime: minFrameUptime) {
                try DesktopAXInspector.assertNotSecureInput()
                guard let encoded = Self.encodeWithinByteBudget(
                    image: warm.cgImage,
                    preferPNG: false,
                    maxBytes: Self.maxEncodedImageBytes
                ) else {
                    throw DesktopAXError(
                        status: 413,
                        code: "image_too_large",
                        message: "Captured frame exceeded ephemeral image size limit (\(Self.maxEncodedImageBytes) bytes)."
                    )
                }
                let path = try Self.writeOwnerOnlyTempImage(data: encoded.data, ext: encoded.ext)
                return DesktopCapturedImageFile(
                    imagePath: path,
                    mimeType: encoded.mimeType,
                    width: encoded.width,
                    height: encoded.height,
                    windowId: warm.windowId,
                    displayId: warm.displayId,
                    scaleFactor: warm.scaleFactor,
                    windowFramePt: warm.targetFramePt,
                    rawCGImage: warm.cgImage,
                    capturedAtMs: warm.capturedAtMs
                )
            }
        }

        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)

        // Match exact windowId when specified, else pick the largest on-screen normal window for pid.
        let pidWindows = content.windows.filter { win in
            win.owningApplication?.processID == pid && win.windowLayer == 0 && win.frame.width >= 32 && win.frame.height >= 32
        }

        let selectedWindow: SCWindow?
        if let requestedWid = windowId {
            selectedWindow = pidWindows.first(where: { $0.windowID == requestedWid })
            if selectedWindow == nil {
                throw DesktopAXError(
                    status: 404,
                    code: "window_not_found",
                    message: "Granted window \(requestedWid) for PID \(pid) is no longer available."
                )
            }
        } else {
            selectedWindow = pidWindows.sorted { lhs, rhs in
                if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
                return (lhs.frame.width * lhs.frame.height) > (rhs.frame.width * rhs.frame.height)
            }.first
        }

        let filter: SCContentFilter
        let targetFramePt: CGRect
        let resolvedWindowId: UInt32?
        let resolvedDisplayId: UInt32?

        if let scWin = selectedWindow {
            if let owner = scWin.owningApplication,
               DesktopTargetDenylist.isDenied(bundleId: owner.bundleIdentifier, appName: owner.applicationName) {
                throw DesktopAXError(status: 403, code: "target_denied", message: "Target app is permanently denied.")
            }
            filter = SCContentFilter(desktopIndependentWindow: scWin)
            targetFramePt = scWin.frame
            resolvedWindowId = scWin.windowID
            resolvedDisplayId = Self.resolveSCDisplay(
                from: content.displays,
                requestedDisplayId: nil,
                preferredRectPt: scWin.frame
            )?.displayID ?? CGMainDisplayID()
        } else if let scApp = content.applications.first(where: { $0.processID == pid }),
                  let targetDisplay = Self.resolveSCDisplay(
                    from: content.displays,
                    requestedDisplayId: displayId,
                    preferredRectPt: cropRectPt
                  ) {
            if DesktopTargetDenylist.isDenied(bundleId: scApp.bundleIdentifier, appName: scApp.applicationName) {
                throw DesktopAXError(status: 403, code: "target_denied", message: "Target app is permanently denied.")
            }
            filter = SCContentFilter(display: targetDisplay, including: [scApp], exceptingWindows: [])
            targetFramePt = targetDisplay.frame
            resolvedWindowId = nil
            resolvedDisplayId = targetDisplay.displayID
        } else {
            throw DesktopAXError(
                status: 404,
                code: "target_not_found",
                message: "No capturable window or running application found for PID \(pid)."
            )
        }

        let backingScale = Self.backingScaleForRect(targetFramePt)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.scalesToFit = true

        let nativeW = max(1, Int((targetFramePt.width * backingScale).rounded()))
        let nativeH = max(1, Int((targetFramePt.height * backingScale).rounded()))

        if cropRectPt != nil {
            config.width = min(4096, nativeW)
            config.height = min(4096, nativeH)
        } else {
            if nativeW > Self.maxOverviewWidthPx {
                let ratio = Double(Self.maxOverviewWidthPx) / Double(nativeW)
                config.width = Self.maxOverviewWidthPx
                config.height = max(1, Int((Double(nativeH) * ratio).rounded()))
            } else {
                config.width = nativeW
                config.height = nativeH
            }
        }

        // Revalidate Secure Event Input immediately before capturing pixels!
        try DesktopAXInspector.assertNotSecureInput()

        let capturedCG: CGImage
        do {
            capturedCG = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw DesktopAXError(
                status: 502,
                code: "capture_failed",
                message: "ScreenCaptureKit capture failed: \(error.localizedDescription)"
            )
        }

        // Revalidate Secure Event Input right after capture before writing anything to disk.
        try DesktopAXInspector.assertNotSecureInput()
        let capturedWallMs = Date().timeIntervalSince1970 * 1000.0

        // Warm persistent SCStream asynchronously for subsequent <15ms non-crop captures (only if not torn down!).
        if cropRectPt == nil, let wid = resolvedWindowId {
            ensurePersistentStream(
                key: .window(windowId: wid, pid: pid, widthPx: config.width, heightPx: config.height),
                filter: filter,
                widthPx: config.width,
                heightPx: config.height,
                windowId: wid,
                displayId: resolvedDisplayId,
                targetFramePt: targetFramePt,
                scaleFactor: Double(backingScale),
                expectedLifecycleGen: startLifecycleGen
            )
        }

        let finalImage: CGImage
        let preferPNG: Bool
        let effectiveFramePt: CGRect
        if let cropPt = cropRectPt {
            guard cropPt.origin.x.isFinite,
                  cropPt.origin.y.isFinite,
                  cropPt.width.isFinite,
                  cropPt.height.isFinite,
                  cropPt.width >= 1.0,
                  cropPt.height >= 1.0 else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_crop_rect",
                    message: "Requested cropRect must specify finite global Quartz origin and positive dimensions."
                )
            }
            // Host contract defines `cropRect` strictly in global Quartz coordinates: intersect cleanly
            // with `targetFramePt` so partial edge overlaps preserve exact clipped width/height and
            // non-overlapping crops fail closed with 400 invalid_crop_rect.
            let clippedGlobal = targetFramePt.intersection(cropPt)
            guard !clippedGlobal.isNull,
                  clippedGlobal.width >= 1.0,
                  clippedGlobal.height >= 1.0 else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_crop_rect",
                    message: "Requested cropRect lies outside the target window bounds."
                )
            }
            let scaleX = CGFloat(capturedCG.width) / max(1, targetFramePt.width)
            let scaleY = CGFloat(capturedCG.height) / max(1, targetFramePt.height)
            let localOriginX = clippedGlobal.origin.x - targetFramePt.origin.x
            let localOriginY = clippedGlobal.origin.y - targetFramePt.origin.y
            let cropPx = CGRect(
                x: max(0, (localOriginX * scaleX).rounded(.down)),
                y: max(0, (localOriginY * scaleY).rounded(.down)),
                width: max(1, (clippedGlobal.width * scaleX).rounded(.up)),
                height: max(1, (clippedGlobal.height * scaleY).rounded(.up))
            ).intersection(CGRect(x: 0, y: 0, width: capturedCG.width, height: capturedCG.height))

            guard !cropPx.isNull,
                  cropPx.width >= 1,
                  cropPx.height >= 1,
                  let cropped = capturedCG.cropping(to: cropPx) else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_crop_rect",
                    message: "Requested cropRect could not be cropped within the captured window image."
                )
            }
            finalImage = cropped
            effectiveFramePt = clippedGlobal
            preferPNG = true
        } else {
            finalImage = capturedCG
            effectiveFramePt = targetFramePt
            preferPNG = false
        }

        guard let encoded = Self.encodeWithinByteBudget(
            image: finalImage,
            preferPNG: preferPNG,
            maxBytes: Self.maxEncodedImageBytes
        ) else {
            throw DesktopAXError(
                status: 413,
                code: "image_too_large",
                message: "Captured frame exceeded ephemeral image size limit (\(Self.maxEncodedImageBytes) bytes)."
            )
        }

        let path = try Self.writeOwnerOnlyTempImage(data: encoded.data, ext: encoded.ext)
        return DesktopCapturedImageFile(
            imagePath: path,
            mimeType: encoded.mimeType,
            width: encoded.width,
            height: encoded.height,
            windowId: resolvedWindowId,
            displayId: resolvedDisplayId,
            scaleFactor: Double(backingScale),
            windowFramePt: effectiveFramePt,
            rawCGImage: finalImage,
            capturedAtMs: capturedWallMs
        )
    }

    /// Captures the target display for explicit-opt-in `Desktop` posture (supporting explicit `displayId`,
    /// `cropRectPt` display, cursor display, or main display fallback) while masking out Superspace
    /// itself AND every permanently denied application (`DesktopTargetDenylist`) at the WindowServer
    /// `SCContentFilter` level.
    func captureDesktopDisplayImage(
        cropRectPt: CGRect? = nil,
        displayId: UInt32? = nil,
        minFrameUptime: TimeInterval? = nil
    ) async throws -> DesktopCapturedImageFile {
        try DesktopAXInspector.assertNotSecureInput()
        guard CGPreflightScreenCaptureAccess() else {
            throw DesktopAXError(
                status: 403,
                code: "screen_recording_denied",
                message: "Screen Recording permission is required to capture the desktop display."
            )
        }

        let startLifecycleGen = currentStreamLifecycleGeneration()
        let excludedPIDsNow = Self.currentExcludedDisplayPIDs()

        // Fast path (<15ms): reuse warm GPU-backed SCStream frame when no cropRect zoom is requested
        // and the set of excluded (Superspace + denied) PIDs has not changed.
        if cropRectPt == nil {
            await waitForFreshStreamSampleIfNeeded(minFrameUptime: minFrameUptime)
            if let warm = tryReadWarmDisplayFrame(
                requestedDisplayId: displayId,
                excludedPids: excludedPIDsNow,
                minFrameUptime: minFrameUptime
            ) {
                try DesktopAXInspector.assertNotSecureInput()
                guard let encoded = Self.encodeWithinByteBudget(
                    image: warm.cgImage,
                    preferPNG: false,
                    maxBytes: Self.maxEncodedImageBytes
                ) else {
                    throw DesktopAXError(
                        status: 413,
                        code: "image_too_large",
                        message: "Captured desktop frame exceeded ephemeral image size limit (\(Self.maxEncodedImageBytes) bytes)."
                    )
                }
                let path = try Self.writeOwnerOnlyTempImage(data: encoded.data, ext: encoded.ext)
                return DesktopCapturedImageFile(
                    imagePath: path,
                    mimeType: encoded.mimeType,
                    width: encoded.width,
                    height: encoded.height,
                    windowId: nil,
                    displayId: warm.displayId,
                    scaleFactor: warm.scaleFactor,
                    windowFramePt: warm.targetFramePt,
                    rawCGImage: warm.cgImage,
                    capturedAtMs: warm.capturedAtMs
                )
            }
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let targetDisplay = Self.resolveSCDisplay(
            from: content.displays,
            requestedDisplayId: displayId,
            preferredRectPt: cropRectPt
        ) else {
            throw DesktopAXError(
                status: 404,
                code: "display_not_found",
                message: displayId != nil
                    ? "Requested display \(displayId!) is not active for Desktop posture observation."
                    : "No active display available for Desktop posture observation."
            )
        }

        let ownPid = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        let excludedApps = content.applications.filter { app in
            if app.processID == ownPid { return true }
            if let ownBundle, !ownBundle.isEmpty, app.bundleIdentifier.lowercased() == ownBundle { return true }
            return DesktopTargetDenylist.isDenied(bundleId: app.bundleIdentifier, appName: app.applicationName)
        }

        let filter = SCContentFilter(
            display: targetDisplay,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )
        let targetFramePt = targetDisplay.frame
        if let cropPt = cropRectPt {
            guard cropPt.origin.x.isFinite,
                  cropPt.origin.y.isFinite,
                  cropPt.width.isFinite,
                  cropPt.height.isFinite,
                  cropPt.width >= 1.0,
                  cropPt.height >= 1.0,
                  targetFramePt.contains(cropPt) else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_crop_rect",
                    message: "Requested cropRect is invalid or lies outside the display bounds."
                )
            }
        }
        let backingScale = Self.backingScaleForRect(targetFramePt)

        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.scalesToFit = true

        let nativeW = max(1, Int((targetFramePt.width * backingScale).rounded()))
        let nativeH = max(1, Int((targetFramePt.height * backingScale).rounded()))
        if cropRectPt != nil {
            config.width = min(4096, nativeW)
            config.height = min(4096, nativeH)
        } else if nativeW > Self.maxOverviewWidthPx {
            let ratio = Double(Self.maxOverviewWidthPx) / Double(nativeW)
            config.width = Self.maxOverviewWidthPx
            config.height = max(1, Int((Double(nativeH) * ratio).rounded()))
        } else {
            config.width = nativeW
            config.height = nativeH
        }

        try DesktopAXInspector.assertNotSecureInput()
        let capturedCG: CGImage
        do {
            capturedCG = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw DesktopAXError(
                status: 502,
                code: "capture_failed",
                message: "ScreenCaptureKit desktop display capture failed: \(error.localizedDescription)"
            )
        }
        try DesktopAXInspector.assertNotSecureInput()
        let capturedWallMs = Date().timeIntervalSince1970 * 1000.0

        if cropRectPt == nil {
            let streamExcluded = Set(excludedApps.map { $0.processID }).union(excludedPIDsNow)
            ensurePersistentStream(
                key: .display(
                    displayId: targetDisplay.displayID,
                    excludedPids: streamExcluded,
                    widthPx: config.width,
                    heightPx: config.height
                ),
                filter: filter,
                widthPx: config.width,
                heightPx: config.height,
                windowId: nil,
                displayId: targetDisplay.displayID,
                targetFramePt: targetFramePt,
                scaleFactor: Double(backingScale),
                expectedLifecycleGen: startLifecycleGen
            )
        }

        let finalImage: CGImage
        let preferPNG: Bool
        let effectiveFramePt: CGRect
        if let cropPt = cropRectPt {
            let scaleX = CGFloat(capturedCG.width) / max(1, targetFramePt.width)
            let scaleY = CGFloat(capturedCG.height) / max(1, targetFramePt.height)
            let localOriginX = cropPt.origin.x - targetFramePt.origin.x
            let localOriginY = cropPt.origin.y - targetFramePt.origin.y
            guard localOriginX >= 0, localOriginY >= 0 else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_crop_rect",
                    message: "Requested cropRect origin lies outside the display bounds."
                )
            }
            let rawCropPx = CGRect(
                x: (localOriginX * scaleX).rounded(.down),
                y: (localOriginY * scaleY).rounded(.down),
                width: (cropPt.width * scaleX).rounded(.up),
                height: (cropPt.height * scaleY).rounded(.up)
            )
            let imageBounds = CGRect(x: 0, y: 0, width: capturedCG.width, height: capturedCG.height)
            guard imageBounds.contains(rawCropPx),
                  rawCropPx.width >= 1,
                  rawCropPx.height >= 1,
                  let cropped = capturedCG.cropping(to: rawCropPx) else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_crop_rect",
                    message: "Requested cropRect could not be cropped within the captured display image."
                )
            }
            finalImage = cropped
            effectiveFramePt = cropPt
            preferPNG = true
        } else {
            finalImage = capturedCG
            effectiveFramePt = targetFramePt
            preferPNG = false
        }

        guard let encoded = Self.encodeWithinByteBudget(
            image: finalImage,
            preferPNG: preferPNG,
            maxBytes: Self.maxEncodedImageBytes
        ) else {
            throw DesktopAXError(
                status: 413,
                code: "image_too_large",
                message: "Captured desktop frame exceeded ephemeral image size limit (\(Self.maxEncodedImageBytes) bytes)."
            )
        }

        let path = try Self.writeOwnerOnlyTempImage(data: encoded.data, ext: encoded.ext)
        return DesktopCapturedImageFile(
            imagePath: path,
            mimeType: encoded.mimeType,
            width: encoded.width,
            height: encoded.height,
            windowId: nil,
            displayId: targetDisplay.displayID,
            scaleFactor: Double(backingScale),
            windowFramePt: effectiveFramePt,
            rawCGImage: finalImage,
            capturedAtMs: capturedWallMs
        )
    }

    // MARK: - Phase 4: Masked Raw Capture (Vision OCR) & Mobile Peek JPEG (`<= 256 KB`)

    /// Captures a masked in-memory `CGImage` for either a scoped window/app or the resolved display,
    /// enforcing `DesktopTargetDenylist`, `SCContentFilter` exclusion of Superspace & denied apps,
    /// and pre-/post-capture `IsSecureEventInputEnabled()` fail-closed checks.
    func captureMaskedCGImage(
        pid: Int32?,
        windowId: UInt32?,
        bundleId: String?,
        appName: String?,
        posture: String,
        maxWidthPx: Int = DesktopObserver.maxOverviewWidthPx,
        displayId: UInt32? = nil
    ) async throws -> DesktopRawCapturedFrame {
        try DesktopAXInspector.assertNotSecureInput()
        guard CGPreflightScreenCaptureAccess() else {
            throw DesktopAXError(
                status: 403,
                code: "screen_recording_denied",
                message: "Screen Recording permission is required to capture macOS windows or displays."
            )
        }

        let normPosture = posture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isDisplayScope = (normPosture == "desktop" || normPosture == "guide")
            && (pid == nil || pid == 0)
            && windowId == nil

        // Fast path: reuse warm persistent SCStream frame when available.
        if isDisplayScope {
            let excludedNow = Self.currentExcludedDisplayPIDs()
            if let warm = tryReadWarmDisplayFrame(requestedDisplayId: displayId, excludedPids: excludedNow) {
                try DesktopAXInspector.assertNotSecureInput()
                return warm
            }
        } else {
            let resolvedPid = try DesktopAXInspector.resolveTargetPID(explicitPid: pid, windowId: windowId)
            _ = try DesktopAXInspector.validateTargetAllowed(pid: resolvedPid, bundleId: bundleId, appName: appName)
            if let warm = tryReadWarmWindowFrame(pid: resolvedPid, requestedWindowId: windowId) {
                try DesktopAXInspector.assertNotSecureInput()
                return warm
            }
        }

        let filter: SCContentFilter
        let targetFramePt: CGRect
        let resolvedWindowId: UInt32?
        let resolvedDisplayId: UInt32?

        if isDisplayScope {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let targetDisplay = Self.resolveSCDisplay(
                from: content.displays,
                requestedDisplayId: displayId,
                preferredRectPt: nil
            ) else {
                throw DesktopAXError(
                    status: 404,
                    code: "display_not_found",
                    message: displayId != nil
                        ? "Requested display \(displayId!) is not active for capture."
                        : "No active display available for capture."
                )
            }
            let ownPid = ProcessInfo.processInfo.processIdentifier
            let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
            let excludedApps = content.applications.filter { app in
                if app.processID == ownPid { return true }
                if let ownBundle, !ownBundle.isEmpty, app.bundleIdentifier.lowercased() == ownBundle { return true }
                return DesktopTargetDenylist.isDenied(bundleId: app.bundleIdentifier, appName: app.applicationName)
            }
            filter = SCContentFilter(
                display: targetDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
            targetFramePt = targetDisplay.frame
            resolvedWindowId = nil
            resolvedDisplayId = targetDisplay.displayID
        } else {
            let resolvedPid = try DesktopAXInspector.resolveTargetPID(explicitPid: pid, windowId: windowId)
            _ = try DesktopAXInspector.validateTargetAllowed(pid: resolvedPid, bundleId: bundleId, appName: appName)

            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            let pidWindows = content.windows.filter { win in
                win.owningApplication?.processID == resolvedPid && win.windowLayer == 0 && win.frame.width >= 32 && win.frame.height >= 32
            }

            let selectedWindow: SCWindow?
            if let requestedWid = windowId {
                selectedWindow = pidWindows.first(where: { $0.windowID == requestedWid })
                if selectedWindow == nil {
                    throw DesktopAXError(
                        status: 404,
                        code: "window_not_found",
                        message: "Granted window \(requestedWid) for PID \(resolvedPid) is no longer available."
                    )
                }
            } else {
                selectedWindow = pidWindows.sorted { lhs, rhs in
                    if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
                    return (lhs.frame.width * lhs.frame.height) > (rhs.frame.width * rhs.frame.height)
                }.first
            }

            if let scWin = selectedWindow {
                if let owner = scWin.owningApplication,
                   DesktopTargetDenylist.isDenied(bundleId: owner.bundleIdentifier, appName: owner.applicationName) {
                    throw DesktopAXError(status: 403, code: "target_denied", message: "Target app is permanently denied.")
                }
                filter = SCContentFilter(desktopIndependentWindow: scWin)
                targetFramePt = scWin.frame
                resolvedWindowId = scWin.windowID
                resolvedDisplayId = Self.resolveSCDisplay(
                    from: content.displays,
                    requestedDisplayId: nil,
                    preferredRectPt: scWin.frame
                )?.displayID ?? CGMainDisplayID()
            } else if let scApp = content.applications.first(where: { $0.processID == resolvedPid }),
                      let targetDisplay = Self.resolveSCDisplay(
                        from: content.displays,
                        requestedDisplayId: displayId,
                        preferredRectPt: nil
                      ) {
                if DesktopTargetDenylist.isDenied(bundleId: scApp.bundleIdentifier, appName: scApp.applicationName) {
                    throw DesktopAXError(status: 403, code: "target_denied", message: "Target app is permanently denied.")
                }
                filter = SCContentFilter(display: targetDisplay, including: [scApp], exceptingWindows: [])
                targetFramePt = targetDisplay.frame
                resolvedWindowId = nil
                resolvedDisplayId = targetDisplay.displayID
            } else {
                throw DesktopAXError(
                    status: 404,
                    code: "target_not_found",
                    message: "No capturable window or running application found for PID \(resolvedPid)."
                )
            }
        }

        let backingScale = Self.backingScaleForRect(targetFramePt)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.scalesToFit = true

        let nativeW = max(1, Int((targetFramePt.width * backingScale).rounded()))
        let nativeH = max(1, Int((targetFramePt.height * backingScale).rounded()))
        let scaled = DesktopPeekSizing.scaledDimensions(
            sourceWidthPx: nativeW,
            sourceHeightPx: nativeH,
            maxWidthPx: max(64, maxWidthPx)
        )
        config.width = scaled.widthPx
        config.height = scaled.heightPx

        try DesktopAXInspector.assertNotSecureInput()
        let capturedCG: CGImage
        do {
            capturedCG = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw DesktopAXError(
                status: 502,
                code: "capture_failed",
                message: "ScreenCaptureKit capture failed: \(error.localizedDescription)"
            )
        }
        try DesktopAXInspector.assertNotSecureInput()

        return DesktopRawCapturedFrame(
            cgImage: capturedCG,
            targetFramePt: targetFramePt,
            windowId: resolvedWindowId,
            displayId: resolvedDisplayId,
            scaleFactor: Double(backingScale),
            capturedAtMs: Date().timeIntervalSince1970 * 1000.0
        )
    }

    /// Captures a masked, mobile-friendly JPEG strictly bounded to `<= maxBytes` (default `256 KB` /
    /// `262_144` bytes) via `DesktopPeekSizing`, honoring `SCContentFilter` exclusions of Superspace &
    /// denied apps and `IsSecureEventInputEnabled()` fail-closed checks, and writes it atomically to an
    /// owner-only `0600` ephemeral temp file.
    func capturePeekJPEG(
        pid: Int32?,
        windowId: UInt32?,
        bundleId: String?,
        appName: String?,
        posture: String,
        maxBytes: Int? = nil,
        displayId: UInt32? = nil
    ) async throws -> DesktopPeekCapturedFile {
        let budget = DesktopPeekSizing.clampMaxBytes(maxBytes)
        let raw = try await captureMaskedCGImage(
            pid: pid,
            windowId: windowId,
            bundleId: bundleId,
            appName: appName,
            posture: posture,
            maxWidthPx: DesktopPeekSizing.defaultMaxWidthPx,
            displayId: displayId
        )

        let plan = DesktopPeekSizing.planEncoding(
            sourceWidthPx: raw.cgImage.width,
            sourceHeightPx: raw.cgImage.height,
            maxBytes: budget
        )

        var lastDimKey: String? = nil
        var cachedScaled: CGImage = raw.cgImage
        var encoded: EncodedImageResult? = nil

        for step in plan.steps {
            let dimKey = "\(step.widthPx)x\(step.heightPx)"
            if dimKey != lastDimKey {
                if step.widthPx == raw.cgImage.width && step.heightPx == raw.cgImage.height {
                    cachedScaled = raw.cgImage
                } else if let resized = Self.resizeImage(raw.cgImage, width: step.widthPx, height: step.heightPx) {
                    cachedScaled = resized
                } else {
                    continue
                }
                lastDimKey = dimKey
            }
            if let jpg = Self.encodeImage(cachedScaled, type: UTType.jpeg.identifier, quality: step.jpegQuality),
               jpg.count <= plan.maxBytes {
                encoded = EncodedImageResult(
                    data: jpg,
                    mimeType: "image/jpeg",
                    ext: "jpg",
                    width: cachedScaled.width,
                    height: cachedScaled.height
                )
                break
            }
        }

        guard let finalEncoded = encoded,
              finalEncoded.data.count <= DesktopPeekSizing.maxAllowedBytes else {
            throw DesktopAXError(
                status: 413,
                code: "image_too_large",
                message: "Peek frame exceeded mobile JPEG budget (\(plan.maxBytes) bytes)."
            )
        }

        // Revalidate Secure Event Input immediately before writing ephemeral file.
        try DesktopAXInspector.assertNotSecureInput()
        let path = try Self.writeOwnerOnlyTempImage(data: finalEncoded.data, ext: "jpg")
        let frameId = "peek-\(UUID().uuidString.lowercased().prefix(12))"

        return DesktopPeekCapturedFile(
            frameId: frameId,
            imagePath: path,
            mimeType: "image/jpeg",
            bytes: finalEncoded.data.count,
            width: finalEncoded.width,
            height: finalEncoded.height,
            windowId: raw.windowId,
            displayId: raw.displayId,
            scaleFactor: raw.scaleFactor
        )
    }

    // MARK: - Ephemeral Temp File Cleanup & Orphan Sweep

    /// Safely unlinks an ephemeral screenshot file if it resides inside `ss-desktop-frames/`.
    static func unlinkTempImageIfPresent(_ path: String?) {
        guard let path, !path.isEmpty else { return }
        let dirPrefix = tempFramesDirectoryURL.path + "/"
        guard path.hasPrefix(dirPrefix) else { return }
        _ = Darwin.unlink(path)
    }

    /// Sweeps orphaned regular owner-only files older than `olderThanSeconds` inside `ss-desktop-frames/`.
    static func sweepOrphanedTempImages(olderThanSeconds: TimeInterval = orphanMaxAgeSeconds, force: Bool = false) {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let shouldRun: Bool = sweepLock.withLock {
            if !force && (nowUptime - lastSweepUptime) < 30.0 {
                return false
            }
            lastSweepUptime = nowUptime
            return true
        }
        guard shouldRun else { return }

        let dirPath = tempFramesDirectoryURL.path
        let uid = getuid()
        var dirSt = stat()
        guard lstat(dirPath, &dirSt) == 0,
              (dirSt.st_mode & S_IFMT) == S_IFDIR,
              dirSt.st_uid == uid else {
            return
        }

        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
            return
        }
        let cutoff = time(nil) - Int(max(1.0, olderThanSeconds))
        for name in entries {
            let fullPath = tempFramesDirectoryURL.appendingPathComponent(name).path
            var st = stat()
            guard lstat(fullPath, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == uid else {
                continue
            }
            if st.st_mtimespec.tv_sec <= cutoff {
                _ = Darwin.unlink(fullPath)
            }
        }
    }

    // MARK: - Private Encoding & Atomic 0600 File Handoff

    private static func backingScaleForRect(_ rect: CGRect) -> CGFloat {
        let screens = NSScreen.screens
        if let primary = screens.first {
            let primaryMaxY = primary.frame.maxY
            let midX = rect.midX
            let appKitMidY = primaryMaxY - rect.midY
            let pt = NSPoint(x: midX, y: appKitMidY)
            if let match = screens.first(where: { $0.frame.contains(pt) }) {
                return max(1.0, match.backingScaleFactor)
            }
            return max(1.0, primary.backingScaleFactor)
        }
        return 2.0
    }

    private struct EncodedImageResult {
        let data: Data
        let mimeType: String
        let ext: String
        let width: Int
        let height: Int
    }

    /// Encodes `image` strictly `<= maxBytes` (`1,500,000` bytes), stepping down JPEG quality and
    /// gracefully downscaling if needed so post-action screenshots never fail with Host 413.
    private static func encodeWithinByteBudget(
        image: CGImage,
        preferPNG: Bool,
        maxBytes: Int
    ) -> EncodedImageResult? {
        if preferPNG,
           let png = encodeImage(image, type: UTType.png.identifier, quality: nil),
           png.count <= maxBytes {
            return EncodedImageResult(data: png, mimeType: "image/png", ext: "png", width: image.width, height: image.height)
        }

        let scales: [Double] = [1.0, 0.75, 0.55, 0.40]
        let qualities: [Double] = [0.80, 0.65, 0.50, 0.36]

        for scale in scales {
            let candidate: CGImage
            if scale >= 0.999 {
                candidate = image
            } else {
                guard let scaled = downscaleImage(image, factor: scale) else { continue }
                candidate = scaled
            }
            for q in qualities {
                if let jpg = encodeImage(candidate, type: UTType.jpeg.identifier, quality: q),
                   jpg.count <= maxBytes {
                    return EncodedImageResult(
                        data: jpg,
                        mimeType: "image/jpeg",
                        ext: "jpg",
                        width: candidate.width,
                        height: candidate.height
                    )
                }
            }
        }
        return nil
    }

    private static func downscaleImage(_ image: CGImage, factor: Double) -> CGImage? {
        let newW = max(64, Int((Double(image.width) * factor).rounded()))
        let newH = max(64, Int((Double(image.height) * factor).rounded()))
        return resizeImage(image, width: newW, height: newH)
    }

    private static func resizeImage(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let newW = max(1, width)
        let newH = max(1, height)
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage()
    }

    private static func encodeImage(_ image: CGImage, type: String, quality: Double?) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, type as CFString, 1, nil) else {
            return nil
        }
        if let quality {
            let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
            CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        } else {
            CGImageDestinationAddImage(dest, image, nil)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Writes image bytes atomically to an owner-only `0600` regular file inside `0700`
    /// `NSTemporaryDirectory()/ss-desktop-frames/`. Rejects any symlink along the leaf directory/file.
    static func writeOwnerOnlyTempImage(data: Data, ext: String) throws -> String {
        sweepOrphanedTempImages(olderThanSeconds: orphanMaxAgeSeconds, force: false)

        let dirURL = tempFramesDirectoryURL
        let dirPath = dirURL.path
        let uid = getuid()

        var dirSt = stat()
        if lstat(dirPath, &dirSt) == 0 {
            guard (dirSt.st_mode & S_IFMT) == S_IFDIR, dirSt.st_uid == uid else {
                throw DesktopAXError(
                    status: 500,
                    code: "temp_dir_unsafe",
                    message: "Ephemeral desktop frame directory failed owner/type verification."
                )
            }
            _ = Darwin.chmod(dirPath, 0o700)
        } else {
            guard Darwin.mkdir(dirPath, 0o700) == 0 || errno == EEXIST else {
                throw DesktopAXError(
                    status: 500,
                    code: "temp_dir_create_failed",
                    message: "Failed to create ephemeral desktop frame directory."
                )
            }
            var createdSt = stat()
            guard lstat(dirPath, &createdSt) == 0,
                  (createdSt.st_mode & S_IFMT) == S_IFDIR,
                  createdSt.st_uid == uid else {
                throw DesktopAXError(
                    status: 500,
                    code: "temp_dir_unsafe",
                    message: "Created ephemeral desktop frame directory failed owner/type verification."
                )
            }
            _ = Darwin.chmod(dirPath, 0o700)
        }

        let token = UUID().uuidString.lowercased()
        let tmpPath = dirURL.appendingPathComponent(".tmp-\(token).\(ext)").path
        let finalPath = dirURL.appendingPathComponent("frame-\(token).\(ext)").path

        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw DesktopAXError(
                status: 500,
                code: "temp_file_create_failed",
                message: "Failed to create ephemeral 0600 frame file."
            )
        }

        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeOK = false
                    break
                }
            }
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        _ = Darwin.close(fd)

        guard writeOK else {
            _ = Darwin.unlink(tmpPath)
            throw DesktopAXError(
                status: 500,
                code: "temp_file_write_failed",
                message: "Failed to write ephemeral frame bytes."
            )
        }

        guard Darwin.rename(tmpPath, finalPath) == 0 else {
            _ = Darwin.unlink(tmpPath)
            throw DesktopAXError(
                status: 500,
                code: "temp_file_rename_failed",
                message: "Failed to atomically publish ephemeral frame file."
            )
        }
        _ = Darwin.chmod(finalPath, mode_t(0o600))
        return finalPath
    }

    /// Captures a clean ScreenCaptureKit PNG crop around a Liquid Ink freehand stroke (excluding
    /// Superspace's own windows and all permanently denied apps) and composites the user's crisp
    /// ink path directly onto the cropped PNG so the model sees the exact circle/arrow drawn.
    func captureInkRegionPNG(
        strokeBoundsGlobalPt: CGRect,
        strokePointsGlobalPt: [CGPoint],
        lightMode: Bool
    ) async -> Data? {
        guard !DesktopAXInspector.isSecureEventInputActive(),
              CGPreflightScreenCaptureAccess() else {
            return nil
        }

        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              !content.displays.isEmpty else {
            return nil
        }

        let centerPt = CGPoint(x: strokeBoundsGlobalPt.midX, y: strokeBoundsGlobalPt.midY)
        let targetDisplay: SCDisplay = content.displays.first(where: { $0.frame.contains(centerPt) })
            ?? content.displays.max(by: { lhs, rhs in
                let la = lhs.frame.intersection(strokeBoundsGlobalPt)
                let ra = rhs.frame.intersection(strokeBoundsGlobalPt)
                let lArea = la.isNull ? 0 : la.width * la.height
                let rArea = ra.isNull ? 0 : ra.width * ra.height
                return lArea < rArea
            })
            ?? content.displays[0]

        let displayFrame = targetDisplay.frame
        let cropRectPt = DesktopInkCropGeometry.computePaddedCropRect(
            strokeBoundsGlobalPt: strokeBoundsGlobalPt,
            screenBoundsGlobalPt: displayFrame
        )
        guard cropRectPt.width >= 1, cropRectPt.height >= 1 else { return nil }

        let ownPid = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        let excludedApps = content.applications.filter { app in
            if app.processID == ownPid { return true }
            if let ownBundle, !ownBundle.isEmpty, app.bundleIdentifier.lowercased() == ownBundle { return true }
            return DesktopTargetDenylist.isDenied(bundleId: app.bundleIdentifier, appName: app.applicationName)
        }

        let filter = SCContentFilter(
            display: targetDisplay,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )

        let backingScale = Self.backingScaleForRect(displayFrame)
        let dims = DesktopInkCropGeometry.proportionalCaptureDimensions(
            frameSizePt: displayFrame.size,
            backingScale: backingScale,
            maxEdgePx: 4096
        )
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.scalesToFit = true
        config.width = dims.width
        config.height = dims.height

        guard !DesktopAXInspector.isSecureEventInputActive(),
              let capturedCG = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              !DesktopAXInspector.isSecureEventInputActive() else {
            return nil
        }

        let scaleX = CGFloat(capturedCG.width) / max(1, displayFrame.width)
        let scaleY = CGFloat(capturedCG.height) / max(1, displayFrame.height)
        let localOriginX = cropRectPt.origin.x - displayFrame.origin.x
        let localOriginY = cropRectPt.origin.y - displayFrame.origin.y
        let rawCropPx = CGRect(
            x: max(0, (localOriginX * scaleX).rounded(.down)),
            y: max(0, (localOriginY * scaleY).rounded(.down)),
            width: max(1, (cropRectPt.width * scaleX).rounded(.up)),
            height: max(1, (cropRectPt.height * scaleY).rounded(.up))
        ).intersection(CGRect(x: 0, y: 0, width: capturedCG.width, height: capturedCG.height))

        guard !rawCropPx.isNull,
              rawCropPx.width >= 1,
              rawCropPx.height >= 1,
              let croppedCG = capturedCG.cropping(to: rawCropPx) else {
            return nil
        }

        let composited = Self.compositeInkStroke(
            onto: croppedCG,
            cropRectGlobalPt: cropRectPt,
            strokePointsGlobalPt: strokePointsGlobalPt,
            lightMode: lightMode
        ) ?? croppedCG

        // Prefer lossless PNG for crisp UI & ink clarity, falling back to bounded re-encode if huge.
        if let png = Self.encodeImage(composited, type: UTType.png.identifier, quality: nil),
           png.count <= AttachmentValidator.maxImageBytes {
            return png
        }
        return Self.encodeWithinByteBudget(
            image: composited,
            preferPNG: true,
            maxBytes: min(Self.maxEncodedImageBytes, AttachmentValidator.maxImageBytes)
        )?.data
    }

    private static func compositeInkStroke(
        onto image: CGImage,
        cropRectGlobalPt: CGRect,
        strokePointsGlobalPt: [CGPoint],
        lightMode: Bool
    ) -> CGImage? {
        guard strokePointsGlobalPt.count >= 2 else { return image }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return image }

        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let scaleX = CGFloat(width) / max(1, cropRectGlobalPt.width)
        let scaleY = CGFloat(height) / max(1, cropRectGlobalPt.height)
        let avgScale = max(1.0, (scaleX + scaleY) * 0.5)

        let path = CGMutablePath()
        for (idx, pt) in strokePointsGlobalPt.enumerated() {
            let x = (pt.x - cropRectGlobalPt.minX) * scaleX
            let y = CGFloat(height) - (pt.y - cropRectGlobalPt.minY) * scaleY
            let mapped = CGPoint(x: x, y: y)
            if idx == 0 {
                path.move(to: mapped)
            } else {
                path.addLine(to: mapped)
            }
        }

        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Subtle high-contrast halo so the ink stroke reads cleanly over arbitrary bright or dark apps.
        let haloColor = lightMode
            ? CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.72)
            : CGColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 0.72)
        ctx.addPath(path)
        ctx.setStrokeColor(haloColor)
        ctx.setLineWidth(6.4 * avgScale)
        ctx.strokePath()

        let strokeColor = lightMode
            ? CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 0.94)
            : CGColor(red: 0.98, green: 0.98, blue: 1.00, alpha: 0.95)
        ctx.addPath(path)
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(3.0 * avgScale)
        ctx.strokePath()

        return ctx.makeImage()
    }
}
