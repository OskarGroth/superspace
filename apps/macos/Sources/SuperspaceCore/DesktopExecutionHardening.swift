import Foundation
import CoreGraphics

// MARK: - Embodied Desktop Execution Hardening Core (Pure Swift — Zero AppKit / SwiftUI / Vision)

// MARK: 1. Remote Bridge Token Binding & Authenticated Wire Client

/// Structured RPC error carried over the remote Tailscale desktop execution channel.
public struct DesktopRemoteWireError: Error, Equatable, Sendable {
    public let status: Int
    public let code: String
    public let message: String

    public init(status: Int, code: String, message: String) {
        self.status = status
        self.code = code
        self.message = message
    }
}

/// Strictly binds a host-issued `remoteToken` to the exact `(connGen, origin, secret)` session
/// that registered it so stale or cross-host tasks can never reuse or leak a token.
public struct DesktopRemoteTokenBinding: Equatable, Sendable {
    public let token: String
    public let connGen: UInt64
    public let origin: String
    public let secret: String

    public init?(token: String, connGen: UInt64, origin: String, secret: String) {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty, !origin.isEmpty, !secret.isEmpty else { return nil }
        self.token = cleanToken
        self.connGen = connGen
        self.origin = origin
        self.secret = secret
    }

    public func matches(connGen: UInt64, origin: String, secret: String) -> Bool {
        self.connGen == connGen && self.origin == origin && self.secret == secret
    }
}

/// Rejects ALL HTTP redirects on remote Tailscale supervision calls so `x-superspace-key`
/// and `remoteToken` are never leaked to another origin.
private final class RemoteBridgeCoreNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Pure-Foundation authenticated HTTPS/Tailscale long-poll wire client implementing
/// `POST /api/desktop/remote/register`, `POST /api/desktop/remote/poll`, and
/// `POST /api/desktop/remote/respond` matching `server/main.ts` + `server/desktopBridge.ts`.
///
/// Security & correctness invariants:
/// - Strictly fail-closed via `DesktopRemoteOriginValidator.isRemoteTailscaleHost(hostURL)` before
///   every request (never connects to public internet origins; redirects and cookies disabled).
/// - Parses `remoteToken` from `/register`, validates non-empty, and binds it strictly to
///   `(connGen, destinationOrigin, pairingSecret)`.
/// - Includes `"remoteToken"` in EVERY `/poll` and `/respond` JSON payload.
/// - Clears `remoteToken` on disconnect, host change, `stop()`, or `401`, forcing a clean re-register.
public final class DesktopRemoteBridgeWireClient: @unchecked Sendable {
    public typealias RPCDispatchHandler = @Sendable (
        _ reqId: String,
        _ method: String,
        _ params: [String: Any],
        _ connGen: UInt64,
        _ respond: @escaping @Sendable (_ ok: Bool, _ result: Any?, _ error: DesktopRemoteWireError?) -> Void
    ) -> Void

    public typealias RespondPayloadPreparer = @Sendable (
        _ ok: Bool,
        _ result: Any?,
        _ error: DesktopRemoteWireError?
    ) -> (ok: Bool, result: Any?, error: DesktopRemoteWireError?, cleanup: @Sendable () -> Void)

    private final class PendingRespondSlot: @unchecked Sendable {
        let runGen: UInt64
        private let lock = NSLock()
        private var cancelled: Bool = false
        private var task: Task<Void, Never>?

        init(runGen: UInt64) {
            self.runGen = runGen
        }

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

    private let deviceId: String
    private let hostURLProvider: @Sendable () -> URL
    private let secretProvider: @Sendable () -> String?
    private let capabilitiesProvider: @Sendable () -> [String: Bool]
    private let onReleaseAllEvent: @Sendable (_ reason: String?) -> Void
    private let onRPCRequest: RPCDispatchHandler
    private let onSessionConnected: @Sendable () -> UInt64
    private let onSessionDisconnected: @Sendable (_ connGen: UInt64) -> Void
    private let isConnectionValid: @Sendable (_ connGen: UInt64) -> Bool
    private let payloadPreparer: RespondPayloadPreparer?
    private let initialBackoffSec: Double
    private let maxBackoffSec: Double
    private let pollTimeoutSec: TimeInterval
    private let controlTimeoutSec: TimeInterval

    private let lock = NSLock()
    private var running: Bool = false
    private var loopGeneration: UInt64 = 0
    private var loopTask: Task<Void, Never>?
    private var activePollTask: Task<Void, Never>?
    private var activeRespondSlots: [UUID: PendingRespondSlot] = [:]
    private var tokenBinding: DesktopRemoteTokenBinding?
    private let session: URLSession
    private let redirectDelegate: RemoteBridgeCoreNoRedirectDelegate

