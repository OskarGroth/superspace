import Foundation
import CoreGraphics
import Darwin
import SuperspaceCore

/// Pure POSIX Unix domain socket client (`AF_UNIX`, `SOCK_STREAM`) connecting Superspace.app to the
/// local Host's dedicated token-authenticated desktop execution bridge (`desktop-exec.sock`).
///
/// Protocol & safety parity with `server/desktopBridge.ts`:
/// - Enforces strict host-to-socket binding via `DesktopBridgeHostBinding` (loopback-only even when
///   `SUPERSPACE_STATE_DIR` is set; only explicit `:4317` binds to production `Superspace`).
/// - Atomic RPC task registration + connection-generation gating + 14s queued `act` deadline.
/// - Shares `DesktopEmergencyStopMachine` across BOTH `observe` and `act`.
/// - Periodic `60s` `DispatchSourceTimer` orphan sweep + immediate unlink on error / socket write failure.
final class DesktopBridgeClient: @unchecked Sendable {
    private static let maxLineBytes: Int = 4 * 1024 * 1024
    private static let initialBackoffSec: Double = 1.0
    private static let maxBackoffSec: Double = 15.0

    /// Atomic cancellation handle registered under `lock` BEFORE a `Task` begins executing so
    /// concurrent `stop()` / disconnect / `rebindForHostChange()` can NEVER miss an in-flight RPC.
    private final class PendingRPCSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled: Bool = false
        private var task: Task<Void, Never>?

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func attach(task: Task<Void, Never>) {
            let shouldCancelNow: Bool = lock.withLock {
                self.task = task
                return cancelled
            }
            if shouldCancelNow {
                task.cancel()
            }
        }

