import Foundation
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
    private var _lastRequestedSizePt: (Int, Int) = (0, 0)
    private var _lastResizeSentAt: CFAbsoluteTime = 0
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
    func ensureStarted(widthPt: Int, heightPt: Int) {
        cancelIdleShutdown()
        if isRunning {
            updateViewportSize(widthPt: widthPt, heightPt: heightPt)
            return
        }
        start(initialWidthPt: widthPt, initialHeightPt: heightPt)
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

    func start(initialWidthPt: Int = 820, initialHeightPt: Int = 760) {
        let clampedW = max(200, min(2560, initialWidthPt))
        let clampedH = max(200, min(1600, initialHeightPt))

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
        _lastResizeSentAt = CFAbsoluteTimeGetCurrent()
        _lastContentKey = ""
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
            "--fps", "60"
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
                self.lifecycleQueue.async { [weak self] in
                    self?.handleHelperMessageOnLifecycleQueue(run: run, type: type, message: msg)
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
            clearAllTexturesLocked(activeEpoch: 0)
        }
        stateLock.unlock()
    }

    private func handleHelperMessageOnLifecycleQueue(run: HelperRun, type: String, message: String?) {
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
            _idleShutdownGen &+= 1
            _idleShutdownWorkItem?.cancel()
            _idleShutdownWorkItem = nil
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
        let hadActivity = _isRunning || _activeRun != nil
        if hadActivity {
            _currentEpoch &+= 1
            _navEpoch = 0
        }
        _isRunning = false
        _isAvailable = false
        _statusNote = "Chromium OSR idle (on-demand · 0 MB)"
        _lastContentKey = ""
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

    func loadHTML(_ html: String, contentKey: String) {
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
        let targetEpoch = _currentEpoch
        _navEpoch &+= 1
        let targetNavEpoch = _navEpoch
        advanceNavEpochLocked(to: targetNavEpoch, clearTexture: hadPriorContent)
        stateLock.unlock()

        guard let data = Self.encodeCommand(["type": "loadHTML", "html": html, "navEpoch": targetNavEpoch]) else { return }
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

    /// Throttled viewport resize so pinch morphs stay 120Hz in Metal while Chromium re-layouts smoothly on settle.
    func updateViewportSize(widthPt: Int, heightPt: Int, immediate: Bool = false) {
        let w = max(200, min(2560, widthPt))
        let h = max(200, min(1600, heightPt))
        let now = CFAbsoluteTimeGetCurrent()

        stateLock.lock()
        let changed = abs(w - _lastRequestedSizePt.0) >= 8 || abs(h - _lastRequestedSizePt.1) >= 8
        let throttleOk = immediate || (now - _lastResizeSentAt) >= 0.14
        guard _isRunning && changed && throttleOk else {
            stateLock.unlock()
            return
        }
        _lastRequestedSizePt = (w, h)
        _lastResizeSentAt = now
        let targetEpoch = _currentEpoch
        stateLock.unlock()

        guard let data = Self.encodeCommand(["type": "resize", "width": w, "height": h]) else { return }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let run = (self._currentEpoch == targetEpoch && self._isRunning) ? self._activeRun : nil
            self.stateLock.unlock()
            run?.enqueueCommand(data, coalesceKey: .resize, isCritical: false)
        }
    }

    // MARK: - Input Forwarding

    func sendMouseMove(xPt: Double, yPt: Double) {
        guard xPt.isFinite, yPt.isFinite else { return }
        enqueueCommandForCurrentRun(["type": "mouseMove", "x": xPt, "y": yPt], coalesceKey: .mouseMove)
    }

    func sendMouseDown(xPt: Double, yPt: Double, clickCount: Int = 1) {
        guard xPt.isFinite, yPt.isFinite else { return }
        enqueueCommandForCurrentRun(["type": "mouseDown", "x": xPt, "y": yPt, "clickCount": clickCount], coalesceKey: .none)
    }

    func sendMouseUp(xPt: Double, yPt: Double, clickCount: Int = 1) {
        guard xPt.isFinite, yPt.isFinite else { return }
        enqueueCommandForCurrentRun(["type": "mouseUp", "x": xPt, "y": yPt, "clickCount": clickCount], coalesceKey: .none)
    }

    func sendMouseEvent(type: String, xPt: Double, yPt: Double, clickCount: Int = 1) {
        switch type {
        case "mouseMove":
            sendMouseMove(xPt: xPt, yPt: yPt)
        case "mouseDown":
            sendMouseDown(xPt: xPt, yPt: yPt, clickCount: clickCount)
        case "mouseUp":
            sendMouseUp(xPt: xPt, yPt: yPt, clickCount: clickCount)
        default:
            break
        }
    }

    func sendMouseWheel(xPt: Double, yPt: Double, deltaX: Double, deltaY: Double) {
        guard xPt.isFinite, yPt.isFinite, deltaX.isFinite, deltaY.isFinite else { return }
        enqueueCommandForCurrentRun(
            ["type": "mouseWheel", "x": xPt, "y": yPt, "deltaX": deltaX, "deltaY": deltaY],
            coalesceKey: .scroll
        )
    }

    func sendScrollEvent(xPt: Double, yPt: Double, deltaX: Double, deltaY: Double) {
        sendMouseWheel(xPt: xPt, yPt: yPt, deltaX: deltaX, deltaY: deltaY)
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
            loadHTML(html, contentKey: "builtin-live-web-stress:\(clamped)")
        }
    }

    func loadDefaultInteractiveArtifact() {
        let accent: Int = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _demoAccentIndex
        }()
        let html = Self.makeBuiltInInteractiveHTML(animate: Self.shouldAnimateBuiltInFallback, accentIndex: accent)
        loadHTML(html, contentKey: "builtin-live-web-stress")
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
        guard let data = Self.encodeCommand(["type": "loadHTML", "html": html, "navEpoch": targetNavEpoch]) else { return }
        run?.enqueueCommand(data, coalesceKey: .none, isCritical: true)
    }

    // MARK: - CSP Fragment Wrapper

    /// Inserts a CSP `<meta>` cleanly into a full HTML document without ever matching tags inside `<!-- ... -->` comments.
    private static func insertCSPMeta(_ cspMeta: String, intoFullDocument html: String) -> String {
        var idx = html.startIndex
        let end = html.endIndex
        var afterDoctype: String.Index?
        var afterHtmlOpen: String.Index?

        while idx < end {
            while idx < end && (html[idx] == " " || html[idx] == "\t" || html[idx] == "\r" || html[idx] == "\n") {
                idx = html.index(after: idx)
            }
            guard idx < end, html[idx] == "<" else { break }

            if html[idx...].hasPrefix("<!--") {
                if let closeComment = html.range(
                    of: "-->",
                    range: html.index(idx, offsetBy: 4, limitedBy: end).map { $0..<end } ?? idx..<end
                ) {
                    idx = closeComment.upperBound
                    continue
                } else {
                    break
                }
            }

            guard let tagEnd = html[idx..<end].firstIndex(of: ">") else { break }
            let afterTag = html.index(after: tagEnd)
            let tagContent = html[html.index(after: idx)..<tagEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerTag = tagContent.lowercased()

            if lowerTag.hasPrefix("!doctype") {
                afterDoctype = afterTag
                idx = afterTag
                continue
            }
            if lowerTag == "html" || lowerTag.hasPrefix("html ") || lowerTag.hasPrefix("html\t") || lowerTag.hasPrefix("html\n") {
                afterHtmlOpen = afterTag
                idx = afterTag
                continue
            }
            if lowerTag == "head" || lowerTag.hasPrefix("head ") || lowerTag.hasPrefix("head\t") || lowerTag.hasPrefix("head\n") {
                var out = html
                out.insert(contentsOf: cspMeta, at: afterTag)
                return out
            }
            break
        }

        let insertPos = afterHtmlOpen ?? afterDoctype ?? html.startIndex
        var out = html
        out.insert(contentsOf: cspMeta, at: insertPos)
        return out
    }

    /// Wraps a raw agent `superspace-ui` / `visual` HTML fragment in Superspace's quiet obsidian visual shell.
    static func wrapVisualFragment(title: String, bodyHTML: String, lightMode: Bool) -> String {
        let cspMeta = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data: blob:; font-src data:;\">"
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        let trimmed = bodyHTML.trimmingCharacters(in: trimChars)
        let lower = trimmed.lowercased()
        if lower.contains("<!doctype") || lower.contains("<html") {
            return insertCSPMeta(cspMeta, intoFullDocument: trimmed)
        }
        let bg = lightMode ? "#f5f7fb" : "#0a0d16"
        let fg = lightMode ? "#111827" : "#f1f5f9"
        let muted = lightMode ? "#64748b" : "#94a3b8"
        let fill = lightMode ? "rgba(15,23,42,0.05)" : "rgba(255,255,255,0.06)"
        let border = lightMode ? "rgba(15,23,42,0.10)" : "rgba(255,255,255,0.10)"
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">\(cspMeta)<style>
        :root { --bg:\(bg); --fg:\(fg); --muted:\(muted); --fill:\(fill); --border:\(border); --add-fg:#34d399; }
        * { box-sizing:border-box; }
        html,body { margin:0; padding:0; min-height:100vh; background:var(--bg); color:var(--fg); font:-apple-system,BlinkMacSystemFont,'SF Pro Text',sans-serif; -webkit-font-smoothing:antialiased; }
        .wrap { max-width:860px; margin:0 auto; padding:56px 32px 120px; }
        h1 { font-size:20px; font-weight:600; letter-spacing:-0.02em; margin:0 0 18px; }
        table { width:100%; border-collapse:collapse; font-size:13px; }
        th,td { text-align:left; padding:10px 12px; border-bottom:1px solid var(--border); }
        th { color:var(--muted); font-weight:500; font-size:11px; text-transform:uppercase; letter-spacing:0.04em; }
        </style></head>
        <body><div class="wrap"><h1>\(title.replacingOccurrences(of: "<", with: "&lt;"))</h1>\(trimmed)</div></body></html>
        """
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
