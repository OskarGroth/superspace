import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Metal
import IOSurface
import Darwin
import CMachIOSurface
import SuperspaceCore

/// Zero-copy Chromium GPU `IOSurface` -> Metal `MTLTexture` bridge.
///
/// Spawns an isolated, zero-window Electron OSR helper (`offscreen: { useSharedTexture: true }`,
/// `sandbox: true`, `contextIsolation: true`, `nodeIntegration: false`) that renders real
/// HTML/CSS/JS/Canvas on the Apple GPU into Chromium's `IOSurface`, sends the capability-scoped
/// Mach port (`IOSurfaceCreateMachPort`) over a 128-bit authenticated Mach channel, and lets
/// Metal bind it directly via `device.makeTexture(descriptor:iosurface:plane: 0)` with zero
/// CPU pixel readback.
final class ChromiumOSRBridge: WebTextureProvider, @unchecked Sendable {

    // MARK: - Per-Run Coalescing & Immutable Session Owner

    private enum CoalesceKey: Equatable {
        case none
        case mouseMove
        case scroll
        case resize
    }

    private struct QueuedCommand {
        let payload: Data
        let coalesceKey: CoalesceKey
        let isCritical: Bool
        let neverDrop: Bool
    }

    /// Immutable per-launch owner for a single Electron OSR subprocess and its Mach receiver.
    ///
    /// Guarantees:
    /// - Each launch owns its own `epoch`, `Process`, stdin/stdout pipes, `DispatchGroup`,
    ///   `CMachIOSurface` receiver handle, non-blocking write queue, and receive thread.
    /// - Stdin pipe is configured `O_NONBLOCK` + `F_SETNOSIGPIPE` before `Process.run()`.
    /// - The receive thread holds a strong reference to its own `HelperRun` and is the SOLE
    ///   owner that calls `superspace_mach_receiver_destroy` in its `defer` on exit.
    private final class HelperRun: @unchecked Sendable {
        static let maxQueuedCommands = 64
        static let maxCriticalQueuedCommands = 256
        static let stalledBackpressureThresholdSec: CFAbsoluteTime = 0.250

        let epoch: UInt64
        let process: Process
        let stdinPipe: Pipe
        let stdoutPipe: Pipe
        let recvGroup = DispatchGroup()
        let receiverPtr: OpaquePointer
        private let lifecycleQueue: DispatchQueue

        // Protects tiny cross-thread flags (`_cancelled`, `_receiverDestroyed`)
        private let flagLock = NSLock()
        private var _cancelled = false
        private var _receiverDestroyed = false

        // Strictly accessed on `lifecycleQueue` ONLY:
        private var pendingCommands: [QueuedCommand] = []
        private var inFlightBytes = Data()
        private var inFlightOffset = 0
        private var backpressureStartedAt: CFAbsoluteTime?
        private var writeSource: DispatchSourceWrite?
        private var writeSourceResumed = false
        private var stdinClosed = false
        private var shutdownStarted = false

        var isCancelled: Bool {
            flagLock.lock()
            defer { flagLock.unlock() }
            return _cancelled
        }

        init(
            epoch: UInt64,
            process: Process,
            stdinPipe: Pipe,
            stdoutPipe: Pipe,
            receiverPtr: OpaquePointer,
            lifecycleQueue: DispatchQueue
        ) {
            self.epoch = epoch
            self.process = process
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
            self.receiverPtr = receiverPtr
            self.lifecycleQueue = lifecycleQueue
        }

        /// Thread-safe, idempotent cancellation that unblocks `mach_msg` immediately without freeing receiver memory.
        func cancelMachReceiver() {
            flagLock.lock()
            _cancelled = true
            if !_receiverDestroyed {
                superspace_mach_receiver_close(receiverPtr)
            }
            flagLock.unlock()
        }

        /// Called ONLY by the receive thread in its exit `defer` (or on launch failure before the thread starts).
        func destroyReceiverOnce() {
            flagLock.lock()
            _cancelled = true
            if !_receiverDestroyed {
                _receiverDestroyed = true
                superspace_mach_receiver_destroy(receiverPtr)
            }
            flagLock.unlock()
        }

        /// Enqueues a JSONL command onto this run's non-blocking bounded pipe writer.
        /// MUST be called on `lifecycleQueue`.
        func enqueueCommand(
            _ data: Data,
            coalesceKey: CoalesceKey = .none,
            isCritical: Bool = false,
            neverDrop: Bool = false
        ) {
            guard !stdinClosed, !isCancelled else { return }

            let now = CFAbsoluteTimeGetCurrent()
            if let bpStart = backpressureStartedAt,
               (now - bpStart) >= Self.stalledBackpressureThresholdSec {
                // Pipe buffer stalled for >250ms: drop coalescable pointer moves cleanly
                if !isCritical && (coalesceKey == .mouseMove || coalesceKey == .scroll) {
                    return
                }
                pendingCommands.removeAll { !$0.isCritical && ($0.coalesceKey == .mouseMove || $0.coalesceKey == .scroll) }
            }

            // Coalesce rapid mouseMove / scroll / resize commands (keep latest only)
            if coalesceKey != .none {
                pendingCommands.removeAll { !$0.isCritical && $0.coalesceKey == coalesceKey }
            }

            if isCritical {
                // Critical commands (auth, ack, clearOrigin, setAllowedOrigin, loadURL, loadHTML):
                // Shed non-critical commands first when above the 64-item non-critical cap,
                // and bypass the 64-item cap cleanly if only critical commands remain (never evict ACKs).
                while pendingCommands.count >= Self.maxQueuedCommands {
                    if let idx = pendingCommands.firstIndex(where: { !$0.isCritical && $0.coalesceKey != .none }) {
                        pendingCommands.remove(at: idx)
                    } else if let idx = pendingCommands.firstIndex(where: { !$0.isCritical }) {
                        pendingCommands.remove(at: idx)
                    } else {
                        break
                    }
                }

                // Hard critical ceiling (256), while NEVER evicting `ack` or `auth` (`neverDrop`).
                while pendingCommands.count >= Self.maxCriticalQueuedCommands {
                    if let idx = pendingCommands.firstIndex(where: { !$0.neverDrop }) {
                        pendingCommands.remove(at: idx)
                    } else {
                        break
                    }
                }
            } else {
                // Non-critical commands obey the 64-item cap and NEVER evict critical commands.
                while pendingCommands.count >= Self.maxQueuedCommands {
                    if let idx = pendingCommands.firstIndex(where: { !$0.isCritical && $0.coalesceKey != .none }) {
                        pendingCommands.remove(at: idx)
                    } else if let idx = pendingCommands.firstIndex(where: { !$0.isCritical }) {
                        pendingCommands.remove(at: idx)
                    } else {
                        flushWritesOnLifecycleQueue()
                        return
                    }
                }
            }

            pendingCommands.append(
                QueuedCommand(payload: data, coalesceKey: coalesceKey, isCritical: isCritical, neverDrop: neverDrop)
            )
            flushWritesOnLifecycleQueue()
        }

        /// Non-blocking drain loop for stdin pipe. MUST be called on `lifecycleQueue`.
        private func flushWritesOnLifecycleQueue() {
            guard !stdinClosed, !isCancelled else { return }
            let fd = stdinPipe.fileHandleForWriting.fileDescriptor
            guard fd >= 0 else {
                closeStdinOnLifecycleQueue()
                return
            }

            while true {
                if inFlightOffset >= inFlightBytes.count {
                    guard !pendingCommands.isEmpty else {
                        backpressureStartedAt = nil
                        suspendWriteSourceIfNeeded()
                        return
                    }
                    let next = pendingCommands.removeFirst()
                    inFlightBytes = next.payload
                    inFlightOffset = 0
                }

                let remaining = inFlightBytes.count - inFlightOffset
                let written: Int = inFlightBytes.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.write(fd, base.advanced(by: inFlightOffset), remaining)
                }

                if written > 0 {
                    inFlightOffset += written
                    backpressureStartedAt = nil
                    continue
                }

                if written == -1 {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        let now = CFAbsoluteTimeGetCurrent()
                        if backpressureStartedAt == nil {
                            backpressureStartedAt = now
                        } else if let start = backpressureStartedAt,
                                  (now - start) >= Self.stalledBackpressureThresholdSec {
                            pendingCommands.removeAll { !$0.isCritical && ($0.coalesceKey == .mouseMove || $0.coalesceKey == .scroll) }
                        }
                        ensureWriteSourceResumed(fd: fd)
                        return
                    }
                    // EPIPE / EBADF / peer closed stdin
                    closeStdinOnLifecycleQueue()
                    return
                }