    public init(
        deviceId: String,
        hostURLProvider: @escaping @Sendable () -> URL,
        secretProvider: @escaping @Sendable () -> String?,
        capabilitiesProvider: @escaping @Sendable () -> [String: Bool],
        onReleaseAllEvent: @escaping @Sendable (_ reason: String?) -> Void,
        onRPCRequest: @escaping RPCDispatchHandler,
        onSessionConnected: @escaping @Sendable () -> UInt64,
        onSessionDisconnected: @escaping @Sendable (_ connGen: UInt64) -> Void,
        isConnectionValid: @escaping @Sendable (_ connGen: UInt64) -> Bool,
        payloadPreparer: RespondPayloadPreparer? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil,
        initialBackoffSec: Double = 1.0,
        maxBackoffSec: Double = 15.0,
        pollTimeoutSec: TimeInterval = 35.0,
        controlTimeoutSec: TimeInterval = 15.0
    ) {
        self.deviceId = deviceId
        self.hostURLProvider = hostURLProvider
        self.secretProvider = secretProvider
        self.capabilitiesProvider = capabilitiesProvider
        self.onReleaseAllEvent = onReleaseAllEvent
        self.onRPCRequest = onRPCRequest
        self.onSessionConnected = onSessionConnected
        self.onSessionDisconnected = onSessionDisconnected
        self.isConnectionValid = isConnectionValid
        self.payloadPreparer = payloadPreparer
        self.initialBackoffSec = max(0.01, initialBackoffSec)
        self.maxBackoffSec = max(self.initialBackoffSec, maxBackoffSec)
        self.pollTimeoutSec = max(0.5, pollTimeoutSec)
        self.controlTimeoutSec = max(0.5, controlTimeoutSec)

        let del = RemoteBridgeCoreNoRedirectDelegate()
        let cfg = sessionConfiguration ?? URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = self.pollTimeoutSec
        cfg.timeoutIntervalForResource = 0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieAcceptPolicy = .never
        self.redirectDelegate = del
        self.session = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
    }

    deinit {
        stop()
        session.invalidateAndCancel()
    }

    /// Snapshot of the currently bound remote token (for diagnostics & unit tests).
    public var activeTokenBinding: DesktopRemoteTokenBinding? {
        lock.withLock { tokenBinding }
    }

    public func start() {
        let runGen: UInt64? = lock.withLock {
            if running { return nil }
            running = true
            loopGeneration &+= 1
            return loopGeneration
        }
        guard let runGen else { return }

        let task = Task<Void, Never> { [weak self] in
            await self?.runRemoteLoop(runGen: runGen)
        }
        lock.withLock {
            if running && loopGeneration == runGen {
                loopTask = task
            } else {
                task.cancel()
            }
        }
    }

    public func stop() {
        let (taskToCancel, pollToCancel, slotsToCancel): (Task<Void, Never>?, Task<Void, Never>?, [PendingRespondSlot]) = lock.withLock {
            running = false
            loopGeneration &+= 1
            tokenBinding = nil
            let t = loopTask
            loopTask = nil
            let p = activePollTask
            activePollTask = nil
            let slots = Array(activeRespondSlots.values)
            activeRespondSlots.removeAll()
            return (t, p, slots)
        }
        pollToCancel?.cancel()
        taskToCancel?.cancel()
        for slot in slotsToCancel {
            slot.cancel()
        }
    }

    public func restartForHostChange() {
        let wasRunning: Bool = lock.withLock { running }
        stop()
        if wasRunning {
            start()
        }
    }

