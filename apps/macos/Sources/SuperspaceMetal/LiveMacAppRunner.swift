import Foundation
import AppKit
import Metal
import Darwin
import SuperspaceCore

/// Strictly human-authorized, PID-exact local SwiftPM Mac App builder & runner.
///
/// Security invariants:
/// - Invoked ONLY from explicit human UI `.buildAndRunMacApp` clicks (NEVER agent-callable, NEVER auto-run).
/// - Validates target name (`SwiftPMExecutableScanner.isValidTargetName`) and canonical package path containment.
/// - Scrubs API-key / provider-override environment variables before spawning `swift build` or the child app.
/// - Binds live 120Hz `ScreenCaptureWindowBridge.startCaptureForPID(pid)` strictly to the exact launched child `pid_t`.
/// - Always terminates tracked build and child processes cleanly on `stop()`, rebuild, slot close, or `deinit`.
final class LiveMacAppRunner: @unchecked Sendable {
    private let device: MTLDevice
    let captureBridge: ScreenCaptureWindowBridge
    private let lock = NSLock()
    private let workQueue = DispatchQueue(label: "dev.superspace.macapp.runner", qos: .userInitiated)

    private var generation: UInt64 = 0
    private var activeBuildProcess: Process?
    private var runningAppProcess: Process?
    private var _activeRunKey: String? = nil
    private var _buildPhase: SwiftUIBuildPhase = .idle
    private var _runningPID: pid_t? = nil
    private var _statusNote: String = ""
    private var _diagnostics: [SwiftUICompileDiagnostic] = []
    private var _rawErrorOutput: String = ""

    /// Invoked on the main queue whenever a new 120Hz live Mac app frame arrives.
    var onFrameAvailable: (() -> Void)?
    /// Invoked on the main queue whenever build/run lifecycle state changes.
    var onStateChanged: ((_ phase: SwiftUIBuildPhase, _ pid: Int32?, _ statusNote: String, _ diagnostics: [SwiftUICompileDiagnostic], _ rawError: String) -> Void)?

    init(device: MTLDevice) {
        self.device = device
        self.captureBridge = ScreenCaptureWindowBridge(device: device)
        self.captureBridge.onFrameAvailable = { [weak self] in
            self?.onFrameAvailable?()
        }
        self.captureBridge.onStateChanged = { [weak self] in
            guard let self else { return }
            let snapshot = self.lock.withLock { () -> (SwiftUIBuildPhase, Int32?, String, [SwiftUICompileDiagnostic], String)? in
                guard self._buildPhase == .running else { return nil }
                let note = self.captureBridge.statusNote
                if !note.isEmpty {
                    self._statusNote = note
                }
                return (self._buildPhase, self._runningPID, self._statusNote, self._diagnostics, self._rawErrorOutput)
            }
            if let snap = snapshot {
                DispatchQueue.main.async { [weak self] in
                    self?.onStateChanged?(snap.0, snap.1, snap.2, snap.3, snap.4)
                }
            }
        }
    }

    deinit {
        stop()
    }

    // MARK: - Live Texture & State Accessors

    var activeRunKey: String? {
        lock.withLock { _activeRunKey }
    }

    var latestTexture: MTLTexture? {
        guard lock.withLock({ _buildPhase == .running && _activeRunKey != nil }) else { return nil }
        return captureBridge.latestTexture
    }

    var textureRunKey: String? {
        let key = lock.withLock { (_buildPhase == .running) ? _activeRunKey : nil }
        guard key != nil, captureBridge.latestTexture != nil else { return nil }
        return key
    }

    var buildPhase: SwiftUIBuildPhase { lock.withLock { _buildPhase } }
    var runningPID: Int32? { lock.withLock { _runningPID } }
    var statusNote: String { lock.withLock { _statusNote } }
    var diagnostics: [SwiftUICompileDiagnostic] { lock.withLock { _diagnostics } }
    var rawErrorOutput: String { lock.withLock { _rawErrorOutput } }

    func updateViewport(sizePt: CGSize, scale: CGFloat) {
        guard lock.withLock({ _buildPhase == .running }) else { return }
        captureBridge.updateTargetSize(widthPt: sizePt.width, heightPt: sizePt.height, scale: scale)
    }

    func forwardClick(normalizedX: CGFloat, normalizedY: CGFloat, doubleClick: Bool) {
        guard lock.withLock({ _buildPhase == .running }) else { return }
        captureBridge.forwardClick(normalizedX: normalizedX, normalizedY: normalizedY, doubleClick: doubleClick)
    }

    func forwardScroll(normalizedX: CGFloat, normalizedY: CGFloat, deltaY: CGFloat) {
        guard lock.withLock({ _buildPhase == .running }) else { return }
        captureBridge.forwardScroll(normalizedX: normalizedX, normalizedY: normalizedY, deltaY: deltaY)
    }