        func cancel() {
            let toCancel: Task<Void, Never>? = lock.withLock {
                cancelled = true
                let t = task
                task = nil
                return t
            }
            toCancel?.cancel()
        }
    }

    let deviceId: String
    private let explicitStateDir: String?
    private let hostURLProvider: @Sendable () -> URL
    let inspector: DesktopAXInspector
    let observer: DesktopObserver
    let executor: DesktopActionExecutor
    let interruptGuard: DesktopInterruptGuard
    let visionPointer: DesktopVisionPointer

    /// Supplies any active human-launched `LiveMacAppRunner` child process for `list_targets`.
    var liveRunnerTargetProvider: (() -> DesktopLiveRunnerTarget?)?
    /// Supplies the verified host pairing secret for authenticated remote Tailscale supervision.
    var secretProvider: (@Sendable () -> String?)?
    /// Notified on the main queue when an Embodied Desktop grant observes or acts on a target app.
    var onDesktopActivity: ((_ grantId: String, _ appName: String, _ posture: String) -> Void)?
    /// Notified on the main queue when bridge connectivity changes.
    var onConnectionChanged: ((_ connected: Bool) -> Void)?
    /// Notified on the main queue when the bridge wants authoritative grant status refreshed from Host.
    var onRequestGrantStatusSync: (() -> Void)?

    private let lock = NSLock()
    private var running: Bool = false
    private var connected: Bool = false
    private var socketFD: Int32 = -1
    private var hostGeneration: UInt64 = 0
    private var connectionGeneration: UInt64 = 0
    private var lastKnownHostURL: URL?
    private var lastSentCapabilities: DesktopTCCCapabilities?
    private var mlxPointerEnabled: Bool = false
    private var mlxPointerURL: String = ""
    private var workerThread: Thread?
    private var remoteTransport: DesktopRemoteBridgeTransport?
    private var activeRPCSlots: [UUID: PendingRPCSlot] = [:]
    private var orphanSweepTimer: DispatchSourceTimer?
    private let sweepQueue = DispatchQueue(label: "dev.superspace.desktop-bridge.orphan-sweep", qos: .utility)
    private let writeLock = NSLock()

    init(
        deviceId: String,
        explicitStateDir: String?,
        hostURLProvider: @escaping @Sendable () -> URL,
        selfImmunityProvider: @escaping () -> DesktopSelfImmunitySnapshot,
        interruptGuard: DesktopInterruptGuard,
        calloutOverlay: DesktopCalloutOverlayWindow = DesktopCalloutOverlayWindow(),
        ariCursor: DesktopAriCursorWindow = DesktopAriCursorWindow(),
        inkOverlay: DesktopInkOverlayWindow = DesktopInkOverlayWindow(),
        clockLogger: DesktopClockLogger = DesktopClockLogger()
    ) {
        self.deviceId = deviceId
        self.explicitStateDir = explicitStateDir
        self.hostURLProvider = hostURLProvider
        self.lastKnownHostURL = hostURLProvider()
        self.inspector = DesktopAXInspector()
        self.observer = DesktopObserver()
        self.visionPointer = DesktopVisionPointer()
        self.executor = DesktopActionExecutor(
            inspector: self.inspector,
            observer: self.observer,
            selfImmunityProvider: selfImmunityProvider,
            calloutOverlay: calloutOverlay,
            ariCursor: ariCursor,
            inkOverlay: inkOverlay,
            clockLogger: clockLogger
        )
        self.interruptGuard = interruptGuard
        self.executor.interruptGuard = interruptGuard
        self.interruptGuard.actionExecutor = self.executor
        self.interruptGuard.onCancelActiveBridgeTasks = { [weak self] in
            self?.cancelAllActiveRPCTasks()
        }
    }

    deinit {
        stop()
    }

    var isConnected: Bool {
        lock.withLock { connected }
    }

    func setMLXPointerConfig(enabled: Bool, url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock {
            mlxPointerEnabled = enabled
            mlxPointerURL = trimmed
        }
    }

    func start() {
        DesktopObserver.sweepOrphanedTempImages(force: true)

        let shouldLaunch: Bool = lock.withLock {
            if running { return false }
            running = true
            lastKnownHostURL = hostURLProvider()
            return true
        }
        guard shouldLaunch else { return }

        startOrphanSweepTimer()

        let remote = DesktopRemoteBridgeTransport(
            deviceId: deviceId,
            hostURLProvider: hostURLProvider,
            secretProvider: { [weak self] in
                self?.secretProvider?()
            },
            capabilitiesProvider: { [weak self] in
                self?.interruptGuard.currentCapabilities ?? DesktopTCCCapabilities(
                    screenRecording: false,
                    accessibility: false,
                    inputMonitoring: false
                )
            },
            onReleaseAllEvent: { [weak self] reason in
                self?.handleReleaseAllEvent(reason: reason)
            },
            onRPCRequest: { [weak self] reqId, method, params, connGen, respond in
                self?.dispatchRemoteRPC(reqId: reqId, method: method, params: params, connGen: connGen, respond: respond)
            },
            onSessionConnected: { [weak self] in
                guard let self else { return 0 }
                let connGen: UInt64 = self.lock.withLock {
                    self.connectionGeneration &+= 1
                    self.connected = true
                    self.lastSentCapabilities = self.interruptGuard.currentCapabilities
                    return self.connectionGeneration
                }
                DispatchQueue.main.async { [weak self] in
                    self?.onConnectionChanged?(true)
                }
                return connGen
            },
            onSessionDisconnected: { [weak self] connGen in
                guard let self else { return }
                let shouldNotify: Bool = self.lock.withLock {
                    guard self.connectionGeneration == connGen else { return false }
                    self.connectionGeneration &+= 1
                    self.connected = false
                    self.lastSentCapabilities = nil
                    return true
                }
                if shouldNotify {
                    self.cancelAllActiveRPCTasks()
                    self.executor.cancelInFlightActions()
                    self.observer.stopStreamCache()
                    self.inspector.invalidateAllCachedFrames()
                    self.interruptGuard.setHasAnyActiveGrant(false)
                    DispatchQueue.main.async { [weak self] in
                        self?.onConnectionChanged?(false)
                    }
                }
            },
            isConnectionValid: { [weak self] connGen in
                self?.isConnectionGenerationValid(connGen) ?? false
            }
        )
        lock.withLock {
            remoteTransport = remote
        }
        remote.start()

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
        let (fdToClose, timerToCancel, remoteToStop): (Int32, DispatchSourceTimer?, DesktopRemoteBridgeTransport?) = lock.withLock {
            running = false
            connected = false
            hostGeneration &+= 1
            connectionGeneration &+= 1
            let fd = socketFD
            socketFD = -1
            workerThread = nil
            let timer = orphanSweepTimer
            orphanSweepTimer = nil
            let remote = remoteTransport
            remoteTransport = nil
            return (fd, timer, remote)
        }
        remoteToStop?.stop()
        timerToCancel?.cancel()
        cancelAllActiveRPCTasks()
        executor.cancelInFlightActions()
        observer.stopStreamCache()
        inspector.invalidateAllCachedFrames()
        interruptGuard.setHasAnyActiveGrant(false)
        if fdToClose >= 0 {
            _ = Darwin.shutdown(fdToClose, SHUT_RDWR)
            _ = Darwin.close(fdToClose)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onConnectionChanged?(false)
        }
    }

    /// Immediately disconnects any existing local socket, cancels in-flight RPCs/actions, invalidates
    /// cached AX frames, and lets the background loop bind strictly to the newly selected host URL.
    /// Only clears `.hostStopFailed` if the normalized host origin actually changed!
    func rebindForHostChange(newHostURL: URL? = nil) {
        let resolvedNewURL = newHostURL ?? hostURLProvider()
        let (fdToClose, prevURL, remoteToRestart): (Int32, URL?, DesktopRemoteBridgeTransport?) = lock.withLock {
            hostGeneration &+= 1
            connectionGeneration &+= 1
            connected = false
            lastSentCapabilities = nil
            let prev = lastKnownHostURL
            lastKnownHostURL = resolvedNewURL
            let fd = socketFD
            socketFD = -1
            return (fd, prev, remoteTransport)
        }
        cancelAllActiveRPCTasks()
        executor.handleHostSwitch(from: prevURL, to: resolvedNewURL)
        observer.stopStreamCache()
        inspector.invalidateAllCachedFrames()
        interruptGuard.setHasAnyActiveGrant(false)
        if fdToClose >= 0 {
            _ = Darwin.shutdown(fdToClose, SHUT_RDWR)
            _ = Darwin.close(fdToClose)
        }
        remoteToRestart?.restartForHostChange()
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

    func cancelAllActiveRPCTasks() {
        let slots: [PendingRPCSlot] = lock.withLock {
            let values = Array(activeRPCSlots.values)
            activeRPCSlots.removeAll()
            return values
        }
        for slot in slots {
            slot.cancel()
        }
    }

    /// Unified `release_all` handler for both local Unix socket and remote Tailscale transports:
    /// cancels all pending RPC tasks, aborts any in-flight executor action (bumping `cancelGeneration`),
    /// hides Ari's cursor, clears desktop ink + deictic freeze, and releases all owned synthetic inputs.
    /// Preserves active-grant flags on ordinary pointer-lease releases (such as `physical_yield`) so
    /// Double-Esc stays armed while the grant itself remains active, and requests an immediate Host sync.
    private func handleReleaseAllEvent(reason: String?) {
        let normReason = (reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let grantEnded = normReason == "revoked"
            || normReason == "emergency_stop"
            || normReason == "desktop_mode_disabled"
            || normReason == "expired"
            || normReason == "session_closed"

        cancelAllActiveRPCTasks()
        executor.cancelInFlightActions(clearDesktopGrant: grantEnded)
        if grantEnded {
            interruptGuard.setHasAnyActiveGrant(false)
        }
        observer.stopStreamCache()
        executor.ariCursor.hide(animated: false)
        executor.inkOverlay.clear(animated: false)
        executor.releaseAll()
        DispatchQueue.main.async { [weak self] in
            self?.onRequestGrantStatusSync?()
        }
    }

    // MARK: - Periodic Orphan Sweep Timer

    private func startOrphanSweepTimer() {
        let timer = DispatchSource.makeTimerSource(queue: sweepQueue)
        timer.schedule(deadline: .now() + 60.0, repeating: 60.0, leeway: .seconds(5))
        timer.setEventHandler {
            DesktopObserver.sweepOrphanedTempImages(olderThanSeconds: DesktopObserver.orphanMaxAgeSeconds, force: true)
        }
        let previous: DispatchSourceTimer? = lock.withLock {
            let old = orphanSweepTimer
            orphanSweepTimer = timer
            return old
        }
        previous?.cancel()
        timer.resume()
    }

    // MARK: - Connection & Read Loop

    private func isRunning() -> Bool {
        lock.withLock { running }
    }

    private func currentHostGeneration() -> UInt64 {
        lock.withLock { hostGeneration }
    }

    private func isConnectionGenerationValid(_ expectedConnGen: UInt64) -> Bool {
        lock.withLock {
            running && connected && connectionGeneration == expectedConnGen
        }
    }

    private func runLoop() {
        var backoffSec = Self.initialBackoffSec

        while isRunning() {
            let genAtAttempt = currentHostGeneration()

            guard let endpoint = resolveLocalBridgeEndpoint() else {
                sleepInterruptibly(seconds: backoffSec, expectedHostGen: genAtAttempt)
                backoffSec = (currentHostGeneration() != genAtAttempt)
                    ? Self.initialBackoffSec
                    : min(Self.maxBackoffSec, backoffSec * 1.75)
                continue
            }

            let fd = connectUnixSocket(path: endpoint.socketPath)
            guard fd >= 0 else {
                sleepInterruptibly(seconds: backoffSec, expectedHostGen: genAtAttempt)
                backoffSec = (currentHostGeneration() != genAtAttempt)
                    ? Self.initialBackoffSec
                    : min(Self.maxBackoffSec, backoffSec * 1.75)
                continue
            }

            // Re-check host generation right after connect in case host switched mid-connect.
            guard isRunning() && currentHostGeneration() == genAtAttempt else {
                _ = Darwin.close(fd)
                backoffSec = Self.initialBackoffSec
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
                sleepInterruptibly(seconds: backoffSec, expectedHostGen: genAtAttempt)
                backoffSec = min(Self.maxBackoffSec, backoffSec * 1.75)
                continue
            }

            let connGen: UInt64 = lock.withLock {
                connectionGeneration &+= 1
                socketFD = fd
                connected = true
                lastSentCapabilities = caps
                return connectionGeneration
            }
            backoffSec = Self.initialBackoffSec
            DispatchQueue.main.async { [weak self] in
                self?.onConnectionChanged?(true)
            }

            readLoop(fd: fd, expectedHostGen: genAtAttempt, connGen: connGen)

            // On disconnect: bump connectionGeneration, cancel ALL in-flight RPCs, abort actions, clear AX cache!
            let shouldClose: Bool = lock.withLock {
                let wasMine = (socketFD == fd)
                if wasMine {
                    socketFD = -1
                }
                if connectionGeneration == connGen {
                    connectionGeneration &+= 1
                }
                connected = false
                lastSentCapabilities = nil
                return wasMine
            }
            cancelAllActiveRPCTasks()
            executor.cancelInFlightActions()
            observer.stopStreamCache()
            inspector.invalidateAllCachedFrames()
            interruptGuard.setHasAnyActiveGrant(false)

            if shouldClose {
                _ = Darwin.close(fd)
            }
            DispatchQueue.main.async { [weak self] in
                self?.onConnectionChanged?(false)
            }

            if isRunning() {
                if currentHostGeneration() != genAtAttempt {
                    backoffSec = Self.initialBackoffSec
                } else {
                    sleepInterruptibly(seconds: backoffSec, expectedHostGen: genAtAttempt)
                    backoffSec = min(Self.maxBackoffSec, backoffSec * 1.75)
                }
            }
        }
    }

    private func readLoop(fd: Int32, expectedHostGen: UInt64, connGen: UInt64) {
        var lineBuffer = Data()
        lineBuffer.reserveCapacity(4096)
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var lastCapCheck = ProcessInfo.processInfo.systemUptime

        while isRunning() && currentHostGeneration() == expectedHostGen {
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
                handleIncomingLine(Data(rawLine), fd: fd, connGen: connGen)
            }
        }
    }

    private func handleIncomingLine(_ data: Data, fd: Int32, connGen: UInt64) {
        guard isConnectionGenerationValid(connGen) else { return }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        let op = obj["op"] as? String ?? ""
        if op == "hello_ack" {
            return
        }

        // Host-initiated control events (`{ op: "event", event: "release_all" }`) on pointer lease expiry/revocation/disable:
        if op == "event",
           let eventName = obj["event"] as? String,
           eventName == "release_all" {
            handleReleaseAllEvent(reason: obj["reason"] as? String)
            return
        }

        // Canonical Host RPC envelope (`server/desktopBridge.ts`):
        // { op: "req", reqId: "dreq-...", method: "list_targets" | "observe" | "act", params: {...} }
        if op == "req",
           let reqId = obj["reqId"] as? String,
           let method = obj["method"] as? String {
            let params = (obj["params"] as? [String: Any]) ?? [:]
            dispatchRPC(fd: fd, connGen: connGen, replyEnvelope: .canonical(reqId: reqId), method: method, params: params)
            return
        }

        // Direct fallback envelope: { id: "...", op: "list_targets" | "observe" | "act" | "point" | "peek", params: {...} }
        if let legacyId = obj["id"] as? String,
           ["list_targets", "observe", "act", "point", "peek"].contains(op) {
            let params = (obj["params"] as? [String: Any]) ?? [:]
            dispatchRPC(fd: fd, connGen: connGen, replyEnvelope: .legacy(id: legacyId), method: op, params: params)
        }
    }

    private enum ReplyEnvelope {
        case canonical(reqId: String)
        case legacy(id: String)
    }

    private func dispatchRPC(
        fd: Int32,
        connGen: UInt64,
        replyEnvelope: ReplyEnvelope,
        method: String,
        params: [String: Any]
    ) {
        let taskId = UUID()
        let slot = PendingRPCSlot()

        // Atomically register slot BEFORE spawning Task so stop()/disconnect/rebind can never miss it!
        let registered: Bool = lock.withLock {
            guard running, connected, connectionGeneration == connGen else { return false }
            activeRPCSlots[taskId] = slot
            return true
        }
        guard registered else { return }

        let actDeadlineUptime = ProcessInfo.processInfo.systemUptime + DesktopActionExecutor.defaultActDeadlineSeconds

        let task = Task<Void, Never> { [weak self] in
            defer {
                self?.removeActiveSlot(taskId)
            }
            guard let self else { return }
            guard !slot.isCancelled, !Task.isCancelled, self.isConnectionGenerationValid(connGen) else {
                return
            }

            do {
                let result = try await self.executeRPCMethod(
                    method: method,
                    params: params,
                    connGen: connGen,
                    slot: slot,
                    actDeadlineUptime: actDeadlineUptime
                )

                if slot.isCancelled || Task.isCancelled || !self.isConnectionGenerationValid(connGen) {
                    if let dict = result as? [String: Any] {
                        DesktopObserver.unlinkTempImageIfPresent(dict["imagePath"] as? String)
                    }
                    return
                }

                self.sendRPCSuccess(fd: fd, connGen: connGen, envelope: replyEnvelope, result: result)
            } catch is CancellationError {
                return
            } catch let axErr as DesktopAXError {
                if !slot.isCancelled && self.isConnectionGenerationValid(connGen) {
                    self.sendRPCFailure(fd: fd, envelope: replyEnvelope, status: axErr.status, code: axErr.code, message: axErr.message)
                }
            } catch {
                if !slot.isCancelled && self.isConnectionGenerationValid(connGen) {
                    self.sendRPCFailure(fd: fd, envelope: replyEnvelope, status: 502, code: "desktop_rpc_failed", message: error.localizedDescription)
                }
            }
        }

        slot.attach(task: task)
    }

    /// Dispatches a remote Tailscale supervision RPC through the EXACT same serialized handler pipeline
    /// as the local Unix socket bridge.
    private func dispatchRemoteRPC(
        reqId: String,
        method: String,
        params: [String: Any],
        connGen: UInt64,
        respond: @escaping @Sendable (_ ok: Bool, _ result: Any?, _ error: DesktopAXError?) -> Void
    ) {
        _ = reqId
        let taskId = UUID()
        let slot = PendingRPCSlot()

        let registered: Bool = lock.withLock {
            guard running, connected, connectionGeneration == connGen else { return false }
            activeRPCSlots[taskId] = slot
            return true
        }
        guard registered else { return }

        let actDeadlineUptime = ProcessInfo.processInfo.systemUptime + DesktopActionExecutor.defaultActDeadlineSeconds

        let task = Task<Void, Never> { [weak self] in
            defer {
                self?.removeActiveSlot(taskId)
            }
            guard let self else { return }
            guard !slot.isCancelled, !Task.isCancelled, self.isConnectionGenerationValid(connGen) else {
                return
            }

            do {
                let result = try await self.executeRPCMethod(
                    method: method,
                    params: params,
                    connGen: connGen,
                    slot: slot,
                    actDeadlineUptime: actDeadlineUptime
                )
                if slot.isCancelled || Task.isCancelled || !self.isConnectionGenerationValid(connGen) {
                    if let dict = result as? [String: Any] {
                        DesktopObserver.unlinkTempImageIfPresent(dict["imagePath"] as? String)
                    }
                    return
                }
                respond(true, result, nil)
            } catch is CancellationError {
                return
            } catch let axErr as DesktopAXError {
                if !slot.isCancelled && self.isConnectionGenerationValid(connGen) {
                    respond(false, nil, axErr)
                }
            } catch {
                if !slot.isCancelled && self.isConnectionGenerationValid(connGen) {
                    respond(false, nil, DesktopAXError(status: 502, code: "desktop_rpc_failed", message: error.localizedDescription))
                }
            }
        }

        slot.attach(task: task)
    }

    private func executeRPCMethod(
        method: String,
        params: [String: Any],
        connGen: UInt64,
        slot: PendingRPCSlot,
        actDeadlineUptime: TimeInterval
    ) async throws -> Any {
        switch method {
        case "list_targets":
            let runnerTarget = self.liveRunnerTargetProvider?()
            let targets = await self.observer.listTargets(
                deviceId: self.deviceId,
                liveRunnerTarget: runnerTarget
            )
            guard !slot.isCancelled, !Task.isCancelled, self.isConnectionGenerationValid(connGen) else {
                throw CancellationError()
            }
            return ["targets": targets]

        case "observe":
            self.notifyActivityIfPresent(params: params)
            return try await self.handleObserve(params: params, connGen: connGen, slot: slot)

        case "act":
            self.notifyActivityIfPresent(params: params)
            return try await self.executor.execute(
                params: params,
                deviceId: self.deviceId,
                deadlineUptime: actDeadlineUptime,
                connectionValid: { [weak self] in
                    guard let self else { return false }
                    return !slot.isCancelled && self.isConnectionGenerationValid(connGen)
                }
            )

        case "point":
            self.notifyActivityIfPresent(params: params)
            return try await self.handlePoint(params: params, connGen: connGen, slot: slot)

        case "peek":
            self.notifyActivityIfPresent(params: params)
            return try await self.handlePeek(params: params, connGen: connGen, slot: slot)

        default:
            throw DesktopAXError(status: 400, code: "unknown_method", message: "Unsupported desktop RPC method: \(method)")
        }
    }

    private func removeActiveSlot(_ id: UUID) {
        lock.withLock {
            _ = activeRPCSlots.removeValue(forKey: id)
        }
    }

    private func notifyActivityIfPresent(params: [String: Any]) {
        guard let grantId = params["grantId"] as? String, !grantId.isEmpty else { return }
        let appName = (params["appName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Mac App"
        let posture = (params["posture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "app"
        interruptGuard.setHasAnyActiveGrant(true)
        if posture.lowercased() == "desktop" {
            executor.setHasActiveDesktopGrant(true)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onDesktopActivity?(grantId, appName, posture)
        }
    }

    private func handleObserve(
        params: [String: Any],
        connGen: UInt64,
        slot: PendingRPCSlot
    ) async throws -> [String: Any] {
        let observeStartMs = Date().timeIntervalSince1970 * 1000.0
        guard let rawGrantId = params["grantId"] as? String else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "observe requires a valid grantId.")
        }
        let grantId = rawGrantId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !grantId.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "observe requires a non-empty grantId.")
        }

        // Enforce emergency-stop suspension state machine for `observe` identically to `act`!
        try executor.assertGrantAllowedForObserve(grantId)

        let posture = ((params["posture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? "app"
        let isDesktopDisplayObserve = (posture == "desktop")
        let isDisplayWideGuideObserve = (posture == "guide")
        if isDesktopDisplayObserve && !executor.isAllowDesktopModeEnabled {
            throw DesktopAXError(
                status: 403,
                code: "desktop_mode_disabled",
                message: "Desktop Mode is disabled locally. Enable \"Allow Desktop Mode\" in Superspace Settings first."
            )
        }

        let explicitPid = DesktopIntegerParsing.parsePID(params["pid"])
        let windowId = DesktopIntegerParsing.parseWindowID(params["windowId"])
        let displayId = DesktopIntegerParsing.parseWindowID(params["displayId"])
        if params["pid"] != nil && explicitPid == nil {
            throw DesktopAXError(status: 400, code: "invalid_pid", message: "observe received out-of-range or invalid PID.")
        }
        if params["windowId"] != nil && windowId == nil {
            throw DesktopAXError(status: 400, code: "invalid_window_id", message: "observe received out-of-range or invalid windowId.")
        }
        if params["displayId"] != nil && displayId == nil {
            throw DesktopAXError(status: 400, code: "invalid_display_id", message: "observe received out-of-range or invalid displayId.")
        }

        let bundleId = params["bundleId"] as? String
        let appName = params["appName"] as? String
        let includeScreenshot = DesktopIntegerParsing.parseJSONBoolean(params["includeScreenshot"]) ?? true
        let includeElements = DesktopIntegerParsing.parseJSONBoolean(params["includeElements"]) ?? true

        let pid: Int32
        if (isDesktopDisplayObserve || isDisplayWideGuideObserve) && explicitPid == nil && windowId == nil {
            pid = 0
        } else {
            pid = try DesktopAXInspector.resolveTargetPID(explicitPid: explicitPid, windowId: windowId)
            _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)
        }
        try DesktopAXInspector.assertNotSecureInput()

        let cropRectPt: CGRect?
        if let rawCrop = params["cropRect"], !(rawCrop is NSNull) {
            guard let parsedCrop = Self.parseCropRect(rawCrop) else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_crop_rect",
                    message: "cropRect must specify finite x, y and positive w, h."
                )
            }
            cropRectPt = parsedCrop
        } else {
            cropRectPt = nil
        }

        // Resolve ONE authoritative window ID for PID-only grants BEFORE launching parallel capture + AX
        // so both branches are guaranteed to observe the exact same window!
        let effectiveWindowId: UInt32? = windowId ?? (pid > 0 ? DesktopAXInspector.resolveAuthoritativeWindowID(pid: pid) : nil)

        // Run screenshot capture (`DesktopObserver`) and unpublished AX collection (`DesktopAXInspector`)
        // in PARALLEL off Swift's cooperative pool, committing to cache ONLY after both succeed and pass checks.
        async let captureOutcome: (image: DesktopCapturedImageFile?, error: DesktopAXError?, fatal: DesktopAXError?, completedMs: Double) = {
            guard includeScreenshot else {
                return (nil, nil, nil, observeStartMs)
            }
            do {
                let img: DesktopCapturedImageFile
                if (isDesktopDisplayObserve || isDisplayWideGuideObserve) && pid == 0 {
                    img = try await observer.captureDesktopDisplayImage(cropRectPt: cropRectPt, displayId: displayId)
                } else {
                    img = try await observer.captureImage(
                        pid: pid,
                        windowId: effectiveWindowId,
                        bundleId: bundleId,
                        appName: appName,
                        cropRectPt: cropRectPt,
                        displayId: displayId
                    )
                }
                return (img, nil, nil, img.capturedAtMs)
            } catch let err as DesktopAXError {
                let doneMs = Date().timeIntervalSince1970 * 1000.0
                if err.code == "target_denied"
                    || err.code == "secure_input_active"
                    || err.code == "window_not_found"
                    || err.code == "window_identity_unverified"
                    || err.code == "invalid_crop_rect"
                    || err.code == "display_not_found" {
                    return (nil, nil, err, doneMs)
                }
                return (nil, err, nil, doneMs)
            } catch {
                return (
                    nil,
                    DesktopAXError(status: 502, code: "capture_failed", message: error.localizedDescription),
                    nil,
                    Date().timeIntervalSince1970 * 1000.0
                )
            }
        }()

        async let axOutcome: (unpublished: DesktopAXUnpublishedObservation?, error: DesktopAXError?, fatal: DesktopAXError?, completedMs: Double) = {
            guard includeElements && pid > 0 else {
                return (nil, nil, nil, observeStartMs)
            }
            do {
                let collected = try await inspector.observeUnpublishedAsync(
                    grantId: grantId,
                    pid: pid,
                    windowId: effectiveWindowId,
                    deviceId: deviceId,
                    bundleId: bundleId,
                    appName: appName,
                    scaleFactor: 2.0
                )
                return (collected, nil, nil, Date().timeIntervalSince1970 * 1000.0)
            } catch let err as DesktopAXError {
                let doneMs = Date().timeIntervalSince1970 * 1000.0
                if err.code == "target_denied"
                    || err.code == "secure_input_active"
                    || err.code == "window_not_found"
                    || err.code == "window_identity_unverified" {
                    return (nil, nil, err, doneMs)
                }
                return (nil, err, nil, doneMs)
            } catch {
                return (
                    nil,
                    DesktopAXError(status: 502, code: "ax_observe_failed", message: error.localizedDescription),
                    nil,
                    Date().timeIntervalSince1970 * 1000.0
                )
            }
        }()

        let (capRes, axRes) = await (captureOutcome, axOutcome)
        let capturedImage = capRes.image
        let screenshotError = capRes.error
        var axUnpublished = axRes.unpublished
        let axError = axRes.error
        let frameCapturedMs = capRes.completedMs
        let axSnapshotMs = axRes.completedMs

        if let fatalCap = capRes.fatal {
            DesktopObserver.unlinkTempImageIfPresent(capturedImage?.imagePath)
            throw fatalCap
        }
        if let fatalAX = axRes.fatal {
            DesktopObserver.unlinkTempImageIfPresent(capturedImage?.imagePath)
            throw fatalAX
        }

        if slot.isCancelled || Task.isCancelled || !isConnectionGenerationValid(connGen) {
            DesktopObserver.unlinkTempImageIfPresent(capturedImage?.imagePath)
            throw CancellationError()
        }

        // Revalidate emergency stop and Secure Event Input BEFORE publishing anything into caches!
        do {
            try executor.assertGrantAllowedForObserve(grantId)
            try DesktopAXInspector.assertNotSecureInput()
        } catch {
            DesktopObserver.unlinkTempImageIfPresent(capturedImage?.imagePath)
            throw error
        }

        // Reject inconsistent window pairs if capture and AX somehow resolved different windows.
        if let capWid = capturedImage?.windowId, let axWid = axUnpublished?.windowId, capWid != axWid {
            axUnpublished = nil
        }

        if axUnpublished == nil && capturedImage == nil {
            if let axError { throw axError }
            if let screenshotError { throw screenshotError }
        }

        let resolvedScaleFactor = capturedImage?.scaleFactor ?? axUnpublished?.scaleFactor ?? 2.0
        let axFrame: DesktopAXObservedFrame?
        if let unpublished = axUnpublished {
            axFrame = try inspector.publishObservation(
                unpublished,
                overrideScaleFactor: resolvedScaleFactor,
                overrideWindowId: capturedImage?.windowId
            )
        } else {
            axFrame = nil
        }

        let fence = axFrame?.fence ?? DesktopFrameFence(
            frameId: "frame-\(UUID().uuidString.lowercased().prefix(12))",
            displayTimeMs: frameCapturedMs,
            deviceId: deviceId,
            pid: pid,
            windowId: capturedImage?.windowId ?? effectiveWindowId,
            axRevision: 0,
            scaleFactor: max(1.0, resolvedScaleFactor)
        )

        let resolvedWindowFrame = capturedImage?.windowFramePt ?? axFrame?.windowFramePt

        // Cache the exact observed CGImage (including cropped zoom geometry) keyed by (grantId, frameId)
        // so subsequent `point` calls with matching `frameId` reuse it directly with accurate geometry!
        if let img = capturedImage,
           let rawCG = img.rawCGImage,
           let wf = resolvedWindowFrame {
            observer.cacheObservedFrame(
                grantId: grantId,
                frameId: fence.frameId,
                pid: pid,
                frame: DesktopRawCapturedFrame(
                    cgImage: rawCG,
                    targetFramePt: wf,
                    windowId: img.windowId ?? fence.windowId,
                    displayId: img.displayId,
                    scaleFactor: img.scaleFactor,
                    capturedAtMs: img.capturedAtMs
                )
            )
        }

        var payload: [String: Any] = [
            "fence": DesktopActionExecutor.encodeFence(fence),
            "elements": (axFrame?.elements ?? []).map(DesktopActionExecutor.encodeElement),
            "observeStartMs": observeStartMs,
            "frameCapturedMs": frameCapturedMs,
            "axSnapshotMs": axSnapshotMs
        ]

        if let wf = resolvedWindowFrame, !wf.isNull, wf.width > 0, wf.height > 0 {
            payload["windowFrame"] = [
                "x": Double(wf.origin.x),
                "y": Double(wf.origin.y),
                "width": Double(wf.size.width),
                "height": Double(wf.size.height)
            ]
        }

        if let confirmedDisplayId = capturedImage?.displayId, confirmedDisplayId >= 1 {
            payload["displayId"] = Int(confirmedDisplayId)
        }

        if let deictic = executor.inkOverlay.deicticContextMatching(
            posture: posture,
            pid: pid,
            windowId: windowId,
            bundleId: bundleId
        ) {
            payload["deicticContext"] = deictic
        }

        if let img = capturedImage {
            payload["imagePath"] = img.imagePath
            payload["imageMimeType"] = img.mimeType
            payload["imageWidth"] = img.width
            payload["imageHeight"] = img.height
            payload["capturedWidth"] = img.width
            payload["capturedHeight"] = img.height
        }

        var omittedReasons: [String] = []
        if let screenshotError { omittedReasons.append(screenshotError.code) }
        if let axError {
            omittedReasons.append(axError.code)
        } else if includeElements && axFrame == nil {
            omittedReasons.append("ax_unavailable")
        }
        if !omittedReasons.isEmpty {
            payload["omittedReason"] = omittedReasons.joined(separator: ",")
        }

        return payload
    }

    /// Phase 4 `point` RPC handler: resolves a target coordinate from a masked frame via optional
    /// loopback MLX pointer / on-device Apple Vision OCR (`DesktopVisionPointer`) with `16pt` AX
    /// verification (`DesktopPointerGrounding`), honoring denylist, Secure Input, and grant scope.
    private func handlePoint(
        params: [String: Any],
        connGen: UInt64,
        slot: PendingRPCSlot
    ) async throws -> [String: Any] {
        guard let rawGrantId = params["grantId"] as? String else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "point requires a valid grantId.")
        }
        let grantId = rawGrantId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !grantId.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "point requires a non-empty grantId.")
        }

        guard let rawInstruction = params["instruction"] as? String else {
            throw DesktopAXError(status: 400, code: "invalid_instruction", message: "point requires a non-empty instruction string.")
        }
        let instruction = rawInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, instruction.count <= 512 else {
            throw DesktopAXError(status: 400, code: "invalid_instruction", message: "point instruction must be 1..512 characters.")
        }

        try executor.assertGrantAllowedForObserve(grantId)

        let posture = ((params["posture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? "app"
        let isDesktopPosture = (posture == "desktop")
        let isDisplayWideGuide = (posture == "guide")
        if isDesktopPosture && !executor.isAllowDesktopModeEnabled {
            throw DesktopAXError(
                status: 403,
                code: "desktop_mode_disabled",
                message: "Desktop Mode is disabled locally. Enable \"Allow Desktop Mode\" in Superspace Settings first."
            )
        }

        let explicitPid = DesktopIntegerParsing.parsePID(params["pid"])
        let windowId = DesktopIntegerParsing.parseWindowID(params["windowId"])
        if params["pid"] != nil && explicitPid == nil {
            throw DesktopAXError(status: 400, code: "invalid_pid", message: "point received out-of-range or invalid PID.")
        }
        if params["windowId"] != nil && windowId == nil {
            throw DesktopAXError(status: 400, code: "invalid_window_id", message: "point received out-of-range or invalid windowId.")
        }

        let bundleId = params["bundleId"] as? String
        let appName = params["appName"] as? String
        let requestedFrameId = (params["frameId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayId = DesktopIntegerParsing.parseWindowID(params["displayId"])
        if params["displayId"] != nil && displayId == nil {
            throw DesktopAXError(status: 400, code: "invalid_display_id", message: "point received out-of-range or invalid displayId.")
        }

        let pid: Int32
        if (isDesktopPosture || isDisplayWideGuide) && explicitPid == nil && windowId == nil {
            pid = 0
        } else {
            pid = try DesktopAXInspector.resolveTargetPID(explicitPid: explicitPid, windowId: windowId)
            _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)
        }
        try DesktopAXInspector.assertNotSecureInput()

        // Fast path: when `frameId` matches the exact cached observed frame in `DesktopObserver`,
        // reuse that exact observed frame instead of re-capturing a brand-new screenshot!
        // On a cache miss, NEVER reuse the stale caller `frameId` for fresh pixels: generate a fresh frameId
        // and fresh AX observation so pixels, AX elements, and frameId stay strictly consistent.
        var rawCapture: DesktopRawCapturedFrame? = observer.cachedObservedFrame(
            grantId: grantId,
            frameId: requestedFrameId,
            pid: pid,
            windowId: windowId
        )
        let usedCachedObservedFrame = (rawCapture != nil && requestedFrameId?.isEmpty == false)
        var captureError: DesktopAXError? = nil
        if rawCapture == nil {
            do {
                rawCapture = try await observer.captureMaskedCGImage(
                    pid: pid > 0 ? pid : nil,
                    windowId: windowId,
                    bundleId: bundleId,
                    appName: appName,
                    posture: posture,
                    maxWidthPx: DesktopObserver.maxOverviewWidthPx,
                    displayId: displayId
                )
            } catch let err as DesktopAXError {
                if err.code == "target_denied"
                    || err.code == "secure_input_active"
                    || err.code == "window_not_found"
                    || err.code == "window_identity_unverified"
                    || err.code == "display_not_found" {
                    throw err
                }
                captureError = err
            }
        }

        var elements: [DesktopElementInfo] = []
        var resolvedFrameId = usedCachedObservedFrame
            ? requestedFrameId!
            : "frame-\(UUID().uuidString.lowercased().prefix(12))"

        if pid > 0 {
            if usedCachedObservedFrame,
               let cached = inspector.cachedElements(
                grantId: grantId,
                frameId: requestedFrameId,
                pid: pid,
                windowId: windowId ?? rawCapture?.windowId
               ) {
                elements = cached
            } else {
                do {
                    let observed = try await inspector.observeAsync(
                        grantId: grantId,
                        pid: pid,
                        windowId: windowId ?? rawCapture?.windowId,
                        deviceId: deviceId,
                        bundleId: bundleId,
                        appName: appName,
                        scaleFactor: rawCapture?.scaleFactor ?? 2.0
                    )
                    elements = observed.elements
                    resolvedFrameId = observed.fence.frameId
                } catch let err as DesktopAXError {
                    if err.code == "target_denied"
                        || err.code == "secure_input_active"
                        || err.code == "window_not_found"
                        || err.code == "window_identity_unverified" {
                        throw err
                    }
                }
            }
        }

        if slot.isCancelled || Task.isCancelled || !isConnectionGenerationValid(connGen) {
            throw CancellationError()
        }

        if rawCapture == nil && elements.isEmpty, let captureError {
            throw captureError
        }

        let mlxCfg: (enabled: Bool, url: String) = lock.withLock {
            (mlxPointerEnabled, mlxPointerURL)
        }
        guard let pointer = await visionPointer.locateTarget(
            instruction: instruction,
            frameId: resolvedFrameId,
            cgImage: rawCapture?.cgImage,
            targetFramePt: rawCapture?.targetFramePt,
            elements: elements,
            mlxPointerEnabled: mlxCfg.enabled,
            mlxPointerURLString: mlxCfg.url
        ) else {
            throw DesktopAXError(
                status: 404,
                code: "point_not_found",
                message: "Could not locate a target matching \"\(instruction.prefix(80))\"."
            )
        }

        if slot.isCancelled || Task.isCancelled || !isConnectionGenerationValid(connGen) {
            throw CancellationError()
        }

        // Revalidate emergency stop & Secure Event Input immediately before returning coordinates.
        try executor.assertGrantAllowedForObserve(grantId)
        try DesktopAXInspector.assertNotSecureInput()

        var payload: [String: Any] = [
            "ok": true,
            "frameId": pointer.frameId,
            "x": pointer.x,
            "y": pointer.y,
            "confidence": pointer.confidence,
            "verifiedWithinPt": pointer.verifiedWithinPt,
            "source": pointer.source
        ]
        if let matchedText = pointer.matchedText {
            payload["matchedText"] = matchedText
        }
        return payload
    }

    /// Phase 4 `peek` RPC handler: captures a masked, mobile-bounded JPEG (`<= 256 KB` default) and
    /// writes an atomic `0600` ephemeral file for host handoff (or remote Tailscale relay).
    private func handlePeek(
        params: [String: Any],
        connGen: UInt64,
        slot: PendingRPCSlot
    ) async throws -> [String: Any] {
        guard let rawGrantId = params["grantId"] as? String else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "peek requires a valid grantId.")
        }
        let grantId = rawGrantId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !grantId.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "peek requires a non-empty grantId.")
        }

        try executor.assertGrantAllowedForObserve(grantId)

        let posture = ((params["posture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? "app"
        let isDesktopPosture = (posture == "desktop")
        let isDisplayWideGuide = (posture == "guide")
        if isDesktopPosture && !executor.isAllowDesktopModeEnabled {
            throw DesktopAXError(
                status: 403,
                code: "desktop_mode_disabled",
                message: "Desktop Mode is disabled locally. Enable \"Allow Desktop Mode\" in Superspace Settings first."
            )
        }

        let explicitPid = DesktopIntegerParsing.parsePID(params["pid"])
        let windowId = DesktopIntegerParsing.parseWindowID(params["windowId"])
        let displayId = DesktopIntegerParsing.parseWindowID(params["displayId"])
        if params["pid"] != nil && explicitPid == nil {
            throw DesktopAXError(status: 400, code: "invalid_pid", message: "peek received out-of-range or invalid PID.")
        }
        if params["windowId"] != nil && windowId == nil {
            throw DesktopAXError(status: 400, code: "invalid_window_id", message: "peek received out-of-range or invalid windowId.")
        }
        if params["displayId"] != nil && displayId == nil {
            throw DesktopAXError(status: 400, code: "invalid_display_id", message: "peek received out-of-range or invalid displayId.")
        }

        let requestedMaxBytes: Int?
        if let rawMax = params["maxBytes"], !(rawMax is NSNull) {
            guard let parsedMax = DesktopIntegerParsing.parseElementRef(rawMax) else {
                throw DesktopAXError(status: 400, code: "invalid_max_bytes", message: "peek maxBytes must be a positive integer.")
            }
            requestedMaxBytes = parsedMax
        } else {
            requestedMaxBytes = nil
        }

        let bundleId = params["bundleId"] as? String
        let appName = params["appName"] as? String

        let pid: Int32?
        if (isDesktopPosture || isDisplayWideGuide) && explicitPid == nil && windowId == nil {
            pid = nil
        } else {
            let resolved = try DesktopAXInspector.resolveTargetPID(explicitPid: explicitPid, windowId: windowId)
            _ = try DesktopAXInspector.validateTargetAllowed(pid: resolved, bundleId: bundleId, appName: appName)
            pid = resolved
        }
        try DesktopAXInspector.assertNotSecureInput()

        let clampedMaxBytes = DesktopPeekSizing.clampMaxBytes(requestedMaxBytes)
        let peekFile = try await observer.capturePeekJPEG(
            pid: pid,
            windowId: windowId,
            bundleId: bundleId,
            appName: appName,
            posture: posture,
            maxBytes: clampedMaxBytes,
            displayId: displayId
        )

        if slot.isCancelled || Task.isCancelled || !isConnectionGenerationValid(connGen) {
            DesktopObserver.unlinkTempImageIfPresent(peekFile.imagePath)
            throw CancellationError()
        }

        do {
            try executor.assertGrantAllowedForObserve(grantId)
            try DesktopAXInspector.assertNotSecureInput()
        } catch {
            DesktopObserver.unlinkTempImageIfPresent(peekFile.imagePath)
            throw error
        }

        return [
            "ok": true,
            "frameId": peekFile.frameId,
            "mimeType": peekFile.mimeType,
            "imagePath": peekFile.imagePath,
            "bytes": peekFile.bytes,
            "width": peekFile.width,
            "height": peekFile.height
        ]
    }

    private func sendRPCSuccess(fd: Int32, connGen: UInt64, envelope: ReplyEnvelope, result: Any) {
        guard isConnectionGenerationValid(connGen) else {
            if let dict = result as? [String: Any] {
                DesktopObserver.unlinkTempImageIfPresent(dict["imagePath"] as? String)
            }
            return
        }
        let msg: [String: Any]
        switch envelope {
        case .canonical(let reqId):
            msg = ["op": "res", "reqId": reqId, "ok": true, "result": result]
        case .legacy(let id):
            msg = ["id": id, "ok": true, "result": result]
        }
        let sent = sendJSONLine(fd: fd, payload: msg)
        if !sent, let dict = result as? [String: Any] {
            DesktopObserver.unlinkTempImageIfPresent(dict["imagePath"] as? String)
        }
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

    // MARK: - POSIX Socket & Strict Local Endpoint Resolution

    private struct LocalEndpoint {
        let socketPath: String
        let token: String
    }

    private func resolveLocalBridgeEndpoint() -> LocalEndpoint? {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)

        let candidates = DesktopBridgeHostBinding.candidateStateDirs(
            hostURL: hostURLProvider(),
            explicitStateDir: explicitStateDir,
            appSupportDir: appSupport.path
        )
        guard !candidates.isEmpty else { return nil }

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

    private func sleepInterruptibly(seconds: Double, expectedHostGen: UInt64) {
        var remaining = seconds
        while remaining > 0 && isRunning() && currentHostGeneration() == expectedHostGen {
            let slice = min(0.2, remaining)
            Thread.sleep(forTimeInterval: slice)
            remaining -= slice
        }
    }

    private static func parseCropRect(_ raw: Any?) -> CGRect? {
        guard let dict = raw as? [String: Any] else { return nil }
        guard let x = DesktopIntegerParsing.parseFiniteDouble(dict["x"]),
              let y = DesktopIntegerParsing.parseFiniteDouble(dict["y"]),
              let w = DesktopIntegerParsing.parseFiniteDouble(dict["w"] ?? dict["width"]),
              let h = DesktopIntegerParsing.parseFiniteDouble(dict["h"] ?? dict["height"]),
              w > 0, h > 0 else {
            return nil
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
