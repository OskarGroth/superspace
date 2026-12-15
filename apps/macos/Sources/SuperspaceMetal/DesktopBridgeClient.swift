import Foundation
import CoreGraphics
import Darwin
import SuperspaceCore

/// Pure POSIX Unix domain socket client (`AF_UNIX`, `SOCK_STREAM`) connecting Superspace.app to the
/// local Host's dedicated token-authenticated desktop execution bridge (`desktop-exec.sock`).
///
/// Protocol parity with `server/desktopBridge.ts`:
/// - Resolves `<stateDir>/desktop-exec.sock` (falling back to `tmpdir/ss-d-<sha1-12>/exec.sock` when > 96 bytes)
///   and reads the 64-hex token from `<stateDir>/desktop-exec.token`.
/// - Sends `{"op":"hello","token":"...","deviceId":"...","capabilities":{...}}\n` on connect.
/// - Handles `{"op":"req","reqId":"...","method":"list_targets"|"observe"|"act","params":{...}}`
///   (and legacy `{"id":"...","op":"..."}` fallback) and replies with `{"op":"res","reqId":"...","ok":...}`.
/// - Graceful exponential reconnect backoff (`1s -> 15s`) with zero crash and zero idle CPU burn.
final class DesktopBridgeClient: @unchecked Sendable {
    private static let maxLineBytes: Int = 4 * 1024 * 1024
    private static let initialBackoffSec: Double = 1.0
    private static let maxBackoffSec: Double = 15.0

    private let deviceId: String
    private let explicitStateDir: String?
    private let hostURLProvider: () -> URL
    let inspector: DesktopAXInspector
    let observer: DesktopObserver
    let executor: DesktopActionExecutor
    let interruptGuard: DesktopInterruptGuard

    /// Supplies any active human-launched `LiveMacAppRunner` child process for `list_targets`.
    var liveRunnerTargetProvider: (() -> DesktopLiveRunnerTarget?)?
    /// Notified on the main queue when an Embodied Desktop grant observes or acts on a target app.
    var onDesktopActivity: ((_ grantId: String, _ appName: String, _ posture: String) -> Void)?
    /// Notified on the main queue when bridge connectivity changes.
    var onConnectionChanged: ((_ connected: Bool) -> Void)?

    private let lock = NSLock()
    private var running: Bool = false
    private var connected: Bool = false
    private var socketFD: Int32 = -1
    private var lastSentCapabilities: DesktopTCCCapabilities?
    private var workerThread: Thread?
    private let writeLock = NSLock()

    init(
        deviceId: String,
        explicitStateDir: String?,
        hostURLProvider: @escaping () -> URL,
        selfImmunityProvider: @escaping () -> DesktopSelfImmunitySnapshot,
        interruptGuard: DesktopInterruptGuard
    ) {
        self.deviceId = deviceId
        self.explicitStateDir = explicitStateDir
        self.hostURLProvider = hostURLProvider
        self.inspector = DesktopAXInspector()
        self.observer = DesktopObserver()
        self.executor = DesktopActionExecutor(
            inspector: self.inspector,
            observer: self.observer,
            selfImmunityProvider: selfImmunityProvider
        )
        self.interruptGuard = interruptGuard
        self.interruptGuard.actionExecutor = self.executor
    }

    deinit {
        stop()
    }

    var isConnected: Bool {
        lock.withLock { connected }
    }

    func start() {
        let shouldLaunch: Bool = lock.withLock {
            if running { return false }
            running = true
            return true
        }
        guard shouldLaunch else { return }

        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = "dev.superspace.desktop-bridge"
        thread.qualityOfService = .utility
        lock.withLock {
            workerThread = thread
        }
        thread.start()
    }

    func stop() {
        let fdToClose: Int32 = lock.withLock {
            running = false
            connected = false
            let fd = socketFD
            socketFD = -1
            workerThread = nil
            return fd
        }
        executor.cancelInFlightActions()
        if fdToClose >= 0 {
            _ = Darwin.shutdown(fdToClose, SHUT_RDWR)
            _ = Darwin.close(fdToClose)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onConnectionChanged?(false)
        }
    }

    /// Pushes refreshed TCC capabilities to the Host if connected and changed.
    func pushCapabilitiesIfChanged() {
        let caps = interruptGuard.currentCapabilities
        let fd: Int32? = lock.withLock {
            guard connected, socketFD >= 0, lastSentCapabilities != caps else { return nil }
            lastSentCapabilities = caps
            return socketFD
        }
        if let fd {
            _ = sendJSONLine(fd: fd, payload: [
                "op": "capabilities",
                "capabilities": caps.jsonDictionary
            ])
        }
    }