    /// Parses a non-empty `remoteToken` from a `POST /api/desktop/remote/register` JSON response body.
    public static func parseRemoteToken(from data: Data) -> String? {
        guard !data.isEmpty,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawToken = json["remoteToken"] as? String else {
            return nil
        }
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Private Token & Loop Management

    private func isRunning(runGen: UInt64) -> Bool {
        lock.withLock { running && loopGeneration == runGen }
    }

    private func storeTokenBinding(_ binding: DesktopRemoteTokenBinding, runGen: UInt64) -> Bool {
        lock.withLock {
            guard running && loopGeneration == runGen else { return false }
            tokenBinding = binding
            return true
        }
    }

    private func currentValidRemoteToken(connGen: UInt64, origin: String, secret: String, runGen: UInt64) -> String? {
        lock.withLock {
            guard running,
                  loopGeneration == runGen,
                  let binding = tokenBinding,
                  binding.matches(connGen: connGen, origin: origin, secret: secret) else {
                return nil
            }
            return binding.token
        }
    }

    private func clearTokenBinding(
        forRunGen runGen: UInt64,
        ifMatchingConnGen connGen: UInt64? = nil,
        cancelActivePoll: Bool = false
    ) {
        let pollToCancel: Task<Void, Never>? = lock.withLock {
            guard loopGeneration == runGen else { return nil }
            let matchedConn: Bool
            if let expected = connGen {
                matchedConn = (tokenBinding?.connGen == expected)
                if matchedConn {
                    tokenBinding = nil
                }
            } else {
                matchedConn = true
                tokenBinding = nil
            }
            if cancelActivePoll && matchedConn {
                let p = activePollTask
                activePollTask = nil
                return p
            }
            return nil
        }
        pollToCancel?.cancel()
    }

    private func cancelRespondTasks(forRunGen runGen: UInt64) {
        let slotsToCancel: [PendingRespondSlot] = lock.withLock {
            var matching: [PendingRespondSlot] = []
            for (id, slot) in activeRespondSlots where slot.runGen == runGen {
                matching.append(slot)
                activeRespondSlots.removeValue(forKey: id)
            }
            return matching
        }
        for slot in slotsToCancel {
            slot.cancel()
        }
    }

    private func removeRespondSlot(_ id: UUID) {
        lock.withLock {
            _ = activeRespondSlots.removeValue(forKey: id)
        }
    }

    private func runRemoteLoop(runGen: UInt64) async {
        var backoffSec = initialBackoffSec

        while isRunning(runGen: runGen) && !Task.isCancelled {
            let hostURL = hostURLProvider()

            // FAIL-CLOSED: strictly allow ONLY validated remote Tailscale origins (`https://*.ts.net` or `100.64.0.0/10`).
            guard DesktopRemoteOriginValidator.isRemoteTailscaleHost(hostURL),
                  let validatedBase = DesktopRemoteOriginValidator.validate(hostURL),
                  let origin = DesktopRemoteOriginValidator.normalizedOrigin(validatedBase) else {
                clearTokenBinding(forRunGen: runGen)
                try? await Task.sleep(nanoseconds: UInt64(min(1.0, maxBackoffSec) * 1_000_000_000))
                continue
            }

            // Never attempt unauthenticated remote registration before pairing completes.
            guard let secret = secretProvider(), !secret.isEmpty else {
                clearTokenBinding(forRunGen: runGen)
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(maxBackoffSec, backoffSec * 1.5)
                continue
            }

            guard let remoteToken = await sendRegister(baseURL: validatedBase, origin: origin, secret: secret),
                  isRunning(runGen: runGen),
                  !Task.isCancelled,
                  DesktopRemoteOriginValidator.normalizedOrigin(hostURLProvider()) == origin,
                  secretProvider() == secret else {
                clearTokenBinding(forRunGen: runGen)
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(maxBackoffSec, backoffSec * 1.75)
                continue
            }

            backoffSec = initialBackoffSec
            let connGen = onSessionConnected()

            guard let binding = DesktopRemoteTokenBinding(
                token: remoteToken,
                connGen: connGen,
                origin: origin,
                secret: secret
            ), storeTokenBinding(binding, runGen: runGen) else {
                onSessionDisconnected(connGen)
                continue
            }

            let pollTask = Task<Void, Never> { [weak self] in
                await self?.pollLoop(baseURL: validatedBase, origin: origin, secret: secret, connGen: connGen, runGen: runGen)
            }
            let attached: Bool = lock.withLock {
                guard running && loopGeneration == runGen else { return false }
                activePollTask = pollTask
                return true
            }
            if !attached {
                pollTask.cancel()
            }
            await pollTask.value
            lock.withLock {
                if loopGeneration == runGen && activePollTask == pollTask {
                    activePollTask = nil
                }
            }

            clearTokenBinding(forRunGen: runGen, ifMatchingConnGen: connGen)
            cancelRespondTasks(forRunGen: runGen)
            onSessionDisconnected(connGen)

            if isRunning(runGen: runGen) && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(maxBackoffSec, backoffSec * 1.75)
            }
        }
    }

    private func pollLoop(baseURL: URL, origin: String, secret: String, connGen: UInt64, runGen: UInt64) async {
        while isRunning(runGen: runGen) && !Task.isCancelled && isConnectionValid(connGen) {
            // Re-verify host, pairing secret, and bound remoteToken have not changed mid-session.
            let liveHost = hostURLProvider()
            guard DesktopRemoteOriginValidator.normalizedOrigin(liveHost) == origin,
                  secretProvider() == secret,
                  let remoteToken = currentValidRemoteToken(connGen: connGen, origin: origin, secret: secret, runGen: runGen),
                  let pollURL = URL(string: "/api/desktop/remote/poll", relativeTo: baseURL) else {
                clearTokenBinding(forRunGen: runGen, ifMatchingConnGen: connGen)
                return
            }

            let body: [String: Any] = [
                "deviceId": deviceId,
                "remoteToken": remoteToken,
                "capabilities": capabilitiesProvider()
            ]
            var req = makeAuthenticatedPost(url: pollURL, origin: origin, secret: secret, body: body)
            req.timeoutInterval = pollTimeoutSec

            do {
                let (data, response) = try await session.data(for: req)
                guard !Task.isCancelled, isRunning(runGen: runGen), isConnectionValid(connGen) else { return }
                guard let http = response as? HTTPURLResponse else { return }

                if http.statusCode == 204 {
                    continue
                }
                if http.statusCode == 401 {
                    clearTokenBinding(forRunGen: runGen, ifMatchingConnGen: connGen)
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    return
                }
                guard !data.isEmpty,
                      let parsed = try? JSONSerialization.jsonObject(with: data) else {
                    continue
                }

                if let dict = parsed as? [String: Any] {
                    if let messages = dict["messages"] as? [[String: Any]] {
                        for msg in messages {
                            handleRemoteMessage(msg, baseURL: baseURL, origin: origin, secret: secret, connGen: connGen, runGen: runGen)
                        }
                    } else {
                        handleRemoteMessage(dict, baseURL: baseURL, origin: origin, secret: secret, connGen: connGen, runGen: runGen)
                    }
                } else if let list = parsed as? [[String: Any]] {
                    for msg in list {
                        handleRemoteMessage(msg, baseURL: baseURL, origin: origin, secret: secret, connGen: connGen, runGen: runGen)
                    }
                }
            } catch is CancellationError {
                return
            } catch let urlErr as URLError where urlErr.code == .timedOut {
                // Normal long-poll idle timeout — immediately re-poll.
                continue
            } catch {
                return
            }
        }
    }

