import Foundation
import CryptoKit
import Darwin

/// Strictly rejects cross-origin HTTP redirects so `x-superspace-key` is never leaked off-origin.
private final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allowedOrigin: String
    init(allowedOrigin: String) { self.allowedOrigin = allowedOrigin }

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

/// Strictly local-first HTTP + SSE client for Superspace's host API.
/// Enforces AGENTS.md hard limits:
/// - Connects ONLY to `http://localhost:*`, `http://127.0.0.1:*`, or `https://*.ts.net`.
/// - Rejects any cross-origin HTTP redirect via `SameOriginRedirectDelegate`.
/// - Never reads Claude, Codex, or Google credentials.
/// - Verifies local host ownership via `/api/pair/prove?nonce=...` HMAC-SHA256 before sending
///   local pairing secrets; supports explicit 6-digit remote Tailscale pairing (`/api/pair/redeem`)
///   saved with `0600` permissions in `~/Library/Application Support/SuperspaceMetal/hosts.json`.
public final class SuperspaceClient: @unchecked Sendable {
    public let baseURL: URL
    public let stateDir: String?
    private weak var state: WorkspaceState?

    /// Optional hook called on the main queue when `activatePreview(port:)` returns a live preview origin.
    public var onPreviewOriginActivated: ((String) -> Void)?

    /// Optional hook called on the main queue whenever sessions or pending approvals update.
    public var onAttentionChanged: (() -> Void)?

    private let stateLock = NSLock()
    private var _verifiedSecret: String?
    private var _streamedSessionId: String?