    // MARK: - Connection & Read Loop

    private func isRunning() -> Bool {
        lock.withLock { running }
    }

    private func runLoop() {
        var backoffSec = Self.initialBackoffSec

        while isRunning() {
            guard let endpoint = resolveLocalBridgeEndpoint() else {
                sleepInterruptibly(seconds: backoffSec)
                backoffSec = min(Self.maxBackoffSec, backoffSec * 1.75)
                continue
            }

            let fd = connectUnixSocket(path: endpoint.socketPath)
            guard fd >= 0 else {
                sleepInterruptibly(seconds: backoffSec)
                backoffSec = min(Self.maxBackoffSec, backoffSec * 1.75)
                continue
            }

            let caps = interruptGuard.currentCapabilities
            let hello: [String: Any] = [
                "op": "hello",
                "token": endpoint.token,
                "deviceId": deviceId,
                "capabilities": caps.jsonDictionary
            ]

            guard sendJSONLine(fd: fd, payload: hello) else {
                _ = Darwin.close(fd)
                sleepInterruptibly(seconds: backoffSec)
                backoffSec = min(Self.maxBackoffSec, backoffSec * 1.75)
                continue
            }

            lock.withLock {
                socketFD = fd
                connected = true
                lastSentCapabilities = caps
            }
            backoffSec = Self.initialBackoffSec
            DispatchQueue.main.async { [weak self] in
                self?.onConnectionChanged?(true)
            }

            readLoop(fd: fd)

            let shouldClose: Bool = lock.withLock {
                let wasMine = (socketFD == fd)
                if wasMine {
                    socketFD = -1
                }
                connected = false
                lastSentCapabilities = nil
                return wasMine
            }
            if shouldClose {
                _ = Darwin.close(fd)
            }
            DispatchQueue.main.async { [weak self] in
                self?.onConnectionChanged?(false)
            }

            if isRunning() {
                sleepInterruptibly(seconds: backoffSec)
                backoffSec = min(Self.maxBackoffSec, backoffSec * 1.75)
            }
        }
    }