                ensureWriteSourceResumed(fd: fd)
                return
            }
        }

        private func ensureWriteSourceResumed(fd: Int32) {
            if writeSource == nil {
                let src = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: lifecycleQueue)
                src.setEventHandler { [weak self] in
                    self?.flushWritesOnLifecycleQueue()
                }
                let pipeToClose = stdinPipe
                src.setCancelHandler {
                    try? pipeToClose.fileHandleForWriting.close()
                }
                writeSource = src
                writeSourceResumed = false
            }
            if let src = writeSource, !writeSourceResumed {
                writeSourceResumed = true
                src.resume()
            }
        }

        private func suspendWriteSourceIfNeeded() {
            if let src = writeSource, writeSourceResumed {
                writeSourceResumed = false
                src.suspend()
            }
        }

        private func closeStdinOnLifecycleQueue() {
            guard !stdinClosed else { return }
            stdinClosed = true
            pendingCommands.removeAll(keepingCapacity: false)
            inFlightBytes.removeAll(keepingCapacity: false)
            inFlightOffset = 0
            backpressureStartedAt = nil

            if let src = writeSource {
                writeSource = nil
                let wasResumed = writeSourceResumed
                writeSourceResumed = false
                src.cancel()
                if !wasResumed {
                    // GCD requires resuming a suspended source after cancel so its cancel handler executes cleanly.
                    src.resume()
                }
            } else {
                try? stdinPipe.fileHandleForWriting.close()
            }
        }

        /// Fully tears down this run on `lifecycleQueue`. Strictly non-blocking & idempotent.
        func shutdownOnLifecycleQueue() {
            guard !shutdownStarted else { return }
            shutdownStarted = true

            // 1. Immediately close Mach receive port to unblock mach_msg without freeing receiver state.
            cancelMachReceiver()

            // 2. Detach stdout handler so no further callbacks fire from this dying run.
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            try? stdoutPipe.fileHandleForReading.close()

            // 3. Best-effort non-blocking quit command (only if not mid-line partial write), then close stdin.
            if !stdinClosed {
                let fd = stdinPipe.fileHandleForWriting.fileDescriptor
                if fd >= 0 && (inFlightOffset == 0 || inFlightOffset >= inFlightBytes.count) {
                    let quitCmd = "{\"type\":\"quit\"}\n"
                    quitCmd.withCString { ptr in
                        _ = Darwin.write(fd, ptr, strlen(ptr))
                    }
                }
                closeStdinOnLifecycleQueue()
            }

            // 4. Terminate child process cleanly if still running.
            if process.isRunning {
                process.terminate()
            }
        }
    }

    // MARK: - Core State & Synchronization

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue

    /// Single serialized lifecycle owner for start/stop/navigation/resize/command I/O.
    private let lifecycleQueue = DispatchQueue(label: "SuperspaceMetal.OSRLifecycle", qos: .userInitiated)

    // Adaptive live-resize constants (30Hz ack-gated drag cadence + exact 1pt settle)
    private static let minViewportWidthPt = 200
    private static let maxViewportWidthPt = 3840
    private static let minViewportHeightPt = 200
    private static let maxViewportHeightPt = 2400
    private static let activeResizeMinIntervalSec: CFAbsoluteTime = 0.033
    private static let inFlightAckTimeoutSec: CFAbsoluteTime = 0.065
    private static let settleDelaySec: CFAbsoluteTime = 0.075
    private static let dragQuantizeStepPt: Int = 4

    /// Fast lock protecting scalar lifecycle state, active run pointer, and callback reference.
    /// Strict global lock ordering: ALWAYS acquire `stateLock` BEFORE `textureLock` when both are needed.
    private let stateLock = NSLock()
    private var _currentEpoch: UInt64 = 0
    private var _navEpoch: UInt64 = 0
    private var _activeRun: HelperRun?
    private var _isRunning: Bool = false
    private var _isAvailable: Bool = false
    private var _statusNote: String = "Chromium OSR idle (on-demand · 0 MB)"
    private var _frameCount: UInt64 = 0
    private var _idleShutdownGen: UInt64 = 0
    private var _idleShutdownWorkItem: DispatchWorkItem?
    private var _lastContentKey: String = ""
    private var _lastVisualPolicyKey: String = ""
    private var _swappingNavEpoch: UInt64 = 0
    private var _swapFallbackWorkItem: DispatchWorkItem?
    private var _lastRequestedSizePt: (Int, Int) = (0, 0)
    private var _lastRequestedScale: Double = 0
    private var _desiredSizePt: (Int, Int) = (0, 0)
    private var _desiredScale: Double = 0
    private var _lastResizeSentAt: CFAbsoluteTime = 0
    private var _resizeSeq: UInt64 = 0
    private var _inFlightResizeSeq: UInt64 = 0
    private var _inFlightResizeSentAt: CFAbsoluteTime = 0
    private var _resizeCadenceWorkItem: DispatchWorkItem?
    private var _resizeSettleWorkItem: DispatchWorkItem?
    private var _demoAccentIndex: Int = 0
    private var _onNewFrame: (() -> Void)?

    /// Dedicated lock strictly guarding texture handoff, active epoch/navEpoch gates, and the private blit texture ring.
    /// Strict global lock ordering: NEVER acquire `stateLock` while holding `textureLock`.
    private let textureLock = NSLock()
    private var _activeTextureEpoch: UInt64 = 0
    private var _activeNavEpoch: UInt64 = 0
    private var _latestTexture: MTLTexture?
    private var _latestGeneration: UInt64 = 0
    private var _highestSeenGeneration: UInt64 = 0
    private var _minGenerationAfterInvalidate: UInt64 = 0
    private var _latestSizePx: (Int, Int) = (0, 0)
    private var privatePool: [MTLTexture?] = [nil, nil, nil, nil]
    private var poolSlot: Int = 0
    private var poolSizePx: (Int, Int) = (0, 0)

    // MARK: - Public Thread-Safe Properties

    var onNewFrame: (() -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onNewFrame
        }
        set {
            stateLock.lock()
            _onNewFrame = newValue
            stateLock.unlock()
        }
    }

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    var latestTexture: MTLTexture? {
        textureLock.lock()
        defer { textureLock.unlock() }
        return _latestTexture
    }

    var latestSizePx: (Int, Int) {
        textureLock.lock()
        defer { textureLock.unlock() }
        return _latestSizePx
    }

    /// Explicit 1-click single-shot snapshot of the current Chromium IOSurface GPU frame as in-memory PNG bytes.
    /// Zero background capture, zero polling, and zero disk writes; called strictly on explicit user `Snap to Chat`.
    func captureCurrentFramePNG() -> Data? {
        let srcTex: MTLTexture? = textureLock.withLock { _latestTexture }
        guard let srcTex else { return nil }
        let width = srcTex.width
        let height = srcTex.height
        guard width > 0, height > 0 else { return nil }

        let stagingDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        stagingDesc.usage = [.shaderRead]
        #if os(macOS)
        stagingDesc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        stagingDesc.storageMode = .shared
        #endif
        guard let stagingTex = device.makeTexture(descriptor: stagingDesc),
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let blit = cmdBuf.makeBlitCommandEncoder() else {
            return nil
        }

        blit.copy(
            from: srcTex,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: stagingTex,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        #if os(macOS)
        if stagingTex.storageMode == .managed {
            blit.synchronize(resource: stagingTex)
        }
        #endif
        blit.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        guard cmdBuf.status == .completed else { return nil }

        let bytesPerRow = width * 4
        var pixelData = Data(count: bytesPerRow * height)
        pixelData.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            stagingTex.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }

        guard let provider = CGDataProvider(data: pixelData as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            return nil
        }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    var frameCount: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _frameCount
    }

    var framesReceived: UInt64 {
        frameCount
    }

    var isAvailable: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isAvailable
    }

    var statusNote: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _statusNote
    }

    // MARK: - Init / Deinit

    init(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue
    }

    deinit {
        stop()
    }

    // MARK: - Strict Pinned Helper Executable Discovery

    private static func isPath(_ candidatePath: String, strictlyInside directoryPath: String) -> Bool {
        let resolvedDir = URL(fileURLWithPath: directoryPath).resolvingSymlinksInPath().path
        let resolvedCandidate = URL(fileURLWithPath: candidatePath).resolvingSymlinksInPath().path
        let prefix = resolvedDir.hasSuffix("/") ? resolvedDir : resolvedDir + "/"
        return resolvedCandidate.hasPrefix(prefix)
    }

    /// Resolves `Electron.app` and `osr-helper/main.mjs` strictly without trusting CWD or `~/superspace`.
    /// - Inside a `.app` bundle: resolves ONLY strictly inside `Bundle.main.resourceURL`.
    /// - As a bare SwiftPM CLI binary: walks up strictly from `Bundle.main.executableURL` to `apps/macos`.
    private static func resolveHelperPaths() -> (electron: String, helperScript: String)? {
        let fm = FileManager.default

        // 1. Signed / packaged `.app` bundle mode: strictly pinned inside Contents/Resources.
        if Bundle.main.bundleURL.pathExtension.lowercased() == "app" {
            guard let resourceURL = Bundle.main.resourceURL else { return nil }
            let resRoot = resourceURL.path
            let helperScript = resourceURL.appendingPathComponent("osr-helper/main.mjs").path
            let addon = resourceURL.appendingPathComponent("osr-helper/iosurface_sender.node").path
            let electron = resourceURL.appendingPathComponent("Electron.app/Contents/MacOS/Electron").path

            guard fm.fileExists(atPath: helperScript),
                  fm.fileExists(atPath: addon),
                  fm.isExecutableFile(atPath: electron),
                  isPath(helperScript, strictlyInside: resRoot),
                  isPath(addon, strictlyInside: resRoot),
                  isPath(electron, strictlyInside: resRoot) else {
                return nil
            }
            return (electron, helperScript)
        }

        // 2. Bare SwiftPM CLI binary mode (dev/benchmark/captures): walk up strictly from executableURL.
        guard let execURL = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        var cur = execURL.deletingLastPathComponent()
        var macosDir: URL?

        for _ in 0..<6 {
            let candidateScript = cur.appendingPathComponent("osr-helper/main.mjs").path
            let candidateAddon = cur.appendingPathComponent("osr-helper/iosurface_sender.node").path
            if fm.fileExists(atPath: candidateScript) && fm.fileExists(atPath: candidateAddon) {
                macosDir = cur
                break
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }

        guard let foundMacosDir = macosDir else { return nil }
        let helperScript = foundMacosDir.appendingPathComponent("osr-helper/main.mjs").path

        var electronCandidates: [String] = [
            foundMacosDir.appendingPathComponent("Electron.app/Contents/MacOS/Electron").path,
            foundMacosDir.appendingPathComponent("node_modules/electron/dist/Electron.app/Contents/MacOS/Electron").path
        ]

        // When inside `<repo>/apps/macos`, check `<repo>/desktop/node_modules/electron` and `<repo>/node_modules/electron`.
        let appsDir = foundMacosDir.deletingLastPathComponent()
        if foundMacosDir.lastPathComponent == "macos" && appsDir.lastPathComponent == "apps" {
            let repoRoot = appsDir.deletingLastPathComponent()
            electronCandidates.append(
                repoRoot.appendingPathComponent("desktop/node_modules/electron/dist/Electron.app/Contents/MacOS/Electron").path
            )
            electronCandidates.append(
                repoRoot.appendingPathComponent("node_modules/electron/dist/Electron.app/Contents/MacOS/Electron").path
            )
        }

        guard let electronBin = electronCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        return (electronBin, helperScript)
    }

    // MARK: - Strict Preview Origin Validation

    /// Validates an explicit preview target URL and returns its exact normalized origin (`scheme://host[:port]`),
    /// or `nil` if disallowed. Allows ONLY loopback `http:` (`localhost`, `127.0.0.1`, `<label>.localhost`)
    /// and real Tailscale `https://*.ts.net` origins with no embedded credentials.
    static func allowedPreviewOrigin(for rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              let rawHost = comps.host, !rawHost.isEmpty,
              comps.user == nil, comps.password == nil else {
            return nil
        }
        let host = rawHost.lowercased()

        let isLoopback: Bool = {
            if host == "localhost" || host == "127.0.0.1" { return true }
            if host.hasSuffix(".localhost") {
                let label = String(host.dropLast(".localhost".count))
                guard !label.isEmpty, !label.contains(".") else { return false }
                return label.unicodeScalars.allSatisfy { s in
                    (s.value >= 97 && s.value <= 122) ||
                    (s.value >= 48 && s.value <= 57) ||
                    s.value == 45
                }
            }
            return false
        }()

        let isTailnet: Bool = {
            guard host.count > 7, host.hasSuffix(".ts.net") else { return false }
            let prefix = host.dropLast(".ts.net".count)
            guard !prefix.isEmpty, !prefix.hasPrefix("."), !prefix.hasSuffix(".") else { return false }
            return prefix.unicodeScalars.allSatisfy { s in
                (s.value >= 97 && s.value <= 122) ||
                (s.value >= 48 && s.value <= 57) ||
                s.value == 45 || s.value == 46
            }
        }()

        let defaultPort: Int
        if scheme == "http" && isLoopback {
            defaultPort = 80
        } else if scheme == "https" && isTailnet {
            defaultPort = 443
        } else {
            return nil
        }

        if let port = comps.port {
            guard port >= 1 && port <= 65535 else { return nil }
            if port == defaultPort {
                return "\(scheme)://\(host)"
            }
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    // MARK: - Serialized Lifecycle API

    /// Lazily starts the isolated Electron OSR helper only when a `.web` slot is opened.
    /// Does nothing (except updating viewport size) if the helper is already running.
    func ensureStarted(widthPt: Int, heightPt: Int, scale: Double? = nil) {
        cancelIdleShutdown()
        if isRunning {
            updateViewportSize(widthPt: widthPt, heightPt: heightPt, scale: scale, immediate: true)
            return
        }
        start(initialWidthPt: widthPt, initialHeightPt: heightPt, scale: scale)
    }

    /// Schedules automatic subprocess teardown when no `.web` slot is visible so RAM returns to 0 MB.
    func scheduleIdleShutdown(afterSeconds: TimeInterval = 20.0) {
        let delay = max(0.5, afterSeconds)
        stateLock.lock()
        _idleShutdownGen &+= 1
        let myGen = _idleShutdownGen
        let myEpoch = _currentEpoch
        _idleShutdownWorkItem?.cancel()
        guard _isRunning else {
            _idleShutdownWorkItem = nil
            stateLock.unlock()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            self?.stopIfIdle(expectedGen: myGen, expectedEpoch: myEpoch)
        }
        _idleShutdownWorkItem = item
        stateLock.unlock()

        lifecycleQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Cancels any pending idle teardown (e.g., when the user re-opens a `.web` slot).
    func cancelIdleShutdown() {
        stateLock.lock()
        _idleShutdownGen &+= 1
        _idleShutdownWorkItem?.cancel()
        _idleShutdownWorkItem = nil
        stateLock.unlock()
    }

    func start(initialWidthPt: Int = 820, initialHeightPt: Int = 760, scale: Double? = nil) {
        let clampedW = max(Self.minViewportWidthPt, min(Self.maxViewportWidthPt, initialWidthPt))
        let clampedH = max(Self.minViewportHeightPt, min(Self.maxViewportHeightPt, initialHeightPt))
        let initialScale = (scale != nil && scale! > 0) ? scale! : 0

        stateLock.lock()
        _idleShutdownGen &+= 1
        _idleShutdownWorkItem?.cancel()
        _idleShutdownWorkItem = nil
        if _isRunning {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        guard let paths = Self.resolveHelperPaths() else {
            stateLock.lock()
            if !_isRunning {
                _isAvailable = false
                _statusNote = "Chromium OSR binary not found (falling back to native Metal surfaces)"
            }
            stateLock.unlock()
            return
        }

        stateLock.lock()
        if _isRunning {
            stateLock.unlock()
            return
        }
        _currentEpoch &+= 1
        let targetEpoch = _currentEpoch
        _navEpoch = 0
        _isRunning = true
        _isAvailable = true
        _statusNote = "Chromium GPU IOSurface active"
        _lastRequestedSizePt = (clampedW, clampedH)
        _desiredSizePt = (clampedW, clampedH)
        _lastRequestedScale = initialScale
        _desiredScale = initialScale
        _lastResizeSentAt = CFAbsoluteTimeGetCurrent()
        _resizeSeq = 0
        _inFlightResizeSeq = 0
        _inFlightResizeSentAt = 0
        _resizeCadenceWorkItem?.cancel()
        _resizeCadenceWorkItem = nil
        _resizeSettleWorkItem?.cancel()
        _resizeSettleWorkItem = nil
        _lastContentKey = ""
        _lastVisualPolicyKey = ""
        _swappingNavEpoch = 0
        _swapFallbackWorkItem?.cancel()
        _swapFallbackWorkItem = nil
        resetTextureGenerationsForNewRunLocked(activeEpoch: targetEpoch)
        stateLock.unlock()

        lifecycleQueue.async { [weak self] in
            self?.startOnLifecycleQueue(
                epoch: targetEpoch,
                paths: paths,
                initialWidthPt: clampedW,
                initialHeightPt: clampedH
            )
        }
    }

    private func startOnLifecycleQueue(
        epoch: UInt64,
        paths: (electron: String, helperScript: String),
        initialWidthPt: Int,
        initialHeightPt: Int
    ) {
        guard isCurrentEpoch(epoch) else { return }

        // Generate 128-bit cryptographic Mach service name & auth token
        var tokenBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes) == errSecSuccess else {
            failStartOnLifecycleQueue(epoch: epoch, note: "CSPRNG failure generating Mach auth token")
            return
        }
        let tokenHex = tokenBytes.map { String(format: "%02x", $0) }.joined()
        let serviceName = "dev.superspace.metal.\(getpid()).\(epoch).\(UUID().uuidString.prefix(12))"

        let recv = serviceName.withCString { cName in
            tokenBytes.withUnsafeBufferPointer { tokPtr in
                superspace_mach_receiver_create(cName, tokPtr.baseAddress!)
            }
        }
        guard let recv else {
            failStartOnLifecycleQueue(epoch: epoch, note: "Failed to register Mach IOSurface receiver")
            return
        }

        // Prepare isolated Electron OSR helper (auth token & service name delivered via stdin, NOT argv!)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: paths.electron)
        proc.arguments = [
            paths.helperScript,
            "--width", "\(initialWidthPt)",
            "--height", "\(initialHeightPt)",
            "--fps", "120"
        ]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ELECTRON_RUN_AS_NODE")
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()

        // Set O_NONBLOCK + F_SETNOSIGPIPE on stdin write end BEFORE spawning helper!
        let writeFd = inPipe.fileHandleForWriting.fileDescriptor
        if writeFd >= 0 {
            let flags = fcntl(writeFd, F_GETFL)
            if flags >= 0 {
                _ = fcntl(writeFd, F_SETFL, flags | O_NONBLOCK)
            }
            _ = fcntl(writeFd, F_SETNOSIGPIPE, 1)
        }

        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        let run = HelperRun(
            epoch: epoch,
            process: proc,
            stdinPipe: inPipe,
            stdoutPipe: outPipe,
            receiverPtr: recv,
            lifecycleQueue: lifecycleQueue
        )

        // Publish run ONLY if epoch is still current
        stateLock.lock()
        guard _currentEpoch == epoch else {
            stateLock.unlock()
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            run.destroyReceiverOnce()
            return
        }
        _activeRun = run
        stateLock.unlock()

        // Line-buffered async stdout reader scoped strictly to this run's epoch
        var stdoutBuffer = Data()
        let maxStdoutBufferBytes = 64 * 1024
        outPipe.fileHandleForReading.readabilityHandler = { [weak self, weak run] handle in
            guard let self, let run, !run.isCancelled else {
                handle.readabilityHandler = nil
                return
            }
            guard let data = try? handle.read(upToCount: 8192), !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            stdoutBuffer.append(data)
            if stdoutBuffer.count > maxStdoutBufferBytes {
                stdoutBuffer.removeAll(keepingCapacity: false)
                return
            }
            while let nlIndex = stdoutBuffer.firstIndex(of: 0x0A) {
                let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nlIndex)
                stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nlIndex)
                guard !lineData.isEmpty,
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let type = obj["type"] as? String else { continue }
                let msg = obj["message"] as? String
                let seq = (obj["seq"] as? NSNumber)?.uint64Value ?? 0
                self.lifecycleQueue.async { [weak self] in
                    self?.handleHelperMessageOnLifecycleQueue(run: run, type: type, message: msg, seq: seq)
                }
            }
        }

        // Epoch-checked termination handler: an old dying helper can NEVER affect a newer run.
        proc.terminationHandler = { [weak self] _ in
            self?.lifecycleQueue.async { [weak self] in
                run.shutdownOnLifecycleQueue()
                self?.handleRunTerminatedOnLifecycleQueue(run: run)
            }
        }

        // Launch per-run Mach receive thread holding a strong reference to its own HelperRun.
        let thread = Thread { [weak self] in
            self?.machReceiveLoop(run: run)
        }
        thread.name = "SuperspaceMetal.IOSurfaceRecv.\(epoch)"
        thread.qualityOfService = .userInteractive
        run.recvGroup.enter()
        thread.start()

        do {
            try proc.run()
            // Re-check epoch in case stop() ran concurrently while spawning.
            guard isCurrentEpoch(epoch) else {
                run.shutdownOnLifecycleQueue()
                return
            }
            if let authData = Self.encodeCommand(["type": "auth", "service": serviceName, "token": tokenHex]) {
                run.enqueueCommand(authData, coalesceKey: .none, isCritical: true, neverDrop: true)
            }
        } catch {
            run.shutdownOnLifecycleQueue()
            handleRunTerminatedOnLifecycleQueue(run: run, note: "Chromium OSR failed to launch")
        }
    }

    private func failStartOnLifecycleQueue(epoch: UInt64, note: String) {
        stateLock.lock()
        if _currentEpoch == epoch {
            _currentEpoch &+= 1
            _navEpoch = 0
            _isRunning = false
            _isAvailable = false
            _statusNote = note
            _activeRun = nil
            _inFlightResizeSeq = 0
            _resizeCadenceWorkItem?.cancel()
            _resizeCadenceWorkItem = nil
            _resizeSettleWorkItem?.cancel()
            _resizeSettleWorkItem = nil
            clearAllTexturesLocked(activeEpoch: 0)
        }
        stateLock.unlock()
    }

    private func handleHelperMessageOnLifecycleQueue(run: HelperRun, type: String, message: String?, seq: UInt64 = 0) {
        guard isCurrentEpoch(run.epoch) else { return }
        if type == "ready" {
            let needsDefault: Bool = {
                stateLock.lock()
                defer { stateLock.unlock() }
                return _currentEpoch == run.epoch && _lastContentKey.isEmpty
            }()
            if needsDefault {
                loadDefaultInteractiveArtifactOnLifecycleQueue(expectedEpoch: run.epoch)
            }
        } else if type == "resizeAck" {
            handleResizeAckOnLifecycleQueue(run: run, ackSeq: seq)
        } else if type == "error", let msg = message {
            stateLock.lock()
            if _currentEpoch == run.epoch {
                _statusNote = "OSR error: \(msg)"
            }
            stateLock.unlock()
        }
    }

    private func handleRunTerminatedOnLifecycleQueue(run: HelperRun, note: String = "Chromium OSR idle (on-demand · 0 MB)") {
        stateLock.lock()
        if _currentEpoch == run.epoch {
            _currentEpoch &+= 1
            _navEpoch = 0
            _activeRun = nil
            _isRunning = false
            _isAvailable = false
            _statusNote = note
            _lastContentKey = ""
        _lastVisualPolicyKey = ""
        _swappingNavEpoch = 0
        _swapFallbackWorkItem?.cancel()
        _swapFallbackWorkItem = nil
            _idleShutdownGen &+= 1
            _idleShutdownWorkItem?.cancel()
            _idleShutdownWorkItem = nil
            _inFlightResizeSeq = 0
            _resizeCadenceWorkItem?.cancel()
            _resizeCadenceWorkItem = nil
            _resizeSettleWorkItem?.cancel()
            _resizeSettleWorkItem = nil
            clearAllTexturesLocked(activeEpoch: 0)
        }
        stateLock.unlock()
    }

    /// Immediately detaches the active helper run and clears textures without EVER blocking the caller/main thread.
    /// Actual terminate/pipe-close/drain runs asynchronously on `lifecycleQueue`.
    func stop() {
        let detached = detachActiveRunForStop(expectedGen: nil, expectedEpoch: nil)
        guard let detached else { return }
        // Capture `detached` strongly (not `self`) so teardown completes even when called from `deinit`.
        lifecycleQueue.async {
            detached.shutdownOnLifecycleQueue()
        }
    }

    /// Bounded shutdown helper intended ONLY for final process exit (strictly <= 400ms wait, never deadlocks).
    func stopForProcessExit() {
        let detached = detachActiveRunForStop(expectedGen: nil, expectedEpoch: nil)
        guard let detached else { return }

        let deadline = DispatchTime.now() + .milliseconds(400)
        // Unblock mach_msg immediately before waiting on lifecycleQueue / recvGroup.
        detached.cancelMachReceiver()

        let teardownDone = DispatchSemaphore(value: 0)
        lifecycleQueue.async {
            detached.shutdownOnLifecycleQueue()
            teardownDone.signal()
        }
        _ = teardownDone.wait(timeout: deadline)
        _ = detached.recvGroup.wait(timeout: deadline)
    }

    private func stopIfIdle(expectedGen: UInt64, expectedEpoch: UInt64) {
        let detached = detachActiveRunForStop(expectedGen: expectedGen, expectedEpoch: expectedEpoch)
        detached?.shutdownOnLifecycleQueue()
    }

    private func detachActiveRunForStop(expectedGen: UInt64?, expectedEpoch: UInt64?) -> HelperRun? {
        stateLock.lock()
        if let expectedGen, _idleShutdownGen != expectedGen {
            stateLock.unlock()
            return nil
        }
        if let expectedEpoch, _currentEpoch != expectedEpoch {
            stateLock.unlock()
            return nil
        }
        _idleShutdownGen &+= 1
        _idleShutdownWorkItem?.cancel()
        _idleShutdownWorkItem = nil
        _inFlightResizeSeq = 0
        _resizeCadenceWorkItem?.cancel()
        _resizeCadenceWorkItem = nil
        _resizeSettleWorkItem?.cancel()
        _resizeSettleWorkItem = nil
        let hadActivity = _isRunning || _activeRun != nil
        if hadActivity {
            _currentEpoch &+= 1
            _navEpoch = 0
        }
        _isRunning = false
        _isAvailable = false
        _statusNote = "Chromium OSR idle (on-demand · 0 MB)"
        _lastContentKey = ""
        _lastVisualPolicyKey = ""
        _swappingNavEpoch = 0
        _swapFallbackWorkItem?.cancel()
        _swapFallbackWorkItem = nil
        let detached = _activeRun
        _activeRun = nil
        if hadActivity {
            clearAllTexturesLocked(activeEpoch: 0)
        }
        stateLock.unlock()

        return detached
    }

    private func isCurrentEpoch(_ epoch: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentEpoch == epoch && _isRunning
    }

    // MARK: - Command Dispatch (Non-Blocking Serialized)

    private static func encodeCommand(_ obj: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(obj),
              var data = try? JSONSerialization.data(withJSONObject: obj) else {
            return nil
        }
        data.append(0x0A)
        return data
    }

    private func enqueueCommandForCurrentRun(
        _ obj: [String: Any],
        coalesceKey: CoalesceKey = .none,
        isCritical: Bool = false
    ) {
        guard let data = Self.encodeCommand(obj) else { return }
        stateLock.lock()
        guard _isRunning else {
            stateLock.unlock()
            return
        }
        // Suspend non-critical input during a hold-last-frame swap so clicks cannot land on stale pixels.
        if !isCritical && _swappingNavEpoch != 0 {
            stateLock.unlock()
            return
        }
        let targetEpoch = _currentEpoch
        stateLock.unlock()

        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let run = (self._currentEpoch == targetEpoch && self._isRunning) ? self._activeRun : nil
            self.stateLock.unlock()
            run?.enqueueCommand(data, coalesceKey: coalesceKey, isCritical: isCritical)
        }
    }

    // MARK: - Content & Fail-Closed Navigation

    func loadHTML(_ html: String, contentKey: String, interactive: Bool = false) {
        stateLock.lock()
        guard _isRunning else {
            stateLock.unlock()
            return
        }
        if _lastContentKey == contentKey {
            stateLock.unlock()
            return
        }
        let hadPriorContent = !_lastContentKey.isEmpty
        _lastContentKey = contentKey
        _lastVisualPolicyKey = ""
        _swappingNavEpoch = 0
        _swapFallbackWorkItem?.cancel()
        _swapFallbackWorkItem = nil
        let targetEpoch = _currentEpoch
        _navEpoch &+= 1
        let targetNavEpoch = _navEpoch
        advanceNavEpochLocked(to: targetNavEpoch, clearTexture: hadPriorContent)
        stateLock.unlock()

        guard let data = Self.encodeCommand([
            "type": "loadHTML",
            "html": html,
            "interactive": interactive,
            "navEpoch": targetNavEpoch,
        ]) else { return }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let run = (self._currentEpoch == targetEpoch && self._isRunning && self._navEpoch == targetNavEpoch) ? self._activeRun : nil
            self.stateLock.unlock()
            run?.enqueueCommand(data, coalesceKey: .none, isCritical: true)
        }
    }

    /// Updates Dark/Light theme tokens in-place on an interactive `system` visual without reloading its JS runtime.
    /// Returns true if the live update was dispatched; false if a full load is needed instead.
    @discardableResult
    func updateVisualTheme(lightMode: Bool, artifactPolicyKey: String, contentKey: String) -> Bool {
        stateLock.lock()
        guard _isRunning,
              !artifactPolicyKey.isEmpty,
              _lastVisualPolicyKey == artifactPolicyKey,
              _swappingNavEpoch == 0 else {
            stateLock.unlock()
            return false
        }
        if _lastContentKey == contentKey {
            stateLock.unlock()
            return true
        }
        _lastContentKey = contentKey
        let targetEpoch = _currentEpoch
        stateLock.unlock()

        guard let data = Self.encodeCommand([
            "type": "updateTheme",
            "scheme": lightMode ? "light" : "dark",
        ]) else { return false }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let run = (self._currentEpoch == targetEpoch && self._isRunning) ? self._activeRun : nil
            self.stateLock.unlock()
            run?.enqueueCommand(data, coalesceKey: .none, isCritical: true)
        }
        return true
    }

    /// Loads an agent/Space visual artifact through the shared `visual-sandbox.mjs` renderer in `osr-helper`,
    /// enforcing `script-src 'none'` by default (`interactive == false`) and `@layer superspace-kit` vs custom canvas parity.
    /// For same-artifact, same-policy updates (`artifactPolicyKey` unchanged), holds the previous GPU texture
    /// until the first valid frame of the new `navEpoch` arrives (zero flash) while suspending input briefly.
    func loadVisual(
        rawHtml: String,
        interactive: Bool,
        appearance: String?,
        lightMode: Bool,
        artifactPolicyKey: String = "",
        contentKey: String
    ) {
        var fallbackSchedule: DispatchWorkItem?
        stateLock.lock()
        guard _isRunning else {
            stateLock.unlock()
            return
        }
        if _lastContentKey == contentKey {
            stateLock.unlock()
            return
        }
        let hadPriorContent = !_lastContentKey.isEmpty
        let canHoldFrame = hadPriorContent && !artifactPolicyKey.isEmpty && _lastVisualPolicyKey == artifactPolicyKey
        _lastContentKey = contentKey
        _lastVisualPolicyKey = artifactPolicyKey
        _swapFallbackWorkItem?.cancel()
        _swapFallbackWorkItem = nil
        let targetEpoch = _currentEpoch
        _navEpoch &+= 1
        let targetNavEpoch = _navEpoch
        advanceNavEpochLocked(to: targetNavEpoch, clearTexture: hadPriorContent && !canHoldFrame)
        if canHoldFrame {
            _swappingNavEpoch = targetNavEpoch
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                var notify: (() -> Void)?
                self.stateLock.lock()
                if self._currentEpoch == targetEpoch &&
                    self._navEpoch == targetNavEpoch &&
                    self._swappingNavEpoch == targetNavEpoch {
                    self._swappingNavEpoch = 0
                    self._swapFallbackWorkItem = nil
                    self.textureLock.lock()
                    self._latestTexture = nil
                    self._latestSizePx = (0, 0)
                    self.textureLock.unlock()
                    notify = self._onNewFrame
                }
                self.stateLock.unlock()
                if let cb = notify {
                    DispatchQueue.main.async { cb() }
                }
            }
            _swapFallbackWorkItem = item
            fallbackSchedule = item
        } else {
            _swappingNavEpoch = 0
        }
        stateLock.unlock()

        if let fallbackSchedule {
            lifecycleQueue.asyncAfter(deadline: .now() + 1.5, execute: fallbackSchedule)
        }

        var payload: [String: Any] = [
            "type": "loadVisual",
            "rawHtml": rawHtml,
            "interactive": interactive,
            "scheme": lightMode ? "light" : "dark",
            "preserveScroll": canHoldFrame,
            "navEpoch": targetNavEpoch,
        ]
        if let app = appearance, app == "system" || app == "custom" {
            payload["appearance"] = app
        }
        guard let data = Self.encodeCommand(payload) else { return }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let run = (self._currentEpoch == targetEpoch && self._isRunning && self._navEpoch == targetNavEpoch) ? self._activeRun : nil
            self.stateLock.unlock()
            run?.enqueueCommand(data, coalesceKey: .none, isCritical: true)
        }
    }

    /// Fail-closed URL loader used by `syncWebContent()` (deduplicated by `contentKey`).
    func loadURL(_ urlString: String, contentKey: String) {
        stateLock.lock()
        guard _isRunning else {
            stateLock.unlock()
            return
        }
        if _lastContentKey == contentKey {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        _ = navigateInternal(url: urlString, contentKey: contentKey)
    }

    /// Fail-closed direct navigation:
    /// 1. Immediately invalidates `latestTexture` so stale pixels from a previous origin never linger.
    /// 2. Strictly validates localhost / `*.ts.net` origin.
    /// 3. Sends updated allowed origin BEFORE navigating (or unloads to blank if disallowed).
    @discardableResult
    func navigate(url: String) -> Bool {
        navigateInternal(url: url, contentKey: "nav:\(url)")
    }

    private func navigateInternal(url urlString: String, contentKey: String) -> Bool {
        // 1. Verify localhost / *.ts.net origin strictly; fail closed immediately in both paths.
        guard let allowedOrigin = Self.allowedPreviewOrigin(for: urlString) else {
            stateLock.lock()
            let targetEpoch = _currentEpoch
            let runningNow = _isRunning
            _lastContentKey = ""
        _lastVisualPolicyKey = ""
        _swappingNavEpoch = 0
        _swapFallbackWorkItem?.cancel()
        _swapFallbackWorkItem = nil
            _navEpoch &+= 1
            let targetNavEpoch = _navEpoch
            if runningNow {
                _statusNote = "Blocked disallowed preview origin"
            }
            advanceNavEpochLocked(to: targetNavEpoch, clearTexture: true)
            stateLock.unlock()

            if runningNow, let clearData = Self.encodeCommand(["type": "clearOrigin", "navEpoch": targetNavEpoch]) {
                lifecycleQueue.async { [weak self] in
                    guard let self else { return }
                    self.stateLock.lock()
                    let run = (self._currentEpoch == targetEpoch && self._isRunning && self._navEpoch == targetNavEpoch) ? self._activeRun : nil
                    self.stateLock.unlock()
                    run?.enqueueCommand(clearData, coalesceKey: .none, isCritical: true)
                }
            }
            return false
        }

        stateLock.lock()
        guard _isRunning else {
            _navEpoch &+= 1
            advanceNavEpochLocked(to: _navEpoch, clearTexture: true)
            stateLock.unlock()
            return false
        }
        _lastContentKey = contentKey
        _lastVisualPolicyKey = ""
        _swappingNavEpoch = 0
        _swapFallbackWorkItem?.cancel()
        _swapFallbackWorkItem = nil
        _statusNote = "Chromium GPU IOSurface active"
        let targetEpoch = _currentEpoch
        _navEpoch &+= 1
        let targetNavEpoch = _navEpoch
        advanceNavEpochLocked(to: targetNavEpoch, clearTexture: true)
        stateLock.unlock()

        // 2. Send explicit allowed origin BEFORE loadURL so helper locks origin policy strictly first.
        guard let allowData = Self.encodeCommand(["type": "setAllowedOrigin", "origin": allowedOrigin, "navEpoch": targetNavEpoch]),
              let loadData = Self.encodeCommand(["type": "loadURL", "url": urlString, "allowedOrigin": allowedOrigin, "navEpoch": targetNavEpoch]) else {
            return false
        }

        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let run = (self._currentEpoch == targetEpoch && self._isRunning && self._navEpoch == targetNavEpoch) ? self._activeRun : nil
            self.stateLock.unlock()
            guard let run else { return }
            run.enqueueCommand(allowData, coalesceKey: .none, isCritical: true)
            run.enqueueCommand(loadData, coalesceKey: .none, isCritical: true)
        }
        return true
    }

    private static func quantizeDragDimension(_ value: Int, minVal: Int, maxVal: Int) -> Int {
        let step = dragQuantizeStepPt
        let snapped = ((value + (step / 2)) / step) * step
        return max(minVal, min(maxVal, snapped))
    }

    /// Adaptive in-flight ack-gated + leading/trailing coalesced viewport resize.
    /// - During active drag (`immediate == false`): fires immediately on leading edge, caps reflow cadence
    ///   at ~30Hz (`33ms`) gated by Chromium paint completion (`resizeAck` with `65ms` safety valve),
    ///   quantizes intermediate dimensions to `4pt` multiples to avoid thrashing IOSurface/Metal allocations,
    ///   and schedules an automatic exact `1pt` trailing settle (`75ms`) once motion pauses.
    /// - On commit/settle (`immediate == true` — e.g. pinch-to-fullscreen target pre-size, `⌘↩`, drag release):
    ///   bypasses cadence/quantization and dispatches the exact `1pt` viewport immediately on frame 0.
    /// - Strictly non-blocking on the caller/main thread, and NEVER blanks `latestTexture`.
    func updateViewportSize(widthPt: Int, heightPt: Int, scale: Double? = nil, immediate: Bool = false) {
        let exactW = max(Self.minViewportWidthPt, min(Self.maxViewportWidthPt, widthPt))
        let exactH = max(Self.minViewportHeightPt, min(Self.maxViewportHeightPt, heightPt))
        let now = CFAbsoluteTimeGetCurrent()

        var dispatchPayload: (epoch: UInt64, w: Int, h: Int, seq: UInt64, forceInvalidate: Bool)? = nil
        var scheduleCadence: (delay: TimeInterval, item: DispatchWorkItem)? = nil
        var scheduleSettle: (delay: TimeInterval, item: DispatchWorkItem)? = nil

        stateLock.lock()
        guard _isRunning else {
            stateLock.unlock()
            return
        }

        let resolvedScale: Double = {
            if let s = scale, s.isFinite && s > 0 { return s }
            if _desiredScale > 0 { return _desiredScale }
            return _lastRequestedScale
        }()

        _desiredSizePt = (exactW, exactH)
        _desiredScale = resolvedScale

        let scaleChanged = resolvedScale > 0 && _lastRequestedScale > 0 && abs(resolvedScale - _lastRequestedScale) >= 0.05
        let exactMatchesLastSent = (_lastRequestedSizePt.0 == exactW && _lastRequestedSizePt.1 == exactH && !scaleChanged)

        if exactMatchesLastSent {
            _resizeCadenceWorkItem?.cancel()
            _resizeCadenceWorkItem = nil
            _resizeSettleWorkItem?.cancel()
            _resizeSettleWorkItem = nil
            stateLock.unlock()
            return
        }

        let targetEpoch = _currentEpoch

        if immediate {
            _resizeCadenceWorkItem?.cancel()
            _resizeCadenceWorkItem = nil
            _resizeSettleWorkItem?.cancel()
            _resizeSettleWorkItem = nil
            _lastRequestedSizePt = (exactW, exactH)
            if resolvedScale > 0 { _lastRequestedScale = resolvedScale }
            _lastResizeSentAt = now
            _resizeSeq &+= 1
            let seq = _resizeSeq
            _inFlightResizeSeq = seq
            _inFlightResizeSentAt = now
            dispatchPayload = (targetEpoch, exactW, exactH, seq, scaleChanged)
        } else {
            let sendW = Self.quantizeDragDimension(exactW, minVal: Self.minViewportWidthPt, maxVal: Self.maxViewportWidthPt)
            let sendH = Self.quantizeDragDimension(exactH, minVal: Self.minViewportHeightPt, maxVal: Self.maxViewportHeightPt)
            let quantizedChanged = (sendW != _lastRequestedSizePt.0 || sendH != _lastRequestedSizePt.1 || scaleChanged)

            let elapsedSinceSend = now - _lastResizeSentAt
            let inFlightElapsed = now - _inFlightResizeSentAt
            let inFlightActive = (_inFlightResizeSeq != 0) && (inFlightElapsed < Self.inFlightAckTimeoutSec)
            let cadenceReady = elapsedSinceSend >= Self.activeResizeMinIntervalSec

            if quantizedChanged && !inFlightActive && cadenceReady {
                // Leading edge / ready cadence tick: send immediately
                _resizeCadenceWorkItem?.cancel()
                _resizeCadenceWorkItem = nil
                _lastRequestedSizePt = (sendW, sendH)
                if resolvedScale > 0 { _lastRequestedScale = resolvedScale }
                _lastResizeSentAt = now
                _resizeSeq &+= 1
                let seq = _resizeSeq
                _inFlightResizeSeq = seq
                _inFlightResizeSentAt = now
                dispatchPayload = (targetEpoch, sendW, sendH, seq, scaleChanged)
            } else if quantizedChanged && _resizeCadenceWorkItem == nil {
                // Defer to the next eligible cadence/ack tick (never drop intermediate drags!)
                let waitForCadence = max(0.0, Self.activeResizeMinIntervalSec - elapsedSinceSend)
                let waitForAck = inFlightActive ? max(0.0, Self.inFlightAckTimeoutSec - inFlightElapsed) : 0.0
                let delay = max(0.004, max(waitForCadence, waitForAck))
                let item = DispatchWorkItem { [weak self] in
                    self?.flushDeferredResizeOnLifecycleQueue(expectedEpoch: targetEpoch, settleExact: false)
                }
                _resizeCadenceWorkItem = item
                scheduleCadence = (delay, item)
            }

            // Always refresh trailing settle timer so exact 1pt dimensions land cleanly after drag stops
            if _lastRequestedSizePt.0 != exactW || _lastRequestedSizePt.1 != exactH || scaleChanged {
                _resizeSettleWorkItem?.cancel()
                let settleItem = DispatchWorkItem { [weak self] in
                    self?.flushDeferredResizeOnLifecycleQueue(expectedEpoch: targetEpoch, settleExact: true)
                }
                _resizeSettleWorkItem = settleItem
                scheduleSettle = (Self.settleDelaySec, settleItem)
            }
        }
        stateLock.unlock()

        if let p = dispatchPayload {
            dispatchResizeCommand(
                epoch: p.epoch,
                widthPt: p.w,
                heightPt: p.h,
                seq: p.seq,
                forceInvalidate: p.forceInvalidate
            )
        }
        if let c = scheduleCadence {
            lifecycleQueue.asyncAfter(deadline: .now() + c.delay, execute: c.item)
        }
        if let s = scheduleSettle {
            lifecycleQueue.asyncAfter(deadline: .now() + s.delay, execute: s.item)
        }
    }

    private func dispatchResizeCommand(
        epoch: UInt64,
        widthPt: Int,
        heightPt: Int,
        seq: UInt64,
        forceInvalidate: Bool
    ) {
        var payload: [String: Any] = [
            "type": "resize",
            "width": widthPt,
            "height": heightPt,
            "seq": seq
        ]
        if forceInvalidate {
            payload["forceInvalidate"] = true
        }
        guard let data = Self.encodeCommand(payload) else { return }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let run = (self._currentEpoch == epoch && self._isRunning) ? self._activeRun : nil
            self.stateLock.unlock()
            run?.enqueueCommand(data, coalesceKey: .resize, isCritical: false)
        }
    }

    /// Invoked on `lifecycleQueue` when Chromium finishes painting a resized surface.
    private func handleResizeAckOnLifecycleQueue(run: HelperRun, ackSeq: UInt64) {
        var flushNow = false
        var scheduleCadence: (delay: TimeInterval, item: DispatchWorkItem)? = nil

        stateLock.lock()
        guard _currentEpoch == run.epoch && _isRunning else {
            stateLock.unlock()
            return
        }
        if ackSeq == 0 || ackSeq >= _inFlightResizeSeq {
            _inFlightResizeSeq = 0
            _inFlightResizeSentAt = 0
        }
        let scaleChanged = _desiredScale > 0 && _lastRequestedScale > 0 && abs(_desiredScale - _lastRequestedScale) >= 0.05
        let exactMatched = (_desiredSizePt.0 == _lastRequestedSizePt.0 && _desiredSizePt.1 == _lastRequestedSizePt.1)
        let desiredQ = (
            Self.quantizeDragDimension(_desiredSizePt.0, minVal: Self.minViewportWidthPt, maxVal: Self.maxViewportWidthPt),
            Self.quantizeDragDimension(_desiredSizePt.1, minVal: Self.minViewportHeightPt, maxVal: Self.maxViewportHeightPt)
        )
        let needsUpdate = (_desiredSizePt.0 >= Self.minViewportWidthPt && _desiredSizePt.1 >= Self.minViewportHeightPt) &&
            (scaleChanged || (!exactMatched && (desiredQ.0 != _lastRequestedSizePt.0 || desiredQ.1 != _lastRequestedSizePt.1)))

        if needsUpdate && _inFlightResizeSeq == 0 {
            let now = CFAbsoluteTimeGetCurrent()
            let elapsed = now - _lastResizeSentAt
            _resizeCadenceWorkItem?.cancel()
            _resizeCadenceWorkItem = nil
            if elapsed >= Self.activeResizeMinIntervalSec {
                flushNow = true
            } else {
                let targetEpoch = _currentEpoch
                let delay = max(0.004, Self.activeResizeMinIntervalSec - elapsed)
                let item = DispatchWorkItem { [weak self] in
                    self?.flushDeferredResizeOnLifecycleQueue(expectedEpoch: targetEpoch, settleExact: false)
                }
                _resizeCadenceWorkItem = item
                scheduleCadence = (delay, item)
            }
        }
        stateLock.unlock()

        if flushNow {
            flushDeferredResizeOnLifecycleQueue(expectedEpoch: run.epoch, settleExact: false)
        } else if let c = scheduleCadence {
            lifecycleQueue.asyncAfter(deadline: .now() + c.delay, execute: c.item)
        }
    }

    /// Flushes a deferred cadence or exact-settle resize directly on `lifecycleQueue`.
    private func flushDeferredResizeOnLifecycleQueue(expectedEpoch: UInt64, settleExact: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        var runToUse: HelperRun?
        var sendW = 0
        var sendH = 0
        var seq: UInt64 = 0
        var forceInvalidate = false
        var reschedule: (delay: TimeInterval, item: DispatchWorkItem)? = nil

        stateLock.lock()
        guard _currentEpoch == expectedEpoch && _isRunning else {
            stateLock.unlock()
            return
        }
        if settleExact {
            _resizeSettleWorkItem = nil
        } else {
            _resizeCadenceWorkItem = nil
        }

        let exactW = _desiredSizePt.0
        let exactH = _desiredSizePt.1
        guard exactW >= Self.minViewportWidthPt && exactH >= Self.minViewportHeightPt else {
            stateLock.unlock()
            return
        }

        let scaleChanged = _desiredScale > 0 && _lastRequestedScale > 0 && abs(_desiredScale - _lastRequestedScale) >= 0.05
        let exactMatched = (exactW == _lastRequestedSizePt.0 && exactH == _lastRequestedSizePt.1)
        if !scaleChanged && exactMatched {
            stateLock.unlock()
            return
        }
        let targetW = settleExact ? exactW : Self.quantizeDragDimension(exactW, minVal: Self.minViewportWidthPt, maxVal: Self.maxViewportWidthPt)
        let targetH = settleExact ? exactH : Self.quantizeDragDimension(exactH, minVal: Self.minViewportHeightPt, maxVal: Self.maxViewportHeightPt)

        guard targetW != _lastRequestedSizePt.0 || targetH != _lastRequestedSizePt.1 || scaleChanged else {
            stateLock.unlock()
            return
        }

        // For non-settle ticks, honor in-flight ack gate (up to safety ceiling)
        if !settleExact {
            let inFlightActive = (_inFlightResizeSeq != 0) && ((now - _inFlightResizeSentAt) < Self.inFlightAckTimeoutSec)
            let elapsed = now - _lastResizeSentAt
            if inFlightActive || elapsed < Self.activeResizeMinIntervalSec {
                let waitAck = inFlightActive ? max(0.0, Self.inFlightAckTimeoutSec - (now - _inFlightResizeSentAt)) : 0.0
                let waitCadence = max(0.0, Self.activeResizeMinIntervalSec - elapsed)
                let delay = max(0.004, max(waitAck, waitCadence))
                let item = DispatchWorkItem { [weak self] in
                    self?.flushDeferredResizeOnLifecycleQueue(expectedEpoch: expectedEpoch, settleExact: false)
                }
                _resizeCadenceWorkItem = item
                reschedule = (delay, item)
                stateLock.unlock()
                if let r = reschedule {
                    lifecycleQueue.asyncAfter(deadline: .now() + r.delay, execute: r.item)
                }
                return
            }
        }

        _lastRequestedSizePt = (targetW, targetH)
        if _desiredScale > 0 { _lastRequestedScale = _desiredScale }
        _lastResizeSentAt = now
        _resizeSeq &+= 1
        seq = _resizeSeq
        _inFlightResizeSeq = seq
        _inFlightResizeSentAt = now
        sendW = targetW
        sendH = targetH
        forceInvalidate = scaleChanged
        runToUse = _activeRun
        if settleExact {
            _resizeCadenceWorkItem?.cancel()
            _resizeCadenceWorkItem = nil
        }
        stateLock.unlock()

        guard let run = runToUse else { return }
        var payload: [String: Any] = [
            "type": "resize",
            "width": sendW,
            "height": sendH,
            "seq": seq
        ]
        if forceInvalidate {
            payload["forceInvalidate"] = true
        }
        if let data = Self.encodeCommand(payload) {
            run.enqueueCommand(data, coalesceKey: .resize, isCritical: false)
        }
    }

    // MARK: - Input Forwarding

    func sendMouseMove(
        xPt: Double,
        yPt: Double,
        modifiers: [String] = [],
        movementX: Double? = nil,
        movementY: Double? = nil
    ) {
        guard xPt.isFinite, yPt.isFinite else { return }
        var cmd: [String: Any] = ["type": "mouseMove", "x": xPt, "y": yPt]
        if !modifiers.isEmpty {
            cmd["modifiers"] = modifiers
        }
        if let dx = movementX, dx.isFinite {
            cmd["movementX"] = dx
        }
        if let dy = movementY, dy.isFinite {
            cmd["movementY"] = dy
        }
        enqueueCommandForCurrentRun(cmd, coalesceKey: .mouseMove)
    }

    func sendMouseDown(
        xPt: Double,
        yPt: Double,
        clickCount: Int = 1,
        button: String = "left",
        modifiers: [String] = []
    ) {
        guard xPt.isFinite, yPt.isFinite else { return }
        var cmd: [String: Any] = [
            "type": "mouseDown",
            "x": xPt,
            "y": yPt,
            "button": button,
            "clickCount": clickCount
        ]
        if !modifiers.isEmpty {
            cmd["modifiers"] = modifiers
        }
        enqueueCommandForCurrentRun(cmd, coalesceKey: .none)
    }

    func sendMouseUp(
        xPt: Double,
        yPt: Double,
        clickCount: Int = 1,
        button: String = "left",
        modifiers: [String] = []
    ) {
        guard xPt.isFinite, yPt.isFinite else { return }
        var cmd: [String: Any] = [
            "type": "mouseUp",
            "x": xPt,
            "y": yPt,
            "button": button,
            "clickCount": clickCount
        ]
        if !modifiers.isEmpty {
            cmd["modifiers"] = modifiers
        }
        enqueueCommandForCurrentRun(cmd, coalesceKey: .none)
    }

    func sendMouseEvent(
        type: String,
        xPt: Double,
        yPt: Double,
        clickCount: Int = 1,
        button: String = "left",
        modifiers: [String] = []
    ) {
        switch type {
        case "mouseMove":
            sendMouseMove(xPt: xPt, yPt: yPt, modifiers: modifiers)
        case "mouseDown":
            sendMouseDown(xPt: xPt, yPt: yPt, clickCount: clickCount, button: button, modifiers: modifiers)
        case "mouseUp":
            sendMouseUp(xPt: xPt, yPt: yPt, clickCount: clickCount, button: button, modifiers: modifiers)
        default:
            break
        }
    }

    func sendMouseWheel(
        xPt: Double,
        yPt: Double,
        deltaX: Double,
        deltaY: Double,
        modifiers: [String] = []
    ) {
        guard xPt.isFinite, yPt.isFinite, deltaX.isFinite, deltaY.isFinite else { return }
        var cmd: [String: Any] = [
            "type": "mouseWheel",
            "x": xPt,
            "y": yPt,
            "deltaX": deltaX,
            "deltaY": deltaY
        ]
        if !modifiers.isEmpty {
            cmd["modifiers"] = modifiers
        }
        enqueueCommandForCurrentRun(cmd, coalesceKey: .scroll)
    }

    func sendScrollEvent(xPt: Double, yPt: Double, deltaX: Double, deltaY: Double, modifiers: [String] = []) {
        sendMouseWheel(xPt: xPt, yPt: yPt, deltaX: deltaX, deltaY: deltaY, modifiers: modifiers)
    }

    /// Forwards a keyboard event (`"keyDown"`, `"char"`, or `"keyUp"`) to the focused offscreen Chromium page.
    func sendKeyEvent(type: String, keyCode: String, modifiers: [String] = []) {
        guard type == "keyDown" || type == "char" || type == "keyUp", !keyCode.isEmpty else { return }
        enqueueCommandForCurrentRun([
            "type": "keyEvent",
            "eventType": type,
            "keyCode": keyCode,
            "modifiers": modifiers
        ], coalesceKey: .none)
    }

    /// Inserts clipboard text directly into the focused input in the offscreen Chromium page.
    func sendPaste(_ text: String) {
        guard !text.isEmpty else { return }
        enqueueCommandForCurrentRun(["type": "paste", "text": text], coalesceKey: .none)
    }

    func setDemoAccent(_ index: Int) {
        let clamped = ((index % 3) + 3) % 3
        stateLock.lock()
        _demoAccentIndex = clamped
        let isDefaultLoaded = _isRunning && _lastContentKey.hasPrefix("builtin-live-web-stress")
        stateLock.unlock()

        if isDefaultLoaded {
            let html = Self.makeBuiltInInteractiveHTML(animate: Self.shouldAnimateBuiltInFallback, accentIndex: clamped)
            loadHTML(html, contentKey: "builtin-live-web-stress:\(clamped)", interactive: true)
        }
    }

    func loadDefaultInteractiveArtifact() {
        let accent: Int = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _demoAccentIndex
        }()
        let html = Self.makeBuiltInInteractiveHTML(animate: Self.shouldAnimateBuiltInFallback, accentIndex: accent)
        loadHTML(html, contentKey: "builtin-live-web-stress", interactive: true)
    }

    private func loadDefaultInteractiveArtifactOnLifecycleQueue(expectedEpoch: UInt64) {
        stateLock.lock()
        guard _currentEpoch == expectedEpoch, _isRunning, _lastContentKey.isEmpty else {
            stateLock.unlock()
            return
        }
        _lastContentKey = "builtin-live-web-stress"
        _navEpoch &+= 1
        let targetNavEpoch = _navEpoch
        let accent = _demoAccentIndex
        let run = _activeRun
        advanceNavEpochLocked(to: targetNavEpoch, clearTexture: false)
        stateLock.unlock()

        let html = Self.makeBuiltInInteractiveHTML(animate: Self.shouldAnimateBuiltInFallback, accentIndex: accent)
        guard let data = Self.encodeCommand(["type": "loadHTML", "html": html, "interactive": true, "navEpoch": targetNavEpoch]) else { return }
        run?.enqueueCommand(data, coalesceKey: .none, isCritical: true)
    }

    // MARK: - Lock-Protected Texture Pool & Mach Zero-Copy Receive Loop

    /// MUST be called while holding `stateLock` (enforces strict `stateLock` -> `textureLock` ordering).
    private func resetTextureGenerationsForNewRunLocked(activeEpoch: UInt64) {
        textureLock.lock()
        _activeTextureEpoch = activeEpoch
        _activeNavEpoch = 0
        _latestTexture = nil
        _latestGeneration = 0
        _highestSeenGeneration = 0
        _minGenerationAfterInvalidate = 0
        _latestSizePx = (0, 0)
        textureLock.unlock()
    }

    /// MUST be called while holding `stateLock` (enforces strict `stateLock` -> `textureLock` ordering).
    private func advanceNavEpochLocked(to navEpoch: UInt64, clearTexture: Bool) {
        textureLock.lock()
        _activeNavEpoch = navEpoch
        if clearTexture {
            _latestTexture = nil
            _latestSizePx = (0, 0)
            _minGenerationAfterInvalidate = max(_minGenerationAfterInvalidate, _highestSeenGeneration)
        }
        textureLock.unlock()
    }

    /// MUST be called while holding `stateLock` (enforces strict `stateLock` -> `textureLock` ordering).
    private func clearAllTexturesLocked(activeEpoch: UInt64) {
        textureLock.lock()
        _activeTextureEpoch = activeEpoch
        _activeNavEpoch = 0
        _latestTexture = nil
        _latestGeneration = 0
        _highestSeenGeneration = 0
        _minGenerationAfterInvalidate = 0
        _latestSizePx = (0, 0)
        privatePool = [nil, nil, nil, nil]
        poolSizePx = (0, 0)
        poolSlot = 0
        textureLock.unlock()
    }

    /// Receive loop owned strictly by a single `HelperRun`.
    /// Never reads shared receiver pointers or shared `DispatchGroup` across restarts.
    private func machReceiveLoop(run: HelperRun) {
        defer {
            run.destroyReceiverOnce()
            run.recvGroup.leave()
        }

        let recv = run.receiverPtr
        while !run.isCancelled {
            let keepGoing: Bool = autoreleasepool {
                if run.isCancelled { return false }

                var received = SuperspaceReceivedSurface(surface: nil, width: 0, height: 0, generation: 0)
                let status = superspace_mach_receiver_recv(recv, 150, &received)
                if status < 0 { return false }
                if status == 0 { return !run.isCancelled }

                guard let rawSurf = received.surface else { return !run.isCancelled }
                // Ownership of retained CF/IOSurfaceRef transferred from C (`IOSurfaceLookupFromMachPort`)
                let ioSurface = rawSurf.takeRetainedValue()
                let w = IOSurfaceGetWidth(ioSurface)
                let h = IOSurfaceGetHeight(ioSurface)
                let gen = received.generation
                let frameNavEpoch = gen >> 32

                guard !run.isCancelled, isCurrentEpoch(run.epoch) else {
                    return false
                }

                var epochMatches = false
                var navEpochMatches = false
                textureLock.lock()
                if _activeTextureEpoch == run.epoch {
                    epochMatches = true
                    navEpochMatches = (frameNavEpoch == _activeNavEpoch)
                    if navEpochMatches && gen > _highestSeenGeneration {
                        _highestSeenGeneration = gen
                    }
                }
                textureLock.unlock()

                guard epochMatches else {
                    return false
                }

                if !navEpochMatches {
                    // Frame belongs to a revoked/superseded navigation: ACK immediately so helper releases IOSurface,
                    // without ever blitting or publishing stale pixels.
                    sendAck(for: run, generation: gen)
                    return !run.isCancelled
                }

                if w >= 2 && h >= 2 {
                    importSurfaceToMetal(run: run, ioSurface: ioSurface, width: w, height: h, generation: gen)
                } else {
                    sendAck(for: run, generation: gen)
                }
                return !run.isCancelled
            }
            if !keepGoing { break }
        }
    }

    private func sendAck(for run: HelperRun, generation: UInt64) {
        guard !run.isCancelled, isCurrentEpoch(run.epoch) else { return }
        guard let data = Self.encodeCommand(["type": "ack", "gen": generation]) else { return }
        lifecycleQueue.async { [weak self] in
            guard let self, self.isCurrentEpoch(run.epoch) else { return }
            run.enqueueCommand(data, coalesceKey: .none, isCritical: true, neverDrop: true)
        }
    }

    private func nextPrivateTexture(width: Int, height: Int, expectedEpoch: UInt64) -> MTLTexture? {
        textureLock.lock()
        guard _activeTextureEpoch == expectedEpoch else {
            textureLock.unlock()
            return nil
        }
        if poolSizePx.0 != width || poolSizePx.1 != height {
            privatePool = [nil, nil, nil, nil]
            poolSizePx = (width, height)
            poolSlot = 0
        }
        var idx = poolSlot
        for _ in 0..<privatePool.count {
            if let candidate = privatePool[idx], let active = _latestTexture, candidate === active {
                idx = (idx + 1) % privatePool.count
                continue
            }
            break
        }
        poolSlot = (idx + 1) % privatePool.count
        if let existing = privatePool[idx] {
            textureLock.unlock()
            return existing
        }
        textureLock.unlock()

        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        dstDesc.usage = [.shaderRead]
        dstDesc.storageMode = .private
        guard let created = device.makeTexture(descriptor: dstDesc) else { return nil }

        textureLock.lock()
        if _activeTextureEpoch == expectedEpoch && poolSizePx.0 == width && poolSizePx.1 == height && idx < privatePool.count {
            privatePool[idx] = created
        }
        textureLock.unlock()
        return created
    }

    /// Binds Chromium's GPU `IOSurface` directly as a zero-copy `MTLTexture` and performs a ~0.05ms
    /// GPU-to-GPU VRAM blit into a pooled private `MTLTexture`, then ACKs ONLY the owning `HelperRun`.
    private func importSurfaceToMetal(
        run: HelperRun,
        ioSurface: IOSurfaceRef,
        width: Int,
        height: Int,
        generation: UInt64
    ) {
        // Verify pixel format is 32-bit BGRA ('BGRA' = 0x42475241) before binding .bgra8Unorm
        guard IOSurfaceGetPixelFormat(ioSurface) == 0x42475241 else {
            sendAck(for: run, generation: generation)
            return
        }

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        srcDesc.usage = [.shaderRead]
        guard let srcTex = device.makeTexture(descriptor: srcDesc, iosurface: ioSurface, plane: 0) else {
            sendAck(for: run, generation: generation)
            return
        }

        guard let dstTex = nextPrivateTexture(width: width, height: height, expectedEpoch: run.epoch),
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let blit = cmdBuf.makeBlitCommandEncoder() else {
            sendAck(for: run, generation: generation)
            return
        }

        blit.copy(
            from: srcTex,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: dstTex,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()

        // Retain both srcTex and ioSurface until GPU blit completes; verify epoch + navEpoch atomically under locks.
        let keptSurface = ioSurface
        let keptSrcTex = srcTex
        let frameNavEpoch = generation >> 32
        cmdBuf.addCompletedHandler { [weak self] _ in
            _ = keptSurface
            _ = keptSrcTex
            guard let self else { return }

            guard !run.isCancelled else { return }

            // Strict global lock ordering (`stateLock` -> `textureLock`) and atomic `_activeTextureEpoch` / `_activeNavEpoch` check:
            // a stale run or superseded navigation can NEVER publish into a replacement run or after revocation.
            var updated = false
            var notifyCallback: (() -> Void)?

            self.stateLock.lock()
            let epochValid = (self._currentEpoch == run.epoch && self._isRunning && !run.isCancelled)
            if epochValid {
                self.textureLock.lock()
                if self._activeTextureEpoch == run.epoch &&
                   frameNavEpoch == self._activeNavEpoch &&
                   generation > self._latestGeneration &&
                   generation > self._minGenerationAfterInvalidate {
                    self._latestGeneration = generation
                    self._latestTexture = dstTex
                    self._latestSizePx = (width, height)
                    updated = true
                }
                self.textureLock.unlock()

                if updated {
                    if self._swappingNavEpoch == frameNavEpoch {
                        self._swappingNavEpoch = 0
                        self._swapFallbackWorkItem?.cancel()
                        self._swapFallbackWorkItem = nil
                    }
                    self._frameCount &+= 1
                    notifyCallback = self._onNewFrame
                }
            }
            self.stateLock.unlock()

            if epochValid {
                self.sendAck(for: run, generation: generation)
            }

            if updated, let callback = notifyCallback {
                DispatchQueue.main.async {
                    callback()
                }
            }
        }
        cmdBuf.commit()
    }

    // MARK: - Calm Static Fallback Surface (0 Hz Idle by Default; Opt-In Animation for Demo/Capture)

    /// Enables continuous canvas animation ONLY during automated demo recording or visual capture runs.
    static var shouldAnimateBuiltInFallback: Bool {
        let args = CommandLine.arguments
        return args.contains("--record-demo") || args.contains("--capture-dir")
    }

    /// Built-in HTML5/CSS/JS/Canvas fallback surface when Preview has no active dev server.
    /// Renders a calm static surface (0 Hz idle) in daily use, preserving vivid `#FFFFFF`, obsidian dark,
    /// and blue/violet contrast quadrants, and animating only when explicitly requested via `?animate=1`
    /// or `--record-demo` / `--capture-dir`.
    static var builtInInteractiveHTML: String {
        makeBuiltInInteractiveHTML(animate: shouldAnimateBuiltInFallback, accentIndex: 0)
    }

    static func makeBuiltInInteractiveHTML(animate: Bool, accentIndex: Int = 0) -> String {
        let safeAccent = ((accentIndex % 3) + 3) % 3
        let animateFlag = animate ? "1" : "0"
        let fpsInitial = animate ? "60" : "0 Hz"
        let canvasTag = animate ? "Live HTML5 Canvas" : "Calm Static Optics"
        let canvasCopy = animate
            ? "Animated ribbons sweep directly behind the floating Sky Capsule so blur motion is unmistakable."
            : "Static luminous optics settle cleanly to 0 Hz idle until you interact or open a live dev server."
        return """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8" />
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data: blob:; font-src data:;" />
          <style>
            * { box-sizing: border-box; margin: 0; padding: 0; }
            html, body {
              width: 100%; height: 100%; overflow: hidden;
              font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Display', sans-serif;
              background: #080b14; color: #f8fafc;
              -webkit-font-smoothing: antialiased;
            }
            .stage {
              position: relative; width: 100%; height: 100%;
              display: grid; grid-template-rows: 1fr 1fr; grid-template-columns: 1fr 1fr;
            }
            .q {
              position: relative; padding: 54px 28px 28px; display: flex; flex-direction: column;
              justify-content: space-between; overflow: hidden;
            }
            .q-vivid {
              background: radial-gradient(circle at 20% 20%, #ec4899 0%, #6366f1 45%, #0ea5e9 100%);
            }
            .q-white {
              background: #ffffff; color: #0f172a;
              background-image: linear-gradient(rgba(15,23,42,0.06) 1px, transparent 1px),
                                linear-gradient(90deg, rgba(15,23,42,0.06) 1px, transparent 1px);
              background-size: 28px 28px;
            }
            .q-dark {
              background: radial-gradient(circle at 75% 65%, #1e293b 0%, #05070e 70%);
              padding-bottom: 112px;
            }
            .q-canvas {
              background: linear-gradient(135deg, #0f172a 0%, #312e81 50%, #db2777 100%);
              padding-bottom: 112px;
            }
            .tag {
              display: inline-flex; align-items: center; gap: 6px; width: fit-content;
              font-size: 11px; font-weight: 600; letter-spacing: 0.06em; text-transform: uppercase;
              padding: 4px 10px; border-radius: 999px;
              background: rgba(255,255,255,0.16); backdrop-filter: blur(8px);
            }
            .q-white .tag { background: rgba(15,23,42,0.07); color: #334155; }
            h2 { font-size: 24px; font-weight: 650; letter-spacing:-0.025em; margin-top: 10px; line-height: 1.15; }
            p { font-size: 13px; opacity: 0.82; margin-top: 6px; max-width: 340px; line-height: 1.45; }
            .row { display: flex; gap: 10px; align-items: center; margin-top: 14px; flex-wrap: wrap; }
            button {
              appearance: none; border: 1px solid rgba(255,255,255,0.28); cursor: pointer;
              background: rgba(15,23,42,0.42); color: #fff; font: 600 13px -apple-system, sans-serif;
              padding: 9px 16px; border-radius: 10px;
            }
            button:hover { background: rgba(15,23,42,0.68); }
            .q-white button { background: #0f172a; color: #fff; border-color: #0f172a; }
            .q-white button:hover { background: #1e293b; }
            .metric-grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 10px; margin-top: 12px; }
            .metric {
              padding: 12px 14px; border-radius: 12px;
              background: rgba(255,255,255,0.12); border: 1px solid rgba(255,255,255,0.16);
            }
            .q-white .metric { background: rgba(15,23,42,0.04); border-color: rgba(15,23,42,0.09); }
            .metric .k { font-size: 10px; text-transform: uppercase; letter-spacing: 0.06em; opacity: 0.7; }
            .metric .v { font-size: 20px; font-weight: 700; margin-top: 3px; font-variant-numeric: tabular-nums; }
            canvas { position: absolute; inset: 0; width: 100%; height: 100%; opacity: 0.88; }
            .overlay-copy { position: relative; z-index: 2; }
            .live-band {
              position: absolute; left: 0; right: 0; bottom: 0; height: 96px;
              background: linear-gradient(90deg, #ffffff 0%, #ffffff 34%, #ec4899 50%, #06b6d4 66%, #02040a 100%);
              opacity: 0.92; pointer-events: none;
            }
          </style>
        </head>
        <body data-animate="\(animateFlag)" data-accent="\(safeAccent)">
          <div class="stage">
            <div class="q q-vivid">
              <div>
                <div class="tag">Chromium GPU · IOSurface</div>
                <h2>Real DOM inside Metal Pass 0</h2>
                <p>This live HTML/CSS/JS document is rendered by Chromium into a macOS IOSurface and bound zero-copy to MTLTexture.</p>
              </div>
              <div class="row">
                <button id="btn">Clicked 0 times</button>
                <button id="themeBtn">Cycle Accent</button>
              </div>
            </div>
            <div class="q q-white">
              <div>
                <div class="tag">Stark #FFFFFF Contrast Stress</div>
                <h2>Editorial Pure White</h2>
                <p>Pinch to fullscreen — Metal's Dual-Kawase blur and Sky Smoke clamp these live white DOM pixels directly.</p>
              </div>
              <div class="metric-grid">
                <div class="metric"><div class="k">Transport</div><div class="v">Mach Port</div></div>
                <div class="metric"><div class="k">CPU Copy</div><div class="v">0 bytes</div></div>
              </div>
            </div>
            <div class="q q-dark">
              <div>
                <div class="tag">Obsidian Void</div>
                <h2>Zero OOPIF Blur Wall</h2>
                <p>Unlike WKWebView CALayerHost, Sky Smoke samples real Chromium pixels behind floating cards and capsules.</p>
              </div>
              <div class="metric-grid">
                <div class="metric"><div class="k">Clicks</div><div class="v" id="clickVal">0</div></div>
                <div class="metric"><div class="k">Idle Cadence</div><div class="v" id="fpsVal">\(fpsInitial)</div></div>
              </div>
            </div>
            <div class="q q-canvas">
              <canvas id="c"></canvas>
              <div class="overlay-copy">
                <div class="tag">\(canvasTag)</div>
                <h2>Optics Under Glass</h2>
              </div>
              <div class="overlay-copy">
                <p>\(canvasCopy)</p>
              </div>
            </div>
            <div class="live-band"></div>
          </div>
          <script>
            let clicks = 0;
            const accents = [
              'radial-gradient(circle at 20% 20%, #ec4899 0%, #6366f1 45%, #0ea5e9 100%)',
              'radial-gradient(circle at 20% 20%, #f59e0b 0%, #ef4444 45%, #7c3aed 100%)',
              'radial-gradient(circle at 20% 20%, #10b981 0%, #06b6d4 45%, #2563eb 100%)'
            ];
            let accentIdx = Number(document.body.getAttribute('data-accent')) || 0;
            document.querySelector('.q-vivid').style.background = accents[accentIdx % accents.length];

            const canvas = document.getElementById('c');
            const ctx = canvas.getContext('2d');
            let staticPhase = 1.45 + accentIdx * 0.9;

            function drawPhase(t) {
              const w = canvas.clientWidth || 400;
              const h = canvas.clientHeight || 300;
              if (canvas.width !== w || canvas.height !== h) {
                canvas.width = w;
                canvas.height = h;
              }
              ctx.clearRect(0, 0, w, h);
              for (let i = 0; i < 4; i++) {
                const x = w * (0.5 + 0.34 * Math.sin(t * (0.7 + i * 0.2) + i * 1.6));
                const y = h * (0.52 + 0.28 * Math.cos(t * (0.6 + i * 0.15) + i * 1.1));
                const r = 46 + i * 24;
                const g = ctx.createRadialGradient(x, y, 4, x, y, r);
                const hue = (210 + i * 52 + t * 28) % 360;
                g.addColorStop(0, 'hsla(' + hue + ',95%,72%,0.92)');
                g.addColorStop(1, 'hsla(' + hue + ',95%,52%,0)');
                ctx.fillStyle = g;
                ctx.beginPath();
                ctx.arc(x, y, r, 0, Math.PI * 2);
                ctx.fill();
              }
            }

            const params = new URLSearchParams(window.location.search || '');
            const animateEnabled =
              params.get('animate') === '1' ||
              document.body.getAttribute('data-animate') === '1';

            document.getElementById('btn').addEventListener('click', () => {
              clicks++;
              document.getElementById('btn').textContent = 'Clicked ' + clicks + ' time' + (clicks === 1 ? '' : 's');
              document.getElementById('clickVal').textContent = String(clicks);
            });
            document.getElementById('themeBtn').addEventListener('click', () => {
              accentIdx = (accentIdx + 1) % accents.length;
              document.querySelector('.q-vivid').style.background = accents[accentIdx];
              if (!animateEnabled) {
                staticPhase += 0.9;
                drawPhase(staticPhase);
              }
            });

            if (animateEnabled) {
              let frames = 0;
              let lastFpsT = performance.now();
              function tick(now) {
                drawPhase(now * 0.0014);
                frames++;
                if (now - lastFpsT >= 500) {
                  document.getElementById('fpsVal').textContent = String(Math.round(frames * 1000 / (now - lastFpsT)));
                  frames = 0;
                  lastFpsT = now;
                }
                requestAnimationFrame(tick);
              }
              requestAnimationFrame(tick);
            } else {
              // Calm static surface: render once and settle cleanly to 0 Hz idle.
              drawPhase(staticPhase);
              window.addEventListener('resize', () => drawPhase(staticPhase));
            }
          </script>
        </body>
        </html>
        """
    }
}
