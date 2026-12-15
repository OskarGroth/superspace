import Foundation
import SuperspaceCore

/// Rejects ALL HTTP redirects on remote Tailscale supervision calls so `x-superspace-key` is never leaked.
private final class RemoteBridgeNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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

/// Authenticated HTTPS/Tailscale long-poll transport (`POST /api/desktop/remote/register`,
/// `POST /api/desktop/remote/poll`, `POST /api/desktop/remote/respond`) activated strictly when
/// `Superspace.app` is paired to a remote Tailscale host (`*.ts.net` or `100.64.0.0/10`).
///
/// Security & safety invariants:
/// - Strictly validated fail-closed by `DesktopRemoteOriginValidator.isRemoteTailscaleHost(url)` before
///   every request — NEVER connects to public internet origins.
/// - Disables HTTP redirects and cookies; authenticates via `x-superspace-key`, `Origin`, and
///   `X-Superspace-Device-Id`.
/// - Dispatches every remote `req` (`list_targets`, `observe`, `act`, `point`, `peek`) through the
///   exact same `DesktopBridgeClient` RPC pipeline and reacts immediately to `event: "release_all"`.
final class DesktopRemoteBridgeTransport: @unchecked Sendable {
    private static let initialBackoffSec: Double = 1.0
    private static let maxBackoffSec: Double = 15.0
    private static let pollTimeoutSec: TimeInterval = 35.0
    private static let controlTimeoutSec: TimeInterval = 15.0

    typealias RPCDispatchHandler = @Sendable (
        _ reqId: String,
        _ method: String,
        _ params: [String: Any],
        _ connGen: UInt64,
        _ respond: @escaping @Sendable (_ ok: Bool, _ result: Any?, _ error: DesktopAXError?) -> Void
    ) -> Void

    private let deviceId: String
    private let hostURLProvider: () -> URL
    private let secretProvider: () -> String?
    private let capabilitiesProvider: () -> DesktopTCCCapabilities
    private let onReleaseAllEvent: @Sendable (_ reason: String?) -> Void
    private let onRPCRequest: RPCDispatchHandler
    private let onSessionConnected: @Sendable () -> UInt64
    private let onSessionDisconnected: @Sendable (_ connGen: UInt64) -> Void
    private let isConnectionValid: @Sendable (_ connGen: UInt64) -> Bool

    private final class PendingRespondSlot: @unchecked Sendable {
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

    private let lock = NSLock()
    private var running: Bool = false
    private var loopTask: Task<Void, Never>?
    private var activeRespondSlots: [UUID: PendingRespondSlot] = [:]
    private let session: URLSession
    private let redirectDelegate: RemoteBridgeNoRedirectDelegate