    private func readLoop(fd: Int32) {
        var lineBuffer = Data()
        lineBuffer.reserveCapacity(4096)
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var lastCapCheck = ProcessInfo.processInfo.systemUptime

        while isRunning() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollRes = Darwin.poll(&pfd, 1, 250)
            if pollRes < 0 {
                if errno == EINTR { continue }
                break
            }
            if pollRes == 0 {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastCapCheck >= 5.0 {
                    lastCapCheck = now
                    _ = interruptGuard.installTapIfPermitted()
                    pushCapabilitiesIfChanged()
                }
                continue
            }
            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 && (pfd.revents & Int16(POLLIN)) == 0 {
                break
            }

            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 {
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                break
            }

            lineBuffer.append(contentsOf: chunk[0..<n])
            if lineBuffer.count > Self.maxLineBytes {
                break
            }

            while let nlIdx = lineBuffer.firstIndex(of: 0x0A) {
                let rawLine = lineBuffer.prefix(upTo: nlIdx)
                lineBuffer.removeSubrange(lineBuffer.startIndex...nlIdx)
                guard !rawLine.isEmpty else { continue }
                handleIncomingLine(Data(rawLine), fd: fd)
            }
        }
    }

    private func handleIncomingLine(_ data: Data, fd: Int32) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        let op = obj["op"] as? String ?? ""
        if op == "hello_ack" {
            return
        }

        // Canonical Host RPC envelope (`server/desktopBridge.ts`):
        // { op: "req", reqId: "dreq-...", method: "list_targets" | "observe" | "act", params: {...} }
        if op == "req",
           let reqId = obj["reqId"] as? String,
           let method = obj["method"] as? String {
            let params = (obj["params"] as? [String: Any]) ?? [:]
            dispatchRPC(fd: fd, replyEnvelope: .canonical(reqId: reqId), method: method, params: params)
            return
        }

        // Direct fallback envelope: { id: "...", op: "list_targets" | "observe" | "act", params: {...} }
        if let legacyId = obj["id"] as? String,
           ["list_targets", "observe", "act"].contains(op) {
            let params = (obj["params"] as? [String: Any]) ?? [:]
            dispatchRPC(fd: fd, replyEnvelope: .legacy(id: legacyId), method: op, params: params)
        }
    }

    private enum ReplyEnvelope {
        case canonical(reqId: String)
        case legacy(id: String)
    }

    private func dispatchRPC(
        fd: Int32,
        replyEnvelope: ReplyEnvelope,
        method: String,
        params: [String: Any]
    ) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let result: Any
                switch method {
                case "list_targets":
                    let runnerTarget = self.liveRunnerTargetProvider?()
                    let targets = await self.observer.listTargets(
                        deviceId: self.deviceId,
                        liveRunnerTarget: runnerTarget
                    )
                    result = ["targets": targets]

                case "observe":
                    self.notifyActivityIfPresent(params: params)
                    result = try await self.handleObserve(params: params)

                case "act":
                    self.notifyActivityIfPresent(params: params)
                    result = try await self.executor.execute(params: params, deviceId: self.deviceId)

                default:
                    throw DesktopAXError(status: 400, code: "unknown_method", message: "Unsupported desktop RPC method: \(method)")
                }

                self.sendRPCSuccess(fd: fd, envelope: replyEnvelope, result: result)
            } catch let axErr as DesktopAXError {
                self.sendRPCFailure(fd: fd, envelope: replyEnvelope, status: axErr.status, code: axErr.code, message: axErr.message)
            } catch {
                self.sendRPCFailure(fd: fd, envelope: replyEnvelope, status: 502, code: "desktop_rpc_failed", message: error.localizedDescription)
            }
        }
    }

    private func notifyActivityIfPresent(params: [String: Any]) {
        guard let grantId = params["grantId"] as? String, !grantId.isEmpty else { return }
        let appName = (params["appName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Mac App"
        let posture = (params["posture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "app"
        DispatchQueue.main.async { [weak self] in
            self?.onDesktopActivity?(grantId, appName, posture)
        }
    }

    private func handleObserve(params: [String: Any]) async throws -> [String: Any] {
        guard let rawPid = params["pid"] as? Int, rawPid > 0 else {
            throw DesktopAXError(status: 400, code: "invalid_pid", message: "observe requires a valid target PID.")
        }
        let pid = Int32(rawPid)
        let windowId: UInt32? = (params["windowId"] as? Int).flatMap { $0 > 0 ? UInt32($0) : nil }
        let bundleId = params["bundleId"] as? String
        let appName = params["appName"] as? String
        let includeScreenshot = (params["includeScreenshot"] as? Bool) ?? true
        let includeElements = (params["includeElements"] as? Bool) ?? true

        _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)

        if DesktopAXInspector.isSecureEventInputActive() {
            throw DesktopAXError(
                status: 403,
                code: "secure_input_active",
                message: "Refusing desktop observation while macOS Secure Event Input is active."
            )
        }

        let cropRectPt = Self.parseCropRect(params["cropRect"])

        var capturedImage: DesktopCapturedImageFile? = nil
        var screenshotError: DesktopAXError? = nil
        if includeScreenshot {
            do {
                capturedImage = try await observer.captureImage(
                    pid: pid,
                    windowId: windowId,
                    bundleId: bundleId,
                    appName: appName,
                    cropRectPt: cropRectPt
                )
            } catch let err as DesktopAXError {
                if err.code == "target_denied" || err.code == "secure_input_active" {
                    throw err
                }
                screenshotError = err
            }
        }

        var axFrame: DesktopAXObservedFrame? = nil
        var axError: DesktopAXError? = nil
        if includeElements {
            do {
                axFrame = try inspector.observe(
                    pid: pid,
                    windowId: capturedImage?.windowId ?? windowId,
                    deviceId: deviceId,
                    bundleId: bundleId,
                    appName: appName,
                    scaleFactor: capturedImage?.scaleFactor ?? 2.0
                )
            } catch let err as DesktopAXError {
                if err.code == "target_denied" || err.code == "secure_input_active" {
                    throw err
                }
                axError = err
            }
        }

        // If every requested modality failed, propagate the primary error.
        if axFrame == nil && capturedImage == nil {
            if let axError { throw axError }
            if let screenshotError { throw screenshotError }
        }

        let fence = axFrame?.fence ?? DesktopFrameFence(
            frameId: "frame-\(UUID().uuidString.lowercased().prefix(12))",
            displayTimeMs: Date().timeIntervalSince1970 * 1000.0,
            deviceId: deviceId,
            pid: pid,
            windowId: capturedImage?.windowId ?? windowId,
            axRevision: 0,
            scaleFactor: capturedImage?.scaleFactor ?? 2.0
        )

        var payload: [String: Any] = [
            "fence": DesktopActionExecutor.encodeFence(fence),
            "elements": (axFrame?.elements ?? []).map(DesktopActionExecutor.encodeElement)
        ]

        if let img = capturedImage {
            payload["imagePath"] = img.imagePath
            payload["imageMimeType"] = img.mimeType
            payload["imageWidth"] = img.width
            payload["imageHeight"] = img.height
        }

        var omittedReasons: [String] = []
        if let screenshotError { omittedReasons.append(screenshotError.code) }
        if let axError { omittedReasons.append(axError.code) }
        if !omittedReasons.isEmpty {
            payload["omittedReason"] = omittedReasons.joined(separator: ",")
        }

        return payload
    }

    private func sendRPCSuccess(fd: Int32, envelope: ReplyEnvelope, result: Any) {
        let msg: [String: Any]
        switch envelope {
        case .canonical(let reqId):
            msg = ["op": "res", "reqId": reqId, "ok": true, "result": result]
        case .legacy(let id):
            msg = ["id": id, "ok": true, "result": result]
        }
        _ = sendJSONLine(fd: fd, payload: msg)
    }

    private func sendRPCFailure(fd: Int32, envelope: ReplyEnvelope, status: Int, code: String, message: String) {
        let msg: [String: Any]
        switch envelope {
        case .canonical(let reqId):
            msg = ["op": "res", "reqId": reqId, "ok": false, "error": message, "status": status, "code": code]
        case .legacy(let id):
            msg = ["id": id, "ok": false, "error": message, "status": status, "code": code]
        }
        _ = sendJSONLine(fd: fd, payload: msg)
    }

    // MARK: - POSIX Socket & Local Endpoint Resolution

    private struct LocalEndpoint {
        let socketPath: String
        let token: String
    }

    private func resolveLocalBridgeEndpoint() -> LocalEndpoint? {
        var candidates: [String] = []

        if let explicit = explicitStateDir?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            candidates.append(explicit)
        } else {
            let url = hostURLProvider()
            let host = (url.host ?? "").lowercased()
            // Only bridge to a local Unix socket when talking to a local Host on this Mac.
            let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1" || host.isEmpty
            guard isLoopback else { return nil }

            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
            let realDir = appSupport.appendingPathComponent("Superspace", isDirectory: true).path
            let port = url.port ?? 4317
            let devDir = appSupport
                .appendingPathComponent("Superspace Dev", isDirectory: true)
                .appendingPathComponent("port-\(port)", isDirectory: true)
                .path

            if port != 4317 {
                candidates.append(devDir)
                candidates.append(realDir)
            } else {
                candidates.append(realDir)
                candidates.append(devDir)
            }
        }

        for dir in candidates {
            let tokenPath = DesktopBridgePaths.tokenPath(stateDir: dir)
            let sockPath = DesktopBridgePaths.socketPath(stateDir: dir)
            guard let token = Self.readSafeTokenFile(path: tokenPath) else { continue }
            var sockSt = stat()
            guard lstat(sockPath, &sockSt) == 0, (sockSt.st_mode & S_IFMT) == S_IFSOCK else {
                continue
            }
            return LocalEndpoint(socketPath: sockPath, token: token)
        }
        return nil
    }

    private static func readSafeTokenFile(path: String) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid() else {
            return nil
        }
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DesktopBridgePaths.isValidHexToken(trimmed) else { return nil }
        return trimmed
    }

    private func connectUnixSocket(path: String) -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard !pathBytes.isEmpty, pathBytes.count <= maxLen else {
            _ = Darwin.close(fd)
            return -1
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen + 1) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
                dst[pathBytes.count] = 0
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, len)
            }
        }
        guard rc == 0 else {
            _ = Darwin.close(fd)
            return -1
        }
        return fd
    }

    private func sendJSONLine(fd: Int32, payload: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(payload),
              var data = try? JSONSerialization.data(withJSONObject: payload) else {
            return false
        }
        data.append(0x0A)

        return writeLock.withLock {
            var ok = true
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
                        ok = false
                        break
                    }
                }
            }
            return ok
        }
    }

    private func sleepInterruptibly(seconds: Double) {
        var remaining = seconds
        while remaining > 0 && isRunning() {
            let slice = min(0.2, remaining)
            Thread.sleep(forTimeInterval: slice)
            remaining -= slice
        }
    }

    private static func parseCropRect(_ raw: Any?) -> CGRect? {
        guard let dict = raw as? [String: Any] else { return nil }
        func num(_ key: String) -> Double? {
            if let d = dict[key] as? Double { return d }
            if let i = dict[key] as? Int { return Double(i) }
            if let n = dict[key] as? NSNumber { return n.doubleValue }
            return nil
        }
        guard let x = num("x"), let y = num("y"),
              let w = num("w") ?? num("width"),
              let h = num("h") ?? num("height"),
              w > 0, h > 0 else {
            return nil
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