    private func handleRemoteMessage(
        _ obj: [String: Any],
        baseURL: URL,
        origin: String,
        secret: String,
        connGen: UInt64,
        runGen: UInt64
    ) {
        let op = obj["op"] as? String ?? ""
        if op == "event",
           let eventName = obj["event"] as? String,
           eventName == "release_all" {
            let reason = obj["reason"] as? String
            onReleaseAllEvent(reason)
            return
        }

        if op == "req",
           let reqId = obj["reqId"] as? String,
           !reqId.isEmpty,
           let method = obj["method"] as? String,
           !method.isEmpty {
            let params = (obj["params"] as? [String: Any]) ?? [:]
            let preparer = self.payloadPreparer
            onRPCRequest(reqId, method, params, connGen) { [weak self] ok, result, error in
                guard let self else {
                    if let preparer {
                        let prep = preparer(false, result, error)
                        prep.cleanup()
                    }
                    return
                }
                let respondTaskId = UUID()
                let slot = PendingRespondSlot(runGen: runGen)
                let registered: Bool = self.lock.withLock {
                    guard self.running, self.loopGeneration == runGen, self.isConnectionValid(connGen) else { return false }
                    self.activeRespondSlots[respondTaskId] = slot
                    return true
                }
                guard registered else {
                    if let preparer {
                        let prep = preparer(false, result, error)
                        prep.cleanup()
                    }
                    return
                }
                let respondTask = Task<Void, Never> { [weak self] in
                    defer {
                        self?.removeRespondSlot(respondTaskId)
                    }
                    await self?.sendRespond(
                        baseURL: baseURL,
                        origin: origin,
                        secret: secret,
                        connGen: connGen,
                        runGen: runGen,
                        slot: slot,
                        reqId: reqId,
                        ok: ok,
                        result: result,
                        error: error
                    )
                }
                slot.attach(task: respondTask)
            }
        }
    }

    private func sendRegister(baseURL: URL, origin: String, secret: String) async -> String? {
        guard DesktopRemoteOriginValidator.isRemoteTailscaleHost(baseURL),
              let url = URL(string: "/api/desktop/remote/register", relativeTo: baseURL) else {
            return nil
        }
        let body: [String: Any] = [
            "deviceId": deviceId,
            "capabilities": capabilitiesProvider()
        ]
        var req = makeAuthenticatedPost(url: url, origin: origin, secret: secret, body: body)
        req.timeoutInterval = controlTimeoutSec
        do {
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { return nil }
            return Self.parseRemoteToken(from: data)
        } catch {
            return nil
        }
    }

    private func sendRespond(
        baseURL: URL,
        origin: String,
        secret: String,
        connGen: UInt64,
        runGen: UInt64,
        slot: PendingRespondSlot,
        reqId: String,
        ok: Bool,
        result: Any?,
        error: DesktopRemoteWireError?
    ) async {
        var effectiveOK = ok
        var effectiveError = error
        var wireResult: Any? = result
        var cleanup: (@Sendable () -> Void)? = nil

        if let preparer = payloadPreparer {
            let prep = preparer(ok, result, error)
            effectiveOK = prep.ok
            wireResult = prep.result
            effectiveError = prep.error
            cleanup = prep.cleanup
        }
        defer {
            cleanup?()
        }

        // Strict (runGen, connGen, destinationOrigin, pairingSecret, remoteToken) binding: never deliver stale/cross-host responses!
        guard !slot.isCancelled,
              !Task.isCancelled,
              isRunning(runGen: runGen),
              isConnectionValid(connGen),
              DesktopRemoteOriginValidator.isRemoteTailscaleHost(baseURL),
              DesktopRemoteOriginValidator.normalizedOrigin(hostURLProvider()) == origin,
              !secret.isEmpty,
              secretProvider() == secret,
              let remoteToken = currentValidRemoteToken(connGen: connGen, origin: origin, secret: secret, runGen: runGen),
              let url = URL(string: "/api/desktop/remote/respond", relativeTo: baseURL) else {
            return
        }

        var body: [String: Any] = [
            "deviceId": deviceId,
            "remoteToken": remoteToken,
            "reqId": reqId,
            "ok": effectiveOK
        ]
        if effectiveOK, let wireResult {
            body["result"] = wireResult
        } else if let effectiveError {
            body["error"] = effectiveError.message
            body["status"] = effectiveError.status
            body["code"] = effectiveError.code
        } else if !effectiveOK {
            body["error"] = "Remote desktop RPC failed."
            body["status"] = 502
            body["code"] = "desktop_rpc_failed"
        }

        var req = makeAuthenticatedPost(url: url, origin: origin, secret: secret, body: body)
        req.timeoutInterval = controlTimeoutSec
        if let (_, response) = try? await session.data(for: req),
           let http = response as? HTTPURLResponse,
           http.statusCode == 401 {
            clearTokenBinding(forRunGen: runGen, ifMatchingConnGen: connGen, cancelActivePoll: true)
        }
    }