    func captureCurrentFramePNG() -> Data? {
        captureBridge.captureCurrentFramePNG()
    }

    // MARK: - Explicit Human Build & Run

    func buildAndRun(
        packageDir: String,
        targetName: String,
        workspaceRoot: String?,
        targetSizePt: CGSize,
        scale: CGFloat
    ) {
        // Always retire any previously running app or build BEFORE validation so failures never orphan a running child!
        stop()

        guard SwiftPMExecutableScanner.isValidTargetName(targetName) else {
            publishError(runKey: nil, note: "Invalid SwiftPM target name", diagnostics: [], rawError: "Invalid target name: \(targetName)")
            return
        }

        // Fail CLOSED when workspaceRoot is missing: never run packages without a verified local workspace boundary.
        guard let wsRoot = workspaceRoot?.trimmingCharacters(in: .whitespacesAndNewlines), !wsRoot.isEmpty else {
            publishError(runKey: nil, note: "Blocked: no active local workspace directory", diagnostics: [], rawError: "Active local workspace root is required.")
            return
        }

        let canonicalRoot = Self.canonicalRealPath(wsRoot)
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : (canonicalRoot + "/")
        let canonicalPkgDir = Self.canonicalRealPath(packageDir)
        guard canonicalPkgDir == canonicalRoot || canonicalPkgDir.hasPrefix(rootPrefix) else {
            publishError(runKey: nil, note: "Blocked: package directory escapes active workspace", diagnostics: [], rawError: "Package path outside active workspace.")
            return
        }

        // Fresh symlink-safe, FIFO-safe manifest re-validation through SwiftPMExecutableScanner!
        let freshTargets = SwiftPMExecutableScanner.scanExecutableTargets(in: canonicalRoot)
        guard freshTargets.contains(where: { Self.canonicalRealPath($0.packageDir) == canonicalPkgDir && $0.name == targetName }) else {
            publishError(runKey: nil, note: "Blocked: target not verified in Package.swift", diagnostics: [], rawError: "Target \(targetName) is not declared in a verified manifest inside \(canonicalRoot).")
            return
        }

        let runKey = SwiftUISourceExtractor.macAppRunKey(packageDir: packageDir, targetName: targetName)

        let myGen: UInt64 = lock.withLock {
            generation &+= 1
            _activeRunKey = runKey
            _buildPhase = .compiling
            _runningPID = nil
            _statusNote = "Running swift build --product \(targetName)…"
            _diagnostics = []
            _rawErrorOutput = ""
            return generation
        }
        notifyStateOnMain(phase: .compiling, pid: nil, note: "Running swift build --product \(targetName)…", diagnostics: [], rawError: "")

        let safeTargetSize = CGSize(width: max(320, targetSizePt.width), height: max(240, targetSizePt.height))
        let safeScale = max(1.0, min(3.0, scale))

        workQueue.async { [weak self] in
            guard let self else { return }
            guard self.isCurrentGeneration(myGen) else { return }

            let scrubbedEnv = Self.makeScrubbedEnvironment()
            let buildResult = self.runTrackedSwiftCommand(
                arguments: ["build", "--package-path", canonicalPkgDir, "--product", targetName],
                environment: scrubbedEnv,
                generation: myGen
            )

            guard self.isCurrentGeneration(myGen) else { return }

            if buildResult.status != 0 {
                let combined = buildResult.combinedOutput
                let parsed = SwiftUICompilerDiagnosticParser.parse(combined, lineOffset: 0)
                let summary = parsed.first?.message ?? "swift build exited with status \(buildResult.status)"
                self.publishError(
                    runKey: runKey,
                    note: summary,
                    diagnostics: parsed,
                    rawError: String(combined.suffix(8192)),
                    expectedGeneration: myGen
                )
                return
            }

            // Resolve built executable binary (`.build/debug/<target>` or `--show-bin-path/<target>`).
            guard let executablePath = self.resolveBuiltExecutablePath(
                packageDir: canonicalPkgDir,
                targetName: targetName,
                environment: scrubbedEnv,
                generation: myGen
            ) else {
                self.publishError(
                    runKey: runKey,
                    note: "Built binary '\(targetName)' not found under .build/debug",
                    diagnostics: [],
                    rawError: "Could not locate built executable for \(targetName) in \(canonicalPkgDir)/.build/debug",
                    expectedGeneration: myGen
                )
                return
            }

            guard self.isCurrentGeneration(myGen) else { return }

            // Spawn the built Mac app as a tracked child Process with scrubbed env.
            let appProc = Process()
            appProc.executableURL = URL(fileURLWithPath: executablePath)
            appProc.currentDirectoryURL = URL(fileURLWithPath: canonicalPkgDir)
            appProc.environment = scrubbedEnv
            appProc.standardOutput = FileHandle.nullDevice
            appProc.standardError = FileHandle.nullDevice

            appProc.terminationHandler = { [weak self] proc in
                guard let self else { return }
                let didReset: Bool = self.lock.withLock {
                    guard self.generation == myGen && self.runningAppProcess === proc else { return false }
                    self.runningAppProcess = nil
                    self._runningPID = nil
                    self._buildPhase = .idle
                    self._activeRunKey = nil
                    self._statusNote = "\(targetName) exited (status \(proc.terminationStatus))"
                    return true
                }
                if didReset {
                    self.captureBridge.stopCapture()
                    self.notifyStateOnMain(
                        phase: .idle,
                        pid: nil,
                        note: "\(targetName) exited (status \(proc.terminationStatus))",
                        diagnostics: [],
                        rawError: ""
                    )
                }
            }

            do {
                let launchedPID: pid_t? = try self.lock.withLock {
                    guard self.generation == myGen else { return nil }
                    try appProc.run()
                    self.runningAppProcess = appProc
                    let pid = appProc.processIdentifier
                    self._runningPID = pid
                    self._buildPhase = .running
                    self._statusNote = "Launched \(targetName) (PID \(pid)) — attaching window…"
                    return pid
                }

                guard let pid = launchedPID, pid > 0 else {
                    Self.terminateProcessGracefully(appProc)
                    return
                }

                self.notifyStateOnMain(
                    phase: .running,
                    pid: pid,
                    note: "Launched \(targetName) (PID \(pid)) — attaching window…",
                    diagnostics: [],
                    rawError: ""
                )

                // Strictly bind ScreenCaptureKit to the EXACT launched child PID (never app-name matching!).
                self.captureBridge.startCaptureForPID(
                    pid,
                    targetSizePt: safeTargetSize,
                    scale: safeScale,
                    retries: 25
                ) { [weak self] captured in
                    guard let self else { return }
                    let snapshot = self.lock.withLock { () -> (SwiftUIBuildPhase, Int32?, String)? in
                        guard self.generation == myGen, self._buildPhase == .running else { return nil }
                        if let captured {
                            self._statusNote = "Live · \(captured.appName) (PID \(pid))"
                        } else {
                            self._statusNote = self.captureBridge.statusNote
                        }
                        return (self._buildPhase, self._runningPID, self._statusNote)
                    }
                    if let snap = snapshot {
                        self.notifyStateOnMain(phase: snap.0, pid: snap.1, note: snap.2, diagnostics: [], rawError: "")
                    }
                }
            } catch {
                self.publishError(
                    runKey: runKey,
                    note: "Failed to launch \(targetName): \(error.localizedDescription)",
                    diagnostics: [],
                    rawError: error.localizedDescription,
                    expectedGeneration: myGen
                )
            }
        }
    }

