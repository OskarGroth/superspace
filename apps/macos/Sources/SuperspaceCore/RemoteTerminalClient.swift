import Foundation

/// Strictly rejects cross-origin HTTP redirects so `x-superspace-key` is never leaked off-origin.
private final class RemoteTerminalRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allowedOrigin: String

    init(allowedOrigin: String) {
        self.allowedOrigin = allowedOrigin
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              let scheme = nextURL.scheme?.lowercased(),
              let host = nextURL.host?.lowercased() else {
            completionHandler(nil)
            return
        }
        let nextOrigin = nextURL.port != nil ? "\(scheme)://\(host):\(nextURL.port!)" : "\(scheme)://\(host)"
        completionHandler(nextOrigin == allowedOrigin ? request : nil)
    }
}

/// Strictly local-first HTTP + SSE client bridging `NativeTerminalPTY` to Superspace's host-owned
/// POSIX PTY endpoints (`/api/terminals`) over localhost or Tailscale (`https://*.ts.net`).
///
/// Enforces AGENTS.md hard limits:
/// - Connects ONLY to `http://localhost:*`, `http://127.0.0.1:*`, or `https://*.ts.net`
///   (requiring a real leading hostname label before `.ts.net`).
/// - Rejects any cross-origin HTTP redirect via `RemoteTerminalRedirectDelegate`.
/// - Sends `Origin` and `x-superspace-key` supplied dynamically by a thread-safe `keyProvider`.
/// - Uses a byte-level SSE parser preserving empty-line delimiters.
/// - Thread-safe via `NSLock`; tears down cleanly via `close()` and `stop()`.
public final class RemoteTerminalClient: @unchecked Sendable {
    public let baseURL: URL

    private let keyProvider: @Sendable () -> String?
    private let lock = NSLock()
    private let session: URLSession
    private let redirectDelegate: RemoteTerminalRedirectDelegate

    private var _isConnected: Bool = false
    private var _activeTerminalId: String? = nil
    private var _onOutput: ((Data) -> Void)? = nil
    private var _onStateChange: ((String) -> Void)? = nil

    private var _stopped: Bool = false
    private var _generation: UInt64 = 0
    private var _lastSeq: Int = 0
    private var _desiredCols: Int = 100
    private var _desiredRows: Int = 28

    private var _streamTask: Task<Void, Never>? = nil
    private var _inputTask: Task<Void, Never>? = nil
    private var _resizeTask: Task<Void, Never>? = nil
    private var _pendingInputs: [String] = []
    private var _pendingInputBytes: Int = 0

    /// Maximum bytes per `POST /api/terminals/:id/input` frame (server cap is 64 KiB).
    private static let maxInputFrameBytes = 32 * 1024
    /// Maximum buffered input while waiting for initial terminal creation.
    private static let maxQueuedInputBytes = 128 * 1024
    /// Strictly escapes path delimiters when embedding terminal IDs into URL paths.
    private static let pathSegmentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:?#%&"))