    private var verifiedSecret: String? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _verifiedSecret
        }
        set {
            stateLock.lock()
            _verifiedSecret = newValue
            stateLock.unlock()
        }
    }

    private var eventsTask: Task<Void, Never>?
    private var sessionStreamTask: Task<Void, Never>?
    private var spacesTask: Task<Void, Never>?

    private let session: URLSession
    private let redirectDelegate: SameOriginRedirectDelegate

    /// Strictly escapes `/`, `:`, `?`, `#`, `%`, `&` when embedding sessionIds or requestIds in URL paths,
    /// and rejects empty or dot-segment traversal strings (`.` / `..`).
    private static let pathSegmentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:?#%&"))

    private static func encodePathSegment(_ raw: String) -> String? {
        guard !raw.isEmpty, raw != ".", raw != ".." else { return nil }
        return raw.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed)
    }

    private static func isRealTailnetHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h.count > 7 && h.hasSuffix(".ts.net") && !h.hasSuffix("..ts.net")
    }

    public init(baseURL: URL, stateDir: String?, state: WorkspaceState) throws {
        guard let host = baseURL.host?.lowercased(), let scheme = baseURL.scheme?.lowercased() else {
            throw NSError(domain: "SuperspaceClient", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid host URL"])
        }
        let isLocal = scheme == "http" && (host == "localhost" || host == "127.0.0.1")
        let isTailnet = scheme == "https" && Self.isRealTailnetHost(host)
        guard isLocal || isTailnet else {
            throw NSError(domain: "SuperspaceClient", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Superspace Metal only connects to localhost or Tailscale (.ts.net)"
            ])
        }

        self.baseURL = baseURL
        self.stateDir = stateDir
        self.state = state

        let origin = baseURL.port != nil ? "\(scheme)://\(host):\(baseURL.port!)" : "\(scheme)://\(host)"
        let del = SameOriginRedirectDelegate(allowedOrigin: origin)
        self.redirectDelegate = del

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieAcceptPolicy = .never
        self.session = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
    }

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

    /// Thread-safe read of the verified host pairing secret (used by `RemoteTerminalClient`).
    public func currentVerifiedSecret() -> String? {
        verifiedSecret
    }

    public func start(initialPairCode: String? = nil) {
        eventsTask?.cancel()
        spacesTask?.cancel()
        eventsTask = Task { [weak self] in
            guard let self else { return }
            if let code = initialPairCode, !code.isEmpty {
                _ = await self.pairWithCode(code)
            } else {
                await self.verifyPairingSecret()
            }
            async let opts: () = self.performFetchStartOptions()
            async let prevs: () = self.performFetchPreviews()
            async let ev: () = self.runEventsStreamLoop()
            async let sp: () = self.runSpacesRefreshLoop()
            _ = await (opts, prevs, ev, sp)
        }
    }

    public func stop() {
        eventsTask?.cancel()
        sessionStreamTask?.cancel()
        spacesTask?.cancel()
        eventsTask = nil
        sessionStreamTask = nil
        spacesTask = nil
        session.invalidateAndCancel()
    }

    /// Exchanges a 6-digit pairing code with `POST /api/pair/redeem` and stores the returned
    /// key with `0600` permissions keyed strictly by `originString`.
    @discardableResult
    public func pairWithCode(_ rawCode: String) async -> (ok: Bool, message: String) {
        let digits = rawCode.filter(\.isNumber)
        guard digits.count == 6 else {
            return (false, "Enter a 6-digit pairing code")
        }
        guard let url = URL(string: "/api/pair/redeem", relativeTo: baseURL) else {
            return (false, "Invalid host URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(originString, forHTTPHeaderField: "Origin")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["code": digits])

        do {
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status), let key = obj?["key"] as? String, !key.isEmpty {
                self.verifiedSecret = key
                self.saveStoredKey(key, forOrigin: originString)
                DispatchQueue.main.async { [weak self] in
                    guard let s = self?.state else { return }
                    s.paired = true
                    s.needsPairing = false
                    s.composerStatusNote = "Paired with \(self?.baseURL.host ?? "host")"
                    s.composerStatusExpiry = s.elapsedTime + 3.5
                    s.markDirty()
                }
                async let sp: () = fetchSpaceSnapshot()
                async let op: () = performFetchStartOptions()
                async let pr: () = performFetchPreviews()
                _ = await (sp, op, pr)
                return (true, "Paired")
            }
            let err = obj?["error"] as? String ?? "HTTP \(status)"
            return (false, err)
        } catch {
            return (false, "Host unreachable")
        }
    }

    public func selectSession(_ sessionId: String) {
        stateLock.lock()
        let unchanged = (_streamedSessionId == sessionId)
        if !unchanged {
            _streamedSessionId = sessionId
        }
        stateLock.unlock()
        guard !unchanged else { return }
        DispatchQueue.main.async { [weak self] in
            guard let s = self?.state else { return }
            s.activeSessionId = sessionId
            let matchedCwd = s.sessions.first(where: { $0.id == sessionId })?.cwd
            s.activeSessionCwd = (matchedCwd?.isEmpty == false) ? matchedCwd : nil
            s.currentStreamId = nil
            s.earlierCursor = nil
            s.loadingEarlier = false
            s.entries = []
            s.toolOutputsById = [:]
            s.expandedToolIds = []
            s.livePartialText = nil
            s.livePhase = "idle"
            s.livePendingCount = 0
            s.activeToolNames = []
            s.pendingRequests = []
            s.questionDraftAnswers = [:]
            s.activePermissionMode = "default"
            if !sessionId.hasPrefix("offline-") {
                s.sessionChanges = nil
                s.selectedDiffFilePath = nil
                s.diffScrollSpring.snap(to: 0)
                s.diffScrollY = 0
            }
            s.inlineVisualHTML = nil
            s.scrollSpring.snap(to: 0)
            s.threadScrollY = 0
            s.markDirty()
            self?.onAttentionChanged?()
        }
        sessionStreamTask?.cancel()
        if !sessionId.hasPrefix("offline-") {
            fetchChanges(sessionId: sessionId)
            sessionStreamTask = Task { [weak self] in
                await self?.runConversationStreamLoop(sessionId: sessionId)
            }
        }
    }

    public func sendMessage(text: String, attachments: [PendingAttachment] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }

        let optimisticText = trimmed.isEmpty
            ? attachments.map { "[\($0.name)]" }.joined(separator: " ")
            : trimmed

        let applyOptimistic: () -> String? = { [weak self] in
            guard let s = self?.state else { return nil }
            let sid = s.activeSessionId ?? s.sessions.first?.id
            s.entries.append(ChatEntry(
                id: "opt-\(UUID().uuidString)",
                kind: "user",
                text: optimisticText,
                toolName: nil,
                isError: false
            ))
            s.pendingAttachments.removeAll()
            s.scrollSpring.animate(to: 0)
            s.composerText = ""
            s.markedText = ""
            s.markDirty()
            return sid
        }

        let targetSessionId: String? = Thread.isMainThread
            ? applyOptimistic()
            : DispatchQueue.main.sync(execute: applyOptimistic)

        guard let sid = targetSessionId, !sid.hasPrefix("offline-") else {
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                s.entries.append(ChatEntry(
                    id: "opt-reply-\(UUID().uuidString)",
                    kind: "assistant",
                    text: "Sent locally (offline demo mode). Connect to a live Superspace host on localhost or Tailscale to drive real runners.",
                    toolName: nil,
                    isError: false
                ))
                s.markDirty()
            }
            return
        }

        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let encodedId = Self.encodePathSegment(sid),
                  let url = URL(string: "/api/sessions/\(encodedId)/messages", relativeTo: self.baseURL) else { return }

            var body: [String: Any] = [
                "text": trimmed,
                "clientId": UUID().uuidString
            ]
            if !attachments.isEmpty {
                body["attachments"] = attachments.map { $0.apiPayload }
            }
            let req = self.makeAuthenticatedPost(url: url, body: body)

            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let note: String
                if (200..<300).contains(status) {
                    note = "Delivered to host"
                } else {
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                    note = "Host: \(errMsg)"
                    if status == 401 {
                        self.markNeedsPairing()
                    }
                }
                self.setStatusNote(note)
            } catch {
                self.setStatusNote("Send failed (host unreachable)")
            }
        }
    }

    /// Strictly validates `imageKey` against `server/images.ts`'s `IMAGE_KEY` regex and fetches
    /// authenticated image bytes from `GET /api/sessions/:id/images/:imageKey` (capped at 10 MiB).
    public func fetchSessionImage(sessionId: String, imageKey: String) async -> Data? {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-"),
              Self.isValidImageKey(imageKey) else {
            return nil
        }
        if verifiedSecret == nil {
            await verifyPairingSecret()
        }
        guard let encodedSid = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedSid)/images/\(imageKey)", relativeTo: baseURL),
              url.scheme?.lowercased() == baseURL.scheme?.lowercased(),
              url.host?.lowercased() == baseURL.host?.lowercased(),
              url.port == baseURL.port else {
            return nil
        }

        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)

        let maxBytes = 10 * 1024 * 1024
        do {
            let (bytes, resp) = try await session.bytes(for: req)
            guard let http = resp as? HTTPURLResponse else { return nil }
            if http.statusCode == 401 {
                markNeedsPairing()
                return nil
            }
            guard http.statusCode == 200 else { return nil }
            if http.expectedContentLength > Int64(maxBytes) {
                return nil
            }
            var data = Data()
            if http.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
            }
            for try await byte in bytes {
                if data.count >= maxBytes {
                    return nil
                }
                data.append(byte)
            }
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }

    private static let imageKeyRegex = try? NSRegularExpression(
        pattern: #"^[0-9a-f-]{36}\.\d{1,4}(?:\.\d{1,4})?$"#,
        options: []
    )

    private static func isValidImageKey(_ key: String) -> Bool {
        guard let regex = imageKeyRegex else { return false }
        let range = NSRange(key.startIndex..<key.endIndex, in: key)
        return regex.firstMatch(in: key, options: [], range: range) != nil
    }

    // MARK: - Approvals, Questions, Plans, Session Lifecycle, Diffs, Previews & Intents

    /// Answers a pending permission, question, or plan request (`POST /api/sessions/:id/requests/:encodedReqId`).
    /// Strictly enforces render-time `expectedRevision` snapshot (never silently substituting a newer revision)
    /// and rejects `"allow"` / `"answer"` if the request is `ended == true`.
    public func answerRequest(
        sessionId: String,
        requestId: String,
        behavior: String,
        remember: String? = nil,
        mode: String? = nil,
        answers: [String: String]? = nil,
        cancel: Bool = false,
        expectedRevision: String? = nil,
        ended: Bool? = nil
    ) {
        let liveEnded: Bool = {
            let lookup: () -> Bool = { [weak self] in
                self?.state?.pendingRequests.first(where: { $0.requestId == requestId })?.ended ?? false
            }
            return Thread.isMainThread ? lookup() : DispatchQueue.main.sync(execute: lookup)
        }()
        if (ended == true || liveEnded) && (behavior == "allow" || behavior == "answer") {
            self.setStatusNote("Request ended — can only dismiss")
            return
        }

        guard !sessionId.hasPrefix("offline-") else {
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                s.pendingRequests.removeAll { $0.requestId == requestId }
                s.questionDraftAnswers.removeValue(forKey: requestId)
                s.livePendingCount = s.pendingRequests.count
                s.composerStatusNote = behavior == "deny" ? "Declined (demo)" : "Approved (demo)"
                s.composerStatusExpiry = s.elapsedTime + 2.5
                s.markDirty()
                self?.onAttentionChanged?()
            }
            return
        }

        // Use ONLY the exact render-time snapshot `expectedRevision` passed by the caller.
        let resolvedRevision = expectedRevision

        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let encodedSid = Self.encodePathSegment(sessionId),
                  let encodedReqId = Self.encodePathSegment(requestId),
                  let url = URL(string: "/api/sessions/\(encodedSid)/requests/\(encodedReqId)", relativeTo: self.baseURL) else {
                return
            }

            var answerObj: [String: Any] = ["behavior": behavior]
            if behavior == "allow" {
                if let remember, !remember.isEmpty { answerObj["remember"] = remember }
                if let mode, !mode.isEmpty { answerObj["mode"] = mode }
            } else if behavior == "deny" {
                if cancel { answerObj["cancel"] = true }
            } else if behavior == "answer" {
                answerObj["answers"] = answers ?? [:]
            }

            var payload: [String: Any] = ["answer": answerObj]
            if let rev = resolvedRevision, !rev.isEmpty {
                payload["expectedRevision"] = rev
            }

            let req = self.makeAuthenticatedPost(url: url, body: payload)
            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    let label = behavior == "deny" ? (cancel ? "Declined & canceled" : "Declined") : (behavior == "answer" ? "Answers submitted" : "Approved")
                    DispatchQueue.main.async { [weak self] in
                        guard let s = self?.state else { return }
                        s.questionDraftAnswers.removeValue(forKey: requestId)
                        s.composerStatusNote = label
                        s.composerStatusExpiry = s.elapsedTime + 2.8
                        s.markDirty()
                    }
                } else {
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                    if status == 401 { self.markNeedsPairing() }
                    self.setStatusNote("Host: \(errMsg)")
                }
            } catch {
                self.setStatusNote("Request failed (host unreachable)")
            }
        }
    }

    /// Fetches available folders and ready agent backends (`GET /api/options`).
    public func fetchStartOptions() {
        Task { [weak self] in
            await self?.performFetchStartOptions()
        }
    }

    private func performFetchStartOptions() async {
        guard let url = URL(string: "/api/options", relativeTo: baseURL) else { return }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            var folders: [String] = []
            if let rawFolderObjs = obj["folders"] as? [[String: Any]] {
                folders = rawFolderObjs.compactMap { $0["path"] as? String }
            } else if let rawFolderStrings = obj["folders"] as? [String] {
                folders = rawFolderStrings
            }

            let backends: [BackendOptionModel] = (obj["backends"] as? [[String: Any]] ?? []).compactMap { b in
                guard let id = b["id"] as? String else { return nil }
                let ready = (b["ready"] as? Bool) ?? false
                let reason = b["reason"] as? String
                return BackendOptionModel(id: id, ready: ready, reason: reason)
            }

            let model = StartOptionsModel(folders: folders, backends: backends)
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                s.startOptions = model
                if s.newSessionSheet.isOpen && !folders.isEmpty {
                    for f in folders where !s.newSessionSheet.folders.contains(f) {
                        s.newSessionSheet.folders.append(f)
                    }
                }
                s.markDirty()
            }
        } catch {
            // Host offline or unpaired
        }
    }

    /// Starts a new session (`POST /api/sessions`) and automatically selects the returned session id.
    public func createSession(cwd: String, backend: String, prompt: String, permissionMode: String) {
        Task { [weak self] in
            _ = await self?.createSessionResult(cwd: cwd, backend: backend, prompt: prompt, permissionMode: permissionMode)
        }
    }

    /// Starts a new session (`POST /api/sessions`) and returns `(ok, message)` for inline modal sheet feedback.
    @discardableResult
    public func createSessionResult(
        cwd: String,
        backend: String,
        prompt: String,
        permissionMode: String
    ) async -> (ok: Bool, message: String) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return (false, "Enter a prompt to start the session") }
        let resolvedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedCwd.isEmpty else { return (false, "Select a workspace folder") }

        if verifiedSecret == nil {
            await verifyPairingSecret()
        }
        guard let url = URL(string: "/api/sessions", relativeTo: baseURL) else {
            return (false, "Invalid host URL")
        }
        let body: [String: Any] = [
            "cwd": resolvedCwd,
            "backend": backend,
            "prompt": trimmedPrompt,
            "permissionMode": permissionMode,
            "clientId": UUID().uuidString
        ]
        let req = makeAuthenticatedPost(url: url, body: body)
        do {
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status), let newId = obj?["id"] as? String, !newId.isEmpty {
                setStatusNote("Started \(backend) session")
                selectSession(newId)
                return (true, "Started")
            } else {
                let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                if status == 401 { markNeedsPairing() }
                setStatusNote("Host: \(errMsg)")
                return (false, errMsg)
            }
        } catch {
            setStatusNote("Create session failed")
            return (false, "Host unreachable")
        }
    }

    /// Updates a session's permission mode (`POST /api/sessions/:id/settings`).
    public func setPermissionMode(sessionId: String, mode: String) {
        guard !sessionId.hasPrefix("offline-") else {
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                s.activePermissionMode = mode
                s.composerStatusNote = "Mode: \(mode)"
                s.composerStatusExpiry = s.elapsedTime + 2.5
                s.markDirty()
            }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let encodedSid = Self.encodePathSegment(sessionId),
                  let url = URL(string: "/api/sessions/\(encodedSid)/settings", relativeTo: self.baseURL) else { return }
            let req = self.makeAuthenticatedPost(url: url, body: ["permissionMode": mode])
            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    DispatchQueue.main.async { [weak self] in
                        guard let s = self?.state else { return }
                        if s.activeSessionId == sessionId {
                            s.activePermissionMode = mode
                        }
                        s.composerStatusNote = "Mode: \(mode)"
                        s.composerStatusExpiry = s.elapsedTime + 2.5
                        s.markDirty()
                    }
                } else {
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                    if status == 401 { self.markNeedsPairing() }
                    self.setStatusNote("Host: \(errMsg)")
                }
            } catch {
                self.setStatusNote("Mode update failed")
            }
        }
    }

    /// Interrupts the active turn (`POST /api/sessions/:id/interrupt`).
    public func interruptSession(sessionId: String) {
        guard !sessionId.hasPrefix("offline-") else {
            self.setStatusNote("Interrupted (demo)")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let encodedSid = Self.encodePathSegment(sessionId),
                  let url = URL(string: "/api/sessions/\(encodedSid)/interrupt", relativeTo: self.baseURL) else { return }
            let req = self.makeAuthenticatedPost(url: url, body: [:])
            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    self.setStatusNote("Interrupt sent")
                } else {
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                    if status == 401 { self.markNeedsPairing() }
                    self.setStatusNote("Host: \(errMsg)")
                }
            } catch {
                self.setStatusNote("Interrupt failed")
            }
        }
    }

    /// Archives a session (`POST /api/sessions/:id/archive` with `["archived": true]`).
    public func archiveSession(sessionId: String) {
        guard !sessionId.hasPrefix("offline-") else {
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                s.sessions.removeAll { $0.id == sessionId }
                if s.activeSessionId == sessionId {
                    s.activeSessionId = s.sessions.first?.id
                    s.activeSessionCwd = s.sessions.first?.cwd
                }
                s.composerStatusNote = "Archived (demo)"
                s.composerStatusExpiry = s.elapsedTime + 2.5
                s.markDirty()
            }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let encodedSid = Self.encodePathSegment(sessionId),
                  let url = URL(string: "/api/sessions/\(encodedSid)/archive", relativeTo: self.baseURL) else { return }
            let req = self.makeAuthenticatedPost(url: url, body: ["archived": true])
            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let s = self.state else { return }
                        s.sessions.removeAll { $0.id == sessionId }
                        s.composerStatusNote = "Session archived"
                        s.composerStatusExpiry = s.elapsedTime + 2.8
                        if s.activeSessionId == sessionId, let next = s.sessions.first {
                            self.selectSession(next.id)
                        } else {
                            s.markDirty()
                        }
                    }
                } else {
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                    if status == 401 { self.markNeedsPairing() }
                    self.setStatusNote("Host: \(errMsg)")
                }
            } catch {
                self.setStatusNote("Archive failed")
            }
        }
    }

    /// Fetches uncommitted git diffs for a session (`GET /api/sessions/:id/changes` or `?file=...`).
    public func fetchChanges(sessionId: String, file: String? = nil) {
        guard !sessionId.hasPrefix("offline-") else { return }
        Task { [weak self] in
            await self?.performFetchChanges(sessionId: sessionId, file: file)
        }
    }

    private func performFetchChanges(sessionId: String, file: String?) async {
        guard let encodedSid = Self.encodePathSegment(sessionId),
              var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return }
        comps.percentEncodedPath = "/api/sessions/\(encodedSid)/changes"
        if let file, !file.isEmpty {
            comps.queryItems = [URLQueryItem(name: "file", value: file)]
        }
        guard let url = comps.url else { return }

        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)

        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let parsed = parseSessionChanges(obj)

            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state, s.activeSessionId == sessionId else { return }
                if let targetFile = file, let existing = s.sessionChanges,
                   let loaded = parsed.files.first(where: { $0.path == targetFile }) {
                    // Merge on-demand file hunks into existing file list
                    let mergedFiles = existing.files.map { $0.path == targetFile ? loaded : $0 }
                    s.sessionChanges = SessionChangesModel(
                        git: parsed.git,
                        branch: parsed.branch ?? existing.branch,
                        files: mergedFiles,
                        note: parsed.note ?? existing.note
                    )
                } else {
                    s.sessionChanges = parsed
                }
                let validFiles = s.sessionChanges?.files ?? []
                if s.selectedDiffFilePath == nil || !validFiles.contains(where: { $0.path == s.selectedDiffFilePath }) {
                    s.selectedDiffFilePath = validFiles.first?.path
                    s.diffScrollSpring.snap(to: 0)
                    s.diffScrollY = 0
                }
                s.markDirty()
            }
        } catch {
            // Host offline or session folder has no git repo
        }
    }

    /// Fetches detected local dev server ports & active preview status (`GET /api/previews`).
    public func fetchPreviews() {
        Task { [weak self] in
            await self?.performFetchPreviews()
        }
    }

    private func performFetchPreviews() async {
        guard let url = URL(string: "/api/previews", relativeTo: baseURL) else { return }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let parsed = parsePreviewStatus(obj)
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                s.previewStatus = parsed
                s.markDirty()
            }
        } catch {
            // Host offline or preview proxy disabled
        }
    }

    /// Activates a detected local dev server port via Superspace's separate-origin preview proxy
    /// (`POST /api/previews/activate`) and triggers loading `status.origin` in Chromium OSR.
    public func activatePreview(port: Int) {
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let url = URL(string: "/api/previews/activate", relativeTo: self.baseURL) else { return }
            let req = self.makeAuthenticatedPost(url: url, body: ["port": port])
            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if (200..<300).contains(status), let obj {
                    let parsed = self.parsePreviewStatus(obj)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let s = self.state else { return }
                        s.previewStatus = parsed
                        if !s.companionSlots.contains(.web) {
                            if s.companionSlots.count < 2 {
                                s.companionSlots.append(.web)
                            } else {
                                s.companionSlots[1] = .web
                            }
                        }
                        s.sceneMode = .webOSR
                        s.composerStatusNote = "Previewing :\(port)"
                        s.composerStatusExpiry = s.elapsedTime + 3.0
                        s.onWebContentChanged?()
                        if let origin = parsed.origin, !origin.isEmpty {
                            self.onPreviewOriginActivated?(origin)
                        }
                        s.markDirty()
                    }
                } else {
                    let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                    if status == 401 { self.markNeedsPairing() }
                    self.setStatusNote("Preview: \(errMsg)")
                }
            } catch {
                self.setStatusNote("Preview activation failed")
            }
        }
    }

    /// Sends a structured human-clicked Tier-1 Surface action as an explicit follow-up message to the active session.
    public func sendSurfaceIntent(action: String, label: String) {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAction = action.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLabel.isEmpty || !cleanAction.isEmpty else { return }
        let msg: String
        if cleanAction.isEmpty || cleanAction == cleanLabel {
            msg = "[Surface Action] \(cleanLabel)"
        } else if cleanLabel.isEmpty {
            msg = "[Surface Action] \(cleanAction)"
        } else {
            msg = "[Surface Action: \(cleanLabel)] \(cleanAction)"
        }
        sendMessage(text: msg)
    }

    /// Lazily fetches an earlier page of conversation history (`GET /api/sessions/:id/earlier?stream=...&cursor=...`),
    /// prepending unique older entries without duplicating IDs while preserving the user's scroll position.
    public func loadEarlierEntries() {
        let params: (sessionId: String, streamId: String, cursor: String)? = {
            let fetch: () -> (String, String, String)? = { [weak self] in
                guard let s = self?.state,
                      !s.loadingEarlier,
                      let sid = s.activeSessionId, !sid.hasPrefix("offline-"),
                      let streamId = s.currentStreamId, !streamId.isEmpty,
                      let cursor = s.earlierCursor, !cursor.isEmpty else {
                    return nil
                }
                s.loadingEarlier = true
                s.markDirty()
                return (sid, streamId, cursor)
            }
            return Thread.isMainThread ? fetch() : DispatchQueue.main.sync(execute: fetch)
        }()

        guard let (sessionId, streamId, cursor) = params else { return }

        Task { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async { [weak self] in
                    guard let s = self?.state, s.activeSessionId == sessionId else { return }
                    if s.loadingEarlier {
                        s.loadingEarlier = false
                        s.markDirty()
                    }
                }
            }

            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let encodedSid = Self.encodePathSegment(sessionId),
                  var comps = URLComponents(url: self.baseURL, resolvingAgainstBaseURL: false) else {
                return
            }
            comps.percentEncodedPath = "/api/sessions/\(encodedSid)/earlier"
            comps.queryItems = [
                URLQueryItem(name: "stream", value: streamId),
                URLQueryItem(name: "cursor", value: cursor)
            ]
            guard let url = comps.url else { return }

            var req = URLRequest(url: url)
            self.applyAuthHeaders(to: &req)

            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 {
                    self.markNeedsPairing()
                    return
                }
                guard status == 200,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    if status == 404 {
                        DispatchQueue.main.async { [weak self] in
                            guard let s = self?.state, s.activeSessionId == sessionId else { return }
                            s.earlierCursor = nil
                            s.loadingEarlier = false
                            s.markDirty()
                        }
                    }
                    return
                }

                let rawEntries = obj["entries"] as? [[String: Any]] ?? []
                var toolOutputs: [String: String] = [:]
                for raw in rawEntries {
                    if let (tid, outText) = self.parseToolResult(raw) {
                        toolOutputs[tid] = outText
                    }
                }
                let parsed = rawEntries.compactMap { self.parseEntry($0) }
                let rawNextCursor = obj["cursor"] as? String
                let nextCursor = (rawNextCursor?.isEmpty == false) ? rawNextCursor : nil

                DispatchQueue.main.async { [weak self] in
                    guard let s = self?.state,
                          s.activeSessionId == sessionId,
                          s.currentStreamId == streamId else { return }
                    for (tid, outText) in toolOutputs {
                        s.toolOutputsById[tid] = outText
                    }
                    let existingIds = Set(s.entries.map(\.id))
                    var seenBatch = Set<String>()
                    let uniqueEarlier = parsed.filter { entry in
                        !existingIds.contains(entry.id) && seenBatch.insert(entry.id).inserted
                    }
                    if !uniqueEarlier.isEmpty {
                        // Because `threadScrollY` is anchored from the bottom (`0 = bottom`),
                        // prepending older blocks above preserves the user's visual scroll position cleanly.
                        s.entries.insert(contentsOf: uniqueEarlier, at: 0)
                    }
                    // Stop pagination once history is exhausted or cap reached
                    s.earlierCursor = (s.entries.count >= 2500) ? nil : nextCursor
                    s.loadingEarlier = false
                    s.markDirty()
                }
            } catch {
                // Network hiccup; defer clears loadingEarlier so user can retry on next scroll
            }
        }
    }

    // MARK: - Authenticated Request & Status Helpers

    private func makeAuthenticatedPost(url: URL, body: [String: Any]) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(originString, forHTTPHeaderField: "Origin")
        applyAuthHeaders(to: &req)
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    private func markNeedsPairing() {
        DispatchQueue.main.async { [weak self] in
            self?.state?.needsPairing = true
            self?.state?.markDirty()
        }
    }

    private func setStatusNote(_ note: String, duration: Double = 3.2) {
        DispatchQueue.main.async { [weak self] in
            guard let s = self?.state else { return }
            s.composerStatusNote = note
            s.composerStatusExpiry = s.elapsedTime + duration
            s.markDirty()
        }
    }

    // MARK: - Pairing Secret Storage (`0600`) & Verification

    private static var appSupportBaseURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    private static var hostsStoreURL: URL {
        appSupportBaseURL
            .appendingPathComponent("SuperspaceMetal", isDirectory: true)
            .appendingPathComponent("hosts.json")
    }

    private func loadStoredKey(forOrigin origin: String) -> String? {
        guard let data = try? Data(contentsOf: Self.hostsStoreURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return nil
        }
        return dict[origin]
    }

    private func saveStoredKey(_ key: String, forOrigin origin: String) {
        let fm = FileManager.default
        let url = Self.hostsStoreURL
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        var dict: [String: String] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            dict = existing
        }
        dict[origin] = key
        guard let out = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }

        // Write atomically via 0600 temp file + rename (zero TOCTOU permission window)
        let tmpPath = dir.appendingPathComponent(".hosts.\(UUID().uuidString).tmp").path
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let wroteAll: Bool = out.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var total = 0
            while total < out.count {
                let n = Darwin.write(fd, base.advanced(by: total), out.count - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        Darwin.close(fd)
        if wroteAll {
            if Darwin.rename(tmpPath, url.path) != 0 {
                Darwin.unlink(tmpPath)
            }
        } else {
            Darwin.unlink(tmpPath)
        }
    }

    /// Reads the saved desktop target URL from `Application Support/Superspace/desktop-target.json` if present.
    public static func readSavedDesktopTargetURL() -> String? {
        let url = appSupportBaseURL
            .appendingPathComponent("Superspace", isDirectory: true)
            .appendingPathComponent("desktop-target.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlStr = obj["url"] as? String,
              let u = URL(string: urlStr),
              let host = u.host?.lowercased(),
              let scheme = u.scheme?.lowercased() else { return nil }
        let ok = (scheme == "http" && (host == "localhost" || host == "127.0.0.1")) ||
                 (scheme == "https" && Self.isRealTailnetHost(host))
        return ok ? urlStr : nil
    }

    private func verifyPairingSecret() async {
        // 1. Check per-origin stored key from explicit pairing (`hosts.json`)
        if let stored = loadStoredKey(forOrigin: originString) {
            if await proveSecretMatchesHost(stored) {
                verifiedSecret = stored
                DispatchQueue.main.async { [weak self] in
                    self?.state?.paired = true
                    self?.state?.needsPairing = false
                    self?.state?.markDirty()
                }
                return
            }
        }

        // 2. For local loopback hosts, verify Superspace's local 0600 secret via HMAC-SHA256 challenge-response
        if !isTailnetHost {
            let port = baseURL.port ?? 4317
            let candidateDir: String
            if let explicit = stateDir, !explicit.isEmpty {
                candidateDir = explicit
            } else if port == 4317 {
                candidateDir = Self.appSupportBaseURL.appendingPathComponent("Superspace", isDirectory: true).path
            } else {
                candidateDir = Self.appSupportBaseURL
                    .appendingPathComponent("Superspace Dev", isDirectory: true)
                    .appendingPathComponent("port-\(port)", isDirectory: true).path
            }

            let secretPath = (candidateDir as NSString).appendingPathComponent("secret")
            if let rawSecret = try? String(contentsOfFile: secretPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               rawSecret.count == 64,
               await proveSecretMatchesHost(rawSecret) {
                verifiedSecret = rawSecret
                DispatchQueue.main.async { [weak self] in
                    self?.state?.paired = true
                    self?.state?.needsPairing = false
                    self?.state?.markDirty()
                }
                return
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.state?.needsPairing = true
                self?.state?.markDirty()
            }
        }
    }

    private static func decodeHexBytes(_ hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(chars.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private func proveSecretMatchesHost(_ candidateSecret: String) async -> Bool {
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes) == errSecSuccess else {
            return false
        }
        let nonce = nonceBytes.map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "/api/pair/prove?nonce=\(nonce)", relativeTo: baseURL) else { return false }
        do {
            let (data, resp) = try await session.data(from: url)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let proof = obj["proof"] as? String,
                  let proofBytes = Self.decodeHexBytes(proof),
                  proofBytes.count == 32 else { return false }
            let key = SymmetricKey(data: Data(candidateSecret.utf8))
            return HMAC<SHA256>.isValidAuthenticationCode(
                proofBytes,
                authenticating: Data("superspace-host-proof:\(nonce)".utf8),
                using: key
            )
        } catch {
            return false
        }
    }

    private func applyAuthHeaders(to req: inout URLRequest) {
        if let key = verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
    }

    // MARK: - Real Space Artifacts (`GET /api/spaces?space=main`)

    private func runSpacesRefreshLoop() async {
        while !Task.isCancelled {
            await fetchSpaceSnapshot()
            try? await Task.sleep(nanoseconds: 12_000_000_000)
        }
    }

    public func fetchSpaceSnapshot() async {
        guard let url = URL(string: "/api/spaces?space=main", relativeTo: baseURL) else { return }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawArts = obj["artifacts"] as? [[String: Any]] else { return }

            let parsed: [SpaceArtifact] = rawArts.compactMap(parseSpaceArtifact)
                .filter { ["surface", "document", "visual", "preview", "decision", "diff"].contains($0.kind) }
                .sorted { $0.updatedAt > $1.updatedAt }

            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                if parsed.isEmpty {
                    if s.spaceArtifacts.isEmpty {
                        s.spaceArtifacts = [WorkspaceState.defaultNativeSurface]
                        s.selectedArtifactId = WorkspaceState.defaultNativeSurface.id
                    }
                } else {
                    s.spaceArtifacts = parsed
                    if s.selectedArtifactId == nil || !parsed.contains(where: { $0.id == s.selectedArtifactId }) {
                        s.selectedArtifactId = parsed.first?.id
                    }
                }
                s.markDirty()
            }
        } catch {
            // Host offline or unpaired; fallback handled cleanly
        }
    }

    private func parseSpaceArtifact(_ dict: [String: Any]) -> SpaceArtifact? {
        guard let id = dict["id"] as? String,
              let kind = dict["kind"] as? String else { return nil }
        let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Artifact"
        let content = (dict["content"] as? String) ?? ""
        let sessionId = dict["sessionId"] as? String
        let updatedAt = (dict["updatedAt"] as? Double) ?? 0
        var surfacePayload: NativeSurfacePayload? = nil
        if kind == "surface", let cData = content.data(using: .utf8) {
            surfacePayload = parseSurfacePayload(cData)
        }
        return SpaceArtifact(
            id: id,
            kind: kind,
            title: title,
            content: content,
            sessionId: sessionId,
            updatedAt: updatedAt,
            surfacePayload: surfacePayload
        )
    }

    private func parseSurfacePayload(_ data: Data) -> NativeSurfacePayload? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawBlocks = obj["blocks"] as? [[String: Any]] else { return nil }
        let subtitle = obj["subtitle"] as? String
        var blocks: [NativeSurfaceBlock] = []
        for b in rawBlocks {
            guard let kind = b["kind"] as? String else { continue }
            let title = b["title"] as? String
            switch kind {
            case "metrics":
                let items = (b["items"] as? [[String: Any]] ?? []).compactMap { it -> NativeSurfaceMetric? in
                    guard let label = it["label"] as? String, let val = it["value"] as? String else { return nil }
                    return NativeSurfaceMetric(label: label, value: val, delta: it["delta"] as? String, tone: (it["tone"] as? String) ?? "neutral")
                }
                if !items.isEmpty { blocks.append(.metrics(title: title, items: items)) }
            case "bars":
                let items = (b["items"] as? [[String: Any]] ?? []).compactMap { it -> NativeSurfaceBar? in
                    guard let label = it["label"] as? String else { return nil }
                    let val = (it["value"] as? Double) ?? Double((it["value"] as? Int) ?? 0)
                    let maxV = (it["max"] as? Double) ?? max(val, 100.0)
                    let disp = (it["display"] as? String) ?? String(format: "%.1f", val)
                    return NativeSurfaceBar(label: label, value: val, maxVal: max(maxV, 0.001), display: disp, tone: (it["tone"] as? String) ?? "accent")
                }
                if !items.isEmpty { blocks.append(.bars(title: title, items: items)) }
            case "steps":
                let items = (b["items"] as? [[String: Any]] ?? []).compactMap { it -> NativeSurfaceStep? in
                    guard let t = it["title"] as? String else { return nil }
                    return NativeSurfaceStep(title: t, detail: it["detail"] as? String, status: (it["status"] as? String) ?? "pending")
                }
                if !items.isEmpty { blocks.append(.steps(title: title, items: items)) }
            case "kv":
                let items = (b["items"] as? [[String: Any]] ?? []).compactMap { it -> NativeSurfaceKv? in
                    guard let k = it["key"] as? String, let v = it["value"] as? String else { return nil }
                    return NativeSurfaceKv(key: k, value: v, mono: (it["mono"] as? Bool) ?? false)
                }
                if !items.isEmpty { blocks.append(.kv(title: title, items: items)) }
            case "compare":
                let cols = b["columns"] as? [String] ?? []
                let rows = (b["rows"] as? [[String: Any]] ?? []).compactMap { r -> NativeSurfaceCompareRow? in
                    guard let lbl = r["label"] as? String, let cells = r["cells"] as? [String] else { return nil }
                    return NativeSurfaceCompareRow(label: lbl, cells: cells)
                }
                if !rows.isEmpty { blocks.append(.compare(title: title, columns: cols, rows: rows)) }
            case "callout":
                if let body = b["body"] as? String {
                    blocks.append(.callout(title: title, body: body, tone: (b["tone"] as? String) ?? "neutral"))
                }
            case "code":
                let lang = (b["language"] as? String) ?? "text"
                let lines: [String]
                if let rawLines = b["lines"] as? [String] {
                    lines = rawLines
                } else if let codeStr = b["code"] as? String {
                    lines = codeStr.components(separatedBy: "\n")
                } else {
                    lines = []
                }
                if !lines.isEmpty {
                    blocks.append(.code(title: title, language: lang, lines: lines))
                }
            case "actions":
                let items: [(label: String, action: String, tone: String)] = (b["items"] as? [[String: Any]] ?? []).compactMap { it in
                    guard let label = it["label"] as? String else { return nil }
                    let action = (it["action"] as? String) ?? label
                    let tone = (it["tone"] as? String) ?? "neutral"
                    return (label: label, action: action, tone: tone)
                }
                if !items.isEmpty {
                    blocks.append(.actions(title: title, items: items))
                }
            default:
                break
            }
        }
        return blocks.isEmpty ? nil : NativeSurfacePayload(subtitle: subtitle, blocks: blocks)
    }

    // MARK: - JSON Parsers for Pending Requests, Diffs & Previews

    private func parsePendingRequest(_ dict: [String: Any]) -> PendingRequestModel? {
        guard let requestId = dict["requestId"] as? String, !requestId.isEmpty else { return nil }
        let kind = (dict["kind"] as? String) ?? "permission"
        let toolName = (dict["toolName"] as? String) ?? "Tool"
        let title = dict["title"] as? String
        let description = dict["description"] as? String
        let blockedPath = dict["blockedPath"] as? String
        let decisionReason = dict["decisionReason"] as? String
        let defaultToNo = (dict["defaultToNo"] as? Bool) ?? false
        let suppressAlwaysAllowRule = (dict["suppressAlwaysAllowRule"] as? Bool) ?? false
        let canCancelTurn = (dict["canCancelTurn"] as? Bool) ?? false
        let ended = (dict["ended"] as? Bool) ?? false
        let revision = dict["revision"] as? String
        let plan = dict["plan"] as? String
        let sessionRule = dict["session"] as? String
        let alwaysRule = dict["always"] as? String

        let inputSummary = summarizeRequestInput(dict["input"] as? [String: Any])

        let questions: [PendingQuestion] = (dict["questions"] as? [[String: Any]] ?? []).compactMap { q in
            guard let qText = q["question"] as? String else { return nil }
            let header = q["header"] as? String
            let multiSelect = (q["multiSelect"] as? Bool) ?? false
            let options: [PendingQuestionOption] = (q["options"] as? [[String: Any]] ?? []).compactMap { o in
                guard let lbl = o["label"] as? String else { return nil }
                return PendingQuestionOption(label: lbl, description: o["description"] as? String)
            }
            return PendingQuestion(question: qText, header: header, multiSelect: multiSelect, options: options)
        }

        return PendingRequestModel(
            id: requestId,
            requestId: requestId,
            kind: kind,
            toolName: toolName,
            title: title,
            description: description,
            blockedPath: blockedPath,
            decisionReason: decisionReason,
            defaultToNo: defaultToNo,
            suppressAlwaysAllowRule: suppressAlwaysAllowRule,
            canCancelTurn: canCancelTurn,
            ended: ended,
            revision: revision,
            plan: plan,
            sessionRule: sessionRule,
            alwaysRule: alwaysRule,
            inputSummary: inputSummary,
            questions: questions
        )
    }

    private func summarizeRequestInput(_ input: [String: Any]?) -> String {
        guard let input, !input.isEmpty else { return "" }
        let priorityKeys = ["command", "cmd", "file_path", "path", "pattern", "url", "description", "query", "prompt"]
        for k in priorityKeys {
            if let s = input[k] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed.count > 260 ? String(trimmed.prefix(259)) + "…" : trimmed
                }
            }
        }
        let pairs = input.keys.sorted().prefix(4).compactMap { k -> String? in
            guard let v = input[k] else { return nil }
            if let s = v as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : "\(k): \(t.prefix(80))"
            }
            if let n = v as? NSNumber {
                return "\(k): \(n)"
            }
            return nil
        }
        let joined = pairs.joined(separator: " · ")
        return joined.count > 260 ? String(joined.prefix(259)) + "…" : joined
    }

    private func parseSessionChanges(_ obj: [String: Any]) -> SessionChangesModel {
        let git = (obj["git"] as? Bool) ?? false
        let branch = obj["branch"] as? String
        let note = obj["note"] as? String
        let files: [ChangedFileModel] = (obj["files"] as? [[String: Any]] ?? []).compactMap { f in
            guard let path = f["path"] as? String else { return nil }
            let oldPath = f["oldPath"] as? String
            let status = (f["status"] as? String) ?? "modified"
            let added = (f["added"] as? Int) ?? 0
            let removed = (f["removed"] as? Int) ?? 0
            let binary = (f["binary"] as? Bool) ?? false
            let tier = f["tier"] as? String
            let hunks: [DiffHunkModel] = (f["hunks"] as? [[String: Any]] ?? []).map { h in
                DiffHunkModel(
                    oldStart: (h["oldStart"] as? Int) ?? 0,
                    oldLines: (h["oldLines"] as? Int) ?? 0,
                    newStart: (h["newStart"] as? Int) ?? 0,
                    newLines: (h["newLines"] as? Int) ?? 0,
                    lines: (h["lines"] as? [String]) ?? []
                )
            }
            return ChangedFileModel(
                path: path,
                oldPath: oldPath,
                status: status,
                hunks: hunks,
                added: added,
                removed: removed,
                binary: binary,
                tier: tier
            )
        }
        return SessionChangesModel(git: git, branch: branch, files: files, note: note)
    }

    private func parsePreviewStatus(_ obj: [String: Any]) -> PreviewStatusModel {
        let enabled = (obj["enabled"] as? Bool) ?? false
        let activePort = obj["activePort"] as? Int
        let origin = obj["origin"] as? String
        let ports: [DetectedPortModel] = (obj["ports"] as? [[String: Any]] ?? []).compactMap { p in
            guard let port = p["port"] as? Int else { return nil }
            let command = (p["command"] as? String) ?? "server"
            let sessionTitle = p["sessionTitle"] as? String
            return DetectedPortModel(port: port, command: command, sessionTitle: sessionTitle)
        }
        return PreviewStatusModel(enabled: enabled, activePort: activePort, origin: origin, ports: ports)
    }

    // MARK: - SSE Event Stream (`/api/events`)

    private func runEventsStreamLoop() async {
        var failCount = 0
        while !Task.isCancelled {
            guard let url = URL(string: "/api/events", relativeTo: baseURL) else { return }
            var req = URLRequest(url: url)
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            applyAuthHeaders(to: &req)

            do {
                let (bytes, resp) = try await session.bytes(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 {
                    DispatchQueue.main.async { [weak self] in
                        guard let s = self?.state else { return }
                        s.connected = false
                        s.needsPairing = true
                        s.statusLabel = "Pairing required (⌘P)"
                        s.populateOfflineFallbackIfEmpty()
                    }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }
                guard status == 200 else {
                    throw URLError(.badServerResponse)
                }
                failCount = 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, let s = self.state else { return }
                    s.connected = true
                    s.needsPairing = false
                    let portPart = self.baseURL.port.map { ":\($0)" } ?? ""
                    s.statusLabel = "Live · \(self.baseURL.host ?? "localhost")\(portPart)"
                    s.markDirty()
                }
                Task { [weak self] in
                    await self?.performFetchStartOptions()
                    await self?.performFetchPreviews()
                }

                try await consumeSSE(bytes: bytes) { [weak self] eventName, payload in
                    self?.handleListEvent(name: eventName, payload: payload)
                }
            } catch {
                failCount += 1
                let currentFails = failCount
                DispatchQueue.main.async { [weak self] in
                    guard let s = self?.state else { return }
                    s.connected = false
                    s.statusLabel = "Demo Mode (offline)"
                    if currentFails >= 1 {
                        s.populateOfflineFallbackIfEmpty()
                    }
                }
            }

            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func handleListEvent(name: String, payload: String) {
        guard let data = payload.data(using: .utf8) else { return }
        if name == "sessions" {
            guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            let parsed = arr.compactMap(parseSessionSummary).sorted { $0.lastActivity > $1.lastActivity }
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                s.sessions = parsed
                if let activeId = s.activeSessionId, let matched = parsed.first(where: { $0.id == activeId }) {
                    if !matched.cwd.isEmpty {
                        s.activeSessionCwd = matched.cwd
                    }
                }
                if s.activeSessionId == nil || !parsed.contains(where: { $0.id == s.activeSessionId }) {
                    let preferred = parsed.first(where: { $0.status == "working" })
                        ?? parsed.first(where: { $0.status == "waiting" })
                        ?? parsed.first
                    if let pick = preferred {
                        self.selectSession(pick.id)
                    }
                }
                s.markDirty()
                self.onAttentionChanged?()
            }
        } else if name == "sessions-delta" {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let upserts = (obj["upsert"] as? [[String: Any]] ?? []).compactMap(parseSessionSummary)
            let removes = Set(obj["remove"] as? [String] ?? [])
            let upsertIds = Set(upserts.map(\.id))
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                var next = s.sessions.filter { !removes.contains($0.id) && !upsertIds.contains($0.id) }
                next.append(contentsOf: upserts)
                next.sort { $0.lastActivity > $1.lastActivity }
                s.sessions = next
                if let activeId = s.activeSessionId, let matched = next.first(where: { $0.id == activeId }), !matched.cwd.isEmpty {
                    s.activeSessionCwd = matched.cwd
                }
                s.markDirty()
                self.onAttentionChanged?()
            }
        } else if name == "space" || name == "spaces" {
            Task { await self.fetchSpaceSnapshot() }
        } else if name == "preview" {
            fetchPreviews()
        }
    }

    private func parseSessionSummary(_ dict: [String: Any]) -> SessionItem? {
        guard let id = dict["id"] as? String else { return nil }
        if dict["archived"] as? Bool == true { return nil }
        let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Untitled Session"
        let projectObj = dict["project"] as? [String: Any]
        let projectName = (projectObj?["name"] as? String) ?? "workspace"
        let cwd = (dict["cwd"] as? String) ?? (projectObj?["path"] as? String) ?? ""
        let backend = (dict["backend"] as? String) ?? "claude"
        let status = (dict["status"] as? String) ?? "idle"
        let attention = dict["attention"] as? String
        let outcome = dict["outcome"] as? String
        let glance = dict["glance"] as? String
        let lastActivity = (dict["lastActivity"] as? Double) ?? 0
        let pendingCount = (dict["pendingCount"] as? Int) ?? 0
        return SessionItem(
            id: id, title: title, projectName: projectName, cwd: cwd, backend: backend,
            status: status, attention: attention, outcome: outcome, glance: glance,
            lastActivity: lastActivity, pendingCount: pendingCount
        )
    }

    // MARK: - Conversation SSE Stream (`/api/sessions/:id/stream`)

    private func runConversationStreamLoop(sessionId: String) async {
        while !Task.isCancelled {
            guard let encodedId = Self.encodePathSegment(sessionId),
                  let url = URL(string: "/api/sessions/\(encodedId)/stream", relativeTo: baseURL) else { return }

            var req = URLRequest(url: url)
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            applyAuthHeaders(to: &req)

            do {
                let (bytes, resp) = try await session.bytes(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }

                try await consumeSSE(bytes: bytes) { [weak self] eventName, payload in
                    if eventName == "conversation" {
                        self?.handleConversationEvent(sessionId: sessionId, payload: payload)
                    }
                }
            } catch {
                if Task.isCancelled { break }
            }

            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func handleConversationEvent(sessionId: String, payload: String) {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        if type == "reset" {
            let rawEntries = (obj["entries"] as? [[String: Any]] ?? [])
            let streamId = obj["stream"] as? String
            let rawCursor = obj["cursor"] as? String
            let cursor = (rawCursor?.isEmpty == false) ? rawCursor : nil
            var inlineVis: (title: String, html: String)? = nil
            var toolOutputs: [String: String] = [:]
            let parsed = rawEntries.compactMap { raw -> ChatEntry? in
                if let (tid, outText) = parseToolResult(raw) {
                    toolOutputs[tid] = outText
                }
                if let text = raw["text"] as? String, let extracted = extractInlineVisual(from: text) {
                    inlineVis = extracted
                }
                return parseEntry(raw)
            }
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state, s.activeSessionId == sessionId else { return }
                s.currentStreamId = streamId
                s.earlierCursor = cursor
                s.loadingEarlier = false
                s.entries = Array(parsed.suffix(2500))
                s.toolOutputsById = toolOutputs
                if let vis = inlineVis {
                    s.inlineVisualHTML = vis
                    s.onWebContentChanged?()
                }
                s.markDirty()
            }
        } else if type == "append" {
            let rawEntries = (obj["entries"] as? [[String: Any]] ?? [])
            var inlineVis: (title: String, html: String)? = nil
            var toolOutputs: [String: String] = [:]
            let parsed = rawEntries.compactMap { raw -> ChatEntry? in
                if let (tid, outText) = parseToolResult(raw) {
                    toolOutputs[tid] = outText
                }
                if let text = raw["text"] as? String, let extracted = extractInlineVisual(from: text) {
                    inlineVis = extracted
                }
                return parseEntry(raw)
            }
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state, s.activeSessionId == sessionId else { return }
                var changed = false
                if !toolOutputs.isEmpty {
                    for (tid, outText) in toolOutputs {
                        s.toolOutputsById[tid] = outText
                    }
                    changed = true
                }
                let existing = Set(s.entries.map(\.id))
                let fresh = parsed.filter { !existing.contains($0.id) }
                if !fresh.isEmpty {
                    let freshUserTexts = Set(fresh.filter { $0.kind == "user" }.map(\.text))
                    s.entries.removeAll { $0.id.hasPrefix("opt-") && freshUserTexts.contains($0.text) }
                    s.entries.append(contentsOf: fresh)
                    if s.entries.count > 2500 {
                        s.entries.removeFirst(s.entries.count - 2500)
                    }
                    if let vis = inlineVis {
                        s.inlineVisualHTML = vis
                        s.onWebContentChanged?()
                    }
                    changed = true
                }
                if changed {
                    s.markDirty()
                }
            }
        } else if type == "live" {
            let live = obj["live"] as? [String: Any]
            let phase = (live?["phase"] as? String) ?? "idle"
            let partialObj = live?["partial"] as? [String: Any]
            let partialText = (partialObj?["thinking"] as? Bool == true) ? nil : (partialObj?["text"] as? String)
            let rawPending = live?["pending"] as? [[String: Any]] ?? []
            let pendingModels = rawPending.compactMap(parsePendingRequest)
            let tools = (live?["activeTools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let settingsObj = live?["settings"] as? [String: Any]
            let permissionMode = (live?["permissionMode"] as? String) ?? (settingsObj?["permissionMode"] as? String)

            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state, s.activeSessionId == sessionId else { return }
                let wasWorking = (s.livePhase == "working")
                s.livePhase = phase
                s.livePartialText = partialText
                s.pendingRequests = pendingModels
                s.livePendingCount = pendingModels.count
                s.activeToolNames = tools
                if let pm = permissionMode, !pm.isEmpty {
                    s.activePermissionMode = pm
                }
                // Prune draft answers for resolved requests
                let activeReqIds = Set(pendingModels.map(\.requestId))
                s.questionDraftAnswers = s.questionDraftAnswers.filter { activeReqIds.contains($0.key) }
                s.markDirty()
                self.onAttentionChanged?()

                if wasWorking && phase != "working" {
                    self.fetchChanges(sessionId: sessionId)
                }
            }
        }
    }

    private func parseEntry(_ dict: [String: Any]) -> ChatEntry? {
        guard let id = dict["id"] as? String, let kind = dict["kind"] as? String else { return nil }
        switch kind {
        case "user":
            let text = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let imageKeys = (dict["imageKeys"] as? [String] ?? []).filter { !$0.isEmpty }
            guard !text.isEmpty || !imageKeys.isEmpty else { return nil }
            return ChatEntry(id: id, kind: "user", text: text, toolName: nil, isError: false, imageKeys: imageKeys)
        case "assistant":
            let raw = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            return ChatEntry(id: id, kind: "assistant", text: raw, toolName: nil, isError: false)
        case "tool-use":
            let name = dict["name"] as? String ?? "Tool"
            let toolUseId = (dict["toolUseId"] as? String) ?? (dict["tool_use_id"] as? String) ?? id
            let input = dict["input"] as? [String: Any]
            let summary = (input?["description"] as? String)
                ?? (input?["command"] as? String)
                ?? (input?["file_path"] as? String).map { ($0 as NSString).lastPathComponent }
                ?? (input?["pattern"] as? String)
                ?? ""
            let label = summary.isEmpty ? name : "\(name) · \(summary)"
            return ChatEntry(id: id, kind: "tool", text: label, toolName: name, isError: false, toolUseId: toolUseId)
        case "tool-result", "tool_result":
            let imageKeys = (dict["imageKeys"] as? [String] ?? []).filter { !$0.isEmpty }
            guard !imageKeys.isEmpty else { return nil }
            return ChatEntry(id: id, kind: "assistant", text: "", toolName: nil, isError: false, imageKeys: imageKeys)
        case "notice":
            let text = dict["text"] as? String ?? ""
            let isErr = (dict["tone"] as? String) == "error"
            return ChatEntry(id: id, kind: "notice", text: text, toolName: nil, isError: isErr)
        default:
            return nil
        }
    }

    private func parseToolResult(_ dict: [String: Any]) -> (toolUseId: String, text: String)? {
        guard let kind = dict["kind"] as? String, kind == "tool-result" || kind == "tool_result" else { return nil }
        guard let toolUseId = (dict["toolUseId"] as? String) ?? (dict["tool_use_id"] as? String), !toolUseId.isEmpty else {
            return nil
        }
        let text = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let capped = text.count > 4000 ? String(text.prefix(4000)) + "\n…" : text
        return (toolUseId, capped)
    }

    /// Extracts fenced ` ```superspace-ui title="..." ... ``` ` HTML blocks so Chromium OSR renders them live.
    private func extractInlineVisual(from text: String) -> (title: String, html: String)? {
        guard let startRange = text.range(of: "```superspace-ui") else { return nil }
        let afterFence = text[startRange.upperBound...]
        guard let newlineIdx = afterFence.firstIndex(of: "\n") else { return nil }
        let headerLine = String(afterFence[..<newlineIdx])
        let bodyAfterHeader = afterFence[afterFence.index(after: newlineIdx)...]
        guard let closeRange = bodyAfterHeader.range(of: "```") else { return nil }
        let htmlBody = String(bodyAfterHeader[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !htmlBody.isEmpty else { return nil }

        var title = "Live Visual Artifact"
        if let tRange = headerLine.range(of: "title=\"") {
            let rest = headerLine[tRange.upperBound...]
            if let endQuote = rest.firstIndex(of: "\"") {
                title = String(rest[..<endQuote])
            }
        }
        return (title, htmlBody)
    }

    /// Byte-level SSE parser preserving empty-line event delimiters (`URLSession.AsyncBytes.lines` drops blank lines!).
    private func consumeSSE(
        bytes: URLSession.AsyncBytes,
        onEvent: (String, String) -> Void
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
                        onEvent(eventName, dataLines.joined(separator: "\n"))
                        dataLines.removeAll(keepingCapacity: true)
                    }
                    eventName = "message"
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