    func stop() {
        let (prevBuild, prevApp) = lock.withLock { () -> (Process?, Process?) in
            generation &+= 1
            let b = activeBuildProcess
            let a = runningAppProcess
            activeBuildProcess = nil
            runningAppProcess = nil
            _activeRunKey = nil
            _buildPhase = .idle
            _runningPID = nil
            _statusNote = ""
            _diagnostics = []
            _rawErrorOutput = ""
            return (b, a)
        }
        captureBridge.stopCapture()
        Self.terminateProcessGracefully(prevBuild)
        Self.terminateProcessGracefully(prevApp)
        notifyStateOnMain(phase: .idle, pid: nil, note: "", diagnostics: [], rawError: "")
    }

    // MARK: - Private Helpers

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        lock.withLock { generation == gen }
    }

    private func publishError(
        runKey: String?,
        note: String,
        diagnostics: [SwiftUICompileDiagnostic],
        rawError: String,
        expectedGeneration: UInt64? = nil
    ) {
        let applied: Bool = lock.withLock {
            if let expected = expectedGeneration, generation != expected { return false }
            _activeRunKey = runKey
            _buildPhase = .error
            _runningPID = nil
            _statusNote = note
            _diagnostics = diagnostics
            _rawErrorOutput = rawError
            return true
        }
        guard applied else { return }
        notifyStateOnMain(phase: .error, pid: nil, note: note, diagnostics: diagnostics, rawError: rawError)
    }

    private func notifyStateOnMain(
        phase: SwiftUIBuildPhase,
        pid: Int32?,
        note: String,
        diagnostics: [SwiftUICompileDiagnostic],
        rawError: String
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(phase, pid, note, diagnostics, rawError)
        }
    }

    private func runTrackedSwiftCommand(
        arguments: [String],
        environment: [String: String],
        generation myGen: UInt64
    ) -> (status: Int32, stdout: String, combinedOutput: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        proc.arguments = arguments
        proc.environment = environment

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let bufLock = NSLock()
        let maxBytes = 128 * 1024
        var stdoutBuf = Data()
        var combinedBuf = Data()

        outPipe.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            guard !chunk.isEmpty else { return }
            bufLock.withLock {
                stdoutBuf.append(chunk)
                if stdoutBuf.count > maxBytes { stdoutBuf.removeFirst(stdoutBuf.count - maxBytes) }
                combinedBuf.append(chunk)
                if combinedBuf.count > maxBytes { combinedBuf.removeFirst(combinedBuf.count - maxBytes) }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            guard !chunk.isEmpty else { return }
            bufLock.withLock {
                combinedBuf.append(chunk)
                if combinedBuf.count > maxBytes { combinedBuf.removeFirst(combinedBuf.count - maxBytes) }
            }
        }

        let started: Bool = lock.withLock {
            guard self.generation == myGen else { return false }
            do {
                try proc.run()
                self.activeBuildProcess = proc
                return true
            } catch {
                return false
            }
        }

        guard started else {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return (-1, "", "Failed to invoke /usr/bin/swift")
        }

        proc.waitUntilExit()

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        let tailOut = outPipe.fileHandleForReading.readDataToEndOfFile()
        let tailErr = errPipe.fileHandleForReading.readDataToEndOfFile()
        bufLock.withLock {
            if !tailOut.isEmpty {
                stdoutBuf.append(tailOut)
                combinedBuf.append(tailOut)
            }
            if !tailErr.isEmpty {
                combinedBuf.append(tailErr)
            }
        }

        lock.withLock {
            if self.activeBuildProcess === proc {
                self.activeBuildProcess = nil
            }
        }

        let outStr = String(data: stdoutBuf, encoding: .utf8) ?? ""
        let combStr = String(data: combinedBuf, encoding: .utf8) ?? ""
        return (proc.terminationStatus, outStr, combStr)
    }

    private func resolveBuiltExecutablePath(
        packageDir: String,
        targetName: String,
        environment: [String: String],
        generation myGen: UInt64
    ) -> String? {
        let fm = FileManager.default
        let pkgPrefix = packageDir.hasSuffix("/") ? packageDir : (packageDir + "/")

        // 1. Standard `.build/debug/<target>` path
        let direct = (packageDir as NSString).appendingPathComponent(".build/debug/\(targetName)")
        if fm.isExecutableFile(atPath: direct) {
            let canon = Self.canonicalRealPath(direct)
            if canon.hasPrefix(pkgPrefix) {
                return canon
            }
        }

        // 2. Fallback via `swift build --package-path <pkgDir> --show-bin-path`
        let binRes = runTrackedSwiftCommand(
            arguments: ["build", "--package-path", packageDir, "--show-bin-path"],
            environment: environment,
            generation: myGen
        )
        if binRes.status == 0 {
            let binDir = binRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !binDir.isEmpty {
                let candidate = (binDir as NSString).appendingPathComponent(targetName)
                if fm.isExecutableFile(atPath: candidate) {
                    let canon = Self.canonicalRealPath(candidate)
                    if canon.hasPrefix(pkgPrefix) {
                        return canon
                    }
                }
            }
        }
        return nil
    }

    private static func makeScrubbedEnvironment() -> [String: String] {
        let src = ProcessInfo.processInfo.environment
        let allowedKeys = [
            "PATH",
            "HOME",
            "USER",
            "LOGNAME",
            "TMPDIR",
            "LANG",
            "LC_ALL",
            "TERM",
            "DEVELOPER_DIR",
            "SDKROOT",
            "__CF_USER_TEXT_ENCODING"
        ]
        var env: [String: String] = [:]
        for key in allowedKeys {
            if let val = src[key], !val.isEmpty {
                env[key] = val
            }
        }
        if env["PATH"] == nil {
            env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        return env
    }

    private static func canonicalRealPath(_ path: String) -> String {
        if let ptr = path.withCString({ Darwin.realpath($0, nil) }) {
            defer { free(ptr) }
            return String(cString: ptr)
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private static func terminateProcessGracefully(_ proc: Process?) {
        guard let proc, proc.isRunning else { return }
        let pid = proc.processIdentifier
        proc.terminate()
        if pid > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
                // Re-verify `proc.isRunning` before escalating to SIGKILL so a recycled PID can never be killed!
                guard proc.isRunning else { return }
                Darwin.kill(pid, SIGKILL)
            }
        }
    }
}