    private func makeAuthenticatedPost(
        url: URL,
        origin: String,
        secret: String,
        body: [String: Any]
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue(deviceId, forHTTPHeaderField: "X-Superspace-Device-Id")
        req.setValue(secret, forHTTPHeaderField: "x-superspace-key")
        if JSONSerialization.isValidJSONObject(body) {
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return req
    }
}

// MARK: 2. Canonical Global Quartz Geometry & Multi-Display Resolution

/// Pure-value display descriptor in global macOS Quartz coordinates (top-left origin, negative on left/above secondary displays).
public struct DesktopDisplayBoundsInfo: Equatable, Sendable {
    public let displayId: UInt32
    public let framePt: CGRect

    public init(displayId: UInt32, framePt: CGRect) {
        self.displayId = displayId
        self.framePt = framePt
    }
}

/// Deterministic multi-display target resolver (replaces hardcoded `displays.first` / `CGMainDisplayID()`).
public enum DesktopDisplayResolver {
    /// Selects the target display in strict priority order:
    /// 1. Explicit `requestedDisplayId` (returns `nil` fail-closed if specified but not found!).
    /// 2. Display containing `preferredRectPt`'s midpoint, or maximizing intersection area with `preferredRectPt`.
    /// 3. Display containing `cursorGlobalPt`.
    /// 4. Display matching `mainDisplayId`.
    /// 5. First display in `displays` as final fallback.
    public static func selectDisplay(
        displays: [DesktopDisplayBoundsInfo],
        requestedDisplayId: UInt32? = nil,
        preferredRectPt: CGRect? = nil,
        cursorGlobalPt: CGPoint? = nil,
        mainDisplayId: UInt32? = nil
    ) -> DesktopDisplayBoundsInfo? {
        guard !displays.isEmpty else { return nil }

        if let requested = requestedDisplayId {
            return displays.first(where: { $0.displayId == requested })
        }

        if let rect = preferredRectPt, !rect.isNull, rect.width > 0, rect.height > 0 {
            let mid = CGPoint(x: rect.midX, y: rect.midY)
            if let containing = displays.first(where: { $0.framePt.contains(mid) }) {
                return containing
            }
            var best: DesktopDisplayBoundsInfo? = nil
            var bestArea: CGFloat = 0
            for d in displays {
                let inter = d.framePt.intersection(rect)
                if !inter.isNull {
                    let area = inter.width * inter.height
                    if area > bestArea {
                        bestArea = area
                        best = d
                    }
                }
            }
            if let best { return best }
        }

        if let cursor = cursorGlobalPt, cursor.x.isFinite, cursor.y.isFinite {
            if let containing = displays.first(where: { $0.framePt.contains(cursor) }) {
                return containing
            }
        }

        if let mainId = mainDisplayId, let main = displays.first(where: { $0.displayId == mainId }) {
            return main
        }

        return displays.first
    }
}

public extension DesktopScrollGeometry {
    /// Default small border/titlebar tolerance (in points) when checking global Quartz points
    /// against a granted window's bounding rectangle.
    static let defaultWindowEdgeTolerancePt: CGFloat = 4.0

