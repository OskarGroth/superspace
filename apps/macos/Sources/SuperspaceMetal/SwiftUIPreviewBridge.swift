import Foundation
import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import Metal
import IOSurface
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import Security
import Darwin
import CMachIOSurface
import SuperspaceCore

/// Native macOS host bridge implementing `SwiftUIPreviewTextureProvider` for:
/// - **Mode 1:** Standalone agent-authored SwiftUI artifacts compiled under an immutable,
///   deny-by-default macOS Seatbelt profile (`sandbox-exec -p`) and rendered via isolated
///   zero-Dock-icon `superspace-swiftui-host` over authenticated zero-copy Mach `IOSurface` IPC.
/// - **Mode 2A:** Real local project `#Preview` & `PreviewProvider` blocks (standalone files or
///   affirmatively confirmed SwiftPM targets built with isolated `--scratch-path` under Seatbelt).
/// - **Mode 2B:** Passive Embedded Live iOS Simulator capture via `ScreenCaptureKit` with
///   unambiguous device/runtime window matching, live-geometry PID-targeted input, Dark/Light sync,
///   and 1-click PNG screenshot attachment.
final class SwiftUIPreviewBridge: NSObject, SwiftUIPreviewTextureProvider, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    // MARK: - Synchronized Helper & Mach Receiver Lifetime Owner

    /// Guarantees single-owner lifecycle for a Mach receiver + helper process pair:
    /// - `cancelAndClose()` holds `stateLock` across `superspace_mach_receiver_close` so it can NEVER
    ///   race with `destroyReceiverAfterExit()`.
    /// - Only the receiver thread calls `destroyReceiverAfterExit()` in its `defer` block (zero UAF / double-free).
    /// - Helper `stdin` writes happen asynchronously on a dedicated serial queue with `O_NONBLOCK`.
    /// - Helper `stderr` drains continuously via `readabilityHandler` into a bounded 16 KB buffer.
    private final class HelperRun: @unchecked Sendable {
        let generation: UInt64
        let runKey: String
        let process: Process
        let stdinHandle: FileHandle
        let stdoutHandle: FileHandle
        let stderrHandle: FileHandle
        let scratchDir: URL?
        let isHeadlessSim: Bool

        private let stateLock = NSLock()
        private var _cancelled = false
        private var _receiverClosed = false
        private var _terminated = false
        private var receiverPtr: OpaquePointer?
        private var stderrRing = Data()
        private let maxStderrBytes = 16 * 1024

        let writeQueue = DispatchQueue(label: "dev.superspace.swiftui.helper-stdin", qos: .userInteractive)

        var isCancelled: Bool {
            stateLock.withLock { _cancelled }
        }

        init(
            generation: UInt64,
            runKey: String,
            process: Process,
            stdinHandle: FileHandle,
            stdoutHandle: FileHandle,
            stderrHandle: FileHandle,
            receiver: OpaquePointer,
            scratchDir: URL?,
            isHeadlessSim: Bool = false
        ) {
            self.generation = generation
            self.runKey = runKey
            self.process = process
            self.stdinHandle = stdinHandle
            self.stdoutHandle = stdoutHandle
            self.stderrHandle = stderrHandle
            self.receiverPtr = receiver
            self.scratchDir = scratchDir
            self.isHeadlessSim = isHeadlessSim

            let fd = stdinHandle.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        }

        func appendStderr(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            stateLock.withLock {
                stderrRing.append(chunk)
                if stderrRing.count > maxStderrBytes {
                    stderrRing.removeFirst(stderrRing.count - maxStderrBytes)
                }
            }
        }

        func snapshotStderrString() -> String {
            let data = stateLock.withLock { stderrRing }
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        /// Blocks inside `superspace_mach_receiver_recv` on the dedicated receiver thread ONLY.
        func recvNextSurface(timeoutMs: UInt32, out: inout SuperspaceReceivedSurface) -> Int32 {
            let ptr: OpaquePointer? = stateLock.withLock {
                (_cancelled || _receiverClosed) ? nil : receiverPtr
            }
            guard let ptr else { return -1 }
            return superspace_mach_receiver_recv(ptr, timeoutMs, &out)
        }

        /// Idempotently marks cancelled and closes the Mach port UNDER `stateLock` so `destroyReceiverAfterExit()`
        /// can never free `receiverPtr` concurrently with `superspace_mach_receiver_close`.
        func cancelAndClose() {
            stateLock.withLock {
                _cancelled = true
                if !_receiverClosed, let p = receiverPtr {
                    _receiverClosed = true
                    superspace_mach_receiver_close(p)
                }
            }
        }

        /// Called strictly ONCE by the receiver thread's `defer` after its receive loop exits.
        func destroyReceiverAfterExit() {
            let ptrToDestroy: OpaquePointer? = stateLock.withLock {
                _cancelled = true
                _receiverClosed = true
                let p = receiverPtr
                receiverPtr = nil
                return p
            }
            if let p = ptrToDestroy {
                superspace_mach_receiver_destroy(p)
            }
        }

        func enqueueCommand(_ payload: [String: Any]) {
            guard !isCancelled else { return }
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            var line = data
            line.append(0x0A)
            writeQueue.async { [weak self] in
                guard let self, !self.isCancelled else { return }
                let fd = self.stdinHandle.fileDescriptor
                guard fd >= 0 else { return }
                line.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    var offset = 0
                    while offset < rawBuf.count && !self.isCancelled {
                        let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                        if written > 0 {
                            offset += written
                        } else if written < 0 && errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                }
            }
        }

        func terminateProcessAndCleanup() {
            let shouldRun: Bool = stateLock.withLock {
                if _terminated { return false }
                _terminated = true
                return true
            }
            cancelAndClose()
            guard shouldRun else { return }

            stdoutHandle.readabilityHandler = nil
            stderrHandle.readabilityHandler = nil
            writeQueue.async { [stdinHandle] in
                try? stdinHandle.close()
            }
            if process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
                    if pid > 0 && Darwin.kill(pid, 0) == 0 {
                        Darwin.kill(pid, SIGKILL)
                    }
                }
            }
            if let dir = scratchDir {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                    try? FileManager.default.removeItem(at: dir)
                }
            }
        }
    }

    // MARK: - Core State

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue?
    private let lock = NSLock()
    /// Serializes tracked compile process registration, launch, and cancellation so a cancel can never
    /// race between setting `activeCompileProc` and calling `proc.run()`.
    private let launchLock = NSLock()
    private let compileQueue = DispatchQueue(label: "dev.superspace.swiftui.compile", qos: .userInitiated)
    private let simVideoQueue = DispatchQueue(label: "dev.superspace.swiftui.sim-video", qos: .userInteractive)

    private final class RemoteHostRun: @unchecked Sendable {
        let generation: UInt64
        let runKey: String
        let sessionId: String
        let remoteRunId: String
        let isRemoteSim: Bool
        weak var client: SuperspaceClient?
        var streamTask: Task<Void, Never>?

        init(
            generation: UInt64,
            runKey: String,
            sessionId: String,
            remoteRunId: String,
            client: SuperspaceClient,
            isRemoteSim: Bool = false
        ) {
            self.generation = generation
            self.runKey = runKey
            self.sessionId = sessionId
            self.remoteRunId = remoteRunId
            self.client = client
            self.isRemoteSim = isRemoteSim
        }

        func sendInput(_ payload: [String: Any]) {
            if isRemoteSim {
                client?.sendRemoteSimulatorInput(runId: remoteRunId, payload: payload)
            } else {
                client?.sendRemoteSwiftUIHostInput(sessionId: sessionId, runId: remoteRunId, payload: payload)
            }
        }

        func stop() {
            streamTask?.cancel()
            streamTask = nil
            if isRemoteSim {
                client?.stopRemoteSimulatorStream(runId: remoteRunId)
            } else {
                client?.stopRemoteSwiftUIHostPreview(sessionId: sessionId, runId: remoteRunId)
            }
        }
    }

    /// Single unified cancellation generation across helper runs, remote host previews, AND Simulator captures.
    private var activeGen: UInt64 = 0
    private var activeRun: HelperRun?
    private var activeRemoteRun: RemoteHostRun?
    private var activeCompileProc: Process?

    private var _latestTexture: MTLTexture?
    private var _retainedIOSurface: IOSurface?
    private var _retainedCVMetalTexture: CVMetalTexture?
    private var _frameLeaseCountsByGen: [UInt64: Int] = [:]
    private var _deferredFrameAckRunByGen: [UInt64: HelperRun] = [:]
    private var _latestHelperFrameGen: UInt64 = 0
    private var _textureRunKey: String? = nil
    private var _buildPhase: SwiftUIBuildPhase = .idle
    private var _activeRunKey: String? = nil
    private var _statusNote: String = ""
    private var _diagnostics: [SwiftUICompileDiagnostic] = []
    private var _frameCount: UInt64 = 0
    private var _compileDurationMs: Int = 0
    private var _isSimulatorStreaming: Bool = false

    private var lastViewportSizePt: CGSize = CGSize(width: 480, height: 600)
    private var lastScale: CGFloat = 2.0
    private var lastLightMode: Bool = false

    // Passive Simulator ScreenCaptureKit state
    private var simStream: SCStream?
    private var simTextureCache: CVMetalTextureCache?
    private var activeSimUDID: String?
    private var activeSimWindowID: CGWindowID = 0
    private var activeSimOwnerPID: pid_t = 0
    private var activeSimName: String = ""
    private var simStreamGen: UInt64 = 0

    /// Strictly human-authorized, PID-exact local SwiftPM Mac App runner.
    let liveMacAppRunner: LiveMacAppRunner

    var onFrameAvailable: (() -> Void)?
    var onStateChanged: (() -> Void)?

    // MARK: - SwiftUIPreviewTextureProvider

    var latestTexture: MTLTexture? {
        if let macTex = liveMacAppRunner.latestTexture, liveMacAppRunner.activeRunKey != nil {
            return macTex
        }
        return lock.withLock { _latestTexture }
    }
    var buildPhase: SwiftUIBuildPhase { lock.withLock { _buildPhase } }
    var activeRunKey: String? {
        if let macKey = liveMacAppRunner.activeRunKey {
            return macKey
        }
        return lock.withLock { _activeRunKey }
    }
    var textureRunKey: String? {
        if let macTexKey = liveMacAppRunner.textureRunKey {
            return macTexKey
        }
        return lock.withLock { _textureRunKey }
    }
    var statusNote: String { lock.withLock { _statusNote } }
    var diagnostics: [SwiftUICompileDiagnostic] { lock.withLock { _diagnostics } }
    var frameCount: UInt64 { lock.withLock { _frameCount } }
    var compileDurationMs: Int { lock.withLock { _compileDurationMs } }
    var isSimulatorStreaming: Bool { lock.withLock { _isSimulatorStreaming } }

    /// Acquires the live texture (if `textureRunKey == expectedRunKey`) and returns a reference-counted
    /// GPU-completion callback that keeps the backing `IOSurface`/`CVMetalTexture` alive until ALL GPU
    /// consumers (renderer + any active PNG snapshot readback) finish, and only then acknowledges `frameGen`
    /// to the isolated helper for safe buffer recycling.
    func acquireFrameForGPU(expectedRunKey: String) -> (texture: MTLTexture, onGPUComplete: @Sendable () -> Void)? {
        if liveMacAppRunner.textureRunKey == expectedRunKey, let macTex = liveMacAppRunner.latestTexture {
            return (macTex, {})
        }
        struct RetainedOwners: @unchecked Sendable {
            let ioSurface: IOSurface?
            let cvTexture: CVMetalTexture?
            let run: HelperRun?
            let frameGen: UInt64
        }
        let acquired: (MTLTexture, RetainedOwners)? = lock.withLock {
            guard _textureRunKey == expectedRunKey, let tex = _latestTexture else { return nil }
            let run = (activeRun?.runKey == expectedRunKey) ? activeRun : nil
            let gen = _latestHelperFrameGen
            if gen > 0, let run {
                _frameLeaseCountsByGen[gen, default: 0] += 1
                _deferredFrameAckRunByGen[gen] = run
            }
            let owners = RetainedOwners(
                ioSurface: _retainedIOSurface,
                cvTexture: _retainedCVMetalTexture,
                run: run,
                frameGen: gen
            )
            return (tex, owners)
        }
        guard let (tex, owners) = acquired else { return nil }
        return (tex, { [weak self] in
            withExtendedLifetime(owners) {
                guard let self, owners.frameGen > 0 else { return }
                let runToAck: HelperRun? = self.lock.withLock {
                    let cur = self._frameLeaseCountsByGen[owners.frameGen] ?? 0
                    if cur <= 1 {
                        self._frameLeaseCountsByGen.removeValue(forKey: owners.frameGen)
                        return self._deferredFrameAckRunByGen.removeValue(forKey: owners.frameGen) ?? owners.run
                    }
                    self._frameLeaseCountsByGen[owners.frameGen] = cur - 1
                    return nil
                }
                if let runToAck {
                    runToAck.enqueueCommand(["type": "frameAck", "gen": owners.frameGen])
                }
            }
        })
    }

    init(device: MTLDevice, commandQueue: MTLCommandQueue? = nil) {
        self.device = device
        self.commandQueue = commandQueue ?? device.makeCommandQueue()
        self.liveMacAppRunner = LiveMacAppRunner(device: device)
        super.init()
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.simTextureCache = cache
        self.liveMacAppRunner.onFrameAvailable = { [weak self] in
            self?.onFrameAvailable?()
        }
    }

    deinit {
        stopAll(clearTexture: true)
    }

    // MARK: - Lifecycle & Viewport Sync

    func setAwaitingApproval(title: String, revision: Int) {
        let (oldRun, oldRemote): (HelperRun?, RemoteHostRun?) = lock.withLock {
            activeGen &+= 1
            let prev = activeRun
            let prevRemote = activeRemoteRun
            activeRun = nil
            activeRemoteRun = nil
            _activeRunKey = nil
            _textureRunKey = nil
            _latestTexture = nil
            _retainedIOSurface = nil
            _retainedCVMetalTexture = nil
            _latestHelperFrameGen = 0
            _buildPhase = .awaitingApproval
            _statusNote = "\(title) · rev \(revision) awaiting approval"
            _diagnostics = []
            _isSimulatorStreaming = false
            return (prev, prevRemote)
        }
        oldRun?.terminateProcessAndCleanup()
        oldRemote?.stop()
        cancelActiveCompileProcess()
        stopSimulatorStream()
        liveMacAppRunner.stop()
        notifyStateChanged()
    }

    func updateViewport(sizePt: CGSize, scale: CGFloat) {
        let clampedW = max(120, min(2400, sizePt.width))
        let clampedH = max(120, min(2000, sizePt.height))
        let clampedScale = max(1.0, min(3.0, scale))
        let (changed, run, remote, isSim) = lock.withLock { () -> (Bool, HelperRun?, RemoteHostRun?, Bool) in
            let diff = abs(lastViewportSizePt.width - clampedW) > 1.5 ||
                abs(lastViewportSizePt.height - clampedH) > 1.5 ||
                abs(lastScale - clampedScale) > 0.05
            if diff {
                lastViewportSizePt = CGSize(width: clampedW, height: clampedH)
                lastScale = clampedScale
            }
            let matchingRun = (activeRun?.runKey == _activeRunKey) ? activeRun : nil
            let matchingRemote = (activeRemoteRun?.runKey == _activeRunKey) ? activeRemoteRun : nil
            return (diff, matchingRun, matchingRemote, _isSimulatorStreaming)
        }
        if changed, !isSim {
            let payload: [String: Any] = [
                "type": "resize",
                "width": Double(clampedW),
                "height": Double(clampedH),
                "scale": Double(clampedScale)
            ]
            run?.enqueueCommand(payload)
            remote?.sendInput(payload)
            liveMacAppRunner.updateViewport(sizePt: CGSize(width: clampedW, height: clampedH), scale: clampedScale)
        }
    }

    func updateAppearance(lightMode: Bool, force: Bool = false) {
        let (changed, run, remote, simUdid, gen) = lock.withLock { () -> (Bool, HelperRun?, RemoteHostRun?, String?, UInt64) in
            let diff = (lastLightMode != lightMode)
            lastLightMode = lightMode
            let matchingRun = (activeRun?.runKey == _activeRunKey) ? activeRun : nil
            let matchingRemote = (activeRemoteRun?.runKey == _activeRunKey) ? activeRemoteRun : nil
            return (diff, matchingRun, matchingRemote, _isSimulatorStreaming ? activeSimUDID : nil, activeGen)
        }
        guard changed || force else { return }
        let payload: [String: Any] = ["type": "appearance", "mode": lightMode ? "light" : "dark"]
        run?.enqueueCommand(payload)
        remote?.sendInput(payload)
        let handledBySimHelper = (run?.isHeadlessSim == true) || (remote?.isRemoteSim == true)
        if !handledBySimHelper, let udid = simUdid, Self.isValidUUID(udid) {
            let appearanceArg = lightMode ? "light" : "dark"
            compileQueue.async { [weak self] in
                guard let self, self.isCurrentGeneration(gen) else { return }
                _ = Self.runProcessWithTimeout(
                    executable: "/usr/bin/xcrun",
                    arguments: ["simctl", "ui", udid, "appearance", appearanceArg],
                    environment: Self.makeMinimalHostEnvironment(),
                    timeoutSeconds: 6.0
                )
            }
        }
    }

    func stopAll(clearTexture: Bool = true) {
        let (oldRun, oldRemote): (HelperRun?, RemoteHostRun?) = lock.withLock {
            activeGen &+= 1
            let prev = activeRun
            let prevRemote = activeRemoteRun
            activeRun = nil
            activeRemoteRun = nil
            _activeRunKey = nil
            _isSimulatorStreaming = false
            activeSimUDID = nil
            activeSimWindowID = 0
            activeSimOwnerPID = 0
            if clearTexture {
                _latestTexture = nil
                _textureRunKey = nil
                _retainedIOSurface = nil
                _retainedCVMetalTexture = nil
                _latestHelperFrameGen = 0
                _diagnostics = []
            }
            _buildPhase = .idle
            _statusNote = ""
            return (prev, prevRemote)
        }
        oldRun?.terminateProcessAndCleanup()
        oldRemote?.stop()
        cancelActiveCompileProcess()
        stopSimulatorStream()
        liveMacAppRunner.stop()
        notifyStateChanged()
    }

    private func cancelActiveCompileProcess() {
        let proc: Process? = launchLock.withLock {
            let p = activeCompileProc
            activeCompileProc = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
                if pid > 0 && Darwin.kill(pid, 0) == 0 {
                    Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    // MARK: - Mode 1 & Mode 2A: Sandboxed macOS SwiftUI Compilation & Live Host

    func compileAndRunMacOS(
        runKey: String,
        source: String,
        title: String,
        previewIndex: Int = 0,
        declarationKind: String? = nil,
        declarationName: String? = nil,
        workspaceRoot: String? = nil,
        packageRoot: String? = nil,
        moduleName: String? = nil,
        xcodeWorkspace: String? = nil,
        xcodeProject: String? = nil,
        xcodeScheme: String? = nil,
        xcodeTarget: String? = nil
    ) {
        let hasXcode = (xcodeWorkspace != nil && !(xcodeWorkspace?.isEmpty ?? true)) ||
            (xcodeProject != nil && !(xcodeProject?.isEmpty ?? true))
        let effectiveModule: String? = hasXcode
            ? (xcodeTarget ?? moduleName ?? xcodeScheme?.replacingOccurrences(of: " ", with: "_"))
            : moduleName

        // Retire the previous helper & clear texture immediately whenever run identity changes!
        // Only preserve the previous texture across an identical-runKey rebuild (zero-flash).
        let (gen, retiredRun, retiredRemote) = lock.withLock { () -> (UInt64, HelperRun?, RemoteHostRun?) in
            activeGen &+= 1
            let sameIdentity = (_activeRunKey == runKey && _textureRunKey == runKey)
            var toRetire: HelperRun? = nil
            let toRetireRemote = activeRemoteRun
            activeRemoteRun = nil
            if !sameIdentity {
                toRetire = activeRun
                activeRun = nil
                _latestTexture = nil
                _textureRunKey = nil
                _retainedIOSurface = nil
                _retainedCVMetalTexture = nil
                _latestHelperFrameGen = 0
            }
            _activeRunKey = runKey
            _buildPhase = .compiling
            _diagnostics = []
            _isSimulatorStreaming = false
            if hasXcode {
                _statusNote = "Building Xcode scheme “\(xcodeScheme ?? effectiveModule ?? title)”…"
            } else if let mod = effectiveModule, !mod.isEmpty {
                _statusNote = "Building SwiftPM target \(mod) in Seatbelt sandbox…"
            } else {
                _statusNote = "Compiling \(title) in Seatbelt sandbox…"
            }
            return (activeGen, toRetire, toRetireRemote)
        }
        retiredRun?.terminateProcessAndCleanup()
        retiredRemote?.stop()
        cancelActiveCompileProcess()
        stopSimulatorStream()
        notifyStateChanged()

        compileQueue.async { [weak self] in
            guard let self, self.isCurrentGeneration(gen) else { return }
            let startTime = CFAbsoluteTimeGetCurrent()

            guard let rawHelperURL = Self.resolveHelperBinaryURL() else {
                self.failBuild(
                    gen: gen,
                    note: "superspace-swiftui-host helper not found. Rebuild Superspace.app.",
                    diagnostics: [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: "Missing helper binary: superspace-swiftui-host")]
                )
                return
            }
            let helperURL = URL(fileURLWithPath: SwiftUISourceExtractor.canonicalSeatbeltPath(rawHelperURL.path))

            guard let toolchain = Self.resolveSwiftCToolchain() else {
                self.failBuild(
                    gen: gen,
                    note: "Xcode / Swift toolchain not found. Install Xcode Command Line Tools.",
                    diagnostics: [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: "Could not resolve macOS swiftc and SDK path via xcrun.")]
                )
                return
            }

            // Canonicalize via Darwin.realpath so Seatbelt receives `/private/var/folders/...` (URL.resolvingSymlinksInPath strips `/private`!)
            let canonicalTempRoot = SwiftUISourceExtractor.canonicalSeatbeltPath(FileManager.default.temporaryDirectory.path)
            let scratchDir = URL(fileURLWithPath: canonicalTempRoot, isDirectory: true)
                .appendingPathComponent("ss-swiftui-\(UUID().uuidString)", isDirectory: true)
            let scratchTmp = scratchDir.appendingPathComponent("tmp", isDirectory: true)
            let scratchHome = scratchDir.appendingPathComponent("home", isDirectory: true)
            let moduleCacheDir = scratchDir.appendingPathComponent("module-cache", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: scratchTmp, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: scratchHome, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: moduleCacheDir, withIntermediateDirectories: true)
            } catch {
                self.failBuild(gen: gen, note: "Could not create build scratch directory", diagnostics: [])
                return
            }

            let wrappedResult = SwiftUISourceExtractor.generateMacOSDylibSource(
                userSource: source,
                previewIndex: previewIndex,
                declarationKind: declarationKind,
                declarationName: declarationName,
                moduleImport: effectiveModule
            )
            let wrapped: SwiftUISourceExtractor.WrappedSource
            switch wrappedResult {
            case .success(let w):
                wrapped = w
            case .failure(let err):
                try? FileManager.default.removeItem(at: scratchDir)
                self.failBuild(
                    gen: gen,
                    note: err.message,
                    diagnostics: [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: err.message)]
                )
                return
            }

            let srcFile = scratchDir.appendingPathComponent("PreviewWrapper.swift")
            let dylibFile = scratchDir.appendingPathComponent("libSuperspacePreview.dylib")

            var extraSwiftFlags: [String] = []
            var readOnlyDirs: [String] = []
            var hostReadOnlyDirs: [String] = []
            var targetMinOS: String? = nil

            if hasXcode {
                guard let wsRoot = workspaceRoot, !wsRoot.isEmpty else {
                    try? FileManager.default.removeItem(at: scratchDir)
                    self.failBuild(gen: gen, note: "Missing workspace root for Xcode build", diagnostics: [])
                    return
                }
                let wsRootReal = SwiftUISourceExtractor.canonicalSeatbeltPath(wsRoot)
                let wsRootPrefix = wsRootReal.hasSuffix("/") ? wsRootReal : (wsRootReal + "/")

                var wsReal: String? = nil
                if let ws = xcodeWorkspace, !ws.isEmpty {
                    let canon = SwiftUISourceExtractor.canonicalSeatbeltPath(ws)
                    guard canon == wsRootReal || canon.hasPrefix(wsRootPrefix) else {
                        try? FileManager.default.removeItem(at: scratchDir)
                        self.failBuild(gen: gen, note: "Blocked: .xcworkspace escapes workspace boundary", diagnostics: [])
                        return
                    }
                    wsReal = canon
                }
                var projReal: String? = nil
                if let proj = xcodeProject, !proj.isEmpty {
                    let canon = SwiftUISourceExtractor.canonicalSeatbeltPath(proj)
                    guard canon == wsRootReal || canon.hasPrefix(wsRootPrefix) else {
                        try? FileManager.default.removeItem(at: scratchDir)
                        self.failBuild(gen: gen, note: "Blocked: .xcodeproj escapes workspace boundary", diagnostics: [])
                        return
                    }
                    projReal = canon
                }
                guard let containerPath = wsReal ?? projReal else {
                    try? FileManager.default.removeItem(at: scratchDir)
                    self.failBuild(gen: gen, note: "Missing Xcode workspace or project path", diagnostics: [])
                    return
                }
                let scheme = xcodeScheme ?? effectiveModule ?? URL(fileURLWithPath: containerPath).deletingPathExtension().lastPathComponent
                let targetMod = effectiveModule ?? scheme.replacingOccurrences(of: " ", with: "_")
                let containerDigest = SHA256.hash(data: Data(containerPath.utf8))
                    .map { String(format: "%02x", $0) }.joined().prefix(16)
                let derivedDataDir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Caches/Superspace/xcode-previews/\(containerDigest)", isDirectory: true)
                try? FileManager.default.createDirectory(at: derivedDataDir, withIntermediateDirectories: true)

                var xcodeArgs: [String] = []
                if let wsReal {
                    xcodeArgs += ["-workspace", wsReal]
                } else if let projReal {
                    xcodeArgs += ["-project", projReal]
                }
                xcodeArgs += [
                    "-scheme", scheme,
                    "-configuration", "Debug",
                    "-destination", "platform=macOS",
                    "-derivedDataPath", derivedDataDir.path,
                    "CODE_SIGNING_ALLOWED=NO",
                    "ONLY_ACTIVE_ARCH=YES",
                    "ENABLE_DEBUG_DYLIB=YES",
                    "build"
                ]
                var xcodeEnv = Self.makeMinimalHostEnvironment()
                xcodeEnv["DEVELOPER_DIR"] = toolchain.developerDir
                xcodeEnv["TMPDIR"] = scratchTmp.path

                let buildRes = self.runTrackedProcess(
                    gen: gen,
                    executable: "/usr/bin/xcodebuild",
                    arguments: xcodeArgs,
                    cwd: URL(fileURLWithPath: containerPath).deletingLastPathComponent().path,
                    environment: xcodeEnv,
                    timeoutSeconds: 180.0
                )
                guard self.isCurrentGeneration(gen) else {
                    try? FileManager.default.removeItem(at: scratchDir)
                    return
                }
                if buildRes.exitCode != 0 {
                    let combined = buildRes.stderr + "\n" + buildRes.stdout
                    let parsed = SwiftUICompilerDiagnosticParser.parse(combined, lineOffset: 0)
                    let tail = combined.split(separator: "\n").suffix(12).joined(separator: "\n")
                    let diags = parsed.isEmpty
                        ? [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: String(tail.prefix(600)))]
                        : parsed
                    try? FileManager.default.removeItem(at: scratchDir)
                    self.failBuild(gen: gen, note: "Xcode build failed for scheme “\(scheme)”", diagnostics: diags)
                    return
                }

                guard let located = Self.locateXcodeProducts(derivedDataDir: derivedDataDir, targetName: targetMod, schemeName: scheme) else {
                    try? FileManager.default.removeItem(at: scratchDir)
                    self.failBuild(
                        gen: gen,
                        note: "No macOS Debug products found for scheme “\(scheme)”",
                        diagnostics: [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: "Expected Debug products under \(derivedDataDir.path)/Build/Products/Debug")]
                    )
                    return
                }
                extraSwiftFlags += located.extraSwiftFlags
                readOnlyDirs.append(located.productsDir)
                hostReadOnlyDirs.append(located.productsDir)
                if let bin = located.minosBinary {
                    targetMinOS = Self.detectBinaryMinOS(binaryPath: bin)
                }
            } else if let pkgRoot = packageRoot, let mod = moduleName, !mod.isEmpty {
                guard let wsRoot = workspaceRoot, !wsRoot.isEmpty else {
                    try? FileManager.default.removeItem(at: scratchDir)
                    self.failBuild(gen: gen, note: "Missing workspace root for SwiftPM build", diagnostics: [])
                    return
                }
                let wsReal = SwiftUISourceExtractor.canonicalSeatbeltPath(wsRoot)
                let pkgReal = SwiftUISourceExtractor.canonicalSeatbeltPath(pkgRoot)
                let wsPrefix = wsReal.hasSuffix("/") ? wsReal : (wsReal + "/")
                guard pkgReal == wsReal || pkgReal.hasPrefix(wsPrefix) else {
                    try? FileManager.default.removeItem(at: scratchDir)
                    self.failBuild(gen: gen, note: "Blocked: SwiftPM package escapes workspace boundary", diagnostics: [])
                    return
                }
                readOnlyDirs.append(pkgReal)

                let spmScratch = scratchDir.appendingPathComponent("spm-build", isDirectory: true)
                try? FileManager.default.createDirectory(at: spmScratch, withIntermediateDirectories: true)

                // Immutable Seatbelt profile passed directly via `-p` (never writable on disk by child!)
                let spmProfile = SwiftUISourceExtractor.buildCompilerSeatbeltProfile(
                    scratchDir: scratchDir.path,
                    readOnlyExtraDirs: readOnlyDirs,
                    developerDir: toolchain.developerDir
                )
                let spmEnv = Self.makeSandboxedEnvironment(scratchDir: scratchDir, includeDeveloperDir: true)
                let buildRes = self.runTrackedProcess(
                    gen: gen,
                    executable: "/usr/bin/sandbox-exec",
                    arguments: [
                        "-p", spmProfile,
                        "/usr/bin/swift", "build",
                        "--disable-sandbox",
                        "--package-path", pkgReal,
                        "--scratch-path", spmScratch.path,
                        "--disable-automatic-resolution",
                        "--skip-update",
                        "-Xswiftc", "-Xfrontend", "-Xswiftc", "-disable-sandbox",
                        "--target", mod
                    ],
                    cwd: scratchDir.path,
                    environment: spmEnv,
                    timeoutSeconds: 90.0
                )
                guard self.isCurrentGeneration(gen) else {
                    try? FileManager.default.removeItem(at: scratchDir)
                    return
                }
                if buildRes.exitCode != 0 {
                    let parsed = SwiftUICompilerDiagnosticParser.parse(buildRes.stderr + "\n" + buildRes.stdout, lineOffset: 0)
                    let fallbackMsg = (buildRes.stderr.isEmpty ? buildRes.stdout : buildRes.stderr)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let diags = parsed.isEmpty
                        ? [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: String(fallbackMsg.prefix(400)))]
                        : parsed
                    try? FileManager.default.removeItem(at: scratchDir)
                    self.failBuild(gen: gen, note: "SwiftPM build failed for target \(mod)", diagnostics: diags)
                    return
                }

                let binPathRes = self.runTrackedProcess(
                    gen: gen,
                    executable: "/usr/bin/sandbox-exec",
                    arguments: [
                        "-p", spmProfile,
                        "/usr/bin/swift", "build",
                        "--disable-sandbox",
                        "--package-path", pkgReal,
                        "--scratch-path", spmScratch.path,
                        "--show-bin-path"
                    ],
                    cwd: scratchDir.path,
                    environment: spmEnv,
                    timeoutSeconds: 10.0
                )
                let debugDir = binPathRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !debugDir.isEmpty && FileManager.default.fileExists(atPath: debugDir) {
                    extraSwiftFlags += ["-I", debugDir, "-I", "\(debugDir)/Modules"]
                    let modBuildDir = URL(fileURLWithPath: debugDir).appendingPathComponent("\(mod).build")
                    if let objFiles = try? FileManager.default.contentsOfDirectory(at: modBuildDir, includingPropertiesForKeys: nil) {
                        let objs = objFiles.filter { $0.pathExtension == "o" }.map(\.path)
                        extraSwiftFlags += objs
                    }
                    let dylibCandidate = URL(fileURLWithPath: debugDir).appendingPathComponent("lib\(mod).dylib")
                    if FileManager.default.fileExists(atPath: dylibCandidate.path) {
                        extraSwiftFlags += ["-L", debugDir, "-l\(mod)", "-Xlinker", "-rpath", "-Xlinker", debugDir]
                    }
                }
            }

            let compilerProfile = SwiftUISourceExtractor.buildCompilerSeatbeltProfile(
                scratchDir: scratchDir.path,
                readOnlyExtraDirs: readOnlyDirs,
                developerDir: toolchain.developerDir
            )
            do {
                try wrapped.source.write(to: srcFile, atomically: true, encoding: .utf8)
            } catch {
                try? FileManager.default.removeItem(at: scratchDir)
                self.failBuild(gen: gen, note: "Failed to stage SwiftUI wrapper source", diagnostics: [])
                return
            }

            // Invoke resolved `swiftc -sdk <sdkPath>` directly under Seatbelt (avoids xcrun_db writes outside scratchDir!)
            // Pass `-Xfrontend -disable-sandbox` so `swift-plugin-server` (for @State/@Observable macros) runs cleanly
            // inside our outer deny-by-default Seatbelt sandbox without attempting forbidden nested `sandbox_apply`.
            var swiftcArgs: [String] = [
                "-p", compilerProfile,
                toolchain.swiftcPath,
                "-sdk", toolchain.sdkPath,
            ]
            if let minOS = targetMinOS {
                #if arch(arm64)
                swiftcArgs += ["-target", "arm64-apple-macos\(minOS)"]
                #else
                swiftcArgs += ["-target", "x86_64-apple-macos\(minOS)"]
                #endif
            }
            swiftcArgs += [
                "-emit-library",
                "-Onone",
                "-Xfrontend", "-disable-sandbox",
                "-module-cache-path", moduleCacheDir.path,
                "-suppress-warnings",
                "-o", dylibFile.path,
                srcFile.path
            ]
            swiftcArgs.append(contentsOf: extraSwiftFlags)

            let compileRes = self.runTrackedProcess(
                gen: gen,
                executable: "/usr/bin/sandbox-exec",
                arguments: swiftcArgs,
                cwd: scratchDir.path,
                environment: Self.makeSandboxedEnvironment(scratchDir: scratchDir, includeDeveloperDir: true),
                timeoutSeconds: 35.0
            )
            guard self.isCurrentGeneration(gen) else {
                try? FileManager.default.removeItem(at: scratchDir)
                return
            }

            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded())
            if compileRes.exitCode != 0 || !FileManager.default.fileExists(atPath: dylibFile.path) {
                let combinedOut = compileRes.stderr.isEmpty ? compileRes.stdout : compileRes.stderr
                let parsed = SwiftUICompilerDiagnosticParser.parse(combinedOut, lineOffset: wrapped.userCodeLineOffset)
                let fallback = combinedOut.trimmingCharacters(in: .whitespacesAndNewlines)
                let diags = parsed.isEmpty
                    ? [SwiftUICompileDiagnostic(
                        line: 1, column: 1, severity: "error",
                        message: fallback.isEmpty ? "Swift compilation failed (exit \(compileRes.exitCode))" : String(fallback.prefix(400))
                    )]
                    : parsed
                try? FileManager.default.removeItem(at: scratchDir)
                self.failBuild(gen: gen, note: "Compile failed (\(elapsedMs)ms)", diagnostics: diags)
                return
            }

            self.launchSandboxedHelper(
                gen: gen,
                runKey: runKey,
                helperURL: helperURL,
                dylibURL: dylibFile,
                scratchDir: scratchDir,
                title: title,
                compileMs: elapsedMs,
                hostReadOnlyDirs: hostReadOnlyDirs
            )
        }
    }

    /// Starts an explicit human-confirmed SwiftUI `#Preview` build & live interactive Retina PNG frame stream
    /// on the paired remote host Mac over Tailscale, rendering received frames natively into Metal.
    func startRemoteHostPreview(
        runKey: String,
        client: SuperspaceClient,
        sessionId: String,
        previewId: String,
        title: String,
        expectedBuildKind: String,
        expectedContainer: String?,
        expectedScheme: String?,
        targetLabel: String? = nil
    ) {
        let (gen, retiredRun, retiredRemote, vpSize, vpScale, light) = lock.withLock { () -> (UInt64, HelperRun?, RemoteHostRun?, CGSize, CGFloat, Bool) in
            activeGen &+= 1
            let prev = activeRun
            let prevRemote = activeRemoteRun
            activeRun = nil
            activeRemoteRun = nil
            let sameIdentity = (_activeRunKey == runKey && _textureRunKey == runKey)
            if !sameIdentity {
                _latestTexture = nil
                _textureRunKey = nil
                _retainedIOSurface = nil
                _retainedCVMetalTexture = nil
                _latestHelperFrameGen = 0
            }
            _activeRunKey = runKey
            _buildPhase = .compiling
            _diagnostics = []
            _isSimulatorStreaming = false
            _statusNote = targetLabel.map { "Building “\($0)” on paired host Mac…" } ?? "Building \(title) on paired host Mac…"
            return (activeGen, prev, prevRemote, lastViewportSizePt, lastScale, lastLightMode)
        }
        retiredRun?.terminateProcessAndCleanup()
        retiredRemote?.stop()
        cancelActiveCompileProcess()
        stopSimulatorStream()
        notifyStateChanged()

        client.startRemoteSwiftUIHostPreview(
            sessionId: sessionId,
            previewId: previewId,
            expectedBuildKind: expectedBuildKind,
            expectedContainer: expectedContainer,
            expectedScheme: expectedScheme,
            width: Double(vpSize.width),
            height: Double(vpSize.height),
            scale: Double(vpScale),
            appearance: light ? "light" : "dark"
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                guard self.isCurrentGeneration(gen) else { return }
                self.failBuild(
                    gen: gen,
                    note: err.localizedDescription,
                    diagnostics: [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: err.localizedDescription)]
                )
            case .success(let started):
                // If user cancelled or switched previews while the HTTP start call was in-flight, immediately stop the orphaned host run!
                guard self.isCurrentGeneration(gen) else {
                    client.stopRemoteSwiftUIHostPreview(sessionId: sessionId, runId: started.runId)
                    return
                }
                let remoteRun = RemoteHostRun(
                    generation: gen,
                    runKey: runKey,
                    sessionId: sessionId,
                    remoteRunId: started.runId,
                    client: client
                )
                let installed: Bool = self.lock.withLock {
                    guard self.activeGen == gen else { return false }
                    self.activeRemoteRun = remoteRun
                    self._statusNote = started.statusNote
                    return true
                }
                guard installed else {
                    remoteRun.stop()
                    return
                }
                self.notifyStateChanged()

                remoteRun.streamTask = client.streamRemoteSwiftUIHostEvents(
                    sessionId: sessionId,
                    runId: started.runId,
                    onEvent: { [weak self, weak remoteRun] eventName, payload in
                        guard let self, self.isCurrentGeneration(gen) else { return }
                        if eventName == "status" {
                            let phaseRaw = (payload["phase"] as? String) ?? "compiling"
                            let note = (payload["statusNote"] as? String) ?? ""
                            let dur = (payload["compileDurationMs"] as? Int) ?? 0
                            let rawDiags = (payload["diagnostics"] as? [[String: Any]]) ?? []
                            let diags: [SwiftUICompileDiagnostic] = rawDiags.compactMap { d in
                                guard let msg = d["message"] as? String else { return nil }
                                return SwiftUICompileDiagnostic(
                                    line: (d["line"] as? Int) ?? 1,
                                    column: (d["column"] as? Int) ?? 1,
                                    severity: (d["severity"] as? String) ?? "error",
                                    message: msg
                                )
                            }
                            if phaseRaw == "error" {
                                self.failBuild(gen: gen, note: note.isEmpty ? "Remote host preview failed" : note, diagnostics: diags)
                            } else {
                                self.lock.withLock {
                                    guard self.activeGen == gen else { return }
                                    if !note.isEmpty { self._statusNote = note }
                                    if dur > 0 { self._compileDurationMs = dur }
                                    self._diagnostics = diags
                                    if phaseRaw == "running" && self._latestTexture != nil {
                                        self._buildPhase = .running
                                    }
                                }
                                self.notifyStateChanged()
                            }
                        } else if eventName == "frame",
                                  let b64 = payload["pngBase64"] as? String,
                                  let pngData = Data(base64Encoded: b64),
                                  let tex = self.decodePNGToTexture(pngData) {
                            let frameGen = UInt64((payload["gen"] as? Int) ?? 0)
                            let (published, transitioned): (Bool, Bool) = self.lock.withLock {
                                guard self.activeGen == gen else { return (false, false) }
                                let wasRunning = (self._buildPhase == .running)
                                self._retainedIOSurface = nil
                                self._retainedCVMetalTexture = nil
                                self._latestTexture = tex
                                self._latestHelperFrameGen = frameGen
                                self._textureRunKey = runKey
                                self._frameCount &+= 1
                                self._buildPhase = .running
                                return (true, !wasRunning)
                            }
                            if published {
                                if frameGen > 0 {
                                    remoteRun?.sendInput(["type": "frameAck", "gen": Int(frameGen)])
                                }
                                if transitioned { self.notifyStateChanged() }
                                DispatchQueue.main.async { [weak self] in
                                    self?.onFrameAvailable?()
                                }
                            }
                        }
                    },
                    onClosed: { [weak self] errMsg in
                        guard let self, self.isCurrentGeneration(gen) else { return }
                        if let errMsg, !errMsg.isEmpty {
                            let isRunning = self.lock.withLock { self._buildPhase == .running }
                            if !isRunning {
                                self.failBuild(
                                    gen: gen,
                                    note: errMsg,
                                    diagnostics: [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: errMsg)]
                                )
                            }
                        }
                    }
                )
            }
        }
    }

    private func decodePNGToTexture(_ pngData: Data) -> MTLTexture? {
        guard let src = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let w = cgImg.width
        let h = cgImg.height
        guard w > 0, h > 0 else { return nil }
        let bpr = ((w * 4) + 63) & ~63
        var buf = Data(count: bpr * h)
        let ok: Bool = buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            let cs = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let ctx = CGContext(
                data: base,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: cs,
                bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        #if os(macOS)
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        desc.storageMode = .shared
        #endif
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        buf.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
        }
        return tex
    }

    private static func locateXcodeProducts(
        derivedDataDir: URL,
        targetName: String,
        schemeName: String? = nil
    ) -> (productsDir: String, extraSwiftFlags: [String], minosBinary: String?)? {
        let derivedReal = SwiftUISourceExtractor.canonicalSeatbeltPath(derivedDataDir.path)
        let derivedPrefix = derivedReal.hasSuffix("/") ? derivedReal : (derivedReal + "/")
        let rawProd = URL(fileURLWithPath: derivedReal, isDirectory: true).appendingPathComponent("Build/Products/Debug", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: rawProd.path) else { return nil }
        let prodReal = SwiftUISourceExtractor.canonicalSeatbeltPath(rawProd.path)
        // Security invariant: ensure resolved `Build/Products/Debug` cannot escape `derivedDataDir` via symlink.
        guard prodReal == derivedReal || prodReal.hasPrefix(derivedPrefix) else { return nil }
        let prodURL = URL(fileURLWithPath: prodReal, isDirectory: true)
        let entries = (try? fm.contentsOfDirectory(atPath: prodReal)) ?? []

        var flags: [String] = ["-I", prodReal, "-F", prodReal]
        let pkgFrameworks = prodURL.appendingPathComponent("PackageFrameworks").path
        if fm.fileExists(atPath: pkgFrameworks) {
            flags += ["-F", pkgFrameworks, "-Xlinker", "-rpath", "-Xlinker", pkgFrameworks]
        }
        flags += ["-Xlinker", "-rpath", "-Xlinker", prodReal]

        // 1. Exact `<App>.app/Contents/MacOS/<Target>.debug.dylib` match first (never grab an unrelated cached app!)
        let appDirs = entries.filter { $0.hasSuffix(".app") }.sorted { a, b in
            let aMatch = a.lowercased() == "\(targetName.lowercased()).app"
            let bMatch = b.lowercased() == "\(targetName.lowercased()).app"
            return aMatch && !bMatch
        }
        for appName in appDirs {
            let macOSDir = prodURL.appendingPathComponent("\(appName)/Contents/MacOS").path
            guard fm.fileExists(atPath: macOSDir) else { continue }
            let exact = URL(fileURLWithPath: macOSDir).appendingPathComponent("\(targetName).debug.dylib").path
            if fm.fileExists(atPath: exact) {
                flags += [exact, "-Xlinker", "-rpath", "-Xlinker", macOSDir]
                return (prodReal, flags, exact)
            }
        }

        // 2. Exact framework target
        let fwBin = prodURL.appendingPathComponent("\(targetName).framework/\(targetName)").path
        if fm.fileExists(atPath: fwBin) {
            flags += ["-framework", targetName]
            return (prodReal, flags, fwBin)
        }

        // 3. Exact object target (`<Target>.o` + sibling dependency `.o` files)
        let targetObj = prodURL.appendingPathComponent("\(targetName).o").path
        if fm.fileExists(atPath: targetObj) {
            let objs = entries
                .filter { $0.hasSuffix(".o") && !$0.lowercased().hasSuffix("tests.o") }
                .map { prodURL.appendingPathComponent($0).path }
            flags += objs
            if let fwItems = try? fm.contentsOfDirectory(atPath: pkgFrameworks) {
                for fw in fwItems where fw.hasSuffix(".framework") {
                    flags += ["-framework", String(fw.dropLast(".framework".count))]
                }
            }
            return (prodReal, flags, targetObj)
        }

        // 4. Fallback: `.debug.dylib` inside an `.app` whose bundle name matches the requested scheme
        if let schemeName,
           let schemeApp = appDirs.first(where: { $0.lowercased() == "\(schemeName.lowercased()).app" }) {
            let macOSDir = prodURL.appendingPathComponent("\(schemeApp)/Contents/MacOS").path
            if let macItems = try? fm.contentsOfDirectory(atPath: macOSDir),
               let anyDebug = macItems.first(where: { $0.hasSuffix(".debug.dylib") }) {
                let dylibPath = URL(fileURLWithPath: macOSDir).appendingPathComponent(anyDebug).path
                flags += [dylibPath, "-Xlinker", "-rpath", "-Xlinker", macOSDir]
                return (prodReal, flags, dylibPath)
            }
        }

        return (prodReal, flags, nil)
    }

    private static func detectBinaryMinOS(binaryPath: String) -> String? {
        let res = runProcessWithTimeout(
            executable: "/usr/bin/otool",
            arguments: ["-l", binaryPath],
            environment: makeMinimalHostEnvironment(),
            timeoutSeconds: 5.0
        )
        guard res.exitCode == 0 else { return nil }
        guard let re = try? NSRegularExpression(pattern: #"\bminos\s+(\d+\.\d+)"#) else { return nil }
        let ns = res.stdout as NSString
        guard let m = re.firstMatch(in: res.stdout, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private func launchSandboxedHelper(
        gen: UInt64,
        runKey: String,
        helperURL: URL,
        dylibURL: URL,
        scratchDir: URL,
        title: String,
        compileMs: Int,
        hostReadOnlyDirs: [String] = []
    ) {
        guard isCurrentGeneration(gen) else {
            try? FileManager.default.removeItem(at: scratchDir)
            return
        }

        var tokenBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes) == errSecSuccess else {
            try? FileManager.default.removeItem(at: scratchDir)
            failBuild(gen: gen, note: "Failed to generate Mach auth token", diagnostics: [])
            return
        }
        let tokenHex = tokenBytes.map { String(format: "%02x", $0) }.joined()
        let serviceName = "dev.superspace.swiftui.\(ProcessInfo.processInfo.processIdentifier).\(gen)"

        let receiverPtr: OpaquePointer? = serviceName.withCString { cName in
            tokenBytes.withUnsafeBufferPointer { tokBuf in
                guard let base = tokBuf.baseAddress else { return nil }
                return superspace_mach_receiver_create(cName, base)
            }
        }
        guard let receiver = receiverPtr else {
            try? FileManager.default.removeItem(at: scratchDir)
            failBuild(gen: gen, note: "Could not register Mach IOSurface receiver", diagnostics: [])
            return
        }

        // Pass immutable host Seatbelt profile directly via `-p` (zero writable policy file on disk!)
        let hostProfile = SwiftUISourceExtractor.buildHostSeatbeltProfile(
            scratchDir: scratchDir.path,
            hostBinaryPath: helperURL.path,
            machServiceName: serviceName,
            readOnlyExtraDirs: hostReadOnlyDirs
        )

        let (vpSize, vpScale, light) = lock.withLock { (lastViewportSizePt, lastScale, lastLightMode) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        proc.arguments = [
            "-p", hostProfile,
            helperURL.path,
            "--dylib", dylibURL.path,
            "--service", serviceName,
            "--token", tokenHex,
            "--width", String(format: "%.1f", vpSize.width),
            "--height", String(format: "%.1f", vpSize.height),
            "--scale", String(format: "%.2f", vpScale),
            "--appearance", light ? "light" : "dark"
        ]
        proc.currentDirectoryURL = scratchDir
        proc.environment = Self.makeSandboxedEnvironment(scratchDir: scratchDir, includeDeveloperDir: false)

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let newRun = HelperRun(
            generation: gen,
            runKey: runKey,
            process: proc,
            stdinHandle: inPipe.fileHandleForWriting,
            stdoutHandle: outPipe.fileHandleForReading,
            stderrHandle: errPipe.fileHandleForReading,
            receiver: receiver,
            scratchDir: scratchDir
        )

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            newRun.appendStderr(chunk)
        }

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                guard let d = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let t = obj["type"] as? String else { continue }
                if t == "error", let msg = obj["message"] as? String {
                    // Immediately terminate & clean up failed helper so it cannot linger or keep rendering
                    newRun.terminateProcessAndCleanup()
                    self?.failBuild(gen: gen, note: msg, diagnostics: [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: msg)])
                }
            }
        }

        proc.terminationHandler = { [weak self] p in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let wasCancelled = newRun.isCancelled
            newRun.cancelAndClose()
            guard let self, !wasCancelled, self.isCurrentGeneration(gen) else { return }
            if p.terminationStatus != 0 {
                let errStr = newRun.snapshotStderrString()
                let msg = errStr.isEmpty ? "SwiftUI preview exited (status \(p.terminationStatus))" : String(errStr.prefix(260))
                self.failBuild(gen: gen, note: msg, diagnostics: [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: msg)])
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            newRun.destroyReceiverAfterExit()
            try? FileManager.default.removeItem(at: scratchDir)
            failBuild(gen: gen, note: "Failed to launch sandboxed SwiftUI host: \(error.localizedDescription)", diagnostics: [])
            return
        }

        let oldRun: HelperRun? = lock.withLock {
            guard activeGen == gen else { return nil }
            let prev = activeRun
            activeRun = newRun
            _compileDurationMs = compileMs
            _statusNote = "Live macOS Sandbox · \(compileMs)ms"
            return prev
        }
        guard isCurrentGeneration(gen) else {
            newRun.terminateProcessAndCleanup()
            newRun.destroyReceiverAfterExit()
            return
        }

        notifyStateChanged()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var retiredOld = false
            defer {
                if !retiredOld { oldRun?.terminateProcessAndCleanup() }
                newRun.destroyReceiverAfterExit()
            }
            while !newRun.isCancelled {
                var received = SuperspaceReceivedSurface(surface: nil, width: 0, height: 0, generation: 0)
                let st = newRun.recvNextSurface(timeoutMs: 150, out: &received)
                if st < 0 { break }
                if st == 0 { continue }
                guard let rawSurf = received.surface else { continue }
                let ioSurf = rawSurf.takeRetainedValue()
                let w = IOSurfaceGetWidth(ioSurf)
                let h = IOSurfaceGetHeight(ioSurf)
                guard w > 0, h > 0, let self, self.isCurrentGeneration(gen) else { break }

                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: w,
                    height: h,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared
                if let tex = self.device.makeTexture(descriptor: desc, iosurface: ioSurf, plane: 0) {
                    let (published, transitionedToRunning): (Bool, Bool) = self.lock.withLock {
                        guard self.activeGen == gen else { return (false, false) }
                        let wasRunning = (self._buildPhase == .running)
                        self._retainedIOSurface = ioSurf
                        self._retainedCVMetalTexture = nil
                        self._latestTexture = tex
                        self._latestHelperFrameGen = received.generation
                        self._textureRunKey = runKey
                        self._frameCount &+= 1
                        self._buildPhase = .running
                        return (true, !wasRunning)
                    }
                    guard published else { break }
                    if !retiredOld {
                        retiredOld = true
                        oldRun?.terminateProcessAndCleanup()
                    }
                    if transitionedToRunning {
                        self.notifyStateChanged()
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.onFrameAvailable?()
                    }
                }
            }
        }
    }

    // MARK: - Mode 2B: Passive Embedded Live iOS Simulator (`ScreenCaptureKit`)

    /// Enumerates available Apple iOS/iPadOS Simulators directly on this local Mac via `xcrun simctl`.
    /// Works identically whether Superspace is connected to localhost or paired remotely over Tailscale.
    func listLocalSimulators(completion: @escaping ([SimulatorDeviceInfo]) -> Void) {
        compileQueue.async {
            let res = Self.runProcessWithTimeout(
                executable: "/usr/bin/xcrun",
                arguments: ["simctl", "list", "devices", "available", "-j"],
                environment: Self.makeMinimalHostEnvironment(),
                timeoutSeconds: 10.0
            )
            guard res.exitCode == 0,
                  let data = res.stdout.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let devicesByRuntime = obj["devices"] as? [String: [[String: Any]]] else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            var out: [SimulatorDeviceInfo] = []
            for (runtime, list) in devicesByRuntime {
                guard runtime.contains("iOS") || runtime.contains("iPadOS") else { continue }
                let osVersion = runtime
                    .replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "")
                    .replacingOccurrences(of: "-", with: " ")
                    .replacingOccurrences(of: "iOS ", with: "iOS ")
                // Normalize "iOS 27 0" -> "iOS 27.0"
                let parts = osVersion.split(separator: " ")
                let cleanOS = parts.count >= 3
                    ? "\(parts[0]) \(parts.dropFirst().joined(separator: "."))"
                    : osVersion
                for d in list {
                    guard (d["isAvailable"] as? Bool) != false,
                          let udid = d["udid"] as? String,
                          let name = d["name"] as? String else { continue }
                    let state = (d["state"] as? String) ?? "Shutdown"
                    let lower = name.lowercased()
                    let family = lower.contains("ipad") ? "ipad" : (lower.contains("iphone") ? "iphone" : "other")
                    out.append(SimulatorDeviceInfo(
                        udid: udid,
                        name: name,
                        state: state,
                        osVersion: cleanOS,
                        deviceFamily: family
                    ))
                }
            }
            out.sort { a, b in
                if a.isBooted != b.isBooted { return a.isBooted && !b.isBooted }
                if a.osVersion != b.osVersion { return a.osVersion > b.osVersion }
                return a.name < b.name
            }
            DispatchQueue.main.async { completion(out) }
        }
    }

    func attachSimulatorCapture(runKey: String, udid: String, deviceName: String, osVersion: String = "") {
        guard Self.isValidUUID(udid) else {
            let gen = lock.withLock { () -> UInt64 in
                activeGen &+= 1
                _activeRunKey = runKey
                return activeGen
            }
            failBuild(gen: gen, note: "Invalid simulator UDID", diagnostics: [])
            return
        }

        let (gen, oldRun, oldRemote) = lock.withLock { () -> (UInt64, HelperRun?, RemoteHostRun?) in
            activeGen &+= 1
            let prev = activeRun
            let prevRemote = activeRemoteRun
            activeRun = nil
            activeRemoteRun = nil
            _activeRunKey = runKey
            _textureRunKey = nil
            _latestTexture = nil
            _retainedIOSurface = nil
            _retainedCVMetalTexture = nil
            _latestHelperFrameGen = 0
            _buildPhase = .compiling
            _statusNote = "Connecting \(deviceName)…"
            _diagnostics = []
            _isSimulatorStreaming = false
            activeSimUDID = udid
            activeSimName = deviceName
            activeSimWindowID = 0
            activeSimOwnerPID = 0
            return (activeGen, prev, prevRemote)
        }
        oldRun?.terminateProcessAndCleanup()
        oldRemote?.stop()
        cancelActiveCompileProcess()
        stopSimulatorStream()
        liveMacAppRunner.stop()
        notifyStateChanged()

        compileQueue.async { [weak self] in
            // Validate generation BEFORE launching any Simulator helper or fallback!
            guard let self, self.isCurrentGeneration(gen) else { return }
            if let simHelperURL = Self.resolveSimHostBinaryURL() {
                self.launchHeadlessSimulatorHelper(
                    gen: gen,
                    runKey: runKey,
                    helperURL: simHelperURL,
                    udid: udid,
                    deviceName: deviceName,
                    osVersion: osVersion
                )
            } else {
                self.attachScreenCaptureSimulatorFallback(
                    gen: gen,
                    runKey: runKey,
                    udid: udid,
                    deviceName: deviceName,
                    osVersion: osVersion
                )
            }
        }
    }

    /// Launches the isolated `superspace-sim-host` process to stream a booted iOS/iPadOS Simulator's
    /// `CoreSimulator` framebuffer zero-copy over Mach `IOSurface` (zero Screen Recording permission,
    /// zero `Simulator.app` window) with direct `IndigoHID` touch/scroll/keyboard/button forwarding.
    private func launchHeadlessSimulatorHelper(
        gen: UInt64,
        runKey: String,
        helperURL: URL,
        udid: String,
        deviceName: String,
        osVersion: String
    ) {
        guard isCurrentGeneration(gen) else { return }

        var tokenBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes) == errSecSuccess else {
            attachScreenCaptureSimulatorFallback(gen: gen, runKey: runKey, udid: udid, deviceName: deviceName, osVersion: osVersion)
            return
        }
        let tokenHex = tokenBytes.map { String(format: "%02x", $0) }.joined()
        let serviceName = "dev.superspace.sim.\(ProcessInfo.processInfo.processIdentifier).\(gen)"

        let receiverPtr: OpaquePointer? = serviceName.withCString { cName in
            tokenBytes.withUnsafeBufferPointer { tokBuf in
                guard let base = tokBuf.baseAddress else { return nil }
                return superspace_mach_receiver_create(cName, base)
            }
        }
        guard let receiver = receiverPtr else {
            attachScreenCaptureSimulatorFallback(gen: gen, runKey: runKey, udid: udid, deviceName: deviceName, osVersion: osVersion)
            return
        }

        let light = lock.withLock { lastLightMode }
        let devDir = Self.resolveSwiftCToolchain()?.developerDir ?? "/Applications/Xcode.app/Contents/Developer"

        let proc = Process()
        proc.executableURL = helperURL
        proc.arguments = [
            "--udid", udid,
            "--service", serviceName,
            "--token", tokenHex,
            "--appearance", light ? "light" : "dark",
            "--developer-dir", devDir
        ]
        proc.environment = Self.makeMinimalHostEnvironment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let newRun = HelperRun(
            generation: gen,
            runKey: runKey,
            process: proc,
            stdinHandle: inPipe.fileHandleForWriting,
            stdoutHandle: outPipe.fileHandleForReading,
            stderrHandle: errPipe.fileHandleForReading,
            receiver: receiver,
            scratchDir: nil,
            isHeadlessSim: true
        )

        let outBufLock = NSLock()
        var outPartial = Data()
        var didTriggerFallback = false

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            newRun.appendStderr(chunk)
        }

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let lines: [Data] = outBufLock.withLock {
                outPartial.append(chunk)
                if outPartial.count > 256 * 1024 {
                    outPartial.removeAll(keepingCapacity: false)
                    return []
                }
                var extracted: [Data] = []
                while let nl = outPartial.firstIndex(of: 0x0A) {
                    let line = outPartial[outPartial.startIndex..<nl]
                    outPartial.removeSubrange(outPartial.startIndex...nl)
                    if !line.isEmpty { extracted.append(Data(line)) }
                }
                return extracted
            }
            for lineData in lines {
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let t = obj["type"] as? String else { continue }
                if t == "error" {
                    let msg = (obj["message"] as? String) ?? "Headless Simulator failed"
                    let fallbackKind = obj["fallback"] as? String
                    let shouldFallbackNow: Bool = outBufLock.withLock {
                        if fallbackKind == "screencapture", !didTriggerFallback {
                            didTriggerFallback = true
                            return true
                        }
                        return false
                    }
                    newRun.terminateProcessAndCleanup()
                    guard let self, self.isCurrentGeneration(gen) else { return }
                    if shouldFallbackNow {
                        self.lock.withLock {
                            if self.activeRun === newRun { self.activeRun = nil }
                            self._statusNote = "Falling back to Simulator window capture…"
                        }
                        self.notifyStateChanged()
                        self.compileQueue.async { [weak self] in
                            self?.attachScreenCaptureSimulatorFallback(
                                gen: gen,
                                runKey: runKey,
                                udid: udid,
                                deviceName: deviceName,
                                osVersion: osVersion
                            )
                        }
                    } else {
                        self.failBuild(gen: gen, note: msg, diagnostics: [])
                    }
                }
            }
        }

        proc.terminationHandler = { [weak self] p in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let wasCancelled = newRun.isCancelled
            let usedFallback = outBufLock.withLock { didTriggerFallback }
            newRun.cancelAndClose()
            guard let self, !wasCancelled, !usedFallback, self.isCurrentGeneration(gen) else { return }
            if p.terminationStatus != 0 {
                let errStr = newRun.snapshotStderrString()
                let msg = errStr.isEmpty ? "Headless Simulator exited (status \(p.terminationStatus))" : String(errStr.prefix(260))
                self.failBuild(gen: gen, note: msg, diagnostics: [])
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            newRun.destroyReceiverAfterExit()
            attachScreenCaptureSimulatorFallback(gen: gen, runKey: runKey, udid: udid, deviceName: deviceName, osVersion: osVersion)
            return
        }

        let installed: Bool = lock.withLock {
            guard activeGen == gen else { return false }
            activeRun = newRun
            _statusNote = "Attaching \(deviceName) (CoreSimulator)…"
            return true
        }
        guard installed else {
            newRun.terminateProcessAndCleanup()
            newRun.destroyReceiverAfterExit()
            return
        }
        notifyStateChanged()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            defer { newRun.destroyReceiverAfterExit() }
            while !newRun.isCancelled {
                var received = SuperspaceReceivedSurface(surface: nil, width: 0, height: 0, generation: 0)
                let st = newRun.recvNextSurface(timeoutMs: 150, out: &received)
                if st < 0 { break }
                if st == 0 { continue }
                guard let rawSurf = received.surface else { continue }
                let ioSurf = rawSurf.takeRetainedValue()
                let w = IOSurfaceGetWidth(ioSurf)
                let h = IOSurfaceGetHeight(ioSurf)
                guard w > 0, h > 0, let self, self.isCurrentGeneration(gen) else { break }

                let pixFmt = IOSurfaceGetPixelFormat(ioSurf)
                let mtlFmt: MTLPixelFormat = (pixFmt == 0x52474241 || pixFmt == 0x41424752) ? .rgba8Unorm : .bgra8Unorm
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: mtlFmt,
                    width: w,
                    height: h,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared
                if let tex = self.device.makeTexture(descriptor: desc, iosurface: ioSurf, plane: 0) {
                    let (published, transitioned): (Bool, Bool) = self.lock.withLock {
                        guard self.activeGen == gen else { return (false, false) }
                        let wasRunning = (self._buildPhase == .running)
                        self._retainedIOSurface = ioSurf
                        self._retainedCVMetalTexture = nil
                        self._latestTexture = tex
                        self._latestHelperFrameGen = received.generation
                        self._textureRunKey = runKey
                        self._frameCount &+= 1
                        self._buildPhase = .running
                        self._isSimulatorStreaming = true
                        self._statusNote = "Live Simulator · \(deviceName) (CoreSimulator)"
                        return (true, !wasRunning)
                    }
                    guard published else { break }
                    if transitioned { self.notifyStateChanged() }
                    DispatchQueue.main.async { [weak self] in
                        self?.onFrameAvailable?()
                    }
                }
            }
        }
    }

    /// Streams a live headless iOS Simulator from the paired remote host Mac over Tailscale SSE
    /// (`superspace-sim-host --frame-stream`) with direct `IndigoHID` touch/scroll/key/button forwarding.
    func startRemoteSimulatorStream(
        runKey: String,
        client: SuperspaceClient,
        udid: String,
        deviceName: String
    ) {
        guard Self.isValidUUID(udid) else {
            let gen = lock.withLock { () -> UInt64 in
                activeGen &+= 1
                _activeRunKey = runKey
                return activeGen
            }
            failBuild(gen: gen, note: "Invalid simulator UDID", diagnostics: [])
            return
        }

        let (gen, oldRun, oldRemote, light) = lock.withLock { () -> (UInt64, HelperRun?, RemoteHostRun?, Bool) in
            activeGen &+= 1
            let prev = activeRun
            let prevRemote = activeRemoteRun
            activeRun = nil
            activeRemoteRun = nil
            _activeRunKey = runKey
            _textureRunKey = nil
            _latestTexture = nil
            _retainedIOSurface = nil
            _retainedCVMetalTexture = nil
            _latestHelperFrameGen = 0
            _buildPhase = .compiling
            _statusNote = "Connecting remote \(deviceName)…"
            _diagnostics = []
            _isSimulatorStreaming = false
            activeSimUDID = udid
            activeSimName = deviceName
            activeSimWindowID = 0
            activeSimOwnerPID = 0
            return (activeGen, prev, prevRemote, lastLightMode)
        }
        oldRun?.terminateProcessAndCleanup()
        oldRemote?.stop()
        cancelActiveCompileProcess()
        stopSimulatorStream()
        liveMacAppRunner.stop()
        notifyStateChanged()

        client.startRemoteSimulatorStream(
            udid: udid,
            appearance: light ? "light" : "dark"
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                guard self.isCurrentGeneration(gen) else { return }
                self.failBuild(gen: gen, note: err.localizedDescription, diagnostics: [])
            case .success(let started):
                // Immediately stop any orphaned remote Simulator stream if user switched away while HTTP was in-flight!
                guard self.isCurrentGeneration(gen) else {
                    client.stopRemoteSimulatorStream(runId: started.runId)
                    return
                }
                let remoteRun = RemoteHostRun(
                    generation: gen,
                    runKey: runKey,
                    sessionId: "",
                    remoteRunId: started.runId,
                    client: client,
                    isRemoteSim: true
                )
                let installed: Bool = self.lock.withLock {
                    guard self.activeGen == gen else { return false }
                    self.activeRemoteRun = remoteRun
                    self._statusNote = started.statusNote
                    return true
                }
                guard installed else {
                    remoteRun.stop()
                    return
                }
                self.notifyStateChanged()

                remoteRun.streamTask = client.streamRemoteSimulatorEvents(
                    runId: started.runId,
                    onEvent: { [weak self, weak remoteRun] eventName, payload in
                        guard let self, self.isCurrentGeneration(gen) else { return }
                        if eventName == "status" {
                            let phaseRaw = (payload["phase"] as? String) ?? "connecting"
                            let note = (payload["statusNote"] as? String) ?? ""
                            if phaseRaw == "error" {
                                self.failBuild(gen: gen, note: note.isEmpty ? "Remote Simulator failed" : note, diagnostics: [])
                            } else {
                                self.lock.withLock {
                                    guard self.activeGen == gen else { return }
                                    if !note.isEmpty { self._statusNote = note }
                                    if phaseRaw == "running" && self._latestTexture != nil {
                                        self._buildPhase = .running
                                        self._isSimulatorStreaming = true
                                    }
                                }
                                self.notifyStateChanged()
                            }
                        } else if eventName == "frame",
                                  let b64 = payload["imageBase64"] as? String,
                                  let imgData = Data(base64Encoded: b64),
                                  let tex = self.decodePNGToTexture(imgData) {
                            let frameGen = UInt64((payload["gen"] as? Int) ?? 0)
                            let (published, transitioned): (Bool, Bool) = self.lock.withLock {
                                guard self.activeGen == gen else { return (false, false) }
                                let wasRunning = (self._buildPhase == .running)
                                self._retainedIOSurface = nil
                                self._retainedCVMetalTexture = nil
                                self._latestTexture = tex
                                self._latestHelperFrameGen = frameGen
                                self._textureRunKey = runKey
                                self._frameCount &+= 1
                                self._buildPhase = .running
                                self._isSimulatorStreaming = true
                                self._statusNote = "Live Remote Simulator · \(deviceName)"
                                return (true, !wasRunning)
                            }
                            if published {
                                if frameGen > 0 {
                                    remoteRun?.sendInput(["type": "frameAck", "gen": Int(frameGen)])
                                }
                                if transitioned { self.notifyStateChanged() }
                                DispatchQueue.main.async { [weak self] in
                                    self?.onFrameAvailable?()
                                }
                            }
                        }
                    },
                    onClosed: { [weak self] errMsg in
                        guard let self, self.isCurrentGeneration(gen) else { return }
                        let msg = (errMsg?.isEmpty == false) ? errMsg! : "Remote Simulator stream disconnected"
                        self.failBuild(gen: gen, note: msg, diagnostics: [])
                    }
                )
            }
        }
    }

    private func attachScreenCaptureSimulatorFallback(
        gen: UInt64,
        runKey: String,
        udid: String,
        deviceName: String,
        osVersion: String
    ) {
        guard isCurrentGeneration(gen) else { return }
        let env = Self.makeMinimalHostEnvironment()
        _ = Self.runProcessWithTimeout(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl", "boot", udid],
            environment: env,
            timeoutSeconds: 18.0
        )
        guard isCurrentGeneration(gen) else { return }

        let light = lock.withLock { lastLightMode }
        _ = Self.runProcessWithTimeout(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl", "ui", udid, "appearance", light ? "light" : "dark"],
            environment: env,
            timeoutSeconds: 6.0
        )
        guard isCurrentGeneration(gen) else { return }

        // Launch Xcode 27 DeviceHub.app (or Xcode 16/26 Simulator.app) without stealing focus
        let openArgs = Self.simulatorAppOpenArguments(udid: udid)
        _ = Self.runProcessWithTimeout(
            executable: "/usr/bin/open",
            arguments: openArgs,
            environment: env,
            timeoutSeconds: 8.0
        )
        guard isCurrentGeneration(gen) else { return }

        pollAndAttachSimulatorWindow(gen: gen, runKey: runKey, udid: udid, deviceName: deviceName, osVersion: osVersion, attemptsRemaining: 16)
    }

    /// Resolves the installed Simulator host app on this Mac:
    /// Xcode 27+ uses `DeviceHub.app` (`com.apple.dt.Devices`), while Xcode 16/26 uses `Simulator.app`.
    private static func simulatorAppOpenArguments(udid: String) -> [String] {
        let fm = FileManager.default
        let devDir = resolveSwiftCToolchain()?.developerDir ?? "/Applications/Xcode.app/Contents/Developer"
        let xcodeContents = URL(fileURLWithPath: devDir).deletingLastPathComponent()
        let deviceHub = xcodeContents.appendingPathComponent("Applications/DeviceHub.app").path
        if fm.fileExists(atPath: deviceHub) {
            return ["-g", deviceHub, "--args", "-CurrentDeviceUDID", udid]
        }
        let classicSim = URL(fileURLWithPath: devDir).appendingPathComponent("Applications/Simulator.app").path
        if fm.fileExists(atPath: classicSim) {
            return ["-g", classicSim, "--args", "-CurrentDeviceUDID", udid]
        }
        return ["-g", "-a", "Simulator", "--args", "-CurrentDeviceUDID", udid]
    }

    private func pollAndAttachSimulatorWindow(gen: UInt64, runKey: String, udid: String, deviceName: String, osVersion: String, attemptsRemaining: Int) {
        guard isCurrentGeneration(gen) else { return }

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self, self.isCurrentGeneration(gen) else { return }
            if let error {
                self.failBuild(
                    gen: gen,
                    note: "Screen Recording permission required for Simulator: \(error.localizedDescription)",
                    diagnostics: []
                )
                return
            }

            let simWindows = (content?.windows ?? []).filter { w in
                let bundle = w.owningApplication?.bundleIdentifier ?? ""
                let isSimHost = (bundle == "com.apple.iphonesimulator" || bundle == "com.apple.dt.Devices")
                return isSimHost && w.windowLayer == 0 && w.frame.width >= 120 && w.frame.height >= 160
            }

            // 1. Prefer exact device name + runtime version match (disambiguates identical device names across runtimes).
            let nameMatches = simWindows.filter { Self.simulatorWindowTitle($0.title ?? "", matchesDeviceName: deviceName) }
            var matches = nameMatches
            if !osVersion.isEmpty && !matches.isEmpty {
                let verNum = osVersion
                    .replacingOccurrences(of: "iOS ", with: "")
                    .replacingOccurrences(of: "iPadOS ", with: "")
                    .trimmingCharacters(in: .whitespaces)
                let runtimeMatches = matches.filter { w in
                    let t = w.title ?? ""
                    return t.contains(osVersion) || (!verNum.isEmpty && t.contains(verNum))
                }
                if !runtimeMatches.isEmpty {
                    matches = runtimeMatches
                } else if matches.count > 1 {
                    // Multiple same-name devices and none carry the requested runtime -> refuse ambiguous match!
                    matches = []
                }
            }

            // 2. Xcode 27 DeviceHub.app hosts simulators inside a unified "Device Hub" window when no separate
            // per-device window title is exposed; attach unambiguously when exactly one DeviceHub window is open.
            if matches.isEmpty {
                let hubWindows = simWindows.filter { ($0.owningApplication?.bundleIdentifier ?? "") == "com.apple.dt.Devices" }
                if hubWindows.count == 1 {
                    matches = hubWindows
                }
            }

            if matches.count > 1 {
                self.failBuild(
                    gen: gen,
                    note: "Multiple Simulator windows match “\(deviceName)”. Close duplicate device windows and retry.",
                    diagnostics: []
                )
                return
            }

            guard let target = matches.first else {
                if attemptsRemaining > 0 {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        self?.pollAndAttachSimulatorWindow(gen: gen, runKey: runKey, udid: udid, deviceName: deviceName, osVersion: osVersion, attemptsRemaining: attemptsRemaining - 1)
                    }
                } else {
                    self.failBuild(
                        gen: gen,
                        note: "Simulator window for “\(deviceName)” not found. Ensure the device window is open and retry.",
                        diagnostics: []
                    )
                }
                return
            }

            self.startSimulatorStream(gen: gen, runKey: runKey, window: target, udid: udid, deviceName: deviceName)
        }
    }

    private static func simulatorWindowTitle(_ title: String, matchesDeviceName deviceName: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let d = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !d.isEmpty else { return false }
        if t == d { return true }
        return t.hasPrefix("\(d) —") || t.hasPrefix("\(d) -") || t.hasPrefix("\(d) (") || t.hasPrefix("\(d) –")
    }

    private func startSimulatorStream(gen: UInt64, runKey: String, window: SCWindow, udid: String, deviceName: String) {
        guard isCurrentGeneration(gen) else { return }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        let scale = lock.withLock { lastScale }
        cfg.width = max(2, Int((window.frame.width * scale).rounded()))
        cfg.height = max(2, Int((window.frame.height * scale).rounded()))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.queueDepth = 3
        cfg.showsCursor = false

        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: simVideoQueue)
        } catch {
            failBuild(gen: gen, note: "Failed to configure Simulator capture: \(error.localizedDescription)", diagnostics: [])
            return
        }

        let prevStream: SCStream? = lock.withLock {
            guard activeGen == gen else { return nil }
            let old = simStream
            simStream = stream
            simStreamGen = gen
            activeSimUDID = udid
            activeSimWindowID = window.windowID
            activeSimOwnerPID = window.owningApplication?.processID ?? 0
            activeSimName = deviceName
            return old
        }
        guard isCurrentGeneration(gen) else {
            stream.stopCapture { _ in }
            return
        }
        prevStream?.stopCapture { _ in }

        stream.startCapture { [weak self] err in
            guard let self else { return }
            guard self.isCurrentGeneration(gen) else {
                stream.stopCapture { _ in }
                return
            }
            if let err {
                self.failBuild(gen: gen, note: "Simulator capture failed: \(err.localizedDescription)", diagnostics: [])
                return
            }
            self.lock.withLock {
                guard self.activeGen == gen else { return }
                self._isSimulatorStreaming = true
                self._buildPhase = .running
                self._statusNote = "Live Simulator · \(deviceName)"
            }
            self.notifyStateChanged()
        }
    }

    private func stopSimulatorStream() {
        let oldStream: SCStream? = lock.withLock {
            let s = simStream
            simStream = nil
            simStreamGen = 0
            activeSimWindowID = 0
            activeSimOwnerPID = 0
            _isSimulatorStreaming = false
            return s
        }
        oldStream?.stopCapture { _ in }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let cache = simTextureCache else { return }

        let expectedRunKey: String? = lock.withLock {
            (simStream === stream && simStreamGen == activeGen && simStreamGen != 0) ? _activeRunKey : nil
        }
        guard let runKey = expectedRunKey else { return }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return }

        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            w,
            h,
            0,
            &cvTex
        )
        guard status == kCVReturnSuccess,
              let validCvTex = cvTex,
              let mtlTex = CVMetalTextureGetTexture(validCvTex) else { return }

        let (published, transitionedToRunning): (Bool, Bool) = lock.withLock {
            guard self.simStream === stream, self.simStreamGen == self.activeGen else { return (false, false) }
            let wasRunning = (self._buildPhase == .running)
            self._retainedCVMetalTexture = validCvTex
            self._retainedIOSurface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
            self._latestTexture = mtlTex
            self._latestHelperFrameGen = 0
            self._textureRunKey = runKey
            self._frameCount &+= 1
            self._buildPhase = .running
            self._isSimulatorStreaming = true
            return (true, !wasRunning)
        }
        guard published else { return }
        if transitionedToRunning { notifyStateChanged() }
        DispatchQueue.main.async { [weak self] in
            self?.onFrameAvailable?()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let matchingGen: UInt64? = lock.withLock {
            guard simStream === stream else { return nil }
            simStream = nil
            _isSimulatorStreaming = false
            return (simStreamGen == activeGen) ? simStreamGen : nil
        }
        if let gen = matchingGen {
            failBuild(gen: gen, note: "Simulator stream stopped: \(error.localizedDescription)", diagnostics: [])
        }
    }

    /// Explicit 1-click single-shot snapshot of the current SwiftUI Preview / Mac App / Simulator GPU frame
    /// strictly bound to `expectedRunKey` and `buildPhase == .running` as in-memory PNG bytes.
    /// Uses a reference-counted GPU frame lease + `withExtendedLifetime` so the helper cannot recycle the
    /// backing `IOSurface` until staging blit completion. Zero background capture, zero polling, zero disk writes.
    func captureCurrentPreviewPNG(expectedRunKey: String? = nil) -> Data? {
        if let expectedRunKey,
           liveMacAppRunner.activeRunKey == expectedRunKey,
           liveMacAppRunner.buildPhase == .running {
            return liveMacAppRunner.captureCurrentFramePNG()
        }
        if expectedRunKey == nil,
           liveMacAppRunner.activeRunKey != nil,
           liveMacAppRunner.buildPhase == .running {
            return liveMacAppRunner.captureCurrentFramePNG()
        }

        struct LeaseOwners {
            let texture: MTLTexture
            let ioSurface: IOSurface?
            let cvTexture: CVMetalTexture?
            let run: HelperRun?
            let frameGen: UInt64
        }

        let leased: LeaseOwners? = lock.withLock {
            guard _buildPhase == .running else { return nil }
            if let expectedRunKey {
                guard _activeRunKey == expectedRunKey, _textureRunKey == expectedRunKey else { return nil }
            }
            guard let tex = _latestTexture else { return nil }
            let run = (activeRun?.runKey == _textureRunKey) ? activeRun : nil
            let gen = _latestHelperFrameGen
            if gen > 0, let run {
                _frameLeaseCountsByGen[gen, default: 0] += 1
                _deferredFrameAckRunByGen[gen] = run
            }
            return LeaseOwners(
                texture: tex,
                ioSurface: _retainedIOSurface,
                cvTexture: _retainedCVMetalTexture,
                run: run,
                frameGen: gen
            )
        }
        guard let leased else { return nil }
        defer {
            if leased.frameGen > 0 {
                let runToAck: HelperRun? = lock.withLock {
                    let cur = _frameLeaseCountsByGen[leased.frameGen] ?? 0
                    if cur <= 1 {
                        _frameLeaseCountsByGen.removeValue(forKey: leased.frameGen)
                        return _deferredFrameAckRunByGen.removeValue(forKey: leased.frameGen) ?? leased.run
                    }
                    _frameLeaseCountsByGen[leased.frameGen] = cur - 1
                    return nil
                }
                if let runToAck {
                    runToAck.enqueueCommand(["type": "frameAck", "gen": leased.frameGen])
                }
            }
        }

        guard let commandQueue else { return nil }
        let srcTex = leased.texture
        let width = srcTex.width
        let height = srcTex.height
        guard width > 0, height > 0 else { return nil }
        guard srcTex.pixelFormat == .bgra8Unorm || srcTex.pixelFormat == .bgra8Unorm_srgb else { return nil }

        let stagingDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: srcTex.pixelFormat,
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

        let completed: Bool = withExtendedLifetime(leased) {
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
            return cmdBuf.status == .completed
        }
        guard completed else { return nil }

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

    func captureSimulatorScreenshot(udid: String, completion: @escaping (Data?) -> Void) {
        guard Self.isValidUUID(udid) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        compileQueue.async {
            let tmpFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("ss-sim-shot-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: tmpFile) }
            let res = Self.runProcessWithTimeout(
                executable: "/usr/bin/xcrun",
                arguments: ["simctl", "io", udid, "screenshot", "--type=png", tmpFile.path],
                environment: Self.makeMinimalHostEnvironment(),
                timeoutSeconds: 10.0
            )
            let data = (res.exitCode == 0) ? (try? Data(contentsOf: tmpFile)) : nil
            DispatchQueue.main.async { completion(data) }
        }
    }

    // MARK: - Live Interactive Input Forwarding

    func sendSimulatorButton(_ name: String) {
        let (run, remote) = lock.withLock { () -> (HelperRun?, RemoteHostRun?) in
            let matchingRun = (activeRun?.runKey == _activeRunKey && activeRun?.isHeadlessSim == true) ? activeRun : nil
            let matchingRemote = (activeRemoteRun?.runKey == _activeRunKey && activeRemoteRun?.isRemoteSim == true) ? activeRemoteRun : nil
            return (matchingRun, matchingRemote)
        }
        let payload: [String: Any] = ["type": "button", "name": name]
        if let run {
            run.enqueueCommand(payload)
        } else if let remote {
            remote.sendInput(payload)
        }
    }

    func sendMouse(type: String, normalizedX: CGFloat, normalizedY: CGFloat, clickCount: Int = 1, button: Int = 0) {
        if liveMacAppRunner.buildPhase == .running, liveMacAppRunner.activeRunKey != nil {
            if type == "mouseDown" {
                liveMacAppRunner.forwardClick(normalizedX: normalizedX, normalizedY: normalizedY, doubleClick: clickCount >= 2)
            }
            return
        }
        let (isSim, run, remote, sz) = lock.withLock { () -> (Bool, HelperRun?, RemoteHostRun?, CGSize) in
            let matchingRun = (activeRun?.runKey == _activeRunKey && _textureRunKey == _activeRunKey) ? activeRun : nil
            let matchingRemote = (activeRemoteRun?.runKey == _activeRunKey && _textureRunKey == _activeRunKey) ? activeRemoteRun : nil
            return (_isSimulatorStreaming, matchingRun, matchingRemote, lastViewportSizePt)
        }
        if isSim {
            if let run, run.isHeadlessSim {
                if type != "mouseMove" {
                    run.enqueueCommand([
                        "type": type,
                        "nx": Double(max(0, min(1, normalizedX))),
                        "ny": Double(max(0, min(1, normalizedY)))
                    ])
                }
                return
            }
            if let remote, remote.isRemoteSim {
                if type != "mouseMove" {
                    remote.sendInput([
                        "type": type,
                        "nx": Double(max(0, min(1, normalizedX))),
                        "ny": Double(max(0, min(1, normalizedY)))
                    ])
                }
                return
            }
            forwardSimulatorMouse(type: type, normalizedX: normalizedX, normalizedY: normalizedY, clickCount: clickCount)
            return
        }
        let x = max(0, min(sz.width, normalizedX * sz.width))
        let y = max(0, min(sz.height, normalizedY * sz.height))
        let payload: [String: Any] = [
            "type": type,
            "x": Double(x),
            "y": Double(y),
            "clickCount": clickCount,
            "button": button
        ]
        if let run {
            run.enqueueCommand(payload)
        } else if let remote {
            // Skip high-frequency hover mouseMove over Tailscale; forward clicks, drags, and releases!
            if type != "mouseMove" {
                remote.sendInput(payload)
            }
        }
    }

    func sendScroll(normalizedX: CGFloat, normalizedY: CGFloat, dx: CGFloat, dy: CGFloat) {
        if liveMacAppRunner.buildPhase == .running, liveMacAppRunner.activeRunKey != nil {
            liveMacAppRunner.forwardScroll(normalizedX: normalizedX, normalizedY: normalizedY, deltaY: dy)
            return
        }
        let (isSim, run, remote, sz) = lock.withLock { () -> (Bool, HelperRun?, RemoteHostRun?, CGSize) in
            let matchingRun = (activeRun?.runKey == _activeRunKey && _textureRunKey == _activeRunKey) ? activeRun : nil
            let matchingRemote = (activeRemoteRun?.runKey == _activeRunKey && _textureRunKey == _activeRunKey) ? activeRemoteRun : nil
            return (_isSimulatorStreaming, matchingRun, matchingRemote, lastViewportSizePt)
        }
        if isSim {
            if let run, run.isHeadlessSim {
                run.enqueueCommand(["type": "scroll", "dx": Double(dx), "dy": Double(dy)])
                return
            }
            if let remote, remote.isRemoteSim {
                remote.sendInput(["type": "scroll", "dx": Double(dx), "dy": Double(dy)])
                return
            }
            guard let target = resolveLiveSimulatorTarget(activateIfNeeded: false, requireTopmostForPID: true) else { return }
            let screenPt = CGPoint(
                x: target.bounds.minX + max(0, min(1, normalizedX)) * target.bounds.width,
                y: target.bounds.minY + max(0, min(1, normalizedY)) * target.bounds.height
            )
            if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) {
                ev.location = screenPt
                ev.postToPid(target.pid)
            }
            return
        }
        let payload: [String: Any] = [
            "type": "scroll",
            "x": Double(max(0, min(sz.width, normalizedX * sz.width))),
            "y": Double(max(0, min(sz.height, normalizedY * sz.height))),
            "dx": Double(dx),
            "dy": Double(dy)
        ]
        if let run {
            run.enqueueCommand(payload)
        } else if let remote {
            remote.sendInput(payload)
        }
    }

    func sendKeyDown(chars: String, keyCode: UInt16, modifiers: UInt) {
        let (isSim, run, remote) = lock.withLock { () -> (Bool, HelperRun?, RemoteHostRun?) in
            let matchingRun = (activeRun?.runKey == _activeRunKey && _textureRunKey == _activeRunKey) ? activeRun : nil
            let matchingRemote = (activeRemoteRun?.runKey == _activeRunKey && _textureRunKey == _activeRunKey) ? activeRemoteRun : nil
            return (_isSimulatorStreaming, matchingRun, matchingRemote)
        }
        let payload: [String: Any] = [
            "type": "keyDown",
            "chars": chars,
            "keyCode": Int(keyCode),
            "modifiers": Int(modifiers)
        ]
        if isSim {
            if let run, run.isHeadlessSim {
                run.enqueueCommand(payload)
                return
            }
            if let remote, remote.isRemoteSim {
                remote.sendInput(payload)
                return
            }
            // Only forward keyboard input when our exact captured Simulator window is the topmost Simulator window
            guard let target = resolveLiveSimulatorTarget(activateIfNeeded: false, requireTopmostForPID: true) else { return }
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                down.postToPid(target.pid)
                up.postToPid(target.pid)
            }
            return
        }
        if let run {
            run.enqueueCommand(payload)
        } else if let remote {
            remote.sendInput(payload)
        }
    }

    /// Re-queries live `CGWindowListCopyWindowInfo` for our exact captured Simulator window ID + owning PID,
    /// optionally verifying that this specific device window is the topmost Simulator window (so keyboard input
    /// never hits a different Simulator device sharing the same PID).
    private func resolveLiveSimulatorTarget(activateIfNeeded: Bool, requireTopmostForPID: Bool) -> (pid: pid_t, bounds: CGRect)? {
        let (winID, pid) = lock.withLock { (activeSimWindowID, activeSimOwnerPID) }
        guard winID != 0, pid > 0 else { return nil }
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], winID) as? [[String: Any]],
              let info = list.first,
              let ownerPID = info[kCGWindowOwnerPID as String] as? Int32,
              ownerPID == pid,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let liveBounds = CGRect(dictionaryRepresentation: boundsDict),
              liveBounds.width >= 120, liveBounds.height >= 160 else {
            return nil
        }
        if requireTopmostForPID {
            guard let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
                return nil
            }
            let firstSimWin = onScreen.first { entry in
                guard let op = entry[kCGWindowOwnerPID as String] as? Int32, op == pid,
                      let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                      let bd = entry[kCGWindowBounds as String] as? NSDictionary,
                      let r = CGRect(dictionaryRepresentation: bd),
                      r.width >= 120, r.height >= 160 else { return false }
                return true
            }
            guard let topNum = firstSimWin?[kCGWindowNumber as String] as? UInt32, topNum == winID else {
                return nil
            }
        }
        if activateIfNeeded {
            NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        }
        return (pid, liveBounds)
    }

    private func forwardSimulatorMouse(type: String, normalizedX: CGFloat, normalizedY: CGFloat, clickCount: Int) {
        guard let target = resolveLiveSimulatorTarget(activateIfNeeded: type == "mouseDown", requireTopmostForPID: false) else { return }
        let screenPt = CGPoint(
            x: target.bounds.minX + max(0, min(1, normalizedX)) * target.bounds.width,
            y: target.bounds.minY + max(0, min(1, normalizedY)) * target.bounds.height
        )
        let cgType: CGEventType
        switch type {
        case "mouseDown": cgType = .leftMouseDown
        case "mouseUp": cgType = .leftMouseUp
        case "mouseDragged": cgType = .leftMouseDragged
        default: cgType = .mouseMoved
        }
        if let ev = CGEvent(mouseEventSource: nil, mouseType: cgType, mouseCursorPosition: screenPt, mouseButton: .left) {
            ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
            ev.postToPid(target.pid)
        }
    }

    // MARK: - Helpers & Bounded Subprocess Runner

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        lock.withLock { activeGen == gen }
    }

    private func failBuild(gen: UInt64, note: String, diagnostics: [SwiftUICompileDiagnostic]) {
        let (updated, staleRun, staleRemote): (Bool, HelperRun?, RemoteHostRun?) = lock.withLock {
            guard activeGen == gen else { return (false, nil, nil) }
            let stale = activeRun
            let staleRem = activeRemoteRun
            activeRun = nil
            activeRemoteRun = nil
            _buildPhase = .error
            _statusNote = note
            _diagnostics = diagnostics
            _isSimulatorStreaming = false
            return (true, stale, staleRem)
        }
        staleRun?.terminateProcessAndCleanup()
        staleRemote?.stop()
        if updated { notifyStateChanged() }
    }

    private func notifyStateChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?()
        }
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func makeSandboxedEnvironment(scratchDir: URL, includeDeveloperDir: Bool) -> [String: String] {
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": scratchDir.appendingPathComponent("home").path,
            "TMPDIR": scratchDir.appendingPathComponent("tmp").path,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8"
        ]
        if includeDeveloperDir, let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !devDir.isEmpty {
            env["DEVELOPER_DIR"] = devDir
        }
        return env
    }

    private static func makeMinimalHostEnvironment() -> [String: String] {
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8"
        ]
        if let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !devDir.isEmpty {
            env["DEVELOPER_DIR"] = devDir
        }
        return env
    }

    private func runTrackedProcess(
        gen: UInt64,
        executable: String,
        arguments: [String],
        cwd: String? = nil,
        environment: [String: String],
        timeoutSeconds: Double
    ) -> ProcessResult {
        return Self.runProcessWithTimeout(
            executable: executable,
            arguments: arguments,
            cwd: cwd,
            environment: environment,
            timeoutSeconds: timeoutSeconds,
            launchSynchronized: { [weak self] proc in
                guard let self else { return false }
                return self.launchLock.withLock {
                    guard self.isCurrentGeneration(gen) else { return false }
                    self.activeCompileProc = proc
                    do {
                        try proc.run()
                        return true
                    } catch {
                        if self.activeCompileProc === proc { self.activeCompileProc = nil }
                        return false
                    }
                }
            },
            onProcessFinished: { [weak self] proc in
                self?.launchLock.withLock {
                    if self?.activeCompileProc === proc { self?.activeCompileProc = nil }
                }
            }
        )
    }

    /// Drains stdout & stderr concurrently via bounded `readabilityHandler` (256 KB cap each),
    /// awaits EOF on both readers with a bounded deadline (preventing truncated diagnostics),
    /// and enforces hard termination (`SIGTERM` -> `SIGKILL`).
    private static func runProcessWithTimeout(
        executable: String,
        arguments: [String],
        cwd: String? = nil,
        environment: [String: String],
        timeoutSeconds: Double,
        launchSynchronized: ((Process) -> Bool)? = nil,
        onProcessFinished: ((Process) -> Void)? = nil
    ) -> ProcessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.environment = environment
        if let cwd { proc.currentDirectoryURL = URL(fileURLWithPath: cwd) }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let bufLock = NSLock()
        var outData = Data()
        var errData = Data()
        var outLeft = false
        var errLeft = false
        let maxCaptureBytes = 256 * 1024
        let eofGroup = DispatchGroup()

        eofGroup.enter()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil
                let shouldLeave: Bool = bufLock.withLock {
                    if outLeft { return false }
                    outLeft = true
                    return true
                }
                if shouldLeave { eofGroup.leave() }
                return
            }
            bufLock.withLock {
                if outData.count < maxCaptureBytes {
                    outData.append(chunk.prefix(maxCaptureBytes - outData.count))
                }
            }
        }

        eofGroup.enter()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil
                let shouldLeave: Bool = bufLock.withLock {
                    if errLeft { return false }
                    errLeft = true
                    return true
                }
                if shouldLeave { eofGroup.leave() }
                return
            }
            bufLock.withLock {
                if errData.count < maxCaptureBytes {
                    errData.append(chunk.prefix(maxCaptureBytes - errData.count))
                }
            }
        }

        let sema = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            sema.signal()
        }

        let started: Bool
        if let syncLaunch = launchSynchronized {
            started = syncLaunch(proc)
        } else {
            do {
                try proc.run()
                started = true
            } catch {
                started = false
            }
        }
        guard started else {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            onProcessFinished?(proc)
            return ProcessResult(exitCode: -1, stdout: "", stderr: "Cancelled or failed to launch \(executable)")
        }

        let timedOut = (sema.wait(timeout: .now() + timeoutSeconds) == .timedOut)
        if timedOut {
            if proc.isRunning {
                proc.terminate()
                if sema.wait(timeout: .now() + 0.4) == .timedOut, proc.isRunning {
                    Darwin.kill(proc.processIdentifier, SIGKILL)
                    _ = sema.wait(timeout: .now() + 0.4)
                }
            }
        } else {
            // Wait briefly for both async pipe readers to observe EOF so trailing diagnostics are never lost!
            _ = eofGroup.wait(timeout: .now() + 0.35)
        }

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()
        onProcessFinished?(proc)

        let (finalOut, finalErr) = bufLock.withLock {
            (
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? ""
            )
        }
        if timedOut {
            return ProcessResult(exitCode: 124, stdout: finalOut, stderr: "Timed out after \(Int(timeoutSeconds))s\n" + finalErr)
        }
        return ProcessResult(exitCode: proc.terminationStatus, stdout: finalOut, stderr: finalErr)
    }

    private static func isValidUUID(_ raw: String) -> Bool {
        UUID(uuidString: raw) != nil && raw.count == 36
    }

    private struct ResolvedToolchain {
        let swiftcPath: String
        let sdkPath: String
        let developerDir: String
    }

    private static let toolchainLock = NSLock()
    private static var cachedToolchain: ResolvedToolchain? = nil

    private static func resolveSwiftCToolchain() -> ResolvedToolchain? {
        if let cached = toolchainLock.withLock({ cachedToolchain }) {
            return cached
        }
        let env = makeMinimalHostEnvironment()
        let swRes = runProcessWithTimeout(
            executable: "/usr/bin/xcrun",
            arguments: ["--sdk", "macosx", "-f", "swiftc"],
            environment: env,
            timeoutSeconds: 8.0
        )
        let sdkRes = runProcessWithTimeout(
            executable: "/usr/bin/xcrun",
            arguments: ["--sdk", "macosx", "--show-sdk-path"],
            environment: env,
            timeoutSeconds: 8.0
        )
        let devRes = runProcessWithTimeout(
            executable: "/usr/bin/xcode-select",
            arguments: ["-p"],
            environment: env,
            timeoutSeconds: 5.0
        )
        // CRITICAL: Never dereference `swiftc` itself (`swiftc` is a symlink to `swift-frontend`,
        // a multicall binary that inspects `argv[0]` to select compiler mode!). Canonicalize ONLY
        // its parent directory so Seatbelt sees real `/private/...` paths while `argv[0]` stays `swiftc`.
        let rawSwiftc = swRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSwiftcURL = URL(fileURLWithPath: rawSwiftc)
        let swiftcDir = SwiftUISourceExtractor.canonicalSeatbeltPath(rawSwiftcURL.deletingLastPathComponent().path)
        let swiftc = URL(fileURLWithPath: swiftcDir, isDirectory: true)
            .appendingPathComponent(rawSwiftcURL.lastPathComponent).path
        let sdk = SwiftUISourceExtractor.canonicalSeatbeltPath(sdkRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        let devRaw = devRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let dev = devRaw.isEmpty ? "/Applications/Xcode.app/Contents/Developer" : SwiftUISourceExtractor.canonicalSeatbeltPath(devRaw)
        guard swRes.exitCode == 0, sdkRes.exitCode == 0,
              FileManager.default.isExecutableFile(atPath: swiftc),
              FileManager.default.fileExists(atPath: sdk) else {
            return nil
        }
        let tc = ResolvedToolchain(swiftcPath: swiftc, sdkPath: sdk, developerDir: dev)
        toolchainLock.withLock { cachedToolchain = tc }
        return tc
    }

    private static func resolveHelperBinaryURL() -> URL? {
        resolveBundledHelper(named: "superspace-swiftui-host")
    }

    private static func resolveSimHostBinaryURL() -> URL? {
        resolveBundledHelper(named: "superspace-sim-host")
    }

    private static func resolveBundledHelper(named name: String) -> URL? {
        let fm = FileManager.default
        if let appBundle = Bundle.main.bundleURL as URL? {
            let bundled = appBundle.appendingPathComponent("Contents/Helpers/\(name)")
            if fm.isExecutableFile(atPath: bundled.path) { return bundled }
        }
        if let exeURL = Bundle.main.executableURL {
            let sibling = exeURL.deletingLastPathComponent().appendingPathComponent(name)
            if fm.isExecutableFile(atPath: sibling.path) { return sibling }
        }
        return nil
    }
}