    private static func encodePathSegment(_ raw: String) -> String? {
        guard !raw.isEmpty, raw != ".", raw != ".." else { return nil }
        return raw.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed)
    }

    private static func isRealTailnetHost(_ host: String) -> Bool {
        let h = host.lowercased()
        guard h.count > 7, h.hasSuffix(".ts.net"), !h.hasPrefix("."), !h.hasSuffix("..ts.net") else {
            return false
        }
        let prefix = h.dropLast(7)
        return !prefix.isEmpty && !prefix.contains("..")
    }

    public init(baseURL: URL, keyProvider: @escaping @Sendable () -> String?) throws {
        guard let host = baseURL.host?.lowercased(), let scheme = baseURL.scheme?.lowercased() else {
            throw NSError(
                domain: "RemoteTerminalClient",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid host URL"]
            )
        }
        let isLocal = scheme == "http" && (host == "localhost" || host == "127.0.0.1")
        let isTailnet = scheme == "https" && Self.isRealTailnetHost(host)
        guard isLocal || isTailnet else {
            throw NSError(
                domain: "RemoteTerminalClient",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "RemoteTerminalClient only connects to localhost or Tailscale (.ts.net)"
                ]
            )
        }

        self.baseURL = baseURL
        self.keyProvider = keyProvider

        let origin = baseURL.port != nil ? "\(scheme)://\(host):\(baseURL.port!)" : "\(scheme)://\(host)"
        let del = RemoteTerminalRedirectDelegate(allowedOrigin: origin)
        self.redirectDelegate = del

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieAcceptPolicy = .never
        self.session = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
    }

    deinit {
        stop()
    }

    // MARK: - Public Properties

    public var originString: String {
        let scheme = (baseURL.scheme ?? "http").lowercased()
        let host = (baseURL.host ?? "localhost").lowercased()
        if let port = baseURL.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    public var isTailnetHost: Bool {
        guard let host = baseURL.host, let scheme = baseURL.scheme?.lowercased() else { return false }
        return scheme == "https" && Self.isRealTailnetHost(host)
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isConnected
    }

    public var activeTerminalId: String? {
        lock.lock()
        defer { lock.unlock() }
        return _activeTerminalId
    }

    /// Invoked directly on the SSE reader context with raw UTF-8 terminal bytes so
    /// `LocalTerminalPTY.feedRemoteOutput(_:)` can feed the VT100 emulator without main-thread stalls.
    public var onOutput: ((Data) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onOutput
        }
        set {
            lock.lock()
            _onOutput = newValue
            lock.unlock()
        }
    }

    /// Invoked on the main queue whenever connection or PTY lifecycle state changes.
    public var onStateChange: ((String) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onStateChange
        }
        set {
            lock.lock()
            _onStateChange = newValue
            lock.unlock()
        }
    }

    // MARK: - Public Lifecycle & I/O API

    /// Opens (or attaches to) a host-owned PTY terminal for `sessionId` and starts streaming output.
    public func open(sessionId: String?, cols: Int, rows: Int) {
        open(sessionId: sessionId, cwd: nil, cols: cols, rows: rows)
    }

    /// Opens (or attaches to) a host-owned PTY terminal with an optional explicit workspace `cwd`.
    public func open(sessionId: String?, cwd: String?, cols: Int, rows: Int) {
        let clampedCols = max(20, min(400, cols))
        let clampedRows = max(5, min(200, rows))
        let cleanSessionId: String? = {
            guard let raw = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  !raw.hasPrefix("offline-") else { return nil }
            return raw
        }()
        let cleanCwd: String? = {
            guard let raw = cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }()

        lock.lock()
        guard !_stopped else {
            lock.unlock()
            return
        }
        _generation &+= 1
        let gen = _generation
        let oldStream = _streamTask
        let oldInput = _inputTask
        let oldResize = _resizeTask
        _streamTask = nil
        _inputTask = nil
        _resizeTask = nil
        _isConnected = false
        _activeTerminalId = nil
        _lastSeq = 0
        _desiredCols = clampedCols
        _desiredRows = clampedRows
        _pendingInputs.removeAll(keepingCapacity: true)
        _pendingInputBytes = 0
        lock.unlock()

        oldStream?.cancel()
        oldInput?.cancel()
        oldResize?.cancel()

        emitStateChange("Connecting…")

        let task = Task<Void, Never> { [weak self] in
            await self?.runTerminalLifecycle(
                generation: gen,
                sessionId: cleanSessionId,
                cwd: cleanCwd,
                initialCols: clampedCols,
                initialRows: clampedRows
            )
        }

        lock.lock()
        if _generation == gen && !_stopped {
            _streamTask = task
        } else {
            task.cancel()
        }
        lock.unlock()
    }

    /// Queues raw terminal input bytes (UTF-8 encoded) and delivers them in strict FIFO order
    /// via `POST /api/terminals/:id/input`.
    public func sendInput(_ data: Data) {
        guard !data.isEmpty else { return }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        guard !text.isEmpty else { return }
        let byteLen = text.utf8.count

        lock.lock()
        guard !_stopped else {
            lock.unlock()
            return
        }
        // Bound queued input if the host is temporarily unreachable so memory stays bounded.
        if _pendingInputBytes + byteLen > Self.maxQueuedInputBytes {
            while !_pendingInputs.isEmpty && _pendingInputBytes + byteLen > Self.maxQueuedInputBytes {
                let dropped = _pendingInputs.removeFirst()
                _pendingInputBytes -= dropped.utf8.count
            }
        }
        _pendingInputs.append(text)
        _pendingInputBytes += byteLen
        let canDrain = (_activeTerminalId != nil && _inputTask == nil)
        let gen = _generation
        if canDrain {
            _inputTask = Task { [weak self] in
                await self?.drainInputQueue(generation: gen)
            }
        }
        lock.unlock()
    }

    /// Resizes the active remote PTY via `POST /api/terminals/:id/resize`.
    public func resize(cols: Int, rows: Int) {
        let clampedCols = max(20, min(400, cols))
        let clampedRows = max(5, min(200, rows))

        lock.lock()
        guard !_stopped else {
            lock.unlock()
            return
        }
        _desiredCols = clampedCols
        _desiredRows = clampedRows
        let termId = _activeTerminalId
        let gen = _generation
        let prevResize = _resizeTask
        _resizeTask = nil
        lock.unlock()

        prevResize?.cancel()

        guard let termId else { return }

        let task = Task<Void, Never> { [weak self] in
            await self?.performResize(termId: termId, cols: clampedCols, rows: clampedRows, generation: gen)
        }

        lock.lock()
        if _generation == gen && !_stopped {
            _resizeTask = task
        } else {
            task.cancel()
        }
        lock.unlock()
    }

    /// Closes the active remote PTY (`POST /api/terminals/:id/close`) and stops streaming,
    /// keeping the client reusable for subsequent `open(...)` calls.
    public func close() {
        lock.lock()
        _generation &+= 1
        let termId = _activeTerminalId
        let oldStream = _streamTask
        let oldInput = _inputTask
        let oldResize = _resizeTask
        _streamTask = nil
        _inputTask = nil
        _resizeTask = nil
        _activeTerminalId = nil
        _isConnected = false
        _lastSeq = 0
        _pendingInputs.removeAll(keepingCapacity: false)
        _pendingInputBytes = 0
        let stopped = _stopped
        lock.unlock()

        oldStream?.cancel()
        oldInput?.cancel()
        oldResize?.cancel()

        if let termId, !stopped {
            let closeReq = makeCloseRequest(termId: termId)
            let urlSession = session
            Task {
                if let closeReq {
                    _ = try? await urlSession.data(for: closeReq)
                }
            }
        }

        if !stopped {
            emitStateChange("Closed")
        }
    }

    /// Permanently tears down the client: cancels SSE & I/O tasks, issues `POST /api/terminals/:id/close`
    /// if a remote PTY is active, and calls `session.invalidateAndCancel()` to break delegate retention.
    public func stop() {
        lock.lock()
        let alreadyStopped = _stopped
        _stopped = true
        _generation &+= 1
        let termId = _activeTerminalId
        let oldStream = _streamTask
        let oldInput = _inputTask
        let oldResize = _resizeTask
        _streamTask = nil
        _inputTask = nil
        _resizeTask = nil
        _activeTerminalId = nil
        _isConnected = false
        _lastSeq = 0
        _pendingInputs.removeAll(keepingCapacity: false)
        _pendingInputBytes = 0
        lock.unlock()

        oldStream?.cancel()
        oldInput?.cancel()
        oldResize?.cancel()

        if alreadyStopped {
            return
        }

        if let termId, let closeReq = makeCloseRequest(termId: termId) {
            let urlSession = session
            Task {
                defer { urlSession.invalidateAndCancel() }
                _ = try? await urlSession.data(for: closeReq)
            }
        } else {
            session.invalidateAndCancel()
        }
    }

    // MARK: - Internal Lifecycle & SSE Loop

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !_stopped && _generation == gen
    }

    private func runTerminalLifecycle(
        generation: UInt64,
        sessionId: String?,
        cwd: String?,
        initialCols: Int,
        initialRows: Int
    ) async {
        while !Task.isCancelled && isCurrentGeneration(generation) {
            // Step 1: Ensure we have an active host PTY (`POST /api/terminals`)
            let currentTermId: String? = {
                lock.lock()
                defer { lock.unlock() }
                return _activeTerminalId
            }()

            let termId: String
            if let existing = currentTermId {
                termId = existing
            } else {
                let dims = currentDesiredDims(fallbackCols: initialCols, fallbackRows: initialRows)
                guard let createdId = await createOrAttachTerminal(
                    sessionId: sessionId,
                    cwd: cwd,
                    cols: dims.cols,
                    rows: dims.rows,
                    generation: generation
                ) else {
                    if Task.isCancelled || !isCurrentGeneration(generation) { break }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                termId = createdId

                let activation: (ok: Bool, latestCols: Int, latestRows: Int) = lock.withLock {
                    guard !_stopped && _generation == generation else {
                        return (false, dims.cols, dims.rows)
                    }
                    _activeTerminalId = termId
                    _lastSeq = 0
                    let latestCols = _desiredCols
                    let latestRows = _desiredRows
                    let hasQueuedInput = !_pendingInputs.isEmpty && _inputTask == nil
                    if hasQueuedInput {
                        _inputTask = Task<Void, Never> { [weak self] in
                            await self?.drainInputQueue(generation: generation)
                        }
                    }
                    return (true, latestCols, latestRows)
                }
                guard activation.ok else { break }

                if activation.latestCols != dims.cols || activation.latestRows != dims.rows {
                    await performResize(termId: termId, cols: activation.latestCols, rows: activation.latestRows, generation: generation)
                }
            }

            // Step 2: Stream output via `GET /api/terminals/:id/stream?sinceSeq=N`
            let streamResult = await streamTerminalOutput(termId: termId, generation: generation)
            if Task.isCancelled || !isCurrentGeneration(generation) {
                break
            }

            switch streamResult {
            case .exited:
                // Process exited cleanly on host; do not auto-respawn unless caller invokes `open(...)`.
                return
            case .notFound:
                // Terminal disappeared (e.g., host restarted or closed externally); re-create on next iteration.
                lock.withLock {
                    if _generation == generation {
                        _activeTerminalId = nil
                        _isConnected = false
                        _lastSeq = 0
                    }
                }
                emitStateChange("Reconnecting…")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            case .unauthorized:
                setConnected(false, generation: generation)
                emitStateChange("Pairing required")
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            case .disconnected:
                setConnected(false, generation: generation)
                emitStateChange("Reconnecting…")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private enum StreamTermination {
        case exited
        case notFound
        case unauthorized
        case disconnected
    }

    private func createOrAttachTerminal(
        sessionId: String?,
        cwd: String?,
        cols: Int,
        rows: Int,
        generation: UInt64
    ) async -> String? {
        guard let url = URL(string: "/api/terminals", relativeTo: baseURL) else { return nil }
        var body: [String: Any] = [
            "cols": cols,
            "rows": rows
        ]
        if let sessionId, !sessionId.isEmpty {
            body["sessionId"] = sessionId
        } else if let cwd, !cwd.isEmpty {
            body["cwd"] = cwd
        }

        let req = makeAuthenticatedRequest(url: url, method: "POST", jsonBody: body)

        do {
            let (data, resp) = try await session.data(for: req)
            guard isCurrentGeneration(generation) else { return nil }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 {
                emitStateChange("Pairing required")
                return nil
            }
            guard (200..<300).contains(status),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? String,
                  !id.isEmpty,
                  Self.encodePathSegment(id) != nil else {
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let err = obj?["error"] as? String ?? "HTTP \(status)"
                emitStateChange("Terminal error: \(err)")
                return nil
            }
            return id
        } catch {
            if !Task.isCancelled && isCurrentGeneration(generation) {
                emitStateChange("Host unreachable")
            }
            return nil
        }
    }

    private func streamTerminalOutput(termId: String, generation: UInt64) async -> StreamTermination {
        guard let encodedId = Self.encodePathSegment(termId),
              var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return .notFound
        }

        let sinceSeq: Int = {
            lock.lock()
            defer { lock.unlock() }
            return _lastSeq
        }()

        comps.percentEncodedPath = "/api/terminals/\(encodedId)/stream"
        comps.queryItems = [URLQueryItem(name: "sinceSeq", value: String(max(0, sinceSeq)))]
        guard let url = comps.url else { return .notFound }

        var req = makeAuthenticatedRequest(url: url, method: "GET", jsonBody: nil)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        do {
            let (bytes, resp) = try await session.bytes(for: req)
            guard isCurrentGeneration(generation) else { return .disconnected }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 { return .unauthorized }
            if status == 404 { return .notFound }
            guard status == 200 else { return .disconnected }

            setConnected(true, generation: generation)
            let hostLabel = baseURL.host ?? "host"
            let portPart = baseURL.port.map { ":\($0)" } ?? ""
            emitStateChange("Remote · \(hostLabel)\(portPart)")

            var terminalExited = false
            try await consumeSSE(bytes: bytes) { [weak self] eventName, payload in
                guard let self, self.isCurrentGeneration(generation) else { return false }
                if eventName == "ping" { return true }
                if eventName == "terminal" || eventName == "message" {
                    let exited = self.handleTerminalEvent(payload: payload, generation: generation)
                    if exited {
                        terminalExited = true
                        return false
                    }
                }
                return true
            }

            return terminalExited ? .exited : .disconnected
        } catch {
            return .disconnected
        }
    }

    /// Handles a JSON `TerminalStreamEvent` payload (`snapshot`, `output`, or `exit`).
    /// Returns `true` when the remote shell process has exited.
    private func handleTerminalEvent(payload: String, generation: UInt64) -> Bool {
        guard let raw = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let type = obj["type"] as? String else {
            return false
        }

        switch type {
        case "snapshot":
            if let chunks = obj["chunks"] as? [[String: Any]] {
                for chunk in chunks {
                    emitChunkIfNewer(chunk, generation: generation)
                }
            }
            if let info = obj["info"] as? [String: Any],
               let running = info["running"] as? Bool,
               !running {
                let code = info["exitCode"] as? Int
                let signal = info["exitSignal"] as? String
                markExited(code: code, signal: signal, generation: generation)
                return true
            }
            return false

        case "output":
            if let chunk = obj["chunk"] as? [String: Any] {
                emitChunkIfNewer(chunk, generation: generation)
            }
            return false

        case "exit":
            let code = obj["code"] as? Int
            let signal = obj["signal"] as? String
            markExited(code: code, signal: signal, generation: generation)
            return true

        default:
            return false
        }
    }

    private func emitChunkIfNewer(_ chunk: [String: Any], generation: UInt64) {
        guard let text = chunk["data"] as? String else { return }
        let seq = (chunk["seq"] as? Int) ?? ((chunk["seq"] as? NSNumber)?.intValue)

        lock.lock()
        guard !_stopped && _generation == generation else {
            lock.unlock()
            return
        }
        if let seq {
            guard seq > _lastSeq else {
                lock.unlock()
                return
            }
            _lastSeq = seq
        }
        let callback = _onOutput
        lock.unlock()

        if !text.isEmpty, let bytes = text.data(using: .utf8), !bytes.isEmpty {
            callback?(bytes)
        }
    }

    private func markExited(code: Int?, signal: String?, generation: UInt64) {
        setConnected(false, generation: generation)
        let label: String
        if let signal, !signal.isEmpty {
            label = "Exited (\(signal))"
        } else if let code {
            label = "Exited (code \(code))"
        } else {
            label = "Exited"
        }
        emitStateChange(label)
    }

    // MARK: - Ordered Input Drain & Resize Helpers

    private func drainInputQueue(generation: UInt64) async {
        while !Task.isCancelled && isCurrentGeneration(generation) {
            let nextBatch: (termId: String, text: String)? = {
                lock.lock()
                defer { lock.unlock() }
                guard !_stopped,
                      _generation == generation,
                      let termId = _activeTerminalId,
                      !_pendingInputs.isEmpty else {
                    _inputTask = nil
                    return nil
                }

                // Coalesce adjacent queued chunks up to `maxInputFrameBytes` while preserving strict FIFO order.
                var combined = _pendingInputs.removeFirst()
                var bytes = combined.utf8.count
                _pendingInputBytes -= bytes

                while let peek = _pendingInputs.first {
                    let peekBytes = peek.utf8.count
                    if bytes + peekBytes > Self.maxInputFrameBytes {
                        break
                    }
                    combined.append(_pendingInputs.removeFirst())
                    bytes += peekBytes
                    _pendingInputBytes -= peekBytes
                }

                return (termId, combined)
            }()

            guard let batch = nextBatch else { return }
            guard let encodedId = Self.encodePathSegment(batch.termId),
                  let url = URL(string: "/api/terminals/\(encodedId)/input", relativeTo: baseURL) else {
                continue
            }

            let req = makeAuthenticatedRequest(url: url, method: "POST", jsonBody: ["data": batch.text])
            do {
                let (_, resp) = try await session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 {
                    emitStateChange("Pairing required")
                }
            } catch {
                if Task.isCancelled { return }
            }
        }

        lock.withLock {
            if _generation == generation {
                _inputTask = nil
            }
        }
    }

    private func performResize(termId: String, cols: Int, rows: Int, generation: UInt64) async {
        guard isCurrentGeneration(generation),
              let encodedId = Self.encodePathSegment(termId),
              let url = URL(string: "/api/terminals/\(encodedId)/resize", relativeTo: baseURL) else {
            return
        }
        let req = makeAuthenticatedRequest(
            url: url,
            method: "POST",
            jsonBody: ["cols": cols, "rows": rows]
        )
        _ = try? await session.data(for: req)
    }

    private func makeCloseRequest(termId: String) -> URLRequest? {
        guard let encodedId = Self.encodePathSegment(termId),
              let url = URL(string: "/api/terminals/\(encodedId)/close", relativeTo: baseURL) else {
            return nil
        }
        var req = makeAuthenticatedRequest(url: url, method: "POST", jsonBody: [:])
        req.timeoutInterval = 2.0
        return req
    }

    // MARK: - Request Building & State Helpers

    private func makeAuthenticatedRequest(url: URL, method: String, jsonBody: [String: Any]?) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(originString, forHTTPHeaderField: "Origin")
        if let key = keyProvider(), !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: jsonBody)
        }
        return req
    }

    private func currentDesiredDims(fallbackCols: Int, fallbackRows: Int) -> (cols: Int, rows: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (_desiredCols > 0 ? _desiredCols : fallbackCols, _desiredRows > 0 ? _desiredRows : fallbackRows)
    }

    private func setConnected(_ connected: Bool, generation: UInt64) {
        lock.lock()
        if _generation == generation && !_stopped {
            _isConnected = connected
        }
        lock.unlock()
    }

    private func emitStateChange(_ label: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let callback = self._onStateChange
            self.lock.unlock()
            callback?(label)
        }
    }

    // MARK: - Byte-Level SSE Parser

    /// Byte-level SSE parser preserving empty-line event delimiters (`URLSession.AsyncBytes.lines` drops blank lines).
    /// Return `false` from `onEvent` to stop consuming the stream early.
    private func consumeSSE(
        bytes: URLSession.AsyncBytes,
        onEvent: (String, String) -> Bool
    ) async throws {
        var lineBuf: [UInt8] = []
        lineBuf.reserveCapacity(4096)
        var eventName = "message"
        var dataLines: [String] = []

        for try await byte in bytes {
            if Task.isCancelled { break }
            if byte == 0x0A {
                if lineBuf.last == 0x0D { lineBuf.removeLast() }
                let line = String(decoding: lineBuf, as: UTF8.self)
                lineBuf.removeAll(keepingCapacity: true)
                if line.isEmpty {
                    if !dataLines.isEmpty {
                        let shouldContinue = onEvent(eventName, dataLines.joined(separator: "\n"))
                        dataLines.removeAll(keepingCapacity: true)
                        eventName = "message"
                        if !shouldContinue { break }
                    } else {
                        eventName = "message"
                    }
                } else if line.hasPrefix("event:") {
                    eventName = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    var d = String(line.dropFirst(5))
                    if d.hasPrefix(" ") { d.removeFirst() }
                    dataLines.append(d)
                }
            } else {
                lineBuf.append(byte)
            }
        }
    }
}