    /// Validates canonical global Quartz coordinates `(x, y)` against `windowFrame` (including negative
    /// secondary-display Quartz coordinates!).
    /// - When both `x` and `y` are `nil`, returns the center of `windowFrame` in global Quartz points.
    /// - When both are provided, requires `(x, y)` to lie inside `windowFrame` expanded by `edgeTolerancePt`
    ///   and returns `CGPoint(x: x, y: y)` directly (NEVER adding `windowFrame.origin`!).
    /// - Returns `nil` if `windowFrame` is empty, only one coordinate is provided, non-finite, or outside bounds.
    static func resolveGlobalPoint(
        x: Double?,
        y: Double?,
        windowFrame: CGRect,
        edgeTolerancePt: CGFloat = defaultWindowEdgeTolerancePt
    ) -> CGPoint? {
        guard !windowFrame.isNull, !windowFrame.isEmpty, windowFrame.width > 0, windowFrame.height > 0 else {
            return nil
        }
        if x == nil && y == nil {
            return CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        }
        guard let gx = x, let gy = y, gx.isFinite, gy.isFinite else {
            return nil
        }
        let tol = edgeTolerancePt.isFinite ? max(0, edgeTolerancePt) : 0
        let expanded = windowFrame.insetBy(dx: -tol, dy: -tol)
        let pt = CGPoint(x: gx, y: gy)
        guard expanded.minX <= pt.x, pt.x <= expanded.maxX,
              expanded.minY <= pt.y, pt.y <= expanded.maxY else {
            return nil
        }
        return pt
    }
}

public extension DesktopPointerGrounding {
    /// Maps MLX / Vision predicted image coordinates `(rawX, rawY)` into canonical global Quartz points
    /// using actual `(capturedWidth, capturedHeight)` and `windowFramePt` (NEVER dividing downscaled
    /// pixels by display `scaleFactor`!). Preserves negative secondary-display Quartz origins cleanly.
    static func mapImageCoordsToGlobalQuartz(
        rawX: Double,
        rawY: Double,
        normalizedFlag: Bool? = nil,
        capturedWidth: Int,
        capturedHeight: Int,
        windowFramePt: CGRect
    ) -> CGPoint? {
        guard rawX.isFinite, rawY.isFinite,
              capturedWidth > 0, capturedHeight > 0,
              !windowFramePt.isNull,
              windowFramePt.width > 0, windowFramePt.height > 0,
              windowFramePt.origin.x.isFinite, windowFramePt.origin.y.isFinite else {
            return nil
        }

        let isImplicitNormalized =
            normalizedFlag != false
            && capturedWidth > 1
            && capturedHeight > 1
            && rawX >= 0.0 && rawX <= 1.0
            && rawY >= 0.0 && rawY <= 1.0

        let globalX: Double
        let globalY: Double
        if normalizedFlag == true || isImplicitNormalized {
            globalX = Double(windowFramePt.origin.x) + rawX * Double(windowFramePt.width)
            globalY = Double(windowFramePt.origin.y) + rawY * Double(windowFramePt.height)
        } else {
            globalX = Double(windowFramePt.origin.x) + (rawX / Double(capturedWidth)) * Double(windowFramePt.width)
            globalY = Double(windowFramePt.origin.y) + (rawY / Double(capturedHeight)) * Double(windowFramePt.height)
        }

        guard globalX.isFinite, globalY.isFinite else { return nil }
        return CGPoint(
            x: (globalX * 100.0).rounded() / 100.0,
            y: (globalY * 100.0).rounded() / 100.0
        )
    }
}

// MARK: 3. Interrupt Guard Escape Scoping Policy

/// Pure decision helper governing when Double-Esc / Single-Esc interception is armed.
/// Prevents hijacking Esc twice in Vim/Xcode when no Embodied Desktop grant or overlay is active.
public enum DesktopInterruptScopePolicy {
    public static func isDesktopControlOrOverlayActive(
        hasActiveDesktopGrant: Bool,
        hasAnyActiveGrant: Bool,
        isDesktopPostureExecuting: Bool,
        hasHeldSyntheticInputs: Bool,
        hasActiveCallouts: Bool,
        isAriCursorVisible: Bool,
        isInkDrawingActive: Bool,
        hasInkContent: Bool
    ) -> Bool {
        hasActiveDesktopGrant
            || hasAnyActiveGrant
            || isDesktopPostureExecuting
            || hasHeldSyntheticInputs
            || hasActiveCallouts
            || isAriCursorVisible
            || isInkDrawingActive
            || hasInkContent
    }
}

// MARK: 4. Layout-Aware Keyboard Mapping, Return/Tab Typing Planner & Phased Pixel Scroll Planner

/// Resolved physical keycode plus whether the active keyboard layout requires Shift to emit the character.
public struct DesktopResolvedKeyStroke: Equatable, Sendable {
    public let keyCode: UInt16
    public let requiresShift: Bool

    public init(keyCode: UInt16, requiresShift: Bool = false) {
        self.keyCode = keyCode
        self.requiresShift = requiresShift
    }
}

/// Pure keyboard keycode lookup helper separating layout-independent special keys from layout-mapped
/// characters (backed at runtime by `TISCopyCurrentKeyboardInputSource()` + `UCKeyTranslate`).
public enum DesktopKeyboardLayoutMapping {
    // Hardware-independent macOS virtual keycodes (Carbon.HIToolbox Events.h)
    public static let kVKReturn: UInt16 = 0x24
    public static let kVKTab: UInt16 = 0x30
    public static let kVKSpace: UInt16 = 0x31
    public static let kVKDelete: UInt16 = 0x33
    public static let kVKEscape: UInt16 = 0x35
    public static let kVKCommand: UInt16 = 0x37
    public static let kVKShift: UInt16 = 0x38
    public static let kVKOption: UInt16 = 0x3A
    public static let kVKControl: UInt16 = 0x3B
    public static let kVKForwardDelete: UInt16 = 0x75
    public static let kVKHome: UInt16 = 0x73
    public static let kVKEnd: UInt16 = 0x77
    public static let kVKPageUp: UInt16 = 0x74
    public static let kVKPageDown: UInt16 = 0x79
    public static let kVKLeftArrow: UInt16 = 0x7B
    public static let kVKRightArrow: UInt16 = 0x7C
    public static let kVKDownArrow: UInt16 = 0x7D
    public static let kVKUpArrow: UInt16 = 0x7E
    public static let kVKF1: UInt16 = 0x7A
    public static let kVKF2: UInt16 = 0x78
    public static let kVKF3: UInt16 = 0x63
    public static let kVKF4: UInt16 = 0x76
    public static let kVKF5: UInt16 = 0x60
    public static let kVKF6: UInt16 = 0x61
    public static let kVKF7: UInt16 = 0x62
    public static let kVKF8: UInt16 = 0x64
    public static let kVKF9: UInt16 = 0x65
    public static let kVKF10: UInt16 = 0x6D
    public static let kVKF11: UInt16 = 0x67
    public static let kVKF12: UInt16 = 0x6F