    init(
        deviceId: String,
        hostURLProvider: @escaping () -> URL,
        secretProvider: @escaping () -> String?,
        capabilitiesProvider: @escaping () -> DesktopTCCCapabilities,
        onReleaseAllEvent: @escaping @Sendable (_ reason: String?) -> Void,
        onRPCRequest: @escaping RPCDispatchHandler,
        onSessionConnected: @escaping @Sendable () -> UInt64,
        onSessionDisconnected: @escaping @Sendable (_ connGen: UInt64) -> Void,
        isConnectionValid: @escaping @Sendable (_ connGen: UInt64) -> Bool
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

        let del = RemoteBridgeNoRedirectDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = Self.pollTimeoutSec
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

    /// Starts the remote Tailscale supervision loop if not already running.
    func start() {
        let shouldStart: Bool = lock.withLock {
            if running { return false }
            running = true
            return true
        }
        guard shouldStart else { return }

        let task = Task<Void, Never> { [weak self] in
            await self?.runRemoteLoop()
        }
        lock.withLock {
            loopTask = task
        }
    }

    /// Immediately stops the remote Tailscale supervision loop and cancels any in-flight poll or respond tasks.
    func stop() {
        let (taskToCancel, slotsToCancel): (Task<Void, Never>?, [PendingRespondSlot]) = lock.withLock {
            running = false
            let t = loopTask
            loopTask = nil
            let slots = Array(activeRespondSlots.values)
            activeRespondSlots.removeAll()
            return (t, slots)
        }
        taskToCancel?.cancel()
        for slot in slotsToCancel {
            slot.cancel()
        }
    }

    private func cancelAllActiveRespondTasks() {
        let slotsToCancel: [PendingRespondSlot] = lock.withLock {
            let slots = Array(activeRespondSlots.values)
            activeRespondSlots.removeAll()
            return slots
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

    /// Cancels the current remote poll session so it re-registers cleanly against the new host URL.
    func restartForHostChange() {
        let wasRunning: Bool = lock.withLock { running }
        stop()
        if wasRunning {
            start()
        }
    }

    // MARK: - Authenticated Remote Loop

    private func isRunning() -> Bool {
        lock.withLock { running }
    }

    private func runRemoteLoop() async {
        var backoffSec = Self.initialBackoffSec

        while isRunning() && !Task.isCancelled {
            let hostURL = hostURLProvider()

            // FAIL-CLOSED: strictly allow ONLY validated remote Tailscale origins (`https://*.ts.net` or `100.64.0.0/10`).
            guard DesktopRemoteOriginValidator.isRemoteTailscaleHost(hostURL),
                  let validatedBase = DesktopRemoteOriginValidator.validate(hostURL),
                  let origin = DesktopRemoteOriginValidator.normalizedOrigin(validatedBase) else {
                try? await Task.sleep(nanoseconds: UInt64(1_000_000_000))
                continue
            }

            // Never attempt unauthenticated remote registration before pairing completes.
            guard let secret = secretProvider(), !secret.isEmpty else {
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(Self.maxBackoffSec, backoffSec * 1.5)
                continue
            }

            let registered = await sendRegister(baseURL: validatedBase, origin: origin, secret: secret)
            guard registered, isRunning(), !Task.isCancelled else {
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(Self.maxBackoffSec, backoffSec * 1.75)
                continue
            }

            backoffSec = Self.initialBackoffSec
            let connGen = onSessionConnected()

            await pollLoop(baseURL: validatedBase, origin: origin, connGen: connGen)

            cancelAllActiveRespondTasks()
            onSessionDisconnected(connGen)

            if isRunning() && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(Self.maxBackoffSec, backoffSec * 1.75)
            }
        }
    }

    private func pollLoop(baseURL: URL, origin: String, connGen: UInt64) async {
        while isRunning() && !Task.isCancelled && isConnectionValid(connGen) {
            // Re-verify host hasn't switched mid-session.
            let liveHost = hostURLProvider()
            guard DesktopRemoteOriginValidator.normalizedOrigin(liveHost) == origin,
                  let secret = secretProvider(),
                  !secret.isEmpty else {
                return
            }

            guard let pollURL = URL(string: "/api/desktop/remote/poll", relativeTo: baseURL) else {
                return
            }

            let caps = capabilitiesProvider()
            let body: [String: Any] = [
                "deviceId": deviceId,
                "capabilities": caps.jsonDictionary
            ]
            var req = makeAuthenticatedPost(url: pollURL, origin: origin, secret: secret, body: body)
            req.timeoutInterval = Self.pollTimeoutSec

            do {
                let (data, response) = try await session.data(for: req)
                guard !Task.isCancelled, isRunning(), isConnectionValid(connGen) else { return }
                guard let http = response as? HTTPURLResponse else { return }

                if http.statusCode == 204 {
                    continue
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
                            handleRemoteMessage(msg, baseURL: baseURL, origin: origin, secret: secret, connGen: connGen)
                        }
                    } else {
                        handleRemoteMessage(dict, baseURL: baseURL, origin: origin, secret: secret, connGen: connGen)
                    }
                } else if let list = parsed as? [[String: Any]] {
                    for msg in list {
                        handleRemoteMessage(msg, baseURL: baseURL, origin: origin, secret: secret, connGen: connGen)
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
        connGen: UInt64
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
            onRPCRequest(reqId, method, params, connGen) { [weak self] ok, result, error in
                guard let self else {
                    if let dict = result as? [String: Any] {
                        DesktopObserver.unlinkTempImageIfPresent(dict["imagePath"] as? String)
                    }
                    return
                }
                let respondTaskId = UUID()
                let slot = PendingRespondSlot()
                let registered: Bool = self.lock.withLock {
                    guard self.running, self.isConnectionValid(connGen) else { return false }
                    self.activeRespondSlots[respondTaskId] = slot
                    return true
                }
                guard registered else {
                    if let dict = result as? [String: Any] {
                        DesktopObserver.unlinkTempImageIfPresent(dict["imagePath"] as? String)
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

    private func sendRegister(baseURL: URL, origin: String, secret: String) async -> Bool {
        guard DesktopRemoteOriginValidator.isRemoteTailscaleHost(baseURL),
              let url = URL(string: "/api/desktop/remote/register", relativeTo: baseURL) else {
            return false
        }
        let caps = capabilitiesProvider()
        let body: [String: Any] = [
            "deviceId": deviceId,
            "capabilities": caps.jsonDictionary
        ]
        var req = makeAuthenticatedPost(url: url, origin: origin, secret: secret, body: body)
        req.timeoutInterval = Self.controlTimeoutSec
        do {
            let (_, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(status)
        } catch {
            return false
        }
    }

    private func sendRespond(
        baseURL: URL,
        origin: String,
        secret: String,
        connGen: UInt64,
        slot: PendingRespondSlot,
        reqId: String,
        ok: Bool,
        result: Any?,
        error: DesktopAXError?
    ) async {
        // Hydrate any local ephemeral `imagePath` into bounded `imageBase64` for remote Tailscale transport,
        // ALWAYS strip `imagePath` so local filesystem paths never leave this Mac, unlink the local file
        // immediately, and FAIL CLOSED if reading the ephemeral file fails.
        var tempPathToUnlink: String? = nil
        var effectiveOK = ok
        var effectiveError = error
        var wireResult: Any? = result

        if var dict = result as? [String: Any], let imgPath = dict["imagePath"] as? String {
            tempPathToUnlink = imgPath
            dict.removeValue(forKey: "imagePath")
            if effectiveOK {
                if dict["imageBase64"] == nil {
                    if let data = Self.readBoundedTempImage(atPath: imgPath) {
                        dict["imageBase64"] = data.base64EncodedString()
                        if dict["bytes"] == nil {
                            dict["bytes"] = data.count
                        }
                        wireResult = dict
                    } else {
                        effectiveOK = false
                        wireResult = nil
                        effectiveError = DesktopAXError(
                            status: 500,
                            code: "ephemeral_image_unavailable",
                            message: "Failed to read ephemeral desktop image for remote Tailscale handoff."
                        )
                    }
                } else {
                    wireResult = dict
                }
            } else {
                wireResult = nil
            }
        }
        defer {
            DesktopObserver.unlinkTempImageIfPresent(tempPathToUnlink)
        }

        // Strict (connGen, destinationOrigin, pairingSecret) binding: never deliver stale/cross-host responses!
        guard !slot.isCancelled,
              !Task.isCancelled,
              isRunning(),
              isConnectionValid(connGen),
              DesktopRemoteOriginValidator.isRemoteTailscaleHost(baseURL),
              DesktopRemoteOriginValidator.normalizedOrigin(hostURLProvider()) == origin,
              !secret.isEmpty,
              secretProvider() == secret,
              let url = URL(string: "/api/desktop/remote/respond", relativeTo: baseURL) else {
            return
        }

        var body: [String: Any] = [
            "deviceId": deviceId,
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
        req.timeoutInterval = Self.controlTimeoutSec
        _ = try? await session.data(for: req)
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

    private static func readBoundedTempImage(atPath path: String) -> Data? {
        let dirPrefix = DesktopObserver.tempFramesDirectoryURL.path + "/"
        guard path.hasPrefix(dirPrefix) else { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              !data.isEmpty,
              data.count <= DesktopObserver.maxEncodedImageBytes else {
            return nil
        }
        return data
    }
}