    /// Resolves layout-independent special named keys (Return, Tab, Escape, Arrows, Modifiers, F1-F12).
    public static func specialKeyCode(for normalizedKey: String) -> UInt16? {
        switch normalizedKey {
        case "return", "enter": return kVKReturn
        case "tab": return kVKTab
        case "space", " ": return kVKSpace
        case "escape", "esc": return kVKEscape
        case "backspace", "delete": return kVKDelete
        case "forwarddelete", "del": return kVKForwardDelete
        case "up", "arrowup": return kVKUpArrow
        case "down", "arrowdown": return kVKDownArrow
        case "left", "arrowleft": return kVKLeftArrow
        case "right", "arrowright": return kVKRightArrow
        case "home": return kVKHome
        case "end": return kVKEnd
        case "pageup": return kVKPageUp
        case "pagedown": return kVKPageDown
        case "cmd", "command", "meta": return kVKCommand
        case "shift": return kVKShift
        case "opt", "option", "alt": return kVKOption
        case "ctrl", "control": return kVKControl
        case "f1": return kVKF1
        case "f2": return kVKF2
        case "f3": return kVKF3
        case "f4": return kVKF4
        case "f5": return kVKF5
        case "f6": return kVKF6
        case "f7": return kVKF7
        case "f8": return kVKF8
        case "f9": return kVKF9
        case "f10": return kVKF10
        case "f11": return kVKF11
        case "f12": return kVKF12
        default: return nil
        }
    }

    /// US ANSI QWERTY fallback map used ONLY when the active keyboard layout table is unavailable
    /// (e.g., headless CI environments) or does not contain the requested key.
    public static let ansiFallbackMap: [String: UInt16] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
        "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
        "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
        "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
        "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32
    ]

    /// Resolves a key name into a `(keyCode, requiresShift)` stroke using (1) layout-independent
    /// special keys, (2) active keyboard layout map (including Shift-required symbols on Nordic/ISO
    /// layouts), and (3) ANSI fallback.
    public static func resolveKeyStroke(
        _ raw: String,
        activeLayoutMap: [String: DesktopResolvedKeyStroke] = [:]
    ) -> DesktopResolvedKeyStroke? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = trimmed.isEmpty && raw == " " ? " " : trimmed.lowercased()
        guard !norm.isEmpty else { return nil }

        if let special = specialKeyCode(for: norm) {
            return DesktopResolvedKeyStroke(keyCode: special, requiresShift: false)
        }
        if let mapped = activeLayoutMap[norm] {
            return mapped
        }
        if let fallback = ansiFallbackMap[norm] {
            return DesktopResolvedKeyStroke(keyCode: fallback, requiresShift: false)
        }
        return nil
    }

    /// Convenience keycode-only lookup wrapper (preserves backwards compatibility with simple callers).
    public static func resolveKeyCode(
        _ raw: String,
        activeLayoutMap: [String: UInt16] = [:]
    ) -> UInt16? {
        let strokeMap = activeLayoutMap.mapValues { DesktopResolvedKeyStroke(keyCode: $0, requiresShift: false) }
        return resolveKeyStroke(raw, activeLayoutMap: strokeMap)?.keyCode
    }
}

/// Atomic typing step distinguishing real Return/Tab virtual key events from bounded Unicode text chunks.
public enum DesktopTypingStep: Equatable, Sendable {
    case unicodeChunk(String)
    case returnKey
    case tabKey
}

/// Splits validated typing text into real `kVK_Return` / `kVK_Tab` steps plus double-space-safe,
/// `<= 16` UTF-16 unit Unicode chunks (never injecting `\n` or `\t` via `virtualKey: 0`!).
public enum DesktopTypingPlanner {
    public static func planSteps(_ text: String) throws -> [DesktopTypingStep] {
        // First run full validation (empty, NUL byte, <= 500 chars) via DesktopPeriodSubstitutionGuard.
        _ = try DesktopPeriodSubstitutionGuard.validatedChunksForUnicodeTyping(text)

        var steps: [DesktopTypingStep] = []
        var buffer = ""

        func flushBuffer() throws {
            guard !buffer.isEmpty else { return }
            let chunks = try DesktopPeriodSubstitutionGuard.validatedChunksForUnicodeTyping(buffer)
            for chunk in chunks {
                steps.append(.unicodeChunk(chunk))
            }
            buffer.removeAll(keepingCapacity: true)
        }

        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s.value == 0x0D { // \r or \r\n
                try flushBuffer()
                steps.append(.returnKey)
                if i + 1 < scalars.count && scalars[i + 1].value == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if s.value == 0x0A { // \n
                try flushBuffer()
                steps.append(.returnKey)
                i += 1
                continue
            }
            if s.value == 0x09 { // \t
                try flushBuffer()
                steps.append(.tabKey)
                i += 1
                continue
            }
            buffer.unicodeScalars.append(s)
            i += 1
        }

        try flushBuffer()
        return steps
    }
}

/// Continuous scroll phase values matching Quartz `CGScrollPhase` (`kCGScrollPhaseBegan` / `Changed` / `Ended`).
public enum DesktopScrollPhase: UInt32, Equatable, Sendable {
    case began = 1
    case changed = 2
    case ended = 4
}

/// A single tick in a smooth multi-tick phased continuous pixel scroll gesture.
public struct DesktopScrollTick: Equatable, Sendable {
    public let dx: Int32
    public let dy: Int32
    public let phase: DesktopScrollPhase
    public let delayMs: Double

    public init(dx: Int32, dy: Int32, phase: DesktopScrollPhase, delayMs: Double) {
        self.dx = dx
        self.dy = dy
        self.phase = phase
        self.delayMs = delayMs
    }
}

/// Plans smooth 4–8 tick phased pixel scroll sequences (`began -> changed -> ended`) so
/// Chromium, Electron, and Safari scroll smoothly without dropping single giant jumps.
public enum DesktopScrollPlanner {
    public static let minTicks: Int = 4
    public static let maxTicks: Int = 8
    public static let maxDeltaPx: Double = 5000.0
    public static let defaultTickDelayMs: Double = 8.0

    public static func planPixelTicks(dx: Double, dy: Double) -> [DesktopScrollTick] {
        let safeDX = dx.isFinite ? max(-maxDeltaPx, min(maxDeltaPx, dx)) : 0
        let safeDY = dy.isFinite ? max(-maxDeltaPx, min(maxDeltaPx, dy)) : 0
        let totalDX = Int32(clamping: Int(safeDX.rounded()))
        let totalDY = Int32(clamping: Int(safeDY.rounded()))
        guard totalDX != 0 || totalDY != 0 else { return [] }

        let magnitude = max(abs(Double(totalDX)), abs(Double(totalDY)))
        let tickCount: Int
        if magnitude <= 120 {
            tickCount = minTicks
        } else if magnitude >= 600 {
            tickCount = maxTicks
        } else {
            let frac = (magnitude - 120.0) / 480.0
            tickCount = minTicks + Int((frac * Double(maxTicks - minTicks)).rounded())
        }

        // Smooth ease-in-out cumulative distribution guaranteeing exact integer sum preservation.
        var ticks: [DesktopScrollTick] = []
        ticks.reserveCapacity(tickCount)
        var accDX: Int32 = 0
        var accDY: Int32 = 0

        for idx in 0..<tickCount {
            let u = Double(idx + 1) / Double(tickCount)
            let eased = DesktopClickPacing.cubicEaseInOut(u)
            let targetDX: Int32 = (idx == tickCount - 1) ? totalDX : Int32(clamping: Int((Double(totalDX) * eased).rounded()))
            let targetDY: Int32 = (idx == tickCount - 1) ? totalDY : Int32(clamping: Int((Double(totalDY) * eased).rounded()))
            let stepDX = targetDX - accDX
            let stepDY = targetDY - accDY
            accDX = targetDX
            accDY = targetDY

            let phase: DesktopScrollPhase
            if idx == 0 {
                phase = .began
            } else if idx == tickCount - 1 {
                phase = .ended
            } else {
                phase = .changed
            }
            let delay = (idx == tickCount - 1) ? 0.0 : defaultTickDelayMs
            ticks.append(DesktopScrollTick(dx: stepDX, dy: stepDY, phase: phase, delayMs: delay))
        }
        return ticks
    }
}

// MARK: 5. 6-Clock Telemetry Propagation Helper

public extension DesktopClockTelemetry {
    /// Resolves a complete 6-clock telemetry record from optional RPC timestamps supplied by Host,
    /// preserving all 6 distinct positive timestamps when provided and falling back gracefully when omitted.
    static func resolveFromRPC(
        observeStartMs: Double?,
        frameCapturedMs: Double?,
        axSnapshotMs: Double?,
        rpcSentMs: Double?,
        actionStartMs: Double,
        actionEndMs: Double,
        posture: String,
        actionType: String,
        ok: Bool,
        physicalYielded: Bool
    ) -> DesktopClockTelemetry {
        func validPositive(_ value: Double?) -> Double? {
            guard let v = value, v.isFinite, v > 0 else { return nil }
            return v
        }
        let resolvedActionStart = validPositive(actionStartMs) ?? 0
        let resolvedActionEnd = validPositive(actionEndMs) ?? resolvedActionStart
        let resolvedRPCSent = validPositive(rpcSentMs) ?? resolvedActionStart
        let resolvedObserveStart = validPositive(observeStartMs) ?? resolvedRPCSent
        let resolvedFrameCaptured = validPositive(frameCapturedMs) ?? resolvedObserveStart
        let resolvedAXSnapshot = validPositive(axSnapshotMs) ?? resolvedFrameCaptured

        return DesktopClockTelemetry(
            observeStartMs: resolvedObserveStart,
            frameCapturedMs: resolvedFrameCaptured,
            axSnapshotMs: resolvedAXSnapshot,
            rpcSentMs: resolvedRPCSent,
            actionStartMs: resolvedActionStart,
            actionEndMs: resolvedActionEnd,
            posture: posture,
            actionType: actionType,
            ok: ok,
            physicalYielded: physicalYielded
        )
    }
}
