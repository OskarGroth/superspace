import Foundation
import CryptoKit
import Darwin

/// Strictly rejects ALL network traffic when `SuperspaceClient` runs in `offlineOnly` mode (e.g. `--verify-ax`).
private final class OfflineBlockingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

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

/// Active human-issued Embodied Desktop grant returned by `POST /api/desktop/grants` and `GET /api/desktop/status`.
public struct DesktopGrantInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let deviceId: String
    public let posture: String
    public let appName: String
    public let bundleId: String?
    public let pid: Int32?
    public let windowId: UInt32?
    public let expiresAtMs: Int64
    public let revokedAtMs: Int64?

    public init(
        id: String,
        sessionId: String,
        deviceId: String,
        posture: String,
        appName: String,
        bundleId: String? = nil,
        pid: Int32? = nil,
        windowId: UInt32? = nil,
        expiresAtMs: Int64,
        revokedAtMs: Int64? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.deviceId = deviceId
        self.posture = posture
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.windowId = windowId
        self.expiresAtMs = expiresAtMs
        self.revokedAtMs = revokedAtMs
    }

    public func isActive(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)) -> Bool {
        revokedAtMs == nil && expiresAtMs > nowMs
    }

    public static func fromJSON(_ dict: [String: Any]) -> DesktopGrantInfo? {
        guard let id = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty,
              let posture = (dict["posture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !posture.isEmpty else {
            return nil
        }
        let sessionId = (dict["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let deviceId = (dict["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let appName = (dict["appName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Desktop"
        let rawBundle = (dict["bundleId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleId = (rawBundle?.isEmpty == false) ? rawBundle : nil

        let pid: Int32? = (dict["pid"] as? NSNumber).flatMap { num in
            let v = num.int64Value
            return (v > 0 && v <= Int64(Int32.max)) ? Int32(v) : nil
        }
        let windowId: UInt32? = (dict["windowId"] as? NSNumber).flatMap { num in
            let v = num.int64Value
            return (v > 0 && v <= Int64(UInt32.max)) ? UInt32(v) : nil
        }
        let expiresAtMs: Int64 = (dict["expiresAt"] as? NSNumber)?.int64Value ?? 0
        let revokedAtMs: Int64? = (dict["revokedAt"] as? NSNumber)?.int64Value

        return DesktopGrantInfo(
            id: id,
            sessionId: sessionId,
            deviceId: deviceId,
            posture: posture,
            appName: appName,
            bundleId: bundleId,
            pid: pid,
            windowId: windowId,
            expiresAtMs: expiresAtMs,
            revokedAtMs: revokedAtMs
        )
    }
}

/// Host response for `GET /api/desktop/status?sessionId=...`.
public struct DesktopStatusInfo: Equatable, Sendable {
    public let connected: Bool
    public let grants: [DesktopGrantInfo]

    public init(connected: Bool, grants: [DesktopGrantInfo]) {
        self.connected = connected
        self.grants = grants
    }

    /// Selects the highest-priority currently active grant scoped strictly to `deviceId` (when provided),
    /// preferring grants for `preferredSessionId` first, then posture (`desktop` > `app` > `guide`), then latest expiry.
    public func primaryActiveGrant(
        forDeviceId deviceId: String? = nil,
        preferredSessionId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) -> DesktopGrantInfo? {
        let requiredDevice = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredSid = preferredSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let active = grants.filter { grant in
            guard grant.isActive(nowMs: nowMs) else { return false }
            if let requiredDevice, !requiredDevice.isEmpty {
                return grant.deviceId == requiredDevice
            }
            return true
        }
        return active.max { lhs, rhs in
            if let preferredSid, !preferredSid.isEmpty {
                let lMatches = (lhs.sessionId == preferredSid)
                let rMatches = (rhs.sessionId == preferredSid)
                if lMatches != rMatches { return !lMatches && rMatches }
            }
            let rank: (String) -> Int = { posture in
                switch posture.lowercased() {
                case "desktop": return 3
                case "app": return 2
                case "guide": return 1
                default: return 0
                }
            }
            let lr = rank(lhs.posture)
            let rr = rank(rhs.posture)
            if lr != rr { return lr < rr }
            return lhs.expiresAtMs < rhs.expiresAtMs
        }
    }
}

/// Error type returned by `SuperspaceClient.createDesktopGrant`.
public enum DesktopGrantClientError: Error, LocalizedError, Equatable, Sendable {
    case invalidRequest(String)
    case hostOriginMismatch
    case cancelled
    case serverError(status: Int, message: String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRequest(let msg): return msg
        case .hostOriginMismatch: return "Host changed before grant could be issued."
        case .cancelled: return "Grant request cancelled."
        case .serverError(_, let msg): return msg
        case .networkError(let msg): return "Could not reach Superspace host: \(msg)"
        }
    }
}

/// Durable per-session outbox record preserving a stable `clientId`, pre-send server entry snapshot,
/// and delivery confirmation across retries, SSE reconnects, and app restarts.
public struct OutboxMessage: Identifiable, Equatable, Sendable, Codable {
    public enum DeliveryStatus: Equatable, Sendable, Codable {
        case sending
        case failed(String)

        private enum CodingKeys: String, CodingKey {
            case kind
            case reason
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try c.decode(String.self, forKey: .kind)
            if kind == "failed" {
                let reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
                self = .failed(reason)
            } else {
                self = .sending
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .sending:
                try c.encode("sending", forKey: .kind)
            case .failed(let reason):
                try c.encode("failed", forKey: .kind)
                try c.encode(reason, forKey: .reason)
            }
        }
    }

    private struct PersistedAttachment: Codable {
        let id: String
        let name: String
        let mimeType: String
        let base64Data: String
        let byteSize: Int
        let pixelWidth: Int
        let pixelHeight: Int
        let isImage: Bool

        init(from attachment: PendingAttachment) {
            self.id = attachment.id
            self.name = attachment.name
            self.mimeType = attachment.mimeType
            self.base64Data = attachment.base64Data
            self.byteSize = attachment.byteSize
            self.pixelWidth = attachment.pixelWidth
            self.pixelHeight = attachment.pixelHeight
            self.isImage = attachment.isImage
        }

        func toPendingAttachment() -> PendingAttachment {
            let raw = Data(base64Encoded: base64Data) ?? Data()
            return PendingAttachment(
                id: id,
                name: name,
                mimeType: mimeType,
                rawData: raw,
                base64Data: base64Data,
                byteSize: byteSize > 0 ? byteSize : raw.count,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                isImage: isImage
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case clientId
        case sessionId
        case text
        case attachments
        case status
        case createdAt
        case preSendServerEntryIds
        case postConfirmed
        case voicePrompt
        case voiceMode
        case interruptedAfterSpoken
    }

    public var id: String { clientId }
    public let clientId: String
    public let sessionId: String
    public let text: String
    public let attachments: [PendingAttachment]
    public var status: DeliveryStatus
    public let createdAt: Date
    public var preSendServerEntryIds: Set<String>
    public var postConfirmed: Bool
    public let voicePrompt: Bool
    public let voiceMode: Bool
    public let interruptedAfterSpoken: String?

    public init(
        clientId: String,
        sessionId: String,
        text: String,
        attachments: [PendingAttachment] = [],
        status: DeliveryStatus = .sending,
        createdAt: Date = Date(),
        preSendServerEntryIds: Set<String> = [],
        postConfirmed: Bool = false,
        voicePrompt: Bool = false,
        voiceMode: Bool = false,
        interruptedAfterSpoken: String? = nil
    ) {
        self.clientId = clientId
        self.sessionId = sessionId
        self.text = text
        self.attachments = attachments
        self.status = status
        self.createdAt = createdAt
        self.preSendServerEntryIds = preSendServerEntryIds
        self.postConfirmed = postConfirmed
        self.voicePrompt = voicePrompt
        self.voiceMode = voiceMode
        self.interruptedAfterSpoken = interruptedAfterSpoken
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.clientId = try c.decode(String.self, forKey: .clientId)
        self.sessionId = try c.decode(String.self, forKey: .sessionId)
        self.text = try c.decode(String.self, forKey: .text)
        let persisted = try c.decodeIfPresent([PersistedAttachment].self, forKey: .attachments) ?? []
        self.attachments = persisted.map { $0.toPendingAttachment() }
        self.status = try c.decode(DeliveryStatus.self, forKey: .status)
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.preSendServerEntryIds = try c.decodeIfPresent(Set<String>.self, forKey: .preSendServerEntryIds) ?? []
        self.postConfirmed = try c.decodeIfPresent(Bool.self, forKey: .postConfirmed) ?? false
        self.voicePrompt = try c.decodeIfPresent(Bool.self, forKey: .voicePrompt) ?? false
        self.voiceMode = try c.decodeIfPresent(Bool.self, forKey: .voiceMode) ?? false
        self.interruptedAfterSpoken = try c.decodeIfPresent(String.self, forKey: .interruptedAfterSpoken)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(clientId, forKey: .clientId)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(text, forKey: .text)
        try c.encode(attachments.map(PersistedAttachment.init(from:)), forKey: .attachments)
        try c.encode(status, forKey: .status)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(preSendServerEntryIds, forKey: .preSendServerEntryIds)
        try c.encode(postConfirmed, forKey: .postConfirmed)
        try c.encode(voicePrompt, forKey: .voicePrompt)
        if voiceMode {
            try c.encode(voiceMode, forKey: .voiceMode)
        }
        if let interruptedAfterSpoken, !interruptedAfterSpoken.isEmpty {
            try c.encode(interruptedAfterSpoken, forKey: .interruptedAfterSpoken)
        }
    }

    public var optimisticDisplayText: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return attachments.map { "[\($0.name)]" }.joined(separator: " ")
    }

    public func toChatEntry() -> ChatEntry {
        let base = optimisticDisplayText
        switch status {
        case .sending:
            return ChatEntry(
                id: "outbox-\(clientId)",
                kind: "user",
                text: base,
                toolName: nil,
                isError: false
            )
        case .failed(let reason):
            let detail = reason.isEmpty ? "" : " (\(reason))"
            return ChatEntry(
                id: "outbox-\(clientId)",
                kind: "user",
                text: "[Not sent — tap ⌘R / retry\(detail)] \(base)",
                toolName: nil,
                isError: true
            )
        }
    }
}

/// Durable on-disk envelope storing both unreconciled per-session outbox items and
/// per-session confirmed server entry IDs so 1-to-1 echo reconciliation survives full restarts.
public struct PersistedOutboxEnvelope: Equatable, Sendable, Codable {
    public let outboxBySession: [String: [OutboxMessage]]
    public let confirmedEntryIdsBySession: [String: Set<String>]

    public init(
        outboxBySession: [String: [OutboxMessage]] = [:],
        confirmedEntryIdsBySession: [String: Set<String>] = [:]
    ) {
        self.outboxBySession = outboxBySession
        self.confirmedEntryIdsBySession = confirmedEntryIdsBySession
    }
}

/// Host-relayed presentation action targeted at a connected client Mac (e.g. `present_client_app`).
public struct ClientActionEvent: Equatable, Sendable {
    public let actionId: String
    public let deviceId: String
    public let action: String
    public let appName: String
    public let focus: Bool
    public let sessionId: String?

    public init(
        actionId: String,
        deviceId: String,
        action: String,
        appName: String,
        focus: Bool,
        sessionId: String? = nil
    ) {
        self.actionId = actionId
        self.deviceId = deviceId
        self.action = action
        self.appName = appName
        self.focus = focus
        self.sessionId = sessionId
    }
}

/// Host-committed agent-authored spoken brief for a completed turn (pure presentation data).
public struct VoiceBriefEvent: Identifiable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let turnKey: String
    public let text: String
    public let voiceRequested: Bool
    public let targetDeviceId: String?
    public let inputClientId: String?
    public let replyDigest: String?
    public let turnStartedAt: Double
    public let turnAt: Double
    public let createdAt: Double

    public init(
        id: String,
        sessionId: String,
        turnKey: String,
        text: String,
        voiceRequested: Bool,
        targetDeviceId: String? = nil,
        inputClientId: String? = nil,
        replyDigest: String? = nil,
        turnStartedAt: Double = 0,
        turnAt: Double = 0,
        createdAt: Double = 0
    ) {
        self.id = id
        self.sessionId = sessionId
        self.turnKey = turnKey
        self.text = text
        self.voiceRequested = voiceRequested
        self.targetDeviceId = targetDeviceId
        self.inputClientId = inputClientId
        self.replyDigest = replyDigest
        self.turnStartedAt = turnStartedAt
        self.turnAt = turnAt
        self.createdAt = createdAt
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
    public let stateDir: String?
    internal weak var state: WorkspaceState?

    /// Thread-safe accessor for the configured host URL (updatable at runtime via `switchHostAndPair`).
    public var baseURL: URL {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _baseURL
    }

    /// Thread-safe accessor for the configured host URL.
    public var currentHostURL: URL { baseURL }

    /// Optional hook called on the main queue when `activatePreview(port:)` returns a live preview origin.
    public var onPreviewOriginActivated: ((String) -> Void)?

    /// Optional hook called on the main queue whenever sessions or pending approvals update.
    public var onAttentionChanged: (() -> Void)?
    public var onSpaceArtifactsUpdated: ((String?) -> Void)?
    public var onSessionChangesUpdated: ((String, SessionChangesModel) -> Void)?
    public var onSessionFilesUpdated: (() -> Void)?

    /// Optional hook called on the main queue when `/api/sessions` SSE connects or reconnects.
    public var onSessionsConnected: (() -> Void)?

    /// Optional hook called on the main queue when the host relays a `client_action` event (e.g. `present_app`).
    public var onClientAction: ((ClientActionEvent) -> Void)?

    /// Optional hook called on the main queue when the host commits a turn-bound `voice_brief` on clean turn completion.
    public var onVoiceBrief: ((VoiceBriefEvent) -> Void)?

    /// Optional hook called on the main queue when a session's `live` SSE state updates (`isBaseline == true` on initial connect/reconnect).
    public var onLiveStateUpdated: ((_ sessionId: String, _ isBaseline: Bool) -> Void)?
    public var onAssistantEntriesAppended: ((_ sessionId: String, _ newAssistantEntries: [ChatEntry]) -> Void)?

    /// Optional hook called on the main queue when a brand-new or untitled session receives its first user prompt,
    /// carrying the host generation captured at send/create time so host switches never rename a session on a new host.
    public var onAutoTitleCandidate: ((_ sessionId: String, _ firstPrompt: String, _ currentTitle: String?, _ expectedHostGen: UInt64) -> Void)?

    /// Stable client device ID advertised via `X-Superspace-Device-Id` on prompts and heartbeats.
    public var clientDeviceId: String? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _clientDeviceId
        }
        set {
            stateLock.lock()
            _clientDeviceId = newValue
            stateLock.unlock()
        }
    }

    internal let stateLock = NSLock()
    private let outboxPersistQueue = DispatchQueue(label: "dev.superspace.outbox-persist", qos: .utility)
    private var _baseURL: URL
    private var _clientDeviceId: String?
    private var _session: URLSession
    private var _redirectDelegate: SameOriginRedirectDelegate
    private var _sessionInvalidated: Bool = false
    private var _verifiedSecret: String?
    private var _streamedSessionId: String?
    internal var _activeSessionId: String?
    private var _firstSessionId: String?
    private var _allowDemoFallback: Bool = false
    private var _endedRequestIds: Set<String> = []
    private var _needsLiveBaselineForSession: String? = nil
    internal var sessionSelectionGen: UInt64 = 0
    private var orchestrationFetchGen: UInt64 = 0
    internal var flowFetchGen: UInt64 = 0
    internal var lastAppliedFlowFetchGen: UInt64 = 0
    internal var routinesFetchGen: UInt64 = 0
    internal var lastAppliedRoutinesFetchGen: UInt64 = 0
    internal var routineRunsFetchSeq: UInt64 = 0
    internal var lastAppliedRoutineRunsFetchGenById: [String: UInt64] = [:]
    internal var mentionsFetchGen: UInt64 = 0
    internal var lastAppliedMentionsFetchGenBySession: [String: UInt64] = [:]
    internal var mentionsMutationGenBySession: [String: UInt64] = [:]
    internal var mentionsInFlightRefreshBySession: [String: Task<Void, Never>] = [:]
    internal var mentionsNeedsTrailingRefreshBySession: Set<String> = []
    internal var workWithDoneFetchGen: UInt64 = 0
    internal var lastAppliedWorkWithDoneFetchGen: UInt64 = 0
    internal var hostSwitchGen: UInt64 = 0
    internal var reviewForwardInfoGen: UInt64 = 0
    internal var reviewForwardSendGen: UInt64 = 0
    internal var inFlightCouncilSessionIds: Set<String> = []
    internal var inFlightThreadSwitchSessionIds: Set<String> = []
    internal var flowDebounceTask: Task<Void, Never>?
    internal var routinesDebounceTask: Task<Void, Never>?
    internal var mentionsDebounceTask: Task<Void, Never>?
    private var sessionFilesFetchGen: UInt64 = 0
    private var filePreviewFetchGen: UInt64 = 0
    private var changesFetchGen: UInt64 = 0
    private var activeChangesSource: WorkspaceState.SessionDiffSource = .workingTree
    private var sessionFilesDebounceTask: Task<Void, Never>?
    private var outboxBySession: [String: [OutboxMessage]] = [:]
    private var confirmedServerEntryIdsBySession: [String: Set<String>] = [:]

    /// Explicitly gates synthetic offline demo sessions, fake approvals, and fake replies.
    /// Defaults to `false` in daily-driver runs; auto-enabled ONLY when CLI arguments include
    /// `--benchmark`, `--capture-dir`, `--record-demo`, `--demo`, or `--demo-approval`.
    public var allowDemoFallback: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _allowDemoFallback
        }
        set {
            stateLock.lock()
            _allowDemoFallback = newValue
            stateLock.unlock()
        }
    }

    /// Thread-safe read of the client's currently selected active session ID.
    public var currentActiveSessionId: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activeSessionId
    }

    /// Returns true ONLY when explicit benchmark, capture, verification, or demo CLI flags are present.
    public static func cliRequestsDemoMode(arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        let demoFlags: Set<String> = ["--benchmark", "--verify-ax", "--capture-dir", "--record-demo", "--demo", "--demo-approval"]
        return arguments.contains { arg in
            demoFlags.contains(arg) ||
            arg.hasPrefix("--capture-dir=") ||
            arg.hasPrefix("--record-demo=") ||
            arg.hasPrefix("--benchmark=")
        }
    }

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
    private var optimisticStartingToken: UInt64 = 0

    /// Thread-safe active `URLSession`, automatically recreated if previously invalidated by `stop()`.
    internal var session: URLSession {
        ensureActiveSession()
    }

    @discardableResult
    private func ensureActiveSession() -> URLSession {
        stateLock.lock()
        defer { stateLock.unlock() }
        if _sessionInvalidated {
            let origin = Self.canonicalOrigin(for: _baseURL)
            let (newSession, newDelegate) = Self.makeURLSession(allowedOrigin: origin, offlineOnly: offlineOnly)
            _session = newSession
            _redirectDelegate = newDelegate
            _sessionInvalidated = false
        }
        return _session
    }

    private static func makeURLSession(allowedOrigin: String, offlineOnly: Bool = false) -> (URLSession, SameOriginRedirectDelegate) {
        let del = SameOriginRedirectDelegate(allowedOrigin: allowedOrigin)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieAcceptPolicy = .never
        if offlineOnly {
            cfg.protocolClasses = [OfflineBlockingURLProtocol.self]
        }
        return (URLSession(configuration: cfg, delegate: del, delegateQueue: nil), del)
    }

    private static func canonicalOrigin(for url: URL) -> String {
        let scheme = (url.scheme ?? "http").lowercased()
        let host = (url.host ?? "localhost").lowercased()
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// Strictly escapes `/`, `:`, `?`, `#`, `%`, `&` when embedding sessionIds or requestIds in URL paths,
    /// and rejects empty or dot-segment traversal strings (`.` / `..`).
    private static let pathSegmentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:?#%&"))

    internal static func encodePathSegment(_ raw: String) -> String? {
        guard !raw.isEmpty, raw != ".", raw != ".." else { return nil }
        return raw.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed)
    }

    private static func isRealTailnetHost(_ host: String) -> Bool {
        let h = host.lowercased()
        guard h.count > 7, h.hasSuffix(".ts.net"), !h.hasSuffix("..ts.net"), !h.hasPrefix(".") else {
            return false
        }
        let labels = h.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 3 else { return false }
        for label in labels {
            guard !label.isEmpty, !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            guard label.unicodeScalars.allSatisfy({
                ($0.value >= 97 && $0.value <= 122) || // a-z
                ($0.value >= 48 && $0.value <= 57) ||  // 0-9
                $0.value == 45                         // -
            }) else { return false }
        }
        return true
    }

    /// Normalizes a user-supplied host URL (auto-prepending `https://` for `*.ts.net` and `http://` for
    /// `localhost` / `127.0.0.1` when the scheme is omitted) and strictly enforces AGENTS.md origin policy:
    /// ONLY `http://localhost:*`, `http://127.0.0.1:*`, or `https://<label>.ts.net`.
    public static func normalizeAndValidateHostURL(_ raw: String) -> URL? {
        validateHostURLWithError(raw).url
    }

    private static func validateHostURLWithError(_ raw: String) -> (url: URL?, error: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (nil, "Enter a host URL")
        }

        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            // Strip any path, query, or fragment to inspect the bare host[:port]
            let authority = trimmed.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first.map(String.init) ?? trimmed
            let hostOnly = authority.split(separator: ":", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
            if hostOnly == "localhost" || hostOnly == "127.0.0.1" {
                candidate = "http://\(trimmed)"
            } else if isRealTailnetHost(hostOnly) {
                candidate = "https://\(trimmed)"
            } else {
                return (nil, "Only localhost, 127.0.0.1, or Tailscale (*.ts.net) hosts are allowed")
            }
        }

        guard let comps = URLComponents(string: candidate),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(),
              !host.isEmpty else {
            return (nil, "Invalid host URL")
        }
        guard comps.user == nil && comps.password == nil else {
            return (nil, "Host URL must not contain credentials")
        }
        if scheme == "http" && isRealTailnetHost(host) {
            return (nil, "Tailscale (*.ts.net) hosts must use https://")
        }
        let isLocal = scheme == "http" && (host == "localhost" || host == "127.0.0.1")
        let isTailnet = scheme == "https" && isRealTailnetHost(host)
        guard isLocal || isTailnet else {
            return (nil, "Only http://localhost, http://127.0.0.1, or https://*.ts.net hosts are allowed")
        }

        var originComps = URLComponents()
        originComps.scheme = scheme
        originComps.host = host
        originComps.port = comps.port
        guard let normalized = originComps.url else {
            return (nil, "Invalid host URL")
        }
        return (normalized, nil)
    }

    public init(baseURL: URL, stateDir: String?, state: WorkspaceState, offlineOnly: Bool = false) throws {
        guard let host = baseURL.host?.lowercased(), let scheme = baseURL.scheme?.lowercased() else {
            throw NSError(domain: "SuperspaceClient", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid host URL"])
        }
        let isLocal = scheme == "http" && (host == "localhost" || host == "127.0.0.1")
        let isTailnet = scheme == "https" && Self.isRealTailnetHost(host)
        guard isLocal || isTailnet else {
            throw NSError(domain: "SuperspaceClient", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Superspace only connects to localhost or Tailscale (.ts.net)"
            ])
        }

        let origin = Self.canonicalOrigin(for: baseURL)
        let (initialSession, initialDelegate) = Self.makeURLSession(allowedOrigin: origin, offlineOnly: offlineOnly)

        self._baseURL = baseURL
        self._session = initialSession
        self._redirectDelegate = initialDelegate
        let trimmedStateDir = stateDir?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.stateDir = (trimmedStateDir?.isEmpty == false) ? trimmedStateDir : nil
        self.state = state
        self.offlineOnly = offlineOnly
        self._allowDemoFallback = offlineOnly || Self.cliRequestsDemoMode()
        if Thread.isMainThread {
            self._activeSessionId = state.activeSessionId
            self._firstSessionId = state.sessions.first?.id
        }

        if !self._allowDemoFallback && !offlineOnly {
            let loaded = Self.loadPersistedOutboxEnvelope(from: Self.outboxStoreURL(forOrigin: origin, stateDir: self.stateDir))
            self.outboxBySession = loaded.outboxBySession
            self.confirmedServerEntryIdsBySession = loaded.confirmedEntryIdsBySession
        }
    }

    public var originString: String {
        Self.canonicalOrigin(for: baseURL)
    }

    public var isTailnetHost: Bool {
        let current = baseURL
        guard let host = current.host, let scheme = current.scheme?.lowercased() else { return false }
        return scheme == "https" && Self.isRealTailnetHost(host)
    }

    /// Thread-safe read of the verified host pairing secret (used by `RemoteTerminalClient`).
    public func currentVerifiedSecret() -> String? {
        verifiedSecret
    }

    /// When `true` (e.g. `--verify-ax` or offline unit harnesses), strictly forbids ALL network requests and persisted outbox loads.
    public var offlineOnly: Bool = false
    /// When `false` (default on iOS), pairing/installation secrets are NEVER written to plaintext `hosts.json` on disk;
    /// callers supply Keychain-backed `secretStoreLoad` / `secretStoreSave` hooks instead.
    #if os(iOS)
    public var persistSecretsToDisk: Bool = false
    #else
    public var persistSecretsToDisk: Bool = true
    #endif
    /// Optional platform secure-storage lookup (e.g. iOS Keychain) keyed by canonical host origin.
    public var secretStoreLoad: ((_ origin: String) -> String?)?
    /// Optional platform secure-storage writer (e.g. iOS Keychain) keyed by canonical host origin.
    public var secretStoreSave: ((_ origin: String, _ key: String) -> Void)?
    /// Counter of network requests attempted while running (asserted `== 0` in `--verify-ax`).
    private var _scheduledNetworkRequestCount: Int = 0
    public var scheduledNetworkRequestCount: Int {
        stateLock.withLock { _scheduledNetworkRequestCount }
    }
    private func recordScheduledNetworkRequest() {
        stateLock.withLock { _scheduledNetworkRequestCount += 1 }
    }

    public func start(initialPairCode: String? = nil) {
        guard !offlineOnly else { return }
        _ = ensureActiveSession()
        startStreams(initialPairCode: initialPairCode, skipInitialVerify: false)
    }

    private func startStreams(initialPairCode: String?, skipInitialVerify: Bool) {
        stateLock.lock()
        let prevEvents = eventsTask
        let prevSpaces = spacesTask
        let allowDemo = _allowDemoFallback
        let expectedHostGen = hostSwitchGen
        eventsTask = nil
        spacesTask = nil
        stateLock.unlock()
        prevEvents?.cancel()
        prevSpaces?.cancel()

        if !offlineOnly && !allowDemo {
            let markInitialLoading = { [weak self] in
                guard let self, self.currentHostSwitchGen == expectedHostGen, let s = self.state else { return }
                if s.sessions.isEmpty && s.entries.isEmpty && !s.needsPairing {
                    s.loadingInitialSessions = true
                }
            }
            if Thread.isMainThread {
                markInitialLoading()
            } else {
                DispatchQueue.main.async(execute: markInitialLoading)
            }
        }

        let task = Task { [weak self] in
            guard let self else { return }
            if let code = initialPairCode, !code.isEmpty {
                _ = await self.pairWithCode(code)
            } else if !skipInitialVerify {
                await self.verifyPairingSecret()
            }
            async let opts: () = self.performFetchStartOptions()
            async let quota: () = self.performFetchQuota()
            async let prevs: () = self.performFetchPreviews()
            async let wsEnv: () = self.fetchWorkspaceEnvironment()
            async let ev: () = self.runEventsStreamLoop()
            async let sp: () = self.runSpacesRefreshLoop()
            _ = await (opts, quota, prevs, wsEnv, ev, sp)
        }
        stateLock.lock()
        eventsTask = task
        stateLock.unlock()
    }

    public func stop() {
        let oldSession: URLSession
        let prevEvents: Task<Void, Never>?
        let prevSession: Task<Void, Never>?
        let prevSpaces: Task<Void, Never>?
        let prevFlowDebounce: Task<Void, Never>?
        let prevSessionFilesDebounce: Task<Void, Never>?
        stateLock.lock()
        sessionSelectionGen &+= 1
        sessionFilesFetchGen &+= 1
        filePreviewFetchGen &+= 1
        changesFetchGen &+= 1
        activeChangesSource = .workingTree
        prevEvents = eventsTask
        prevSession = sessionStreamTask
        prevSpaces = spacesTask
        prevFlowDebounce = flowDebounceTask
        prevSessionFilesDebounce = sessionFilesDebounceTask
        eventsTask = nil
        sessionStreamTask = nil
        spacesTask = nil
        flowDebounceTask = nil
        sessionFilesDebounceTask = nil
        oldSession = _session
        _sessionInvalidated = true
        stateLock.unlock()
        prevEvents?.cancel()
        prevSession?.cancel()
        prevSpaces?.cancel()
        prevFlowDebounce?.cancel()
        prevSessionFilesDebounce?.cancel()
        oldSession.invalidateAndCancel()
    }

    /// Switches to a new validated host origin at runtime, cancelling prior streams, recreating the
    /// same-origin `URLSession`, persisting `SuperspaceMetal/target.json` (`0600`), and clearing stale UI state.
    private func switchBaseURL(to newURL: URL) {
        let newOrigin = Self.canonicalOrigin(for: newURL)
        let (newSession, newDelegate) = Self.makeURLSession(allowedOrigin: newOrigin, offlineOnly: offlineOnly)

        let oldSession: URLSession
        let prevEvents: Task<Void, Never>?
        let prevSession: Task<Void, Never>?
        let prevSpaces: Task<Void, Never>?
        let allowDemo: Bool

        stateLock.lock()
        sessionSelectionGen &+= 1
        prevEvents = eventsTask
        prevSession = sessionStreamTask
        prevSpaces = spacesTask
        eventsTask = nil
        sessionStreamTask = nil
        spacesTask = nil
        oldSession = _session
        _baseURL = newURL
        _session = newSession
        _redirectDelegate = newDelegate
        _sessionInvalidated = false
        _verifiedSecret = nil
        _streamedSessionId = nil
        _activeSessionId = nil
        _firstSessionId = nil
        _endedRequestIds.removeAll()
        flowFetchGen &+= 1
        lastAppliedFlowFetchGen = flowFetchGen
        routinesFetchGen &+= 1
        lastAppliedRoutinesFetchGen = routinesFetchGen
        routineRunsFetchSeq &+= 1
        lastAppliedRoutineRunsFetchGenById.removeAll()
        mentionsFetchGen &+= 1
        lastAppliedMentionsFetchGenBySession.removeAll()
        mentionsMutationGenBySession.removeAll()
        mentionsNeedsTrailingRefreshBySession.removeAll()
        let prevMentionsInFlight = Array(mentionsInFlightRefreshBySession.values)
        mentionsInFlightRefreshBySession.removeAll()
        workWithDoneFetchGen &+= 1
        lastAppliedWorkWithDoneFetchGen = workWithDoneFetchGen
        hostSwitchGen &+= 1
        reviewForwardInfoGen &+= 1
        reviewForwardSendGen &+= 1
        inFlightCouncilSessionIds.removeAll()
        inFlightThreadSwitchSessionIds.removeAll()
        sessionFilesFetchGen &+= 1
        filePreviewFetchGen &+= 1
        changesFetchGen &+= 1
        activeChangesSource = .workingTree
        let prevFlowTask = flowDebounceTask
        let prevRoutinesTask = routinesDebounceTask
        let prevMentionsTask = mentionsDebounceTask
        let prevFilesTask = sessionFilesDebounceTask
        flowDebounceTask = nil
        routinesDebounceTask = nil
        mentionsDebounceTask = nil
        sessionFilesDebounceTask = nil
        allowDemo = _allowDemoFallback
        stateLock.unlock()

        prevEvents?.cancel()
        prevSession?.cancel()
        prevSpaces?.cancel()
        prevFlowTask?.cancel()
        prevRoutinesTask?.cancel()
        prevMentionsTask?.cancel()
        for t in prevMentionsInFlight { t.cancel() }
        prevFilesTask?.cancel()
        oldSession.invalidateAndCancel()

        if !allowDemo && !offlineOnly {
            let loaded = Self.loadPersistedOutboxEnvelope(from: Self.outboxStoreURL(forOrigin: newOrigin, stateDir: self.stateDir))
            stateLock.lock()
            if Self.canonicalOrigin(for: _baseURL) == newOrigin {
                outboxBySession = loaded.outboxBySession
                confirmedServerEntryIdsBySession = loaded.confirmedEntryIdsBySession
            }
            stateLock.unlock()
        } else {
            stateLock.lock()
            outboxBySession = [:]
            confirmedServerEntryIdsBySession = [:]
            stateLock.unlock()
        }

        if !offlineOnly {
            Self.saveMetalTargetURL(newOrigin, stateDir: self.stateDir)
        }

        let updateMain = { [weak self] in
            guard let self, let s = self.state else { return }
            s.hostURL = newURL
            s.clearDesktopGrantState()
            self.onHostURLChanged?(newURL)
            s.approvedSwiftPMPackageTargets = []
            s.swiftuiProjectPreviews = []
            s.selectedSwiftUIProjectPreviewId = nil
            s.swiftuiPendingPackageBuildPreviewId = nil
            s.connected = false
            s.paired = false
            s.needsPairing = false
            s.sessions = []
            s.activeSessionId = nil
            s.activeSessionCwd = nil
            s.currentStreamId = nil
            s.earlierCursor = nil
            s.loadingEarlier = false
            s.loadingInitialSessions = false
            s.loadingSessionHistory = false
            s.entries = []
            s.flowSnapshot = nil
            s.selectedFlowItemId = nil
            s.resetWorkStateForHostSwitch()
            s.blindAuditLaunchingSessionIds.removeAll()
            s.councilLaunchingSessionIds.removeAll()
            s.resetReviewForwardPanelState()
            s.resetInlineMentionsStateForHostSwitch()
            s.reviewForwardSentDigestBySession.removeAll()
            s.reviewForwardClientIdByOpKey.removeAll()
            s.pendingPeekOffer = nil
            s.lastAnnouncedPulseItem = nil
            s.lastSpokenWorkBriefOrdinals = [:]
            s.withdrawnBannerItem = nil
            s.simGrants = []
            s.selectedSimulatorUDID = nil
            s.swiftpmExecutableTargets = []
            s.selectedMacAppTargetId = nil
            s.toolOutputsById = [:]
            s.toolInputsById = [:]
            s.toolDiffHunksById = [:]
            s.toolErrorsById = []
            s.toolPatchStatsById = [:]
            s.toolAgentIdsById = [:]
            s.toolChildSessionIdsById = [:]
            s.expandedToolIds = []
            s.expandedActivityGroupIds = []
            s.expandedOverflowIds = []
            s.livePartialText = nil
            s.livePhase = "idle"
            s.livePendingCount = 0
            s.activeToolNames = []
            s.liveFocus = nil
            s.liveThoughtPreview = nil
            s.liveThinking = false
            s.liveTurnStartedAt = nil
            s.livePhaseStartedAt = nil
            s.liveActiveTools = []
            s.liveQueuedMessages = []
            s.liveAgentNote = nil
            s.liveModel = nil
            s.liveError = nil
            s.liveLimit = nil
            s.liveMcpServers = []
            s.liveThoughtExpanded = false
            s.checklistExpanded = false
            s.turnCheckpoints = []
            s.pendingRequests = []
            s.questionDraftAnswers = [:]
            s.activePermissionMode = s.defaultPermissionMode
            s.sessionChanges = nil
            s.sessionChangesLoadedSource = nil
            s.selectedDiffFilePath = nil
            s.reviewPinsBySession = [:]
            s.composerDraftBySession = [:]
            s.composerDraftContainsRepoCodeBySession = [:]
            s.composerContainsRepoCode = false
            s.composerEditor.reset(text: "")
            s.pendingAttachments = []
            s.pendingAttachmentsBySession = [:]
            s.sessionFiles = []
            s.sessionFilesSessionId = nil
            s.filePreview = nil
            s.filePreviewLoadingPath = nil
            s.fileViewerHighlightPath = nil
            s.fileViewerHighlightLine = nil
            s.fileViewerScrollSpring.snap(to: 0)
            s.fileViewerScrollY = 0
            s.documentReviewFeedbackOpenForKey = nil
            s.documentReviewSubmittingKey = nil
            s.documentReviewRetryBanner = nil
            s.spaceArtifacts = []
            s.selectedArtifactId = nil
            s.previewStatus = PreviewStatusModel(enabled: false, activePort: nil, origin: nil, ports: [])
            s.startOptions = StartOptionsModel(folders: [], backends: [], profiles: [])
            s.providerQuotas = []
            s.threadSwitchInFlightSessionIds = []
            s.inlineVisualHTML = nil
            s.scrollSpring.snap(to: 0)
            s.threadScrollY = 0
            s.diffScrollSpring.snap(to: 0)
            s.diffScrollY = 0
            let portPart = newURL.port.map { ":\($0)" } ?? ""
            s.statusLabel = "Connecting · \(newURL.host ?? "localhost")\(portPart)"
            s.markDirty()
            self.onAttentionChanged?()
        }
        if Thread.isMainThread {
            updateMain()
        } else {
            DispatchQueue.main.async(execute: updateMain)
        }
    }

    private enum ParsedSecretCredential {
        case empty
        case directKey(String)
        case pairToken(String)
        case sixDigitCode(String)
        case invalid
    }

    private static let pairTokenRegex = try? NSRegularExpression(
        pattern: #"(?:^|[#?&])pair-code=([0-9a-fA-F]{32})(?:$|[^0-9a-fA-F])"#,
        options: []
    )
    private static let directKeyParamRegex = try? NSRegularExpression(
        pattern: #"(?:^|[#?&])pair=([0-9a-fA-F]{64})(?:$|[^0-9a-fA-F])"#,
        options: []
    )

    private static func isASCIIHexString(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        return s.unicodeScalars.allSatisfy { v in
            (v.value >= 48 && v.value <= 57) ||
            (v.value >= 65 && v.value <= 70) ||
            (v.value >= 97 && v.value <= 102)
        }
    }

    private static func extractRegexGroup(_ regex: NSRegularExpression?, in text: String) -> String? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange]).lowercased()
    }

    private static func parseSecretCredential(_ raw: String) -> ParsedSecretCredential {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        if let token = extractRegexGroup(pairTokenRegex, in: trimmed) {
            return .pairToken(token)
        }
        if let key = extractRegexGroup(directKeyParamRegex, in: trimmed) {
            return .directKey(key)
        }
        if trimmed.count == 64 && isASCIIHexString(trimmed) {
            return .directKey(trimmed.lowercased())
        }
        if trimmed.count == 32 && isASCIIHexString(trimmed) {
            return .pairToken(trimmed.lowercased())
        }
        let digits = trimmed.filter { $0.isASCII && $0.isNumber }
        if digits.count == 6 {
            return .sixDigitCode(digits)
        }
        return .invalid
    }

    /// Switches host (if changed) and verifies or pairs with a 6-digit code, `#pair-code=<32hex>` token,
    /// or 64-hex direct install key. Enforces AGENTS.md localhost / `https://*.ts.net` origin policy and
    /// persists `SuperspaceMetal/target.json` + `hosts.json` with `0600` permissions.
    @discardableResult
    public func switchHostAndPair(hostURLString: String, secretInput: String) async -> (ok: Bool, message: String) {
        guard !offlineOnly else {
            return (false, "Offline mode — network pairing disabled")
        }
        let trimmedHostInput = hostURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = secretInput.trimmingCharacters(in: .whitespacesAndNewlines)

        // If hostURLString was omitted, try extracting origin from a pasted `#pair-code=` link, else current host.
        let effectiveHostRaw: String
        if !trimmedHostInput.isEmpty {
            effectiveHostRaw = trimmedHostInput
        } else if trimmedSecret.contains("://"),
                  let pastedURL = URL(string: trimmedSecret),
                  let scheme = pastedURL.scheme,
                  let host = pastedURL.host, !host.isEmpty {
            effectiveHostRaw = pastedURL.port != nil ? "\(scheme)://\(host):\(pastedURL.port!)" : "\(scheme)://\(host)"
        } else {
            effectiveHostRaw = originString
        }

        let validated = Self.validateHostURLWithError(effectiveHostRaw)
        guard let targetURL = validated.url else {
            return (false, validated.error ?? "Invalid host URL")
        }

        let targetOrigin = Self.canonicalOrigin(for: targetURL)
        let hostDisplay = targetURL.host ?? "host"
        let hostChanged = (targetOrigin != originString)
        if hostChanged {
            switchBaseURL(to: targetURL)
        } else {
            _ = ensureActiveSession()
        }
        let (reqCtx, expectedHostGen) = snapshotRequestContextWithHostGen()
        guard reqCtx.origin == targetOrigin else {
            return (false, "Host changed")
        }

        let credential = Self.parseSecretCredential(trimmedSecret)
        switch credential {
        case .empty:
            await verifyPairingSecret()
            guard currentHostSwitchGen == expectedHostGen else {
                return (false, "Host changed")
            }
            if verifiedSecret != nil {
                startStreams(initialPairCode: nil, skipInitialVerify: true)
                async let sp: () = fetchSpaceSnapshot()
                async let wsEnv: () = fetchWorkspaceEnvironment()
                async let op: () = performFetchStartOptions()
                async let qt: () = performFetchQuota()
                async let pr: () = performFetchPreviews()
                _ = await (sp, wsEnv, op, qt, pr)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == expectedHostGen, let s = self.state else { return }
                    s.paired = true
                    s.needsPairing = false
                    s.composerStatusNote = "Connected to \(hostDisplay)"
                    s.composerStatusExpiry = s.elapsedTime + 3.5
                    s.markDirty()
                }
                return (true, "Connected to \(hostDisplay)")
            }

            // Probe host reachability so we report either pairing-required vs unreachable clearly.
            let reachable = await probeHostReachable(baseURL: targetURL, session: reqCtx.session)
            guard currentHostSwitchGen == expectedHostGen else {
                return (false, "Host changed")
            }
            if hostChanged {
                startStreams(initialPairCode: nil, skipInitialVerify: true)
            }
            if reachable {
                markNeedsPairing(expectedHostGen: expectedHostGen)
                return (false, "Host requires a 6-digit pairing code")
            }
            return (false, "Host unreachable")

        case .directKey(let key):
            let outcome = await proveSecretOutcome(key, context: reqCtx)
            switch outcome {
            case .matched:
                return await completePairingSuccess(
                    key: key,
                    targetOrigin: targetOrigin,
                    hostDisplay: hostDisplay,
                    expectedHostGen: expectedHostGen
                )
            case .mismatched:
                return (false, "Install key did not match \(hostDisplay)")
            case .unreachable:
                return (false, "Host unreachable")
            }

        case .pairToken(let token):
            return await redeemPairingPayload(
                ["token": token],
                context: reqCtx,
                targetOrigin: targetOrigin,
                hostDisplay: hostDisplay,
                expectedHostGen: expectedHostGen
            )

        case .sixDigitCode(let digits):
            return await redeemPairingPayload(
                ["code": digits],
                context: reqCtx,
                targetOrigin: targetOrigin,
                hostDisplay: hostDisplay,
                expectedHostGen: expectedHostGen
            )

        case .invalid:
            return (false, "Enter a 6-digit code, #pair-code link, or 64-hex key")
        }
    }

    private func probeHostReachable(baseURL targetURL: URL, session targetSession: URLSession? = nil) async -> Bool {
        guard let url = URL(string: "/api/health", relativeTo: targetURL) else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        let effectiveSession = targetSession ?? session
        do {
            let (_, resp) = try await effectiveSession.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return status > 0
        } catch {
            return false
        }
    }

    private func redeemPairingPayload(
        _ payload: [String: Any],
        context reqCtx: AtomicRequestContext,
        targetOrigin: String,
        hostDisplay: String,
        expectedHostGen: UInt64
    ) async -> (ok: Bool, message: String) {
        guard let url = URL(string: "/api/pair/redeem", relativeTo: reqCtx.baseURL) else {
            return (false, "Invalid host URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(targetOrigin, forHTTPHeaderField: "Origin")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await reqCtx.session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status), let key = obj?["key"] as? String, !key.isEmpty {
                return await completePairingSuccess(
                    key: key,
                    targetOrigin: targetOrigin,
                    hostDisplay: hostDisplay,
                    expectedHostGen: expectedHostGen
                )
            }
            let err = obj?["error"] as? String ?? "HTTP \(status)"
            return (false, err)
        } catch {
            guard currentHostSwitchGen == expectedHostGen else {
                return (false, "Host changed")
            }
            return (false, "Host unreachable")
        }
    }

    private func installVerifiedSecretIfMatching(
        _ key: String,
        expectedOrigin: String,
        expectedHostGen: UInt64
    ) -> Bool {
        stateLock.withLock {
            guard hostSwitchGen == expectedHostGen,
                  Self.canonicalOrigin(for: _baseURL) == expectedOrigin else {
                return false
            }
            _verifiedSecret = key
            return true
        }
    }

    private func completePairingSuccess(
        key: String,
        targetOrigin: String,
        hostDisplay: String,
        expectedHostGen: UInt64
    ) async -> (ok: Bool, message: String) {
        guard installVerifiedSecretIfMatching(
            key,
            expectedOrigin: targetOrigin,
            expectedHostGen: expectedHostGen
        ) else {
            return (false, "Host changed")
        }
        self.saveStoredKey(key, forOrigin: targetOrigin)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentHostSwitchGen == expectedHostGen, let s = self.state else { return }
            s.paired = true
            s.needsPairing = false
            s.composerStatusNote = "Paired with \(hostDisplay)"
            s.composerStatusExpiry = s.elapsedTime + 3.5
            s.markDirty()
        }
        guard currentHostSwitchGen == expectedHostGen else {
            return (false, "Host changed")
        }
        // Restart SSE streams with the newly verified pairing key and refresh initial snapshots.
        self.startStreams(initialPairCode: nil, skipInitialVerify: true)
        async let sp: () = fetchSpaceSnapshot()
        async let wsEnv: () = fetchWorkspaceEnvironment()
        async let op: () = performFetchStartOptions()
        async let qt: () = performFetchQuota()
        async let pr: () = performFetchPreviews()
        _ = await (sp, wsEnv, op, qt, pr)
        return (true, "Paired with \(hostDisplay)")
    }

    /// Exchanges a 6-digit pairing code (or `#pair-code=` token / 64-hex key) against the current host
    /// and stores the verified key with `0600` permissions keyed strictly by `originString`.
    @discardableResult
    public func pairWithCode(_ rawCode: String) async -> (ok: Bool, message: String) {
        await switchHostAndPair(hostURLString: baseURL.absoluteString, secretInput: rawCode)
    }

    private func currentSelectionGeneration() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionSelectionGen
    }

    internal func isCurrentSelection(generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionSelectionGen == generation
    }

    public func selectSession(
        _ sessionId: String,
        expectedGeneration: UInt64? = nil,
        expectedHostGen: UInt64? = nil
    ) {
        stateLock.lock()
        if let expectedHost = expectedHostGen, hostSwitchGen != expectedHost {
            stateLock.unlock()
            return
        }
        if let expected = expectedGeneration, sessionSelectionGen != expected {
            stateLock.unlock()
            return
        }
        let unchanged = (_streamedSessionId == sessionId && _activeSessionId == sessionId)
        guard !unchanged else {
            stateLock.unlock()
            return
        }
        sessionSelectionGen &+= 1
        sessionFilesFetchGen &+= 1
        filePreviewFetchGen &+= 1
        changesFetchGen &+= 1
        activeChangesSource = .workingTree
        reviewForwardInfoGen &+= 1
        reviewForwardSendGen &+= 1
        mentionsFetchGen &+= 1
        inFlightCouncilSessionIds.removeAll()
        let myGen = sessionSelectionGen
        _streamedSessionId = sessionId
        _activeSessionId = sessionId
        _endedRequestIds.removeAll()
        let prevStream = sessionStreamTask
        let prevFilesDebounce = sessionFilesDebounceTask
        let prevMentionsDebounce = mentionsDebounceTask
        let prevMentionsInFlightSel = Array(mentionsInFlightRefreshBySession.values)
        mentionsInFlightRefreshBySession.removeAll()
        mentionsNeedsTrailingRefreshBySession.removeAll()
        sessionStreamTask = nil
        sessionFilesDebounceTask = nil
        mentionsDebounceTask = nil
        stateLock.unlock()

        prevStream?.cancel()
        prevFilesDebounce?.cancel()
        prevMentionsDebounce?.cancel()
        for t in prevMentionsInFlightSel { t.cancel() }

        // Synchronously apply on main thread so calling `sendMessage` in the same runloop turn
        // always observes the newly selected `state.activeSessionId`.
        if Thread.isMainThread {
            applySessionSelectionOnMain(sessionId: sessionId, generation: myGen)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.applySessionSelectionOnMain(sessionId: sessionId, generation: myGen)
            }
        }

        if !sessionId.hasPrefix("offline-") {
            fetchChanges(sessionId: sessionId)
            fetchCheckpoints(for: sessionId)
            fetchOrchestration(sessionId: sessionId)
            Task { [weak self] in
                _ = await self?.fetchInlineMentions(sessionId: sessionId)
            }
            let newTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.runConversationStreamLoop(sessionId: sessionId, generation: myGen)
            }
            var shouldCancelNewTask = false
            stateLock.lock()
            if sessionSelectionGen == myGen {
                sessionStreamTask = newTask
            } else {
                shouldCancelNewTask = true
            }
            stateLock.unlock()
            if shouldCancelNewTask {
                newTask.cancel()
            }
        }
    }

    private func applySessionSelectionOnMain(sessionId: String, generation: UInt64) {
        guard let s = self.state else { return }
        guard self.isCurrentSelection(generation: generation),
              self.currentActiveSessionId == sessionId else { return }
        s.activeSessionId = sessionId
        let matchedCwd = s.sessions.first(where: { $0.id == sessionId })?.cwd
        s.activeSessionCwd = (matchedCwd?.isEmpty == false) ? matchedCwd : nil
        s.activeSessionDeviceId = nil
        s.currentStreamId = nil
        s.earlierCursor = nil
        s.loadingEarlier = false
        s.loadingSessionHistory = !self.offlineOnly && !sessionId.hasPrefix("offline-")
        if let snap = s.orchestrationSnapshot {
            let inSameLineage = (snap.rootSessionId == sessionId) || snap.nodes.contains(where: { $0.id == sessionId })
            if inSameLineage {
                s.selectedOrchestrationNodeId = sessionId
            } else {
                s.orchestrationSnapshot = nil
                s.selectedOrchestrationNodeId = nil
                s.orchestrationReplayStep = nil
                s.orchestrationReplayPlaying = false
                s.orchestrationScrollY = 0
                s.orchestrationScrollSpring.snap(to: 0)
            }
        }
        s.entries = self.outboxChatEntries(for: sessionId)
        s.toolOutputsById = [:]
        s.toolInputsById = [:]
        s.toolDiffHunksById = [:]
        s.toolErrorsById = []
        s.toolPatchStatsById = [:]
        s.toolAgentIdsById = [:]
        s.toolChildSessionIdsById = [:]
        s.expandedToolIds = []
        s.expandedActivityGroupIds = []
        s.expandedOverflowIds = []
        s.livePartialText = nil
        s.livePhase = "idle"
        s.livePendingCount = 0
        s.activeToolNames = []
        s.liveFocus = nil
        s.liveThoughtPreview = nil
        s.liveThinking = false
        s.liveTurnStartedAt = nil
        s.livePhaseStartedAt = nil
        s.liveActiveTools = []
        s.liveQueuedMessages = []
        s.liveAgentNote = nil
        s.liveModel = nil
        s.liveError = nil
        s.liveLimit = nil
        s.liveMcpServers = []
        s.liveThoughtExpanded = false
        s.checklistExpanded = false
        s.resetReviewForwardPanelState()
        s.resetInlineMentionsForSessionSwitch(nextSessionId: sessionId)
        s.turnCheckpoints = []
        s.pendingRequests = []
        s.questionDraftAnswers = [:]
        s.activePermissionMode = s.defaultPermissionMode
        if sessionId.hasPrefix("offline-") {
            s.restoreOfflineFallbackEntries(for: sessionId)
        } else {
            s.sessionChanges = nil
            s.sessionChangesLoadedSource = nil
            s.selectedDiffFilePath = nil
            s.activeDiffHunkIndex = 0
            s.pendingDiffSelectLastHunkPath = nil
            s.diffScrollSpring.snap(to: 0)
            s.diffScrollY = 0
            if s.sessionFilesSessionId != sessionId {
                s.sessionFiles = []
                s.sessionFilesSessionId = nil
            }
            s.filePreview = nil
            s.filePreviewLoadingPath = nil
            s.fileViewerScrollSpring.snap(to: 0)
            s.fileViewerScrollY = 0
        }
        s.inlineVisualHTML = nil
        s.scrollSpring.snap(to: 0)
        s.threadScrollY = 0
        s.markDirty()
        self.onAttentionChanged?()
    }

    /// Thread-safe snapshot of pending/failed outbox messages for a session.
    public func pendingOutbox(for sessionId: String) -> [OutboxMessage] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return outboxBySession[sessionId] ?? []
    }

    private func outboxChatEntries(for sessionId: String) -> [ChatEntry] {
        pendingOutbox(for: sessionId).map { $0.toChatEntry() }
    }

    @discardableResult
    public func sendMessage(
        text: String,
        attachments: [PendingAttachment] = [],
        voicePrompt: Bool = false,
        voiceMode: Bool = false,
        interruptedAfterSpoken: String? = nil,
        clearComposer: Bool = true,
        targetSessionId explicitSessionId: String? = nil
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return false }

        // Resolve target session synchronously without `DispatchQueue.main.sync`.
        // Client-owned `_activeSessionId` is updated synchronously in `selectSession(_:)`,
        // eliminating same-turn races with `state.activeSessionId`.
        let targetSessionId: String? = {
            if let explicitSessionId, !explicitSessionId.isEmpty {
                return explicitSessionId
            }
            stateLock.lock()
            let lockedActive = _activeSessionId
            let lockedFirst = _firstSessionId
            stateLock.unlock()

            if let lockedActive {
                return lockedActive
            }
            if Thread.isMainThread, let s = self.state {
                let resolved = s.activeSessionId ?? s.sessions.first?.id
                if let resolved {
                    stateLock.lock()
                    if _activeSessionId == nil {
                        _activeSessionId = resolved
                    }
                    stateLock.unlock()
                }
                return resolved
            }
            return lockedFirst
        }()

        guard let sid = targetSessionId, !sid.isEmpty else {
            let restoreIfEmpty = { [weak self] in
                guard let s = self?.state else { return }
                if s.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && s.pendingAttachments.isEmpty {
                    s.composerText = trimmed
                    s.pendingAttachments = attachments
                }
                s.composerStatusNote = "Host offline — no active session"
                s.composerStatusExpiry = s.elapsedTime + 3.2
                s.markDirty()
            }
            if Thread.isMainThread { restoreIfEmpty() } else { DispatchQueue.main.async(execute: restoreIfEmpty) }
            return false
        }

        if sid.hasPrefix("offline-") {
            guard self.allowDemoFallback else {
                let restoreIfEmpty = { [weak self] in
                    guard let s = self?.state else { return }
                    if s.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && s.pendingAttachments.isEmpty {
                        s.composerText = trimmed
                        s.pendingAttachments = attachments
                    }
                    s.composerStatusNote = "Host offline — reconnect to send"
                    s.composerStatusExpiry = s.elapsedTime + 3.2
                    s.markDirty()
                }
                if Thread.isMainThread { restoreIfEmpty() } else { DispatchQueue.main.async(execute: restoreIfEmpty) }
                return false
            }

            let optimisticText = trimmed.isEmpty
                ? attachments.map { "[\($0.name)]" }.joined(separator: " ")
                : trimmed
            let applyDemo = { [weak self] in
                guard let s = self?.state else { return }
                s.entries.append(ChatEntry(
                    id: "outbox-\(UUID().uuidString)",
                    kind: "user",
                    text: optimisticText,
                    toolName: nil,
                    isError: false
                ))
                s.entries.append(ChatEntry(
                    id: "opt-reply-\(UUID().uuidString)",
                    kind: "assistant",
                    text: "Sent locally (offline demo mode). Connect to a live Superspace host on localhost or Tailscale to drive real runners.",
                    toolName: nil,
                    isError: false
                ))
                if clearComposer {
                    s.pendingAttachments.removeAll()
                    s.composerText = ""
                    s.markedText = ""
                }
                s.scrollSpring.animate(to: 0)
                s.markDirty()
            }
            if Thread.isMainThread { applyDemo() } else { DispatchQueue.main.async(execute: applyDemo) }
            return true
        }

        // 1. Durably enqueue into per-session outbox with a stable `clientId` and pre-send server entry
        //    ID snapshot, then synchronously fsync to disk (`0600`) BEFORE clearing composer or launching delivery.
        var preSendIds: Set<String> = []
        if Thread.isMainThread, let s = self.state, s.activeSessionId == sid {
            for entry in s.entries where !entry.id.hasPrefix("outbox-") && !entry.id.hasPrefix("opt-") {
                preSendIds.insert(entry.id)
            }
        }
        let clientId = UUID().uuidString
        let shouldPersistToDisk: Bool
        let outboxMessage: OutboxMessage
        stateLock.lock()
        if let confirmed = confirmedServerEntryIdsBySession[sid] {
            preSendIds.formUnion(confirmed)
        }
        outboxMessage = OutboxMessage(
            clientId: clientId,
            sessionId: sid,
            text: trimmed,
            attachments: attachments,
            status: .sending,
            createdAt: Date(),
            preSendServerEntryIds: preSendIds,
            postConfirmed: false,
            voicePrompt: voicePrompt,
            voiceMode: voiceMode,
            interruptedAfterSpoken: interruptedAfterSpoken
        )
        outboxBySession[sid, default: []].append(outboxMessage)
        shouldPersistToDisk = !_allowDemoFallback
        let capturedContext = AtomicRequestContext(
            baseURL: _baseURL,
            origin: Self.canonicalOrigin(for: _baseURL),
            verifiedSecret: _verifiedSecret,
            clientDeviceId: _clientDeviceId,
            session: _session
        )
        let capturedHostGen = hostSwitchGen
        stateLock.unlock()

        if shouldPersistToDisk {
            guard persistOutboxSynchronously() else {
                stateLock.lock()
                if var list = outboxBySession[sid] {
                    list.removeAll { $0.clientId == clientId }
                    if list.isEmpty {
                        outboxBySession.removeValue(forKey: sid)
                    } else {
                        outboxBySession[sid] = list
                    }
                }
                stateLock.unlock()
                let reportPersistError = { [weak self] in
                    guard let s = self?.state else { return }
                    s.composerStatusNote = "Could not save draft locally — message kept in composer"
                    s.composerStatusExpiry = s.elapsedTime + 3.5
                    s.markDirty()
                }
                if Thread.isMainThread {
                    reportPersistError()
                } else {
                    DispatchQueue.main.async(execute: reportPersistError)
                }
                return false
            }
        }

        // 2. Append optimistic entry and clear composer only after durable outbox insertion.
        let optimisticEntry = outboxMessage.toChatEntry()
        let applyOptimisticUI = { [weak self] in
            guard let self, let s = self.state else { return }
            let existingTitle = s.sessions.first(where: { $0.id == sid })?.title
            let shouldConsiderAutoTitle = !trimmed.isEmpty
                && SessionTitleFormatter.needsAutoTitle(currentTitle: existingTitle, firstPrompt: trimmed)
            if s.activeSessionId == sid {
                if !s.entries.contains(where: { $0.id == optimisticEntry.id }) {
                    s.entries.append(optimisticEntry)
                }
                if s.livePhase != "working" {
                    s.livePhase = "starting"
                    s.pendingTurnFinishAffectSessionId = nil
                    s.pendingTurnFinishAffectDeadline = 0
                    s.invalidatePendingAffect()
                    s.recordAssistantTurnBoundary()
                    if s.liveTurnStartedAt == nil {
                        s.liveTurnStartedAt = Date().timeIntervalSince1970 * 1000.0
                    }
                    self.optimisticStartingToken &+= 1
                    let watchToken = self.optimisticStartingToken
                    DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) { [weak self] in
                        guard let self, self.optimisticStartingToken == watchToken,
                              let st = self.state, st.activeSessionId == sid,
                              st.livePhase == "starting" else { return }
                        st.livePhase = "idle"
                        st.liveTurnStartedAt = nil
                        st.markDirty()
                    }
                }
                s.scrollSpring.animate(to: 0)
            }
            if clearComposer {
                s.pendingAttachments.removeAll()
                s.composerText = ""
                s.markedText = ""
            }
            s.markDirty()
            if shouldConsiderAutoTitle && self.currentHostSwitchGen == capturedHostGen {
                self.onAutoTitleCandidate?(sid, trimmed, existingTitle, capturedHostGen)
            }
        }
        if Thread.isMainThread {
            applyOptimisticUI()
        } else {
            DispatchQueue.main.async(execute: applyOptimisticUI)
        }

        // 3. Deliver asynchronously with stable `clientId`, bound atomically to the enqueue-time host snapshot.
        Task { [weak self] in
            await self?.deliverOutboxMessage(
                outboxMessage,
                capturedContext: capturedContext,
                capturedHostGen: capturedHostGen
            )
        }
        return true
    }

    /// Retries all failed outbox messages for `sessionId` reusing their original stable `clientId`s.
    public func retryOutbox(sessionId: String) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-") else { return }

        var toRetry: [OutboxMessage] = []
        stateLock.lock()
        if var list = outboxBySession[sessionId] {
            for idx in list.indices {
                if case .failed = list[idx].status {
                    list[idx].status = .sending
                    toRetry.append(list[idx])
                }
            }
            outboxBySession[sessionId] = list
            if !toRetry.isEmpty {
                schedulePersistOutboxLocked()
            }
        }
        let capturedContext = AtomicRequestContext(
            baseURL: _baseURL,
            origin: Self.canonicalOrigin(for: _baseURL),
            verifiedSecret: _verifiedSecret,
            clientDeviceId: _clientDeviceId,
            session: _session
        )
        let capturedHostGen = hostSwitchGen
        stateLock.unlock()

        guard !toRetry.isEmpty else { return }

        let updateUI = { [weak self] in
            guard let s = self?.state, s.activeSessionId == sessionId else { return }
            for msg in toRetry {
                let entry = msg.toChatEntry()
                if let existingIdx = s.entries.firstIndex(where: { $0.id == entry.id }) {
                    s.entries[existingIdx] = entry
                } else {
                    s.entries.append(entry)
                }
                // Clear auto-restored draft if the user hasn't modified it before retrying.
                if s.composerText == msg.text && s.pendingAttachments == msg.attachments {
                    s.composerText = ""
                    s.markedText = ""
                    s.pendingAttachments = []
                }
            }
            s.composerStatusNote = toRetry.count == 1 ? "Retrying message…" : "Retrying \(toRetry.count) messages…"
            s.composerStatusExpiry = s.elapsedTime + 2.5
            s.markDirty()
        }
        if Thread.isMainThread {
            updateUI()
        } else {
            DispatchQueue.main.async(execute: updateUI)
        }

        for msg in toRetry {
            Task { [weak self] in
                await self?.deliverOutboxMessage(
                    msg,
                    capturedContext: capturedContext,
                    capturedHostGen: capturedHostGen
                )
            }
        }
    }

    private func deliverOutboxMessage(
        _ message: OutboxMessage,
        capturedContext: AtomicRequestContext? = nil,
        capturedHostGen: UInt64? = nil
    ) async {
        let fallback = snapshotRequestContextWithHostGen()
        let myHostGen = capturedHostGen ?? fallback.hostGen
        var ctx = capturedContext ?? fallback.context
        if ctx.verifiedSecret == nil {
            guard stateLock.withLock({ self.hostSwitchGen == myHostGen }) else { return }
            await self.verifyPairingSecret()
            let refreshed = snapshotRequestContextWithHostGen()
            guard refreshed.hostGen == myHostGen else { return }
            ctx = refreshed.context
        }
        guard stateLock.withLock({ self.hostSwitchGen == myHostGen }) else { return }
        guard let encodedId = Self.encodePathSegment(message.sessionId),
              let url = URL(string: "/api/sessions/\(encodedId)/messages", relativeTo: ctx.baseURL) else {
            self.markOutboxMessageFailed(
                sessionId: message.sessionId,
                clientId: message.clientId,
                reason: "invalid session URL"
            )
            self.setStatusNote("Send failed (invalid session URL)")
            return
        }

        var body: [String: Any] = [
            "text": message.text,
            "clientId": message.clientId
        ]
        if message.voicePrompt {
            body["voicePrompt"] = true
        }
        if message.voiceMode {
            body["voiceMode"] = true
        }
        if let excerpt = message.interruptedAfterSpoken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !excerpt.isEmpty {
            body["interruptedAfterSpoken"] = String(excerpt.prefix(180))
        }
        if !message.attachments.isEmpty {
            body["attachments"] = message.attachments.map { $0.apiPayload }
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(ctx.origin, forHTTPHeaderField: "Origin")
        if let devId = ctx.clientDeviceId, !devId.isEmpty {
            req.setValue(devId, forHTTPHeaderField: "X-Superspace-Device-Id")
        }
        if let key = ctx.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard stateLock.withLock({ self.hostSwitchGen == myHostGen }) else { return }
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) {
                // Mark POST-confirmed and keep in outbox as `.sending` until SSE echo reconciles it cleanly.
                self.stateLock.withLock {
                    if var list = self.outboxBySession[message.sessionId],
                       let idx = list.firstIndex(where: { $0.clientId == message.clientId }) {
                        list[idx].postConfirmed = true
                        self.outboxBySession[message.sessionId] = list
                        self.schedulePersistOutboxLocked()
                    }
                }
                self.setStatusNote("Delivered to host")
            } else {
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                if status == 401 {
                    self.markNeedsPairing()
                }
                self.markOutboxMessageFailed(
                    sessionId: message.sessionId,
                    clientId: message.clientId,
                    reason: errMsg
                )
                self.setStatusNote("Host: \(errMsg)")
            }
        } catch {
            self.markOutboxMessageFailed(
                sessionId: message.sessionId,
                clientId: message.clientId,
                reason: "host unreachable"
            )
            self.setStatusNote("Send failed (host unreachable)")
        }
    }

    private func markOutboxMessageFailed(sessionId: String, clientId: String, reason: String) {
        var failedMessage: OutboxMessage?
        var hasOtherSending = false
        stateLock.lock()
        if var list = outboxBySession[sessionId],
           let idx = list.firstIndex(where: { $0.clientId == clientId }) {
            list[idx].status = .failed(reason)
            failedMessage = list[idx]
            outboxBySession[sessionId] = list
            hasOtherSending = list.contains(where: { if case .sending = $0.status { return true }; return false })
            schedulePersistOutboxLocked()
        }
        stateLock.unlock()

        guard let updated = failedMessage else { return }
        let updatedEntry = updated.toChatEntry()

        DispatchQueue.main.async { [weak self] in
            guard let s = self?.state, s.activeSessionId == sessionId else { return }
            if !hasOtherSending && s.livePhase == "starting" {
                s.livePhase = "idle"
                s.liveTurnStartedAt = nil
            }
            if let idx = s.entries.firstIndex(where: { $0.id == updatedEntry.id }) {
                s.entries[idx] = updatedEntry
            } else {
                s.entries.append(updatedEntry)
            }
            // Restore failed text & attachments into composer if the user hasn't started typing a new message.
            if s.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               s.markedText.isEmpty,
               s.pendingAttachments.isEmpty {
                s.composerText = updated.text
                s.pendingAttachments = updated.attachments
            }
            s.markDirty()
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
        let currentBase = baseURL
        guard let encodedSid = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedSid)/images/\(imageKey)", relativeTo: currentBase),
              url.scheme?.lowercased() == currentBase.scheme?.lowercased(),
              url.host?.lowercased() == currentBase.host?.lowercased(),
              url.port == currentBase.port else {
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

    /// Maps a native approval action to the host `SandboxProxy.resolveHeldRequest` decision string.
    public static func sandboxHeldDecision(behavior: String, remember: String?) -> String {
        if behavior == "allow" {
            return (remember == "session") ? "allow_session" : "allow_once"
        }
        return "deny"
    }

    /// Fallback to the legacy `/api/sessions/:id/requests/:reqId` approval endpoint is permitted ONLY
    /// when `/api/sandbox/held/:id/resolve` explicitly returns HTTP 404 (never on transport errors/timeouts).
    public static func shouldFallbackSandboxHeldResolution(statusCode: Int?, transportError: Bool) -> Bool {
        !transportError && statusCode == 404
    }

    /// Validates a held-domain request ID (`sandbox:<id>`), returning the safe held ID segment or `nil`
    /// if empty, dot-segment (`.` / `..`), or containing slashes / unsafe characters.
    public static func validatedSandboxHeldId(from requestId: String) -> String? {
        guard requestId.hasPrefix("sandbox:") else { return nil }
        let heldId = String(requestId.dropFirst("sandbox:".count))
        guard !heldId.isEmpty, heldId != ".", heldId != ".." else { return nil }
        for scalar in heldId.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            let isSafePunct = (v == 0x2D || v == 0x5F || v == 0x2E) // '-', '_', '.'
            if !isAlphaNum && !isSafePunct {
                return nil
            }
        }
        return heldId
    }

    /// Answers a pending permission, question, or plan request (`POST /api/sessions/:id/requests/:encodedReqId`),
    /// routing held-domain requests (`sandbox:<id>`) to `POST /api/sandbox/held/:id/resolve` with automatic
    /// fallback to the session request endpoint if the host does not expose the held-domain route.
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
        message: String? = nil,
        expectedRevision: String? = nil,
        ended: Bool? = nil
    ) {
        let isAllowOrAnswer = (behavior == "allow" || behavior == "answer")
        if ended == true && isAllowOrAnswer {
            self.setStatusNote("Request ended — can only dismiss")
            return
        }

        let cachedEnded: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _endedRequestIds.contains(requestId)
        }()
        if cachedEnded && isAllowOrAnswer {
            self.setStatusNote("Request ended — can only dismiss")
            return
        }

        if Thread.isMainThread, isAllowOrAnswer {
            let liveEnded = self.state?.pendingRequests.first(where: { $0.requestId == requestId })?.ended ?? false
            if liveEnded {
                self.setStatusNote("Request ended — can only dismiss")
                return
            }
        }

        if sessionId.hasPrefix("offline-") {
            guard self.allowDemoFallback else {
                self.setStatusNote("Host offline — cannot answer request")
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                if isAllowOrAnswer,
                   s.pendingRequests.first(where: { $0.requestId == requestId })?.ended == true {
                    s.composerStatusNote = "Request ended — can only dismiss"
                    s.composerStatusExpiry = s.elapsedTime + 3.2
                    s.markDirty()
                    return
                }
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
            if isAllowOrAnswer {
                let liveEnded = await MainActor.run { [weak self] in
                    self?.state?.pendingRequests.first(where: { $0.requestId == requestId })?.ended ?? false
                }
                if liveEnded {
                    self.setStatusNote("Request ended — can only dismiss")
                    return
                }
            }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }

            // Route sandbox held-domain decisions (`sandbox:<id>`) to `POST /api/sandbox/held/:id/resolve`
            // with graceful 404 fallback to the standard session request approval endpoint.
            // Malformed `sandbox:` IDs fail closed instead of falling through to the legacy endpoint.
            if requestId.hasPrefix("sandbox:") {
                guard let heldId = Self.validatedSandboxHeldId(from: requestId),
                      let encodedHeldId = Self.encodePathSegment(heldId),
                      let heldURL = URL(string: "/api/sandbox/held/\(encodedHeldId)/resolve", relativeTo: self.baseURL) else {
                    self.setStatusNote("Invalid held network request ID")
                    return
                }
                let decision = Self.sandboxHeldDecision(behavior: behavior, remember: remember)
                var heldPayload: [String: Any] = ["decision": decision]
                if let rev = resolvedRevision, !rev.isEmpty {
                    heldPayload["expectedRevision"] = rev
                }
                let heldReq = self.makeAuthenticatedPost(url: heldURL, body: heldPayload)
                do {
                    let (data, resp) = try await self.session.data(for: heldReq)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if (200..<300).contains(status) {
                        let label: String
                        switch decision {
                        case "allow_session": label = "Allowed domain for session"
                        case "allow_once": label = "Allowed domain once"
                        default: label = "Denied domain"
                        }
                        DispatchQueue.main.async { [weak self] in
                            guard let s = self?.state else { return }
                            s.pendingRequests.removeAll { $0.requestId == requestId }
                            s.questionDraftAnswers.removeValue(forKey: requestId)
                            s.livePendingCount = s.pendingRequests.count
                            s.composerStatusNote = label
                            s.composerStatusExpiry = s.elapsedTime + 2.8
                            s.markDirty()
                            self?.onAttentionChanged?()
                        }
                        return
                    }
                    if !Self.shouldFallbackSandboxHeldResolution(statusCode: status, transportError: false) {
                        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                        let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                        if status == 401 { self.markNeedsPairing() }
                        self.setStatusNote("Host: \(errMsg)")
                        return
                    }
                } catch {
                    // Never replay on transport errors/timeouts — only HTTP 404 falls back to legacy approval endpoint.
                    self.setStatusNote("Request failed (host unreachable)")
                    return
                }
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
                if let cleanMsg = message?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanMsg.isEmpty {
                    answerObj["message"] = cleanMsg
                }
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
        guard !offlineOnly else { return }
        recordScheduledNetworkRequest()
        Task { [weak self] in
            await self?.performFetchStartOptions()
        }
    }

    private func performFetchStartOptions() async {
        guard !offlineOnly else { return }
        let (reqCtx, expectedHostGen) = snapshotRequestContextWithHostGen()
        guard let url = URL(string: "/api/options", relativeTo: reqCtx.baseURL) else { return }
        let req = Self.makeAuthenticatedGet(url: url, context: reqCtx)
        do {
            let (data, resp) = try await reqCtx.session.data(for: req)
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

            let profiles = Self.decodeProfiles(fromStartOptions: obj)

            let defaultPermMode = (obj["defaultPermissionMode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = StartOptionsModel(folders: folders, backends: backends, profiles: profiles)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == expectedHostGen, let s = self.state else { return }
                s.startOptions = model
                if let dm = defaultPermMode, !dm.isEmpty {
                    s.defaultPermissionMode = dm
                    if !s.newSessionSheet.isOpen,
                       let idx = s.newSessionSheet.modes.firstIndex(where: { $0.id == dm }) {
                        s.newSessionSheet.selectedModeIndex = idx
                    }
                }
                if s.newSessionSheet.isOpen {
                    for f in folders where !s.newSessionSheet.folders.contains(f) {
                        s.newSessionSheet.folders.append(f)
                    }
                    s.newSessionSheet.syncHostReadiness(backends: backends, profiles: profiles)
                }
                s.markDirty()
            }
        } catch {
            // Host offline or unpaired
        }
    }

    /// Decodes Claude & Codex named profiles from a `GET /api/options` payload.
    /// Supports both unified `profiles` entries carrying `backend: "claude" | "codex"` (default `"claude"`)
    /// and an optional separate `codexProfiles` array, deduplicated by `(backend, name)`.
    public static func decodeProfiles(fromStartOptions obj: [String: Any]) -> [ProfileOptionModel] {
        var out: [ProfileOptionModel] = []
        var seen: Set<String> = []
        func appendList(_ rawList: [[String: Any]]?, defaultBackend: String) {
            guard let rawList else { return }
            for p in rawList {
                guard let name = (p["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { continue }
                let rawBackend = (p["backend"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let backend = (rawBackend?.isEmpty == false) ? rawBackend! : defaultBackend
                guard ProfileOptionModel.backendSupportsNamedProfiles(backend) else { continue }
                let key = "\(backend):\(name)"
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                let ready = (p["ready"] as? Bool) ?? false
                let reason = p["reason"] as? String
                let login = p["login"] as? String
                out.append(ProfileOptionModel(name: name, backend: backend, ready: ready, reason: reason, login: login))
            }
        }
        appendList(obj["profiles"] as? [[String: Any]], defaultBackend: "claude")
        appendList(obj["codexProfiles"] as? [[String: Any]], defaultBackend: "codex")
        return out
    }

    /// Fetches per-backend / per-profile quota snapshots (`GET /api/quota`) including per-window usage-pace forecasts.
    public func fetchQuota() {
        guard !offlineOnly else { return }
        recordScheduledNetworkRequest()
        Task { [weak self] in
            await self?.performFetchQuota()
        }
    }

    private func performFetchQuota() async {
        guard !offlineOnly else { return }
        let (reqCtx, expectedHostGen) = snapshotRequestContextWithHostGen()
        guard let url = URL(string: "/api/quota", relativeTo: reqCtx.baseURL) else { return }
        let req = Self.makeAuthenticatedGet(url: url, context: reqCtx)
        do {
            let (data, resp) = try await reqCtx.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let quotas = ProviderQuotaModel.decodeSnapshot(from: data) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == expectedHostGen, let s = self.state else { return }
                s.providerQuotas = quotas
                s.markDirty()
            }
        } catch {
            // Host offline or unpaired
        }
    }

    /// Starts a new session (`POST /api/sessions`) and automatically selects the returned session id.
    public func createSession(
        cwd: String,
        backend: String,
        prompt: String,
        permissionMode: String,
        profile: String? = nil,
        expectedHostGen: UInt64? = nil
    ) {
        let pinnedHostGen = expectedHostGen ?? currentHostSwitchGen
        Task { [weak self] in
            _ = await self?.createSessionResult(
                cwd: cwd,
                backend: backend,
                prompt: prompt,
                permissionMode: permissionMode,
                profile: profile,
                expectedHostGen: pinnedHostGen
            )
        }
    }

    /// Starts a new session (`POST /api/sessions`) and returns `(ok, message)` for inline modal sheet feedback.
    @discardableResult
    public func createSessionResult(
        cwd: String,
        backend: String,
        prompt: String,
        permissionMode: String,
        profile: String? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> (ok: Bool, message: String) {
        let pinnedHostGen = expectedHostGen ?? currentHostSwitchGen
        guard !offlineOnly else { return (false, "Offline mode — cannot start session") }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return (false, "Enter a prompt to start the session") }
        let resolvedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedCwd.isEmpty else { return (false, "Select a workspace folder") }

        if verifiedSecret == nil {
            await verifyPairingSecret()
        }
        let (reqCtx, snapshotHostGen) = snapshotRequestContextWithHostGen()
        guard snapshotHostGen == pinnedHostGen else {
            return (false, "Host changed")
        }
        guard let url = URL(string: "/api/sessions", relativeTo: reqCtx.baseURL) else {
            return (false, "Invalid host URL")
        }
        var body: [String: Any] = [
            "cwd": resolvedCwd,
            "backend": backend,
            "prompt": trimmedPrompt,
            "permissionMode": permissionMode,
            "clientId": UUID().uuidString
        ]
        if ProfileOptionModel.backendSupportsNamedProfiles(backend),
           let trimmedProfile = profile?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedProfile.isEmpty,
           trimmedProfile != "main" {
            body["profile"] = trimmedProfile
        }
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: reqCtx)
        do {
            let (data, resp) = try await reqCtx.session.data(for: req)
            guard currentHostSwitchGen == pinnedHostGen else {
                return (false, "Host changed")
            }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status), let newId = obj?["id"] as? String, !newId.isEmpty {
                setStatusNote("Started \(backend) session", expectedHostGen: pinnedHostGen)
                selectSession(newId, expectedHostGen: pinnedHostGen)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == pinnedHostGen else { return }
                    self.onAutoTitleCandidate?(newId, trimmedPrompt, nil, pinnedHostGen)
                }
                return (true, "Started")
            } else {
                let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                if status == 401 { markNeedsPairing(expectedHostGen: pinnedHostGen) }
                setStatusNote("Host: \(errMsg)", expectedHostGen: pinnedHostGen)
                return (false, errMsg)
            }
        } catch {
            guard currentHostSwitchGen == pinnedHostGen else {
                return (false, "Host changed")
            }
            setStatusNote("Create session failed", expectedHostGen: pinnedHostGen)
            return (false, "Host unreachable")
        }
    }

    /// Creates a new named Claude or Codex profile on the host (`POST /api/profiles`).
    /// Antigravity stays single-account and is rejected cleanly before hitting the network.
    @discardableResult
    public func createProfile(
        name: String,
        backend: String = "claude",
        expectedHostGen: UInt64? = nil
    ) async -> (ok: Bool, message: String) {
        let pinnedHostGen = expectedHostGen ?? currentHostSwitchGen
        guard !offlineOnly else { return (false, "Offline mode — cannot create profile") }
        let normalizedBackend = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ProfileOptionModel.backendSupportsNamedProfiles(normalizedBackend) else {
            return (false, "Only Claude and Codex support named profiles")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "main" else {
            return (false, "Use lowercase letters, digits, and dashes")
        }
        if verifiedSecret == nil {
            await verifyPairingSecret()
        }
        let (reqCtx, snapshotHostGen) = snapshotRequestContextWithHostGen()
        guard snapshotHostGen == pinnedHostGen else {
            return (false, "Host changed")
        }
        guard let url = URL(string: "/api/profiles", relativeTo: reqCtx.baseURL) else {
            return (false, "Invalid host URL")
        }
        let body: [String: Any] = [
            "name": trimmed,
            "backend": normalizedBackend
        ]
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: reqCtx)
        do {
            let (data, resp) = try await reqCtx.session.data(for: req)
            guard currentHostSwitchGen == pinnedHostGen else { return (false, "Host changed") }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status) {
                let backendLabel = normalizedBackend == "codex" ? "Codex" : "Claude"
                var mergedList: [ProfileOptionModel] = []
                if let rawProfiles = obj?["profiles"] as? [[String: Any]], !rawProfiles.isEmpty {
                    mergedList = Self.decodeProfiles(fromStartOptions: [
                        (normalizedBackend == "codex") ? "codexProfiles" : "profiles": rawProfiles
                    ])
                } else if let rawSingle = obj?["profile"] as? [String: Any] {
                    mergedList = Self.decodeProfiles(fromStartOptions: [
                        (normalizedBackend == "codex") ? "codexProfiles" : "profiles": [rawSingle]
                    ])
                }
                if !mergedList.isEmpty {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentHostSwitchGen == pinnedHostGen, let s = self.state else { return }
                        s.mergeProfiles(mergedList, forBackend: normalizedBackend)
                    }
                }
                setStatusNote("Created \(backendLabel) profile '\(trimmed)'", expectedHostGen: pinnedHostGen)
                fetchStartOptions()
                fetchQuota()
                return (true, "Created \(backendLabel) profile '\(trimmed)'")
            }
            let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
            if status == 401 { markNeedsPairing(expectedHostGen: pinnedHostGen) }
            setStatusNote("Profile: \(errMsg)", expectedHostGen: pinnedHostGen)
            return (false, errMsg)
        } catch {
            guard currentHostSwitchGen == pinnedHostGen else {
                return (false, "Host changed")
            }
            return (false, "Host unreachable")
        }
    }

    /// Launches the official interactive CLI login flow in Terminal on the Mac host (`POST /api/profiles/:name/login`).
    @discardableResult
    public func openProfileLogin(
        name: String,
        backend: String = "claude",
        expectedHostGen: UInt64? = nil
    ) async -> (ok: Bool, message: String) {
        let pinnedHostGen = expectedHostGen ?? currentHostSwitchGen
        guard !offlineOnly else { return (false, "Offline mode — login unavailable") }
        let normalizedBackend = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ProfileOptionModel.backendSupportsNamedProfiles(normalizedBackend) else {
            return (false, "Only Claude and Codex support profile login")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let encoded = Self.encodePathSegment(trimmed) else {
            return (false, "Invalid profile name")
        }
        if verifiedSecret == nil {
            await verifyPairingSecret()
        }
        let (reqCtx, snapshotHostGen) = snapshotRequestContextWithHostGen()
        guard snapshotHostGen == pinnedHostGen else {
            return (false, "Host changed")
        }
        if let host = reqCtx.baseURL.host, reqCtx.baseURL.scheme?.lowercased() == "https", Self.isRealTailnetHost(host) {
            return (false, "Run the login command on your Mac host")
        }
        guard let url = URL(string: "/api/profiles/\(encoded)/login", relativeTo: reqCtx.baseURL) else {
            return (false, "Invalid host URL")
        }
        let req = Self.makeAuthenticatedPost(url: url, body: ["backend": normalizedBackend], context: reqCtx)
        do {
            let (data, resp) = try await reqCtx.session.data(for: req)
            guard currentHostSwitchGen == pinnedHostGen else { return (false, "Host changed") }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status) {
                setStatusNote("Opened login in Terminal for \(trimmed)", expectedHostGen: pinnedHostGen)
                return (true, "Opened login in Terminal")
            }
            let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
            if status == 401 { markNeedsPairing(expectedHostGen: pinnedHostGen) }
            setStatusNote("Login: \(errMsg)", expectedHostGen: pinnedHostGen)
            return (false, errMsg)
        } catch {
            guard currentHostSwitchGen == pinnedHostGen else {
                return (false, "Host changed")
            }
            return (false, "Host unreachable")
        }
    }

    public func tryReserveThreadSwitch(
        sessionId: String,
        expectedHostGen: UInt64? = nil
    ) -> (reserved: Bool, hostGen: UInt64, selectionGen: UInt64) {
        stateLock.withLock {
            if let expected = expectedHostGen, hostSwitchGen != expected {
                return (false, hostSwitchGen, sessionSelectionGen)
            }
            guard !inFlightThreadSwitchSessionIds.contains(sessionId) else {
                return (false, hostSwitchGen, sessionSelectionGen)
            }
            inFlightThreadSwitchSessionIds.insert(sessionId)
            return (true, hostSwitchGen, sessionSelectionGen)
        }
    }

    private func releaseThreadSwitch(sessionId: String, expectedHostGen: UInt64) {
        stateLock.withLock {
            if hostSwitchGen == expectedHostGen {
                inFlightThreadSwitchSessionIds.remove(sessionId)
            }
        }
    }

    /// Explicitly carries over a thread to another ready profile or model (`POST /api/threads/:id/switch`).
    /// Pins atomic request credentials/host generation + selection generation from user activation,
    /// fails closed if `/segments` preflight fails, refuses to silently switch an inactive historical
    /// segment (jumps to its active segment instead), sends `expectedActiveSessionId` for server-side
    /// optimistic locking, and transfers draft text + attachments only when the target has neither.
    @discardableResult
    public func switchThread(
        sessionId: String,
        targetBackend: String,
        profile: String? = nil,
        clientId: String = UUID().uuidString,
        expectedHostGen: UInt64? = nil,
        expectedSelectionGen: UInt64? = nil
    ) async -> (ok: Bool, message: String) {
        let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let (capturedHostGen, capturedSelectionGen): (UInt64, UInt64) = stateLock.withLock {
            (hostSwitchGen, sessionSelectionGen)
        }
        let initialHostGen = expectedHostGen ?? capturedHostGen
        let pinnedSelectionGen = expectedSelectionGen ?? capturedSelectionGen

        func cleanupOnMain(note: String? = nil) {
            releaseThreadSwitch(sessionId: trimmedSid, expectedHostGen: initialHostGen)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == initialHostGen, let s = self.state else { return }
                s.threadSwitchInFlightSessionIds.remove(trimmedSid)
                if let note {
                    s.composerStatusNote = note
                    s.composerStatusExpiry = s.elapsedTime + 3.5
                }
                s.markDirty()
            }
        }

        guard !offlineOnly else {
            cleanupOnMain()
            return (false, "Offline mode — cannot switch thread")
        }
        guard !trimmedSid.isEmpty,
              !trimmedSid.hasPrefix("offline-"),
              let encodedSid = Self.encodePathSegment(trimmedSid) else {
            cleanupOnMain()
            return (false, "Invalid session")
        }
        if verifiedSecret == nil {
            await verifyPairingSecret()
        }
        let (reqCtx, snapshotHostGen) = snapshotRequestContextWithHostGen()
        guard snapshotHostGen == initialHostGen else {
            cleanupOnMain()
            return (false, "Host changed")
        }

        // Fail-closed `/segments` preflight: verify the viewed session is still the thread's active segment.
        // If preflight fails or is malformed, abort rather than silently switching an unknown active segment.
        guard let segURL = URL(string: "/api/threads/\(encodedSid)/segments", relativeTo: reqCtx.baseURL) else {
            cleanupOnMain(note: "Switch failed: invalid host URL")
            return (false, "Invalid host URL")
        }
        do {
            let segReq = Self.makeAuthenticatedGet(url: segURL, context: reqCtx)
            let (segData, segResp) = try await reqCtx.session.data(for: segReq)
            guard currentHostSwitchGen == initialHostGen else {
                cleanupOnMain()
                return (false, "Host changed")
            }
            let segStatus = (segResp as? HTTPURLResponse)?.statusCode ?? 0
            guard segStatus == 200,
                  let segObj = try? JSONSerialization.jsonObject(with: segData) as? [String: Any],
                  let activeSegId = segObj["activeSessionId"] as? String,
                  !activeSegId.isEmpty else {
                if segStatus == 401 { markNeedsPairing(expectedHostGen: initialHostGen) }
                let errMsg = ((try? JSONSerialization.jsonObject(with: segData)) as? [String: Any])?["error"] as? String
                    ?? (segStatus > 0 ? "HTTP \(segStatus)" : "Unable to verify active segment")
                cleanupOnMain(note: "Switch failed: \(errMsg)")
                return (false, errMsg)
            }
            if activeSegId != trimmedSid {
                releaseThreadSwitch(sessionId: trimmedSid, expectedHostGen: initialHostGen)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == initialHostGen, let s = self.state else { return }
                    // Always clear the in-flight marker even if user navigated away before preflight returned.
                    s.threadSwitchInFlightSessionIds.remove(trimmedSid)
                    if self.currentSessionSelectionGen == pinnedSelectionGen && s.activeSessionId == trimmedSid {
                        self.selectSession(
                            activeSegId,
                            expectedGeneration: pinnedSelectionGen,
                            expectedHostGen: initialHostGen
                        )
                        s.composerStatusNote = "Thread already continued — opened active segment"
                        s.composerStatusExpiry = s.elapsedTime + 3.2
                    }
                    s.markDirty()
                }
                return (true, "Opened active segment")
            }
        } catch {
            guard currentHostSwitchGen == initialHostGen else {
                cleanupOnMain()
                return (false, "Host changed")
            }
            cleanupOnMain(note: "Switch failed: host unreachable")
            return (false, "Host unreachable")
        }

        guard currentHostSwitchGen == initialHostGen else {
            cleanupOnMain()
            return (false, "Host changed")
        }
        guard let url = URL(string: "/api/threads/\(encodedSid)/switch", relativeTo: reqCtx.baseURL) else {
            cleanupOnMain()
            return (false, "Invalid host URL")
        }
        var body: [String: Any] = [
            "targetBackend": targetBackend,
            "clientId": clientId,
            "expectedActiveSessionId": trimmedSid
        ]
        if ProfileOptionModel.backendSupportsNamedProfiles(targetBackend),
           let trimmedProfile = profile?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedProfile.isEmpty,
           trimmedProfile != "main" {
            body["profile"] = trimmedProfile
        }
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: reqCtx)
        do {
            let (data, resp) = try await reqCtx.session.data(for: req)
            guard currentHostSwitchGen == initialHostGen else {
                cleanupOnMain()
                return (false, "Host changed")
            }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(status),
               let nextSid = obj?["activeSessionId"] as? String, !nextSid.isEmpty {
                let targetLabel: String = {
                    switch targetBackend.lowercased() {
                    case "codex":
                        if let p = profile, !p.isEmpty, p != "main" {
                            return "Codex (\(p))"
                        }
                        return "Codex"
                    case "antigravity": return "Gemini"
                    default:
                        if let p = profile, !p.isEmpty, p != "main" {
                            return "Claude (\(p))"
                        }
                        return "Claude"
                    }
                }()
                releaseThreadSwitch(sessionId: trimmedSid, expectedHostGen: initialHostGen)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == initialHostGen, let s = self.state else { return }
                    s.threadSwitchInFlightSessionIds.remove(trimmedSid)
                    var draftKeptOnPrior = false
                    // Only migrate unsent draft & switch view if the user never navigated away (guards A->B->A race).
                    if self.currentSessionSelectionGen == pinnedSelectionGen && s.activeSessionId == trimmedSid && nextSid != trimmedSid {
                        let sourceHadDraft = !s.composerEditor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !s.pendingAttachments.isEmpty
                        let transferred = s.transferCarryOverDraft(from: trimmedSid, to: nextSid)
                        draftKeptOnPrior = sourceHadDraft && !transferred
                        self.selectSession(
                            nextSid,
                            expectedGeneration: pinnedSelectionGen,
                            expectedHostGen: initialHostGen
                        )
                    }
                    s.composerStatusNote = draftKeptOnPrior
                        ? "Continued in \(targetLabel) — previous draft kept on prior segment"
                        : "Continued in \(targetLabel)"
                    s.composerStatusExpiry = s.elapsedTime + 3.5
                    s.markDirty()
                }
                fetchQuota()
                return (true, "Continued in \(targetLabel)")
            } else {
                let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                if status == 401 { markNeedsPairing(expectedHostGen: initialHostGen) }
                cleanupOnMain(note: "Switch failed: \(errMsg)")
                return (false, errMsg)
            }
        } catch {
            guard currentHostSwitchGen == initialHostGen else {
                cleanupOnMain()
                return (false, "Host changed")
            }
            cleanupOnMain(note: "Switch failed: host unreachable")
            return (false, "Host unreachable")
        }
    }

    /// Updates the host's default permission mode for all new sessions (`POST /api/settings/default-mode`).
    public func setDefaultPermissionMode(mode: String) {
        guard !offlineOnly else { return }
        let expectedHostGen = currentHostSwitchGen
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let url = URL(string: "/api/settings/default-mode", relativeTo: self.baseURL) else { return }
            let req = self.makeAuthenticatedPost(url: url, body: ["permissionMode": mode])
            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let persisted = (obj?["defaultPermissionMode"] as? String) ?? mode
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentHostSwitchGen == expectedHostGen, let s = self.state else { return }
                        s.defaultPermissionMode = persisted
                        if !s.newSessionSheet.isOpen,
                           let idx = s.newSessionSheet.modes.firstIndex(where: { $0.id == persisted }) {
                            s.newSessionSheet.selectedModeIndex = idx
                        }
                        s.markDirty()
                    }
                }
            } catch {
                // Best-effort host default sync
            }
        }
    }

    /// Updates a session's permission mode (`POST /api/sessions/:id/settings`).
    public func setPermissionMode(sessionId: String, mode: String) {
        if sessionId.hasPrefix("offline-") {
            guard self.allowDemoFallback else {
                self.setStatusNote("Host offline — cannot change mode")
                return
            }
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
    public func interruptSession(sessionId: String, completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        if sessionId.hasPrefix("offline-") {
            if self.allowDemoFallback {
                self.setStatusNote("Interrupted (demo)")
            } else {
                self.setStatusNote("Host offline — cannot interrupt")
            }
            let ok = self.allowDemoFallback
            if let completion {
                Task { @MainActor in completion(ok) }
            }
            return
        }
        Task { [weak self] in
            var succeeded = false
            defer {
                if let completion {
                    let result = succeeded
                    Task { @MainActor in completion(result) }
                }
            }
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
                    succeeded = true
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

    /// Renames a session on the host (`POST /api/sessions/:id/title` with `["title": title]`).
    public func renameSession(sessionId: String, title: String, expectedHostGen: UInt64? = nil) {
        let cleanTitle = SessionTitleFormatter.collapseWhitespace(title)
        guard !sessionId.isEmpty, !cleanTitle.isEmpty, !sessionId.hasPrefix("offline-"), !offlineOnly else { return }
        let pinnedHostGen = expectedHostGen ?? currentHostSwitchGen
        Task { [weak self] in
            guard let self else { return }
            _ = await self.renameSessionResult(
                sessionId: sessionId,
                title: cleanTitle,
                expectedHostGen: pinnedHostGen
            )
        }
    }

    /// Renames a session on the host (`POST /api/sessions/:id/title`) and updates local session state on success.
    @discardableResult
    public func renameSessionResult(
        sessionId: String,
        title: String,
        expectedHostGen: UInt64? = nil
    ) async -> Bool {
        let pinnedHostGen = expectedHostGen ?? currentHostSwitchGen
        let cleanTitle = SessionTitleFormatter.collapseWhitespace(title)
        guard !offlineOnly, !sessionId.isEmpty, !sessionId.hasPrefix("offline-"), !cleanTitle.isEmpty else {
            return false
        }
        if verifiedSecret == nil {
            await verifyPairingSecret()
        }
        let (reqCtx, snapshotHostGen) = snapshotRequestContextWithHostGen()
        guard snapshotHostGen == pinnedHostGen else { return false }
        guard let encodedSid = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedSid)/title", relativeTo: reqCtx.baseURL) else {
            return false
        }
        let req = Self.makeAuthenticatedPost(url: url, body: ["title": cleanTitle], context: reqCtx)
        do {
            let (_, resp) = try await reqCtx.session.data(for: req)
            guard currentHostSwitchGen == pinnedHostGen else { return false }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == pinnedHostGen, let s = self.state else { return }
                    if let idx = s.sessions.firstIndex(where: { $0.id == sessionId }) {
                        s.sessions[idx].title = cleanTitle
                        s.markDirty()
                    }
                }
                return true
            } else if status == 401 {
                markNeedsPairing(expectedHostGen: pinnedHostGen)
            }
            return false
        } catch {
            return false
        }
    }

    /// Archives a session (`POST /api/sessions/:id/archive` with `["archived": true]`).
    public func archiveSession(sessionId: String) {
        if sessionId.hasPrefix("offline-") {
            guard self.allowDemoFallback else {
                self.setStatusNote("Host offline — cannot archive")
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                s.sessions.removeAll { $0.id == sessionId }
                if s.activeSessionId == sessionId {
                    s.activeSessionId = s.sessions.first?.id
                    s.activeSessionCwd = s.sessions.first?.cwd
                    self.stateLock.lock()
                    self._activeSessionId = s.activeSessionId
                    self._streamedSessionId = s.activeSessionId
                    self._firstSessionId = s.sessions.first?.id
                    self.stateLock.unlock()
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
                    self.clearSessionTracking(sessionId: sessionId)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let s = self.state else { return }
                        s.sessions.removeAll { $0.id == sessionId }
                        self.stateLock.lock()
                        self._firstSessionId = s.sessions.first?.id
                        self.stateLock.unlock()
                        s.composerStatusNote = "Session archived"
                        s.composerStatusExpiry = s.elapsedTime + 2.8
                        if s.activeSessionId == sessionId, let next = s.sessions.first {
                            self.selectSession(next.id)
                        } else if s.activeSessionId == sessionId {
                            s.activeSessionId = nil
                            s.activeSessionCwd = nil
                            self.stateLock.lock()
                            self.sessionSelectionGen &+= 1
                            self._activeSessionId = nil
                            self._streamedSessionId = nil
                            let prev = self.sessionStreamTask
                            self.sessionStreamTask = nil
                            self.stateLock.unlock()
                            prev?.cancel()
                            s.markDirty()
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

    /// Launches a blind read-only cross-model second opinion (`POST /api/sessions/:id/review`).
    public func requestBlindReview(sessionId: String, targetBackend: String) {
        postSessionOrchestrationAction(
            sessionId: sessionId,
            actionPath: "review",
            body: ["backend": targetBackend, "clientId": "rev-\(UUID().uuidString.prefix(12))"],
            progressNote: "Starting blind \(targetBackend) review…",
            successNote: "Blind review started"
        )
    }

    /// Hands off the current thread to another backend (`POST /api/sessions/:id/handoff`).
    public func requestCrossModelHandoff(sessionId: String, targetBackend: String) {
        postSessionOrchestrationAction(
            sessionId: sessionId,
            actionPath: "handoff",
            body: ["backend": targetBackend, "clientId": "ho-\(UUID().uuidString.prefix(12))"],
            progressNote: "Handing off to \(targetBackend)…",
            successNote: "Handed off to \(targetBackend)"
        )
    }

    /// Forks the active session into a branched copy (`POST /api/sessions/:id/fork`).
    public func forkSession(sessionId: String) {
        postSessionOrchestrationAction(
            sessionId: sessionId,
            actionPath: "fork",
            body: ["clientId": "fork-\(UUID().uuidString.prefix(12))"],
            progressNote: "Forking session…",
            successNote: "Session forked"
        )
    }

    private func postSessionOrchestrationAction(
        sessionId: String,
        actionPath: String,
        body: [String: Any],
        progressNote: String,
        successNote: String
    ) {
        guard !sessionId.hasPrefix("offline-") else {
            setStatusNote("Requires live Superspace host")
            return
        }
        setStatusNote(progressNote)
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let encodedSid = Self.encodePathSegment(sessionId),
                  let url = URL(string: "/api/sessions/\(encodedSid)/\(actionPath)", relativeTo: self.baseURL) else { return }
            let req = self.makeAuthenticatedPost(url: url, body: body)
            do {
                let (data, resp) = try await self.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if status >= 200 && status < 300 {
                    let newId = (obj?["id"] as? String) ?? (obj?["sessionId"] as? String)
                    self.setStatusNote(successNote)
                    if let newId, !newId.isEmpty {
                        DispatchQueue.main.async { [weak self] in
                            self?.selectSession(newId)
                        }
                    }
                } else {
                    let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                    if status == 401 { self.markNeedsPairing() }
                    self.setStatusNote("Host: \(errMsg)")
                }
            } catch {
                self.setStatusNote("Action failed")
            }
        }
    }

    /// Pure URL builder for `GET /api/sessions/:id/changes` (optional `?file=...`).
    public static func changesURL(baseURL: URL, sessionId: String, file: String? = nil) -> URL? {
        guard let encodedSid = encodePathSegment(sessionId),
              var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        comps.percentEncodedPath = "/api/sessions/\(encodedSid)/changes"
        if let file, !file.isEmpty {
            comps.queryItems = [URLQueryItem(name: "file", value: file)]
        }
        return comps.url
    }

    /// Pure URL builder for `GET /api/sessions/:id/branch` (optional `?file=...` for lazy hunk loading).
    public static func branchDiffURL(baseURL: URL, sessionId: String, file: String? = nil) -> URL? {
        guard let encodedSid = encodePathSegment(sessionId),
              var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        comps.percentEncodedPath = "/api/sessions/\(encodedSid)/branch"
        if let file, !file.isEmpty {
            comps.queryItems = [URLQueryItem(name: "file", value: file)]
        }
        return comps.url
    }

    /// Atomically advances the monotonic diff request generation and active diff source under `stateLock`
    /// and mirrors both onto `WorkspaceState` so late responses from an older source or generation are dropped.
    /// - For full fetches (`isFullFetch == true`), immediately clears any stale `sessionChanges` from a different
    ///   loaded source so working-tree files cannot linger while a branch diff is loading (or vice versa).
    /// - For single-file lazy hunk fetches (`isFullFetch == false`), refuses to supersede an in-flight fetch or
    ///   merge into a different loaded source (returns `nil`).
    private func beginChangesFetch(source: WorkspaceState.SessionDiffSource, isFullFetch: Bool) -> UInt64? {
        if !isFullFetch {
            let sourceMatchesActive = stateLock.withLock { self.activeChangesSource == source }
            guard sourceMatchesActive else { return nil }
            if Thread.isMainThread, let s = self.state, !s.canMergeSingleFileChanges(source: source) {
                return nil
            }
        }
        let gen: UInt64 = stateLock.withLock {
            changesFetchGen &+= 1
            activeChangesSource = source
            return changesFetchGen
        }
        let applyMain: () -> Void = { [weak self] in
            guard let self, let s = self.state else { return }
            s.sessionChangesSource = source
            s.sessionChangesRequestGen = gen
            if isFullFetch && s.sessionChangesLoadedSource != source {
                s.sessionChanges = nil
                s.sessionChangesLoadedSource = nil
                s.selectedDiffFilePath = nil
                s.activeDiffHunkIndex = 0
                s.pendingDiffSelectLastHunkPath = nil
                s.diffScrollSpring.snap(to: 0)
                s.diffScrollY = 0
                s.markDirty()
            }
        }
        if Thread.isMainThread {
            applyMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let stillLatest = self.stateLock.withLock { self.changesFetchGen == gen && self.activeChangesSource == source }
                guard stillLatest else { return }
                applyMain()
            }
        }
        return gen
    }

    /// Fetches uncommitted git diffs for a session (`GET /api/sessions/:id/changes` or `?file=...`).
    public func fetchChanges(sessionId: String, file: String? = nil) {
        guard !sessionId.hasPrefix("offline-") else { return }
        let isFullFetch = (file == nil || file?.isEmpty == true)
        guard let reqGen = beginChangesFetch(source: .workingTree, isFullFetch: isFullFetch) else { return }
        Task { [weak self] in
            await self?.performFetchChanges(sessionId: sessionId, file: file, requestGen: reqGen)
        }
    }

    /// Fetches cumulative branch diff (`mergeBase..HEAD`) for a worktree session (`GET /api/sessions/:id/branch` or `?file=...`),
    /// so committed worktree changes display cleanly even when the working tree is clean.
    public func fetchBranchDiff(sessionId: String, file: String? = nil) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-") else { return }
        let isFullFetch = (file == nil || file?.isEmpty == true)
        guard let reqGen = beginChangesFetch(source: .branch, isFullFetch: isFullFetch) else { return }
        Task { [weak self] in
            await self?.performFetchBranchDiff(sessionId: sessionId, file: file, requestGen: reqGen)
        }
    }

    // MARK: - Workspace File Search & Read-Only File Preview (`GET /api/sessions/:id/files` & `/file?meta=1`)

    /// Decodes either a bare JSON string array (`["src/a.swift"]`, as returned by `server/main.ts`)
    /// or an object wrapper (`{ "files": ["src/a.swift"] }`).
    public static func parseSessionFiles(_ data: Data) -> [String]? {
        if let arr = try? JSONDecoder().decode([String].self, from: data) {
            return arr
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let files = obj["files"] as? [String] {
            return files
        }
        return nil
    }

    /// Decodes `FilePreviewMeta` from `GET /api/sessions/:id/file?meta=1`.
    public static func parseFilePreview(_ data: Data) -> FilePreviewModel? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = obj["path"] as? String, !path.isEmpty,
              let kind = obj["kind"] as? String, !kind.isEmpty else {
            return nil
        }
        let name = obj["name"] as? String
        let mime = (obj["mime"] as? String) ?? "text/plain"
        let language = obj["language"] as? String
        let size = (obj["size"] as? Int) ?? Int((obj["size"] as? Double) ?? 0)
        let truncated = (obj["truncated"] as? Bool) ?? false
        let rawText = obj["text"] as? String
        let lines: [String]
        if let rawText {
            let normalized = rawText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            lines = normalized.isEmpty ? [] : normalized.components(separatedBy: "\n")
        } else {
            lines = []
        }
        return FilePreviewModel(
            path: path,
            name: name,
            kind: kind,
            mime: mime,
            language: language,
            size: size,
            truncated: truncated,
            lines: lines,
            error: nil
        )
    }

    internal struct AtomicRequestContext {
        let baseURL: URL
        let origin: String
        let verifiedSecret: String?
        let clientDeviceId: String?
        let session: URLSession
    }

    internal func beginReviewForwardInfoFetch() -> UInt64 {
        stateLock.withLock {
            reviewForwardInfoGen &+= 1
            return reviewForwardInfoGen
        }
    }

    internal func beginReviewForwardSend() -> UInt64 {
        stateLock.withLock {
            reviewForwardSendGen &+= 1
            return reviewForwardSendGen
        }
    }

    internal func tryReserveCouncilLaunch(sessionId: String) -> Bool {
        stateLock.withLock {
            guard !inFlightCouncilSessionIds.contains(sessionId) else { return false }
            inFlightCouncilSessionIds.insert(sessionId)
            return true
        }
    }

    internal func releaseCouncilLaunch(sessionId: String, expectedHostGen: UInt64) {
        stateLock.withLock {
            if hostSwitchGen == expectedHostGen {
                inFlightCouncilSessionIds.remove(sessionId)
            }
        }
    }

    internal func snapshotRequestContextWithHostGen() -> (context: AtomicRequestContext, hostGen: UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let ctx = AtomicRequestContext(
            baseURL: _baseURL,
            origin: Self.canonicalOrigin(for: _baseURL),
            verifiedSecret: _verifiedSecret,
            clientDeviceId: _clientDeviceId,
            session: _session
        )
        return (ctx, hostSwitchGen)
    }

    public var currentHostSwitchGen: UInt64 {
        stateLock.withLock { hostSwitchGen }
    }

    public var currentSessionSelectionGen: UInt64 {
        stateLock.withLock { sessionSelectionGen }
    }

    internal func invalidateReviewForwardGenerations() {
        stateLock.withLock {
            reviewForwardInfoGen &+= 1
            reviewForwardSendGen &+= 1
        }
    }

    internal func snapshotRequestContext() -> AtomicRequestContext {
        stateLock.lock()
        defer { stateLock.unlock() }
        return AtomicRequestContext(
            baseURL: _baseURL,
            origin: Self.canonicalOrigin(for: _baseURL),
            verifiedSecret: _verifiedSecret,
            clientDeviceId: _clientDeviceId,
            session: _session
        )
    }

    internal static func makeAuthenticatedPost(
        url: URL,
        body: [String: Any],
        context: AtomicRequestContext
    ) -> URLRequest {
        makeAuthenticatedJSONRequest(url: url, method: "POST", body: body, context: context)
    }

    internal static func makeAuthenticatedPatch(
        url: URL,
        body: [String: Any],
        context: AtomicRequestContext
    ) -> URLRequest {
        makeAuthenticatedJSONRequest(url: url, method: "PATCH", body: body, context: context)
    }

    private static func makeAuthenticatedJSONRequest(
        url: URL,
        method: String,
        body: [String: Any],
        context: AtomicRequestContext
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(context.origin, forHTTPHeaderField: "Origin")
        if let devId = context.clientDeviceId, !devId.isEmpty {
            req.setValue(devId, forHTTPHeaderField: "X-Superspace-Device-Id")
        }
        if let key = context.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    internal static func makeAuthenticatedGet(
        url: URL,
        context: AtomicRequestContext
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue(context.origin, forHTTPHeaderField: "Origin")
        if let devId = context.clientDeviceId, !devId.isEmpty {
            req.setValue(devId, forHTTPHeaderField: "X-Superspace-Device-Id")
        }
        if let key = context.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        return req
    }

    /// Percent-encodes a single URL query parameter value, explicitly encoding literal `+` as `%2B`
    /// so Express/URLSearchParams never decode `+` as a space.
    public static func percentEncodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#%?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Synchronously allocates the next generation for a session file search so late-starting async tasks
    /// can never supersede a newer user query.
    public func beginSessionFilesFetch() -> UInt64 {
        stateLock.withLock {
            sessionFilesFetchGen &+= 1
            return sessionFilesFetchGen
        }
    }

    /// Synchronously allocates the next generation for a file preview fetch so late-starting async tasks
    /// can never supersede a newer file selection.
    public func beginFilePreviewFetch() -> UInt64 {
        stateLock.withLock {
            filePreviewFetchGen &+= 1
            return filePreviewFetchGen
        }
    }

    /// Debounces live query fetches while typing in `⌘P` Quick File Picker.
    public func scheduleSessionFilesFetch(sessionId: String, query: String) {
        guard !offlineOnly, !sessionId.isEmpty, !sessionId.hasPrefix("offline-") else { return }
        recordScheduledNetworkRequest()
        let gen = beginSessionFilesFetch()
        let prevTask: Task<Void, Never>? = stateLock.withLock {
            let old = sessionFilesDebounceTask
            sessionFilesDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 90_000_000)
                guard !Task.isCancelled, let self else { return }
                _ = await self.fetchSessionFiles(sessionId: sessionId, query: query, generation: gen)
            }
            return old
        }
        prevTask?.cancel()
    }

    /// Fetches matching relative file paths for a session (`GET /api/sessions/:id/files?q=...`).
    /// Captures an immutable host/auth context and commits strictly on main thread iff origin, active session,
    /// and fetch sequence still match.
    @discardableResult
    public func fetchSessionFiles(
        sessionId: String,
        query: String = "",
        generation: UInt64? = nil
    ) async -> [String]? {
        guard !offlineOnly, !sessionId.isEmpty, !sessionId.hasPrefix("offline-"),
              let encodedSid = Self.encodePathSegment(sessionId) else {
            return nil
        }
        recordScheduledNetworkRequest()
        let ctx = snapshotRequestContext()
        let myGen = generation ?? beginSessionFilesFetch()
        guard var comps = URLComponents(url: ctx.baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.percentEncodedPath = "/api/sessions/\(encodedSid)/files"
        comps.percentEncodedQuery = "q=\(Self.percentEncodeQueryValue(query))"
        guard let url = comps.url else { return nil }

        var req = URLRequest(url: url)
        if let key = ctx.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }

        do {
            let (data, resp) = try await ctx.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let files = Self.parseSessionFiles(data) else {
                return nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                guard self.originString == ctx.origin else { return }
                guard s.activeSessionId == sessionId else { return }
                let isLatest = self.stateLock.withLock { self.sessionFilesFetchGen == myGen }
                guard isLatest else { return }
                s.sessionFiles = files
                s.sessionFilesSessionId = sessionId
                s.markDirty()
                self.onSessionFilesUpdated?()
            }
            return files
        } catch {
            return nil
        }
    }

    /// Fetches verified read-only workspace file preview metadata & inline text (`GET /api/sessions/:id/file?path=...&meta=1`).
    /// Captures an immutable host/auth context and commits strictly on main thread iff origin, `state.activeSessionId`,
    /// requested path, and latest request sequence match.
    @discardableResult
    internal func fetchFilePreview(
        sessionId: String,
        path: String,
        generation: UInt64? = nil,
        jumpToLine: Int? = nil,
        capturedContext: AtomicRequestContext? = nil,
        capturedHostGen: UInt64? = nil
    ) async -> FilePreviewModel? {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-"), !path.isEmpty,
              let encodedSid = Self.encodePathSegment(sessionId) else {
            return nil
        }
        let fallback = snapshotRequestContextWithHostGen()
        let ctx = capturedContext ?? fallback.context
        let myHostGen = capturedHostGen ?? fallback.hostGen
        let myGen = generation ?? beginFilePreviewFetch()
        let stillValidBeforeSend = stateLock.withLock {
            self.hostSwitchGen == myHostGen && self.filePreviewFetchGen == myGen
        }
        guard stillValidBeforeSend else { return nil }
        guard var comps = URLComponents(url: ctx.baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.percentEncodedPath = "/api/sessions/\(encodedSid)/file"
        comps.percentEncodedQuery = "path=\(Self.percentEncodeQueryValue(path))&meta=1"
        guard let url = comps.url else { return nil }

        var req = URLRequest(url: url)
        if let key = ctx.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }

        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let result: FilePreviewModel
            if status == 200, let parsed = Self.parseFilePreview(data) {
                result = parsed
            } else {
                let errMsg: String = {
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let msg = obj["error"] as? String, !msg.isEmpty {
                        return msg
                    }
                    if status == 403 { return "Access to restricted file is forbidden" }
                    if status == 404 { return "File not found in workspace" }
                    if status == 413 { return "File exceeds preview size limit" }
                    if status == 415 { return "Unsupported file type for preview" }
                    return status > 0 ? "Could not open file (HTTP \(status))" : "Could not open file"
                }()
                result = FilePreviewModel(
                    path: path,
                    kind: "error",
                    mime: "text/plain",
                    size: 0,
                    truncated: false,
                    lines: [],
                    error: errMsg
                )
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                guard self.originString == ctx.origin else { return }
                guard s.activeSessionId == sessionId else { return }
                guard s.filePreviewLoadingPath == nil || s.filePreviewLoadingPath == path else { return }
                let isLatest = self.stateLock.withLock { self.filePreviewFetchGen == myGen }
                guard isLatest else { return }
                s.filePreview = result
                s.filePreviewLoadingPath = nil
                if let target = jumpToLine, target >= 1, result.error == nil, result.isInlineTextKind, !result.lines.isEmpty {
                    let clampedLine = max(1, min(target, result.lines.count))
                    s.fileViewerHighlightPath = result.path
                    s.fileViewerHighlightLine = clampedLine
                    let targetY = max(0.0, Double(clampedLine - 4) * Double(FileViewerView.lineHeightPt))
                    s.fileViewerScrollSpring.snap(to: targetY)
                    s.fileViewerScrollY = targetY
                } else {
                    s.fileViewerHighlightPath = nil
                    s.fileViewerHighlightLine = nil
                    s.fileViewerScrollSpring.snap(to: 0)
                    s.fileViewerScrollY = 0
                }
                s.markDirty()
            }
            return result
        } catch {
            let errModel = FilePreviewModel(
                path: path,
                kind: "error",
                mime: "text/plain",
                size: 0,
                truncated: false,
                lines: [],
                error: "Could not load file from host"
            )
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                guard self.originString == ctx.origin else { return }
                guard s.activeSessionId == sessionId else { return }
                guard s.filePreviewLoadingPath == nil || s.filePreviewLoadingPath == path else { return }
                let isLatest = self.stateLock.withLock { self.filePreviewFetchGen == myGen }
                guard isLatest else { return }
                s.filePreview = errModel
                s.filePreviewLoadingPath = nil
                s.markDirty()
            }
            return errModel
        }
    }

    internal func applyFetchedSessionChangesOnMain(
        _ parsed: SessionChangesModel,
        sessionId: String,
        file: String?,
        source: WorkspaceState.SessionDiffSource,
        requestGen: UInt64,
        hostGen: UInt64
    ) {
        let isLatest: Bool = self.stateLock.withLock {
            self.hostSwitchGen == hostGen
                && self.changesFetchGen == requestGen
                && self.activeChangesSource == source
        }
        guard isLatest,
              let s = self.state,
              s.shouldApplySessionChangesResponse(sessionId: sessionId, source: source, requestGen: requestGen) else {
            return
        }
        if let targetFile = file, !targetFile.isEmpty {
            // Single-file lazy hunk responses MUST only merge into a loaded file list from the exact same diff source.
            guard s.canMergeSingleFileChanges(source: source),
                  let existing = s.sessionChanges else {
                return
            }
            if let loaded = parsed.files.first(where: { $0.path == targetFile }) {
                let mergedFiles = existing.files.map { $0.path == targetFile ? loaded : $0 }
                s.sessionChanges = SessionChangesModel(
                    git: parsed.git,
                    branch: parsed.branch ?? existing.branch,
                    files: mergedFiles,
                    note: parsed.note ?? existing.note
                )
            }
        } else {
            s.sessionChanges = parsed
            s.sessionChangesLoadedSource = source
        }
        let validFiles = s.sessionChanges?.files ?? []
        if s.selectedDiffFilePath == nil || !validFiles.contains(where: { $0.path == s.selectedDiffFilePath }) {
            let riskOrderedFirst = s.sessionChanges.map { s.cachedDiffGuidance(for: $0).orderedFiles.first?.path } ?? DiffGuidance.orderedFiles(validFiles).first?.path
            s.selectedDiffFilePath = riskOrderedFirst
            s.activeDiffHunkIndex = 0
            s.pendingDiffSelectLastHunkPath = nil
            s.diffScrollSpring.snap(to: 0)
            s.diffScrollY = 0
        } else if let pendingPath = s.pendingDiffSelectLastHunkPath,
                  pendingPath == s.selectedDiffFilePath,
                  let loaded = validFiles.first(where: { $0.path == pendingPath }),
                  !loaded.hunks.isEmpty {
            let lastIdx = loaded.hunks.count - 1
            s.activeDiffHunkIndex = lastIdx
            s.pendingDiffSelectLastHunkPath = nil
            let offsetY = Double(DiffsView.hunkContentOffsetY(
                in: loaded,
                hunkIndex: lastIdx,
                collapseUnchanged: s.diffCollapseUnchanged
            ))
            s.diffScrollSpring.snap(to: offsetY)
            s.diffScrollY = offsetY
        }
        s.markDirty()
        if let latestChanges = s.sessionChanges {
            self.onSessionChangesUpdated?(sessionId, latestChanges)
        }
    }

    private func applyFetchedSessionChanges(
        _ parsed: SessionChangesModel,
        sessionId: String,
        file: String?,
        source: WorkspaceState.SessionDiffSource,
        requestGen: UInt64,
        hostGen: UInt64
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.applyFetchedSessionChangesOnMain(
                parsed,
                sessionId: sessionId,
                file: file,
                source: source,
                requestGen: requestGen,
                hostGen: hostGen
            )
        }
    }

    private func performFetchChanges(sessionId: String, file: String?, requestGen: UInt64) async {
        let captured = snapshotRequestContextWithHostGen()
        let ctx = captured.context
        let myHostGen = captured.hostGen
        guard let url = Self.changesURL(baseURL: ctx.baseURL, sessionId: sessionId, file: file) else { return }

        let req = Self.makeAuthenticatedGet(url: url, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let parsed = parseSessionChanges(obj)
            applyFetchedSessionChanges(
                parsed,
                sessionId: sessionId,
                file: file,
                source: .workingTree,
                requestGen: requestGen,
                hostGen: myHostGen
            )
        } catch {
            // Host offline or session folder has no git repo
        }
    }

    private func performFetchBranchDiff(sessionId: String, file: String?, requestGen: UInt64) async {
        let captured = snapshotRequestContextWithHostGen()
        let ctx = captured.context
        let myHostGen = captured.hostGen
        guard let url = Self.branchDiffURL(baseURL: ctx.baseURL, sessionId: sessionId, file: file) else { return }

        let req = Self.makeAuthenticatedGet(url: url, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let rawParsed = parseSessionChanges(obj)
            let branchLabel: String? = {
                let src = (obj["branch"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let base = (obj["baseBranch"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let src, !src.isEmpty, let base, !base.isEmpty {
                    return "\(src) vs \(base)"
                }
                return src ?? rawParsed.branch
            }()
            let parsed = SessionChangesModel(
                git: rawParsed.git,
                branch: branchLabel,
                files: rawParsed.files,
                note: rawParsed.note
            )
            applyFetchedSessionChanges(
                parsed,
                sessionId: sessionId,
                file: file,
                source: .branch,
                requestGen: requestGen,
                hostGen: myHostGen
            )
        } catch {
            // Host offline or not a git worktree
        }
    }

    /// Fetches per-turn hidden-ref git checkpoints for a session (`GET /api/sessions/:id/checkpoints`).
    public func fetchCheckpoints(for sessionId: String) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-") else { return }
        Task { [weak self] in
            await self?.performFetchCheckpoints(sessionId: sessionId)
        }
    }

    private func performFetchCheckpoints(sessionId: String) async {
        guard let encodedSid = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedSid)/checkpoints", relativeTo: baseURL) else { return }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)

        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let rawList = obj["checkpoints"] as? [[String: Any]] ?? []
            let parsed: [TurnCheckpointModel] = rawList.compactMap { c in
                guard let turn = c["turn"] as? Int,
                      let ref = c["ref"] as? String,
                      let oid = c["oid"] as? String else { return nil }
                return TurnCheckpointModel(
                    turn: turn,
                    ref: ref,
                    oid: oid,
                    headOid: (c["headOid"] as? String) ?? "",
                    branch: c["branch"] as? String,
                    reason: (c["reason"] as? String) ?? "turn",
                    createdAt: (c["createdAt"] as? Double) ?? 0,
                    filesChanged: (c["filesChanged"] as? Int) ?? 0,
                    added: (c["added"] as? Int) ?? 0,
                    removed: (c["removed"] as? Int) ?? 0
                )
            }
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state, s.activeSessionId == sessionId else { return }
                if s.turnCheckpoints != parsed {
                    s.turnCheckpoints = parsed
                    s.markDirty()
                }
            }
        } catch {
            // Host offline or session folder has no git repo
        }
    }

    /// Refreshes checkpoints and active diffs after a checkpoint revert ONLY if the reverted session
    /// is still the active session on the same host, preserving the session's active diff source.
    internal func refreshAfterCheckpointRevertOnMain(sessionId: String, expectedHostGen: UInt64) {
        guard self.currentHostSwitchGen == expectedHostGen,
              let s = self.state,
              s.activeSessionId == sessionId else {
            return
        }
        self.fetchCheckpoints(for: sessionId)
        if s.sessionChangesSource == .branch {
            self.fetchBranchDiff(sessionId: sessionId)
        } else {
            self.fetchChanges(sessionId: sessionId)
        }
    }

    /// Reverts the workspace to a prior per-turn checkpoint (`POST /api/sessions/:id/checkpoints/:turn/revert`).
    public func revertCheckpoint(sessionId: String, turn: Int) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-"), turn > 0 else { return }
        let captured = snapshotRequestContextWithHostGen()
        let myHostGen = captured.hostGen
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard self.currentHostSwitchGen == myHostGen,
                  let encodedSid = Self.encodePathSegment(sessionId),
                  let url = URL(string: "/api/sessions/\(encodedSid)/checkpoints/\(turn)/revert", relativeTo: captured.context.baseURL) else {
                return
            }
            let req = self.makeAuthenticatedPost(url: url, body: [:])
            do {
                let (data, resp) = try await captured.context.session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    self.setStatusNote("Reverted to turn \(turn)")
                    DispatchQueue.main.async { [weak self] in
                        self?.refreshAfterCheckpointRevertOnMain(sessionId: sessionId, expectedHostGen: myHostGen)
                    }
                } else {
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let errMsg = obj?["error"] as? String ?? "HTTP \(status)"
                    if status == 401 { self.markNeedsPairing() }
                    self.setStatusNote("Revert failed: \(errMsg)")
                }
            } catch {
                self.setStatusNote("Revert failed (host unreachable)")
            }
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
        if Thread.isMainThread {
            guard let params = beginLoadEarlierOnMain() else { return }
            Task { [weak self] in
                await self?.performLoadEarlierEntries(
                    sessionId: params.sessionId,
                    streamId: params.streamId,
                    cursor: params.cursor
                )
            }
        } else {
            Task { [weak self] in
                guard let self else { return }
                let params = await MainActor.run { [weak self] in
                    self?.beginLoadEarlierOnMain()
                }
                guard let params else { return }
                await self.performLoadEarlierEntries(
                    sessionId: params.sessionId,
                    streamId: params.streamId,
                    cursor: params.cursor
                )
            }
        }
    }

    private func beginLoadEarlierOnMain() -> (sessionId: String, streamId: String, cursor: String)? {
        guard let s = self.state,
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

    private func performLoadEarlierEntries(sessionId: String, streamId: String, cursor: String) async {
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
            var toolInputs: [String: String] = [:]
            var toolDiffHunks: [String: [String]] = [:]
            var toolErrors: Set<String> = []
            var toolPatchStats: [String: ToolPatchStats] = [:]
            var toolAgentIds: [String: String] = [:]
            var toolChildSessionIds: [String: String] = [:]
            for raw in rawEntries {
                if let inp = self.parseToolUseInput(raw) {
                    toolInputs[inp.toolUseId] = inp.summary
                }
                if let linked = self.parseToolUseChildSessionId(raw) {
                    toolChildSessionIds[linked.toolUseId] = linked.childSessionId
                }
                if let res = self.parseToolResult(raw) {
                    if let outText = res.text { toolOutputs[res.toolUseId] = outText }
                    if res.isError { toolErrors.insert(res.toolUseId) }
                    if let stats = res.patchStats { toolPatchStats[res.toolUseId] = stats }
                    if let diffLines = res.diffLines { toolDiffHunks[res.toolUseId] = diffLines }
                    if let aid = res.agentId { toolAgentIds[res.toolUseId] = aid }
                    if let cid = res.childSessionId { toolChildSessionIds[res.toolUseId] = cid }
                }
            }
            let parsed = rawEntries.compactMap { self.parseEntry($0) }
            if !parsed.isEmpty {
                self.stateLock.withLock {
                    var known = self.confirmedServerEntryIdsBySession[sessionId] ?? []
                    for entry in parsed {
                        known.insert(entry.id)
                    }
                    self.confirmedServerEntryIdsBySession[sessionId] = known
                }
            }
            let rawNextCursor = obj["cursor"] as? String
            let nextCursor = (rawNextCursor?.isEmpty == false) ? rawNextCursor : nil

            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state,
                      s.activeSessionId == sessionId,
                      s.currentStreamId == streamId else { return }
                for (tid, outText) in toolOutputs {
                    s.toolOutputsById[tid] = outText
                }
                for (tid, inText) in toolInputs {
                    s.toolInputsById[tid] = inText
                }
                for (tid, diffLines) in toolDiffHunks {
                    s.toolDiffHunksById[tid] = diffLines
                }
                if !toolOutputs.isEmpty || !toolInputs.isEmpty || !toolDiffHunks.isEmpty {
                    s.toolMetadataVersion &+= 1
                }
                s.toolErrorsById.formUnion(toolErrors)
                for (tid, stats) in toolPatchStats {
                    s.toolPatchStatsById[tid] = stats
                }
                for (tid, aid) in toolAgentIds {
                    s.toolAgentIdsById[tid] = aid
                }
                for (tid, cid) in toolChildSessionIds {
                    s.toolChildSessionIdsById[tid] = cid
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

    /// Sends an ephemeral client presence heartbeat (app names only — never window titles) to the host.
    public func sendClientHeartbeat(
        deviceId: String,
        deviceName: String,
        canCaptureWindows: Bool,
        screenRecordingGranted: Bool,
        openApps: [String],
        installedApps: [String],
        activeApp: String?
    ) {
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let url = URL(string: "/api/client/heartbeat", relativeTo: self.baseURL) else { return }
            var body: [String: Any] = [
                "deviceId": deviceId,
                "deviceName": deviceName,
                "platform": "macos",
                "canCaptureWindows": canCaptureWindows,
                "screenRecordingGranted": screenRecordingGranted,
                "openApps": openApps,
                "installedApps": installedApps
            ]
            if let activeApp, !activeApp.isEmpty {
                body["activeApp"] = activeApp
            }
            let req = self.makeAuthenticatedPost(url: url, body: body)
            _ = try? await self.session.data(for: req)
        }
    }

    /// Reports the outcome of a host-dispatched `client_action` (`present_app`) back to the host.
    public func sendClientActionResult(
        actionId: String,
        ok: Bool,
        status: String,
        appName: String,
        error: String? = nil
    ) {
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let url = URL(string: "/api/client/action-result", relativeTo: self.baseURL) else { return }
            var body: [String: Any] = [
                "actionId": actionId,
                "ok": ok,
                "status": status,
                "appName": appName
            ]
            if let error, !error.isEmpty {
                body["error"] = error
            }
            let req = self.makeAuthenticatedPost(url: url, body: body)
            _ = try? await self.session.data(for: req)
        }
    }

    /// Optional hook invoked on the main queue whenever the active host URL switches cleanly.
    public var onHostURLChanged: ((URL) -> Void)?

    /// Verifies that `currentBaseURL` still matches `expectedHostOrigin` before dispatching an
    /// emergency-stop HTTP request (failing closed on host switch or malformed origin).
    public static func desktopStopTargetMatchesExpectedHost(
        currentBaseURL: URL,
        expectedHostOrigin: String?
    ) -> Bool {
        guard let rawExpected = expectedHostOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawExpected.isEmpty else {
            return true
        }
        guard let expectedURL = URL(string: rawExpected), expectedURL.host != nil else {
            return false
        }
        return DesktopBridgeHostBinding.normalizedOrigin(currentBaseURL)
            == DesktopBridgeHostBinding.normalizedOrigin(expectedURL)
    }

    /// Triggers an immediate host-side Embodied Desktop emergency stop (`POST /api/desktop/stop`),
    /// revoking all active desktop grants across sessions. When `expectedHostOrigin` is supplied,
    /// aborts without sending any HTTP request if the client has already switched to a different host.
    public func triggerDesktopEmergencyStop(
        reason: String = "human_emergency_stop",
        expectedHostOrigin: String? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        Task { [weak self] in
            guard let self else {
                completion?(false)
                return
            }
            let initialBase: URL = self.stateLock.withLock { self._baseURL }
            guard Self.desktopStopTargetMatchesExpectedHost(
                currentBaseURL: initialBase,
                expectedHostOrigin: expectedHostOrigin
            ) else {
                completion?(false)
                return
            }

            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }

            let (base, reqSession): (URL, URLSession) = self.stateLock.withLock { (self._baseURL, self._session) }
            guard Self.desktopStopTargetMatchesExpectedHost(
                currentBaseURL: base,
                expectedHostOrigin: expectedHostOrigin
            ) else {
                completion?(false)
                return
            }
            guard let url = URL(string: "/api/desktop/stop", relativeTo: base) else {
                completion?(false)
                return
            }
            let req = self.makeAuthenticatedPost(url: url, body: ["reason": reason])
            do {
                let (_, response) = try await reqSession.data(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let ok = (200..<300).contains(status)
                if !ok {
                    fputs("[Superspace] POST /api/desktop/stop returned HTTP \(status); keeping local emergency suspension latched.\n", stderr)
                }
                completion?(ok)
            } catch {
                fputs("[Superspace] POST /api/desktop/stop failed (\(error.localizedDescription)); keeping local emergency suspension latched.\n", stderr)
                completion?(false)
            }
        }
    }

    /// Pushes explicit partial Embodied Desktop settings (`allowDesktopMode`, `mlxPointerEnabled`,
    /// loopback-validated `mlxPointerURL`) to the Superspace Host (`PATCH /api/desktop/settings`).
    /// Only non-nil fields are included in the JSON patch so toggling one field never clobbers another.
    public func updateDesktopSettings(
        allowDesktopMode: Bool? = nil,
        mlxPointerEnabled: Bool? = nil,
        mlxPointerURL: String? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        let sanitizedURL: String? = mlxPointerURL.map {
            DesktopLoopbackURLValidator.normalizedURLString($0) ?? ""
        }
        guard allowDesktopMode != nil || mlxPointerEnabled != nil || sanitizedURL != nil else {
            completion?(true)
            return
        }
        Task { [weak self] in
            guard let self else {
                completion?(false)
                return
            }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            let (base, reqSession): (URL, URLSession) = self.stateLock.withLock { (self._baseURL, self._session) }
            guard let url = URL(string: "/api/desktop/settings", relativeTo: base) else {
                completion?(false)
                return
            }
            var body: [String: Any] = [:]
            if let allowDesktopMode {
                body["allowDesktopMode"] = allowDesktopMode
            }
            if let mlxPointerEnabled {
                body["mlxPointerEnabled"] = mlxPointerEnabled
            }
            if let sanitizedURL {
                body["mlxPointerURL"] = sanitizedURL
            }
            let req = self.makeAuthenticatedPatch(url: url, body: body)
            do {
                let (_, response) = try await reqSession.data(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let ok = (200..<300).contains(status)
                if !ok {
                    fputs("[Superspace] PATCH /api/desktop/settings returned HTTP \(status).\n", stderr)
                }
                completion?(ok)
            } catch {
                fputs("[Superspace] PATCH /api/desktop/settings failed (\(error.localizedDescription)).\n", stderr)
                completion?(false)
            }
        }
    }

    /// Decodes a `POST /api/desktop/grants` response payload (`{ "grant": {...} }` or bare object).
    public static func parseDesktopGrantResponse(_ data: Data) -> DesktopGrantInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let grantDict = root["grant"] as? [String: Any] {
            return DesktopGrantInfo.fromJSON(grantDict)
        }
        return DesktopGrantInfo.fromJSON(root)
    }

    /// Host-owned Embodied Desktop settings returned by `GET /api/desktop/settings`.
    public struct DesktopSettingsInfo: Equatable, Sendable {
        public let allowDesktopMode: Bool
        public let mlxPointerEnabled: Bool
        public let mlxPointerURL: String?

        public init(allowDesktopMode: Bool, mlxPointerEnabled: Bool, mlxPointerURL: String?) {
            self.allowDesktopMode = allowDesktopMode
            self.mlxPointerEnabled = mlxPointerEnabled
            self.mlxPointerURL = mlxPointerURL
        }
    }

    /// Decodes a `GET /api/desktop/settings` payload.
    public static func parseDesktopSettingsResponse(_ data: Data) -> DesktopSettingsInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let allowDesktopMode = (root["allowDesktopMode"] as? Bool) ?? true
        let mlxPointerEnabled = (root["mlxPointerEnabled"] as? Bool) ?? false
        let rawUrl = (root["mlxPointerURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mlxPointerURL = (rawUrl?.isEmpty == false) ? rawUrl : nil
        return DesktopSettingsInfo(
            allowDesktopMode: allowDesktopMode,
            mlxPointerEnabled: mlxPointerEnabled,
            mlxPointerURL: mlxPointerURL
        )
    }

    /// Fetches host-owned Embodied Desktop settings (`GET /api/desktop/settings`) so reconnecting
    /// never overwrites the host's `allowDesktopMode` preference with stale client defaults.
    public func fetchDesktopSettings(
        expectedHostOrigin: String? = nil,
        completion: @escaping @Sendable (DesktopSettingsInfo?) -> Void
    ) {
        Task { [weak self] in
            guard let self else {
                completion(nil)
                return
            }
            let initialSnap = self.snapshotRequestContextWithHostGen()
            guard Self.desktopStopTargetMatchesExpectedHost(
                currentBaseURL: initialSnap.context.baseURL,
                expectedHostOrigin: expectedHostOrigin
            ) else {
                completion(nil)
                return
            }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            let snap = self.snapshotRequestContextWithHostGen()
            guard snap.hostGen == initialSnap.hostGen,
                  Self.desktopStopTargetMatchesExpectedHost(
                    currentBaseURL: snap.context.baseURL,
                    expectedHostOrigin: expectedHostOrigin
                  ),
                  let url = URL(string: "/api/desktop/settings", relativeTo: snap.context.baseURL) else {
                completion(nil)
                return
            }
            let req = Self.makeAuthenticatedGet(url: url, context: snap.context)
            do {
                let (data, response) = try await snap.context.session.data(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status), let parsed = Self.parseDesktopSettingsResponse(data) else {
                    completion(nil)
                    return
                }
                completion(parsed)
            } catch {
                completion(nil)
            }
        }
    }

    /// Decodes a `GET /api/desktop/status` response payload (`{ "connected": bool, "grants": [...] }`).
    public static func parseDesktopStatusResponse(_ data: Data) -> DesktopStatusInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let connected = (root["connected"] as? Bool) ?? false
        let rawGrants = (root["grants"] as? [[String: Any]]) ?? []
        let grants = rawGrants.compactMap(DesktopGrantInfo.fromJSON)
        return DesktopStatusInfo(connected: connected, grants: grants)
    }

    /// Creates a human-issued time-bounded Embodied Desktop grant (`POST /api/desktop/grants`),
    /// authenticated with the pairing secret and guarded by `expectedHostOrigin`.
    public func createDesktopGrant(
        sessionId: String,
        deviceId: String,
        posture: String,
        appName: String,
        bundleId: String? = nil,
        pid: Int32? = nil,
        windowId: UInt32? = nil,
        ttlMs: Int = 15 * 60 * 1000,
        expectedHostOrigin: String? = nil,
        completion: (@Sendable (Result<DesktopGrantInfo, DesktopGrantClientError>) -> Void)? = nil
    ) {
        let cleanSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDeviceId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPosture = posture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanAppName = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBundleId = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clampedTTL = max(60_000, min(60 * 60 * 1000, ttlMs))

        guard !cleanSid.isEmpty, !cleanDeviceId.isEmpty, !cleanPosture.isEmpty, !cleanAppName.isEmpty else {
            completion?(.failure(.invalidRequest("Missing required desktop grant parameters.")))
            return
        }

        Task { [weak self] in
            guard let self else {
                completion?(.failure(.cancelled))
                return
            }
            let initialSnap = self.snapshotRequestContextWithHostGen()
            guard Self.desktopStopTargetMatchesExpectedHost(
                currentBaseURL: initialSnap.context.baseURL,
                expectedHostOrigin: expectedHostOrigin
            ) else {
                completion?(.failure(.hostOriginMismatch))
                return
            }

            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }

            let snap = self.snapshotRequestContextWithHostGen()
            guard snap.hostGen == initialSnap.hostGen,
                  Self.desktopStopTargetMatchesExpectedHost(
                    currentBaseURL: snap.context.baseURL,
                    expectedHostOrigin: expectedHostOrigin
                  ) else {
                completion?(.failure(.hostOriginMismatch))
                return
            }
            guard let url = URL(string: "/api/desktop/grants", relativeTo: snap.context.baseURL) else {
                completion?(.failure(.invalidRequest("Invalid desktop grant URL.")))
                return
            }

            var body: [String: Any] = [
                "sessionId": cleanSid,
                "deviceId": cleanDeviceId,
                "posture": cleanPosture,
                "appName": cleanAppName,
                "ttlMs": clampedTTL
            ]
            if let cleanBundleId, !cleanBundleId.isEmpty {
                body["bundleId"] = cleanBundleId
            }
            if let pid, pid > 0 {
                body["pid"] = Int(pid)
            }
            if let windowId, windowId > 0 {
                body["windowId"] = Int(windowId)
            }

            let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
            do {
                let (data, response) = try await snap.context.session.data(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status), let grant = Self.parseDesktopGrantResponse(data) else {
                    let errObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let msg = (errObj?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    completion?(.failure(.serverError(
                        status: status,
                        message: (msg?.isEmpty == false) ? msg! : "Could not grant desktop access (HTTP \(status))."
                    )))
                    return
                }
                completion?(.success(grant))
            } catch {
                completion?(.failure(.networkError(error.localizedDescription)))
            }
        }
    }

    /// Fetches live Embodied Desktop bridge & active grant status (`GET /api/desktop/status?sessionId=...`),
    /// authenticated with the pairing secret and guarded by `expectedHostOrigin`.
    public func fetchDesktopStatus(
        sessionId: String?,
        expectedHostOrigin: String? = nil,
        completion: @escaping @Sendable (DesktopStatusInfo?) -> Void
    ) {
        let cleanSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            guard let self else {
                completion(nil)
                return
            }
            let initialSnap = self.snapshotRequestContextWithHostGen()
            guard Self.desktopStopTargetMatchesExpectedHost(
                currentBaseURL: initialSnap.context.baseURL,
                expectedHostOrigin: expectedHostOrigin
            ) else {
                completion(nil)
                return
            }

            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }

            let snap = self.snapshotRequestContextWithHostGen()
            guard snap.hostGen == initialSnap.hostGen,
                  Self.desktopStopTargetMatchesExpectedHost(
                    currentBaseURL: snap.context.baseURL,
                    expectedHostOrigin: expectedHostOrigin
                  ) else {
                completion(nil)
                return
            }

            let path: String
            if let cleanSid, !cleanSid.isEmpty {
                path = "/api/desktop/status?sessionId=\(Self.percentEncodeQueryValue(cleanSid))"
            } else {
                path = "/api/desktop/status"
            }
            guard let url = URL(string: path, relativeTo: snap.context.baseURL) else {
                completion(nil)
                return
            }

            let req = Self.makeAuthenticatedGet(url: url, context: snap.context)
            do {
                let (data, response) = try await snap.context.session.data(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status), let parsed = Self.parseDesktopStatusResponse(data) else {
                    completion(nil)
                    return
                }
                completion(parsed)
            } catch {
                completion(nil)
            }
        }
    }

    /// Handle for an active streaming `/api/tts/stream` synthesis request; call `cancel()` for instant barge-in.
    public final class TTSStreamHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var _task: URLSessionDataTask?
        private var _session: URLSession?
        private var _cancelled: Bool = false

        init() {}

        func attach(task: URLSessionDataTask, session: URLSession) {
            lock.lock()
            let wasCancelled = _cancelled
            if !wasCancelled {
                _task = task
                _session = session
            }
            lock.unlock()
            if wasCancelled {
                task.cancel()
                session.invalidateAndCancel()
            }
        }

        public func cancel() {
            lock.lock()
            _cancelled = true
            let task = _task
            let sess = _session
            _task = nil
            _session = nil
            lock.unlock()
            task?.cancel()
            sess?.invalidateAndCancel()
        }
    }

    private final class TTSStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let allowedOrigin: String
        private let onSpokenText: (@Sendable (String) -> Void)?
        private let onPCMChunk: @Sendable (Data, Int) -> Void
        private let onComplete: @Sendable (Error?) -> Void
        private let lock = NSLock()
        private var sampleRate: Int = 24_000
        private var statusCode: Int = 0
        private var errorBody = Data()
        private var finished = false

        init(
            allowedOrigin: String,
            onSpokenText: (@Sendable (String) -> Void)?,
            onPCMChunk: @escaping @Sendable (Data, Int) -> Void,
            onComplete: @escaping @Sendable (Error?) -> Void
        ) {
            self.allowedOrigin = allowedOrigin
            self.onSpokenText = onSpokenText
            self.onPCMChunk = onPCMChunk
            self.onComplete = onComplete
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Strictly enforce same-origin (AGENTS.md zero cross-origin redirect rule)
            if let u = request.url, let scheme = u.scheme, let host = u.host {
                let portStr = u.port.map { ":\($0)" } ?? ""
                let nextOrigin = "\(scheme)://\(host)\(portStr)"
                if nextOrigin == allowedOrigin {
                    completionHandler(request)
                    return
                }
            }
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            var resolvedSpoken: String? = nil
            if let http = response as? HTTPURLResponse {
                lock.lock()
                statusCode = http.statusCode
                if let srHeader = http.value(forHTTPHeaderField: "X-Superspace-TTS-Sample-Rate"),
                   let parsed = Int(srHeader), parsed >= 8000, parsed <= 96000 {
                    sampleRate = parsed
                }
                if let rawSpoken = http.value(forHTTPHeaderField: "X-Superspace-TTS-Spoken"),
                   let decoded = rawSpoken.removingPercentEncoding, !decoded.isEmpty {
                    resolvedSpoken = decoded
                }
                lock.unlock()
            }
            if let resolvedSpoken {
                onSpokenText?(resolvedSpoken)
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            let code = statusCode
            let sr = sampleRate
            if code != 200 {
                if errorBody.count < 4096 {
                    errorBody.append(data)
                }
            }
            lock.unlock()
            if code == 200 && !data.isEmpty {
                onPCMChunk(data, sr)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            let code = statusCode
            let errData = errorBody
            lock.unlock()
            session.finishTasksAndInvalidate()

            if let error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    onComplete(nil)
                } else {
                    onComplete(error)
                }
                return
            }
            if code != 200 && code != 204 {
                let msg = (try? JSONSerialization.jsonObject(with: errData) as? [String: Any])?["error"] as? String
                    ?? "TTS HTTP \(code)"
                onComplete(NSError(domain: "SuperspaceTTS", code: code, userInfo: [NSLocalizedDescriptionKey: msg]))
                return
            }
            onComplete(nil)
        }
    }

    /// Streams raw 24kHz mono signed 16-bit LE PCM chunks from the host's `/api/tts/stream`
    /// endpoint over the authenticated Tailscale/localhost connection.
    @discardableResult
    public func streamTTS(
        text: String,
        voice: VoiceReplyPersona = .jarvis,
        language: String = "auto",
        sanitize: Bool = true,
        summaryMode: Bool = false,
        maxSentences: Int? = nil,
        onSpokenText: (@Sendable (String) -> Void)? = nil,
        onPCMChunk: @escaping @Sendable (Data, Int) -> Void,
        onComplete: @escaping @Sendable (Error?) -> Void
    ) -> TTSStreamHandle {
        let handle = TTSStreamHandle()
        Task { [weak self] in
            guard let self else {
                onComplete(nil)
                return
            }
            if self.verifiedSecret == nil {
                await self.verifyPairingSecret()
            }
            guard let url = URL(string: "/api/tts/stream", relativeTo: self.baseURL) else {
                onComplete(NSError(domain: "SuperspaceTTS", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid TTS URL"]))
                return
            }
            var body: [String: Any] = [
                "text": text,
                "voice": voice.rawValue,
                "language": language,
                "sanitize": sanitize,
                "summaryMode": summaryMode
            ]
            if let maxSentences {
                body["maxSentences"] = maxSentences
            }
            let req = self.makeAuthenticatedPost(url: url, body: body)
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 120
            let delegate = TTSStreamDelegate(
                allowedOrigin: self.originString,
                onSpokenText: onSpokenText,
                onPCMChunk: onPCMChunk,
                onComplete: onComplete
            )
            let streamSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            let task = streamSession.dataTask(with: req)
            handle.attach(task: task, session: streamSession)
            task.resume()
        }
        return handle
    }

    /// Fetches durable saved turn briefs for a session (newest first) for manual replay without auto-speaking.
    public func fetchSessionBriefs(sessionId: String) async -> [VoiceBriefEvent] {
        if self.verifiedSecret == nil {
            await self.verifyPairingSecret()
        }
        guard let encodedId = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedId)/briefs", relativeTo: self.baseURL) else {
            return []
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyAuthHeaders(to: &req)
        guard let (data, resp) = try? await self.session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["briefs"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap(Self.parseVoiceBriefDict)
    }

    // MARK: - Authenticated Request & Status Helpers

    internal func makeAuthenticatedPost(url: URL, body: [String: Any]) -> URLRequest {
        makeAuthenticatedRequest(url: url, method: "POST", body: body)
    }

    internal func makeAuthenticatedPatch(url: URL, body: [String: Any]) -> URLRequest {
        makeAuthenticatedRequest(url: url, method: "PATCH", body: body)
    }

    private func makeAuthenticatedRequest(url: URL, method: String, body: [String: Any]) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(originString, forHTTPHeaderField: "Origin")
        if let devId = clientDeviceId, !devId.isEmpty {
            req.setValue(devId, forHTTPHeaderField: "X-Superspace-Device-Id")
        }
        applyAuthHeaders(to: &req)
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    private func markNeedsPairing(expectedHostGen: UInt64? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let expected = expectedHostGen, self.currentHostSwitchGen != expected { return }
            self.state?.needsPairing = true
            self.state?.loadingInitialSessions = false
            self.state?.markDirty()
        }
    }

    private func setStatusNote(_ note: String, duration: Double = 3.2, expectedHostGen: UInt64? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let expected = expectedHostGen, self.currentHostSwitchGen != expected { return }
            guard let s = self.state else { return }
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

    private static func normalizedStateDirURL(_ stateDir: String?) -> URL? {
        guard let raw = stateDir?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }

    /// Rejects symlinks on the parent directory (if it already exists) and verifies a readable file is a regular non-symlink file.
    private static func isSafeReadableFile(_ url: URL) -> Bool {
        let dir = url.deletingLastPathComponent()
        var dirSt = stat()
        guard lstat(dir.path, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        return true
    }

    /// Ensures the destination directory exists and is a real directory (not a symlink).
    /// Only applies `0700` to directories created by Superspace itself or the default app-owned `Application Support/Superspace` folder,
    /// avoiding mutating permissions on a pre-existing caller-supplied `stateDir`.
    private static func ensureSafeWritableDirectory(_ dir: URL, isCallerSuppliedStateDir: Bool) -> Bool {
        let fm = FileManager.default
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
            if !isCallerSuppliedStateDir {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            }
            return true
        }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var createdSt = stat()
            return lstat(dir.path, &createdSt) == 0 && (createdSt.st_mode & S_IFMT) == S_IFDIR
        } catch {
            return false
        }
    }

    public static func hostsStoreURL(stateDir: String? = nil) -> URL {
        if let dir = normalizedStateDirURL(stateDir) {
            return dir.appendingPathComponent("hosts.json")
        }
        return appSupportBaseURL
            .appendingPathComponent("Superspace", isDirectory: true)
            .appendingPathComponent("hosts.json")
    }

    private static var legacyHostsStoreURL: URL {
        appSupportBaseURL
            .appendingPathComponent("SuperspaceMetal", isDirectory: true)
            .appendingPathComponent("hosts.json")
    }

    public static func metalTargetStoreURL(stateDir: String? = nil) -> URL {
        if let dir = normalizedStateDirURL(stateDir) {
            return dir.appendingPathComponent("target.json")
        }
        return appSupportBaseURL
            .appendingPathComponent("Superspace", isDirectory: true)
            .appendingPathComponent("target.json")
    }

    private static var legacyMetalTargetStoreURL: URL {
        appSupportBaseURL
            .appendingPathComponent("SuperspaceMetal", isDirectory: true)
            .appendingPathComponent("target.json")
    }

    private static func originHash(for origin: String) -> String {
        let digest = SHA256.hash(data: Data(origin.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Per-origin disk persistence path for durable outbox records (`0600` permissions).
    /// When `stateDir` is set, stores strictly inside `stateDir` so QA/test runs never touch shared Application Support.
    public static func outboxStoreURL(forOrigin origin: String, stateDir: String? = nil) -> URL {
        if let dir = normalizedStateDirURL(stateDir) {
            return dir.appendingPathComponent("outbox.\(originHash(for: origin)).json")
        }
        return appSupportBaseURL
            .appendingPathComponent("Superspace", isDirectory: true)
            .appendingPathComponent("outbox.\(originHash(for: origin)).json")
    }

    /// Loads persisted outbox envelope (both unreconciled messages and confirmed server entry IDs)
    /// from `url`, marking any previously `.sending` items from an interrupted/crashed run as
    /// `.failed("Interrupted — retry")` so the user can retry cleanly. Decodes legacy plain
    /// `[String: [OutboxMessage]]` payloads seamlessly if present.
    public static func loadPersistedOutboxEnvelope(from url: URL) -> PersistedOutboxEnvelope {
        guard isSafeReadableFile(url),
              let data = try? Data(contentsOf: url), !data.isEmpty else {
            return PersistedOutboxEnvelope()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let rawOutbox: [String: [OutboxMessage]]
        let rawConfirmed: [String: Set<String>]
        if let envelope = try? decoder.decode(PersistedOutboxEnvelope.self, from: data) {
            rawOutbox = envelope.outboxBySession
            rawConfirmed = envelope.confirmedEntryIdsBySession
        } else if let legacy = try? decoder.decode([String: [OutboxMessage]].self, from: data) {
            rawOutbox = legacy
            rawConfirmed = [:]
        } else {
            return PersistedOutboxEnvelope()
        }

        var recovered: [String: [OutboxMessage]] = [:]
        for (sid, msgs) in rawOutbox where !msgs.isEmpty {
            recovered[sid] = msgs.map { msg in
                var copy = msg
                if case .sending = copy.status {
                    copy.status = .failed("Interrupted — retry")
                }
                return copy
            }
        }
        let nonEmptyConfirmed = rawConfirmed.filter { !$0.value.isEmpty }
        return PersistedOutboxEnvelope(
            outboxBySession: recovered,
            confirmedEntryIdsBySession: nonEmptyConfirmed
        )
    }

    /// Loads persisted outbox records from `url`, marking any previously `.sending` items
    /// from an interrupted/crashed run as `.failed("Interrupted — retry")` so the user can retry cleanly.
    public static func loadPersistedOutbox(from url: URL) -> [String: [OutboxMessage]] {
        loadPersistedOutboxEnvelope(from: url).outboxBySession
    }

    /// Atomically persists the full outbox envelope (`outboxBySession` + `confirmedEntryIdsBySession`)
    /// to `url` with `0600` permissions (`O_NOFOLLOW | O_CLOEXEC` temp file + `fsync` + `rename`),
    /// deleting the file when `snapshot` is empty. Never strips or mutates attachments.
    /// Returns `true` on durable success and `false` on any encoding or I/O failure.
    @discardableResult
    public static func writePersistedOutbox(
        _ snapshot: [String: [OutboxMessage]],
        confirmedEntryIdsBySession: [String: Set<String>] = [:],
        to url: URL
    ) -> Bool {
        let fm = FileManager.default
        let nonEmpty = snapshot.filter { !$0.value.isEmpty }
        if nonEmpty.isEmpty {
            if isSafeReadableFile(url) {
                do {
                    try fm.removeItem(at: url)
                } catch {
                    return false
                }
            }
            return true
        }

        let dir = url.deletingLastPathComponent()
        var existingDirSt = stat()
        let dirExisted = (lstat(dir.path, &existingDirSt) == 0)
        if dirExisted && (existingDirSt.st_mode & S_IFMT) != S_IFDIR {
            return false
        }
        if !dirExisted {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                return false
            }
        }
        var leafSt = stat()
        if lstat(url.path, &leafSt) == 0 && (leafSt.st_mode & S_IFMT) != S_IFREG {
            return false
        }

        var scopedConfirmed: [String: Set<String>] = [:]
        for sid in nonEmpty.keys {
            if let ids = confirmedEntryIdsBySession[sid], !ids.isEmpty {
                scopedConfirmed[sid] = ids
            }
        }
        let envelope = PersistedOutboxEnvelope(
            outboxBySession: nonEmpty,
            confirmedEntryIdsBySession: scopedConfirmed
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let out = try? encoder.encode(envelope) else {
            return false
        }

        let tmpPath = dir.appendingPathComponent(".outbox.\(UUID().uuidString).tmp").path
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let wroteAll: Bool = out.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return out.isEmpty }
            var total = 0
            while total < out.count {
                let n = Darwin.write(fd, base.advanced(by: total), out.count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                total += n
            }
            return true
        }
        let synced = wroteAll && (Darwin.fsync(fd) == 0)
        let closed = (Darwin.close(fd) == 0)
        guard synced && closed else {
            Darwin.unlink(tmpPath)
            return false
        }
        guard Darwin.rename(tmpPath, url.path) == 0 else {
            Darwin.unlink(tmpPath)
            return false
        }
        return true
    }

    /// Synchronously persists the latest outbox envelope on `outboxPersistQueue` with `fsync` + atomic `rename`.
    /// Must NOT be called while holding `stateLock`.
    private func persistOutboxSynchronously() -> Bool {
        guard !offlineOnly else { return true }
        let url = Self.outboxStoreURL(forOrigin: originString, stateDir: self.stateDir)
        return outboxPersistQueue.sync {
            let (snapshot, confirmed, demoMode): ([String: [OutboxMessage]], [String: Set<String>], Bool) = self.stateLock.withLock {
                (self.outboxBySession, self.confirmedServerEntryIdsBySession, self._allowDemoFallback)
            }
            guard !demoMode else { return true }
            return Self.writePersistedOutbox(snapshot, confirmedEntryIdsBySession: confirmed, to: url)
        }
    }

    /// Must be called while holding `stateLock`. Enqueues an ordered atomic `0600` write off-thread,
    /// strictly skipped when `allowDemoFallback == true` or `offlineOnly == true`.
    private func schedulePersistOutboxLocked() {
        guard !_allowDemoFallback && !offlineOnly else { return }
        let fallbackSnapshot = outboxBySession
        let fallbackConfirmed = confirmedServerEntryIdsBySession
        let url = Self.outboxStoreURL(forOrigin: Self.canonicalOrigin(for: _baseURL), stateDir: self.stateDir)
        outboxPersistQueue.async { [weak self] in
            let snapshot: [String: [OutboxMessage]]
            let confirmed: [String: Set<String>]
            if let self {
                let latest: ([String: [OutboxMessage]], [String: Set<String>], Bool) = self.stateLock.withLock {
                    (self.outboxBySession, self.confirmedServerEntryIdsBySession, self._allowDemoFallback)
                }
                guard !latest.2 else { return }
                snapshot = latest.0
                confirmed = latest.1
            } else {
                snapshot = fallbackSnapshot
                confirmed = fallbackConfirmed
            }
            _ = Self.writePersistedOutbox(snapshot, confirmedEntryIdsBySession: confirmed, to: url)
        }
    }

    private func loadStoredKey(forOrigin origin: String) -> String? {
        guard !offlineOnly else { return nil }
        if let secureKey = secretStoreLoad?(origin), !secureKey.isEmpty {
            return secureKey
        }
        guard persistSecretsToDisk else { return nil }
        let url = Self.hostsStoreURL(stateDir: self.stateDir)
        if Self.isSafeReadableFile(url),
           let data = try? Data(contentsOf: url),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let key = dict[origin] {
            return key
        }
        // Only fall back to legacy Application Support store when not isolated via `stateDir`.
        if Self.normalizedStateDirURL(self.stateDir) == nil,
           Self.isSafeReadableFile(Self.legacyHostsStoreURL),
           let legacyData = try? Data(contentsOf: Self.legacyHostsStoreURL),
           let dict = try? JSONSerialization.jsonObject(with: legacyData) as? [String: String],
           let key = dict[origin] {
            return key
        }
        return nil
    }

    private func saveStoredKey(_ key: String, forOrigin origin: String) {
        guard !offlineOnly else { return }
        secretStoreSave?(origin, key)
        guard persistSecretsToDisk else { return }
        let isIsolated = Self.normalizedStateDirURL(self.stateDir) != nil
        let url = Self.hostsStoreURL(stateDir: self.stateDir)
        let dir = url.deletingLastPathComponent()
        guard Self.ensureSafeWritableDirectory(dir, isCallerSuppliedStateDir: isIsolated) else { return }
        var leafSt = stat()
        if lstat(url.path, &leafSt) == 0 && (leafSt.st_mode & S_IFMT) != S_IFREG { return }

        var dict: [String: String] = [:]
        if !isIsolated,
           Self.isSafeReadableFile(Self.legacyHostsStoreURL),
           let legacyData = try? Data(contentsOf: Self.legacyHostsStoreURL),
           let legacy = try? JSONSerialization.jsonObject(with: legacyData) as? [String: String] {
            dict = legacy
        }
        if Self.isSafeReadableFile(url),
           let data = try? Data(contentsOf: url),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (k, v) in existing { dict[k] = v }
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

    /// Exposes secure secret persistence for unit verification without making raw storage helpers public.
    public func persistSecretForTesting(_ key: String, forOrigin origin: String) {
        saveStoredKey(key, forOrigin: origin)
    }

    public func readStoredSecretForTesting(forOrigin origin: String) -> String? {
        loadStoredKey(forOrigin: origin)
    }

    /// Atomically persists Superspace's chosen host URL (`0600`), isolated under `stateDir` when provided.
    public static func saveMetalTargetURL(_ origin: String, stateDir: String? = nil) {
        let isIsolated = normalizedStateDirURL(stateDir) != nil
        let url = metalTargetStoreURL(stateDir: stateDir)
        let dir = url.deletingLastPathComponent()
        guard ensureSafeWritableDirectory(dir, isCallerSuppliedStateDir: isIsolated) else { return }
        var leafSt = stat()
        if lstat(url.path, &leafSt) == 0 && (leafSt.st_mode & S_IFMT) != S_IFREG { return }

        guard let out = try? JSONSerialization.data(
            withJSONObject: ["url": origin],
            options: [.prettyPrinted, .sortedKeys]
        ) else { return }

        let tmpPath = dir.appendingPathComponent(".target.\(UUID().uuidString).tmp").path
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let wroteAll: Bool = out.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var total = 0
            while total < out.count {
                let n = Darwin.write(fd, base.advanced(by: total), out.count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                total += n
            }
            return true
        }
        let synced = wroteAll && (Darwin.fsync(fd) == 0)
        let closed = (Darwin.close(fd) == 0)
        if synced && closed {
            if Darwin.rename(tmpPath, url.path) != 0 {
                Darwin.unlink(tmpPath)
            }
        } else {
            Darwin.unlink(tmpPath)
        }
    }

    private static func readValidatedTargetURL(from fileURL: URL) -> String? {
        guard isSafeReadableFile(fileURL),
              let data = try? Data(contentsOf: fileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlStr = obj["url"] as? String,
              let normalized = normalizeAndValidateHostURL(urlStr) else { return nil }
        return canonicalOrigin(for: normalized)
    }

    /// Reads Superspace's own saved host target (`target.json`), strictly isolated inside `stateDir` when set.
    /// Falls back read-only to legacy `SuperspaceMetal/target.json` and `Superspace/desktop-target.json` only when unisolated.
    public static func readSavedDesktopTargetURL(stateDir: String? = nil) -> String? {
        if normalizedStateDirURL(stateDir) != nil {
            return readValidatedTargetURL(from: metalTargetStoreURL(stateDir: stateDir))
        }
        if let target = readValidatedTargetURL(from: metalTargetStoreURL()) {
            return target
        }
        if let legacyMetalTarget = readValidatedTargetURL(from: legacyMetalTargetStoreURL) {
            return legacyMetalTarget
        }
        let legacyURL = appSupportBaseURL
            .appendingPathComponent("Superspace", isDirectory: true)
            .appendingPathComponent("desktop-target.json")
        return readValidatedTargetURL(from: legacyURL)
    }

    private func verifyPairingSecret() async {
        guard !offlineOnly else { return }
        let (reqCtx, expectedHostGen) = snapshotRequestContextWithHostGen()
        let currentBase = reqCtx.baseURL
        let currentOrigin = reqCtx.origin
        let currentIsTailnet: Bool = {
            guard let host = currentBase.host, let scheme = currentBase.scheme?.lowercased() else { return false }
            return scheme == "https" && Self.isRealTailnetHost(host)
        }()

        // 1. Check per-origin stored key from explicit pairing (`hosts.json`)
        if let stored = loadStoredKey(forOrigin: currentOrigin) {
            if await proveSecretMatchesHost(stored, context: reqCtx) {
                if installVerifiedSecretIfMatching(stored, expectedOrigin: currentOrigin, expectedHostGen: expectedHostGen) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentHostSwitchGen == expectedHostGen else { return }
                        self.state?.paired = true
                        self.state?.needsPairing = false
                        self.state?.markDirty()
                    }
                }
                return
            }
        }

        // 2. For local loopback hosts, verify Superspace's local 0600 secret via HMAC-SHA256 challenge-response
        if !currentIsTailnet {
            let port = currentBase.port ?? 4317
            let candidateDir: String
            if let explicitDir = Self.normalizedStateDirURL(stateDir) {
                candidateDir = explicitDir.path
            } else if port == 4317 {
                candidateDir = Self.appSupportBaseURL.appendingPathComponent("Superspace", isDirectory: true).path
            } else {
                candidateDir = Self.appSupportBaseURL
                    .appendingPathComponent("Superspace Dev", isDirectory: true)
                    .appendingPathComponent("port-\(port)", isDirectory: true).path
            }

            let secretURL = URL(fileURLWithPath: candidateDir, isDirectory: true).appendingPathComponent("secret")
            if Self.isSafeReadableFile(secretURL),
               let rawSecret = try? String(contentsOfFile: secretURL.path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               rawSecret.count == 64,
               await proveSecretMatchesHost(rawSecret, context: reqCtx) {
                if installVerifiedSecretIfMatching(rawSecret, expectedOrigin: currentOrigin, expectedHostGen: expectedHostGen) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentHostSwitchGen == expectedHostGen else { return }
                        self.state?.paired = true
                        self.state?.needsPairing = false
                        self.state?.markDirty()
                    }
                }
                return
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == expectedHostGen, self.originString == currentOrigin else { return }
                self.state?.needsPairing = true
                self.state?.loadingInitialSessions = false
                self.state?.markDirty()
            }
        }
    }

    private enum ProofOutcome {
        case matched
        case mismatched
        case unreachable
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

    private func proveSecretOutcome(_ candidateSecret: String, context: AtomicRequestContext? = nil) async -> ProofOutcome {
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes) == errSecSuccess else {
            return .mismatched
        }
        let nonce = nonceBytes.map { String(format: "%02x", $0) }.joined()
        let reqCtx = context ?? snapshotRequestContext()
        guard let url = URL(string: "/api/pair/prove?nonce=\(nonce)", relativeTo: reqCtx.baseURL) else { return .unreachable }
        do {
            let (data, resp) = try await reqCtx.session.data(from: url)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let proof = obj["proof"] as? String,
                  let proofBytes = Self.decodeHexBytes(proof),
                  proofBytes.count == 32 else { return .mismatched }
            let key = SymmetricKey(data: Data(candidateSecret.utf8))
            let valid = HMAC<SHA256>.isValidAuthenticationCode(
                proofBytes,
                authenticating: Data("superspace-host-proof:\(nonce)".utf8),
                using: key
            )
            return valid ? .matched : .mismatched
        } catch {
            return .unreachable
        }
    }

    private func proveSecretMatchesHost(_ candidateSecret: String, context: AtomicRequestContext? = nil) async -> Bool {
        await proveSecretOutcome(candidateSecret, context: context) == .matched
    }

    internal func applyAuthHeaders(to req: inout URLRequest) {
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

    public struct SpaceEventPayload: Equatable, Sendable {
        public let spaceId: String
        public let artifactId: String?
        public let sessionId: String?
        public let kind: String?
        public let fromAgent: Bool

        public init(spaceId: String, artifactId: String?, sessionId: String?, kind: String?, fromAgent: Bool) {
            self.spaceId = spaceId
            self.artifactId = artifactId
            self.sessionId = sessionId
            self.kind = kind
            self.fromAgent = fromAgent
        }
    }

    public static func parseSpaceEvent(_ data: Data) -> SpaceEventPayload? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let spaceId = (obj["spaceId"] as? String) ?? "main"
        let artifactId = (obj["artifactId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionId = (obj["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = (obj["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fromAgent = (obj["fromAgent"] as? Bool) ?? false
        return SpaceEventPayload(
            spaceId: spaceId,
            artifactId: (artifactId?.isEmpty == false) ? artifactId : nil,
            sessionId: (sessionId?.isEmpty == false) ? sessionId : nil,
            kind: (kind?.isEmpty == false) ? kind : nil,
            fromAgent: fromAgent
        )
    }

    public func fetchSpaceSnapshot(
        autoPresentArtifactId: String? = nil,
        sourceSessionId: String? = nil
    ) async {
        guard let url = URL(string: "/api/spaces?space=main", relativeTo: baseURL) else { return }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawArts = obj["artifacts"] as? [[String: Any]] else { return }

            let parsed: [SpaceArtifact] = rawArts.compactMap(parseSpaceArtifact)
                .filter { ["surface", "document", "visual", "swiftui", "preview", "decision", "diff"].contains($0.kind) }
                .sorted { $0.updatedAt > $1.updatedAt }

            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                s.applySpaceSnapshot(
                    parsed,
                    autoPresentArtifactId: autoPresentArtifactId,
                    sourceSessionId: sourceSessionId
                )
                self?.onSpaceArtifactsUpdated?(autoPresentArtifactId)
            }
        } catch {
            // Host offline or unpaired; fallback handled cleanly
        }
    }

    /// Restores an artifact to a prior revision with an atomic `expectedRevision` conflict guard.
    public func restoreArtifactRevision(artifactId: String, targetRevision: Int, expectedRevision: Int) {
        guard !artifactId.isEmpty, targetRevision >= 1, expectedRevision >= 1 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let s = self?.state else { return }
            s.pendingUndoArtifactId = artifactId
            s.undoableArtifactEdit = nil
            s.markDirty()
        }
        Task { [weak self] in
            guard let self,
                  let encodedId = Self.encodePathSegment(artifactId),
                  let url = URL(string: "/api/spaces/main/artifacts/\(encodedId)/restore", relativeTo: self.baseURL) else { return }
            let body: [String: Any] = [
                "revision": targetRevision,
                "expectedRevision": expectedRevision,
            ]
            let req = self.makeAuthenticatedPost(url: url, body: body)
            do {
                let (_, resp) = try await self.session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code < 200 || code >= 300 {
                    DispatchQueue.main.async { [weak self] in
                        guard let s = self?.state else { return }
                        s.pendingUndoArtifactId = nil
                        if code == 409 {
                            s.composerStatusNote = "Artifact updated again — reload before undoing"
                        } else {
                            s.composerStatusNote = "Could not restore artifact revision (HTTP \(code))"
                        }
                        s.composerStatusExpiry = s.elapsedTime + 3.0
                        s.markDirty()
                    }
                }
                await self.fetchSpaceSnapshot()
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let s = self?.state else { return }
                    s.pendingUndoArtifactId = nil
                    s.markDirty()
                }
            }
        }
    }

    // MARK: - SwiftUI Project #Previews & Apple Simulators

    public func fetchSwiftUIPreviews(sessionId: String) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-") else { return }
        guard let encodedId = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedId)/swiftui/previews", relativeTo: baseURL) else { return }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil { await self.verifyPairingSecret() }
            var req = URLRequest(url: url)
            self.applyAuthHeaders(to: &req)
            do {
                let (data, resp) = try await self.session.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawList = obj["previews"] as? [[String: Any]] else { return }
                let items: [SwiftUIProjectPreviewItem] = rawList.compactMap { d in
                    guard let id = d["id"] as? String,
                          let title = d["title"] as? String,
                          let filePath = d["filePath"] as? String,
                          let relativePath = d["relativePath"] as? String else { return nil }
                    let line = (d["line"] as? Int) ?? Int((d["line"] as? Double) ?? 1)
                    let idx = (d["previewIndex"] as? Int) ?? Int((d["previewIndex"] as? Double) ?? 0)
                    let kind = (d["kind"] as? String) ?? "macro"
                    let declName = d["declarationName"] as? String
                    let pkgRoot = d["packageRoot"] as? String
                    let modName = d["moduleName"] as? String
                    let xcode = d["xcodeProject"] as? String
                    let xcodeWs = d["xcodeWorkspace"] as? String
                    let xcodeScheme = d["xcodeScheme"] as? String
                    let xcodeTarget = d["xcodeTarget"] as? String
                    let platRaw = (d["platformHint"] as? String) ?? "macos"
                    return SwiftUIProjectPreviewItem(
                        id: id,
                        title: title,
                        filePath: filePath,
                        relativePath: relativePath,
                        line: line,
                        previewIndex: idx,
                        kind: kind,
                        declarationName: declName,
                        packageRoot: pkgRoot,
                        moduleName: modName,
                        xcodeProject: xcode,
                        xcodeWorkspace: xcodeWs,
                        xcodeScheme: xcodeScheme,
                        xcodeTarget: xcodeTarget,
                        platformHint: platRaw == "ios" ? .ios : .macos
                    )
                }
                DispatchQueue.main.async { [weak self] in
                    guard let s = self?.state, s.activeSessionId == sessionId else { return }
                    s.swiftuiProjectPreviews = items
                    s.markDirty()
                }
            } catch {
                // ignore transient network errors
            }
        }
    }

    public func fetchSwiftUIPreviewSource(
        sessionId: String,
        relativePath: String,
        completion: @escaping (String?) -> Void
    ) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-"), !relativePath.isEmpty,
              let encodedId = Self.encodePathSegment(sessionId),
              var comps = URLComponents(string: "/api/sessions/\(encodedId)/swiftui/preview-source") else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        comps.queryItems = [URLQueryItem(name: "path", value: relativePath)]
        guard let url = comps.url(relativeTo: baseURL) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil { await self.verifyPairingSecret() }
            var req = URLRequest(url: url)
            self.applyAuthHeaders(to: &req)
            do {
                let (data, resp) = try await self.session.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let src = obj["source"] as? String else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                DispatchQueue.main.async { completion(src) }
            } catch {
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    public func startRemoteSwiftUIHostPreview(
        sessionId: String,
        previewId: String,
        expectedBuildKind: String,
        expectedContainer: String?,
        expectedScheme: String?,
        width: Double,
        height: Double,
        scale: Double,
        appearance: String,
        completion: @escaping (Result<(runId: String, statusNote: String), Error>) -> Void
    ) {
        guard !sessionId.isEmpty, !previewId.isEmpty,
              let encodedId = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedId)/swiftui/host-preview/start", relativeTo: baseURL) else {
            DispatchQueue.main.async {
                completion(.failure(NSError(domain: "SuperspaceSwiftUI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid host preview URL"])))
            }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil { await self.verifyPairingSecret() }
            var body: [String: Any] = [
                "confirmed": true,
                "previewId": previewId,
                "expectedBuildKind": expectedBuildKind,
                "width": width,
                "height": height,
                "scale": scale,
                "appearance": appearance
            ]
            if let expectedContainer, !expectedContainer.isEmpty {
                body["expectedContainer"] = expectedContainer
            }
            if let expectedScheme, !expectedScheme.isEmpty {
                body["expectedScheme"] = expectedScheme
            }
            // Use `makeAuthenticatedPost` so BOTH `Origin` and `X-Superspace-Secret` are sent!
            let req = self.makeAuthenticatedPost(url: url, body: body)
            do {
                let (data, resp) = try await self.session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                guard code == 200, let runId = obj["runId"] as? String, !runId.isEmpty else {
                    let msg = (obj["error"] as? String) ?? "Host preview failed (HTTP \(code))"
                    DispatchQueue.main.async {
                        completion(.failure(NSError(domain: "SuperspaceSwiftUI", code: code, userInfo: [NSLocalizedDescriptionKey: msg])))
                    }
                    return
                }
                let note = (obj["statusNote"] as? String) ?? "Building on remote host…"
                DispatchQueue.main.async { completion(.success((runId, note))) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    public func streamRemoteSwiftUIHostEvents(
        sessionId: String,
        runId: String,
        onEvent: @escaping @Sendable (_ event: String, _ data: [String: Any]) -> Void,
        onClosed: @escaping @Sendable (_ errorMessage: String?) -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self,
                  let encodedId = Self.encodePathSegment(sessionId),
                  let encodedRun = Self.encodePathSegment(runId),
                  let url = URL(string: "/api/sessions/\(encodedId)/swiftui/host-preview/\(encodedRun)/events", relativeTo: self.baseURL) else {
                onClosed("Invalid remote preview stream URL")
                return
            }
            if self.verifiedSecret == nil { await self.verifyPairingSecret() }
            var req = URLRequest(url: url)
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.timeoutInterval = 3600
            self.applyAuthHeaders(to: &req)
            do {
                let (bytes, resp) = try await self.session.bytes(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    onClosed("Remote preview stream refused (HTTP \(code))")
                    return
                }
                // Use byte-level `consumeSSE` because Foundation's `AsyncBytes.lines` drops blank lines!
                try await self.consumeSSE(bytes: bytes) { eventName, joined in
                    if let d = joined.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        onEvent(eventName, obj)
                    }
                }
                if !Task.isCancelled {
                    onClosed(nil)
                }
            } catch {
                if !Task.isCancelled {
                    onClosed(error.localizedDescription)
                }
            }
        }
    }

    public func sendRemoteSwiftUIHostInput(sessionId: String, runId: String, payload: [String: Any]) {
        guard let encodedId = Self.encodePathSegment(sessionId),
              let encodedRun = Self.encodePathSegment(runId),
              let url = URL(string: "/api/sessions/\(encodedId)/swiftui/host-preview/\(encodedRun)/input", relativeTo: baseURL) else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let req = self.makeAuthenticatedPost(url: url, body: payload)
            _ = try? await self.session.data(for: req)
        }
    }

    public func stopRemoteSwiftUIHostPreview(sessionId: String, runId: String) {
        guard let encodedId = Self.encodePathSegment(sessionId),
              let encodedRun = Self.encodePathSegment(runId),
              let url = URL(string: "/api/sessions/\(encodedId)/swiftui/host-preview/\(encodedRun)/stop", relativeTo: baseURL) else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let req = self.makeAuthenticatedPost(url: url, body: [:])
            _ = try? await self.session.data(for: req)
        }
    }

    public func fetchSwiftUISimulators() {
        guard let url = URL(string: "/api/swiftui/simulators", relativeTo: baseURL) else { return }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil { await self.verifyPairingSecret() }
            var req = URLRequest(url: url)
            self.applyAuthHeaders(to: &req)
            do {
                let (data, resp) = try await self.session.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawList = obj["simulators"] as? [[String: Any]] else { return }
                let sims: [SimulatorDeviceInfo] = rawList.compactMap { d in
                    guard let udid = d["udid"] as? String,
                          let name = d["name"] as? String else { return nil }
                    let stateStr = (d["state"] as? String) ?? "Shutdown"
                    let osVer = (d["osVersion"] as? String) ?? "iOS"
                    let fam = (d["deviceFamily"] as? String) ?? "iphone"
                    return SimulatorDeviceInfo(udid: udid, name: name, state: stateStr, osVersion: osVer, deviceFamily: fam)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let s = self?.state else { return }
                    s.swiftuiSimulators = sims
                    s.markDirty()
                }
            } catch {
                // ignore transient errors
            }
        }
    }

    public func startRemoteSimulatorStream(
        udid: String,
        appearance: String,
        completion: @escaping (Result<(runId: String, statusNote: String), Error>) -> Void
    ) {
        guard !udid.isEmpty,
              let url = URL(string: "/api/swiftui/simulators/stream/start", relativeTo: baseURL) else {
            DispatchQueue.main.async {
                completion(.failure(NSError(domain: "SuperspaceSwiftUI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid Simulator stream URL"])))
            }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil { await self.verifyPairingSecret() }
            let body: [String: Any] = [
                "udid": udid,
                "appearance": appearance
            ]
            let req = self.makeAuthenticatedPost(url: url, body: body)
            do {
                let (data, resp) = try await self.session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                guard code == 200, let runId = obj["runId"] as? String, !runId.isEmpty else {
                    let msg = (obj["error"] as? String) ?? "Remote Simulator stream failed (HTTP \(code))"
                    DispatchQueue.main.async {
                        completion(.failure(NSError(domain: "SuperspaceSwiftUI", code: code, userInfo: [NSLocalizedDescriptionKey: msg])))
                    }
                    return
                }
                let note = (obj["statusNote"] as? String) ?? "Attaching remote Simulator…"
                DispatchQueue.main.async { completion(.success((runId, note))) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    public func streamRemoteSimulatorEvents(
        runId: String,
        onEvent: @escaping @Sendable (_ event: String, _ data: [String: Any]) -> Void,
        onClosed: @escaping @Sendable (_ errorMessage: String?) -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self,
                  let encodedRun = Self.encodePathSegment(runId),
                  let url = URL(string: "/api/swiftui/simulators/stream/\(encodedRun)/events", relativeTo: self.baseURL) else {
                onClosed("Invalid remote Simulator event stream URL")
                return
            }
            if self.verifiedSecret == nil { await self.verifyPairingSecret() }
            var req = URLRequest(url: url)
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.timeoutInterval = 3600
            self.applyAuthHeaders(to: &req)
            do {
                let (bytes, resp) = try await self.session.bytes(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    onClosed("Remote Simulator stream refused (HTTP \(code))")
                    return
                }
                try await self.consumeSSE(bytes: bytes) { eventName, joined in
                    if let d = joined.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        onEvent(eventName, obj)
                    }
                }
                if !Task.isCancelled {
                    onClosed(nil)
                }
            } catch {
                if !Task.isCancelled {
                    onClosed(error.localizedDescription)
                }
            }
        }
    }

    private var remoteSimInputTask: Task<Void, Never>?

    public func sendRemoteSimulatorInput(runId: String, payload: [String: Any]) {
        guard let encodedRun = Self.encodePathSegment(runId),
              let url = URL(string: "/api/swiftui/simulators/stream/\(encodedRun)/input", relativeTo: baseURL) else {
            return
        }
        let req = makeAuthenticatedPost(url: url, body: payload)
        stateLock.lock()
        let prev = remoteSimInputTask
        let next = Task { [weak self] in
            await prev?.value
            guard let self else { return }
            _ = try? await self.session.data(for: req)
        }
        remoteSimInputTask = next
        stateLock.unlock()
    }

    public func stopRemoteSimulatorStream(runId: String) {
        guard let encodedRun = Self.encodePathSegment(runId),
              let url = URL(string: "/api/swiftui/simulators/stream/\(encodedRun)/stop", relativeTo: baseURL) else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let req = self.makeAuthenticatedPost(url: url, body: [:])
            _ = try? await self.session.data(for: req)
        }
    }

    public func captureRemoteSimulatorScreenshot(udid: String, completion: @escaping (Data?) -> Void) {
        guard !udid.isEmpty,
              let url = URL(string: "/api/swiftui/simulators/action", relativeTo: baseURL) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if self.verifiedSecret == nil { await self.verifyPairingSecret() }
            let req = self.makeAuthenticatedPost(url: url, body: [
                "udid": udid,
                "action": "screenshot"
            ])
            do {
                let (data, resp) = try await self.session.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let b64 = obj["screenshotBase64"] as? String,
                      let png = Data(base64Encoded: b64) else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                DispatchQueue.main.async { completion(png) }
            } catch {
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    // MARK: - Live Multi-Agent Constellation Sync

    public func fetchOrchestration(sessionId: String) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("offline-") else { return }
        stateLock.lock()
        orchestrationFetchGen &+= 1
        let myGen = orchestrationFetchGen
        stateLock.unlock()
        Task { [weak self] in
            guard let self,
                  let encoded = Self.encodePathSegment(sessionId),
                  let url = URL(string: "/api/sessions/\(encoded)/orchestration", relativeTo: self.baseURL) else { return }
            var req = URLRequest(url: url)
            self.applyAuthHeaders(to: &req)
            do {
                let (data, resp) = try await self.session.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let snap = Self.parseOrchestrationSnapshot(data) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, let s = self.state else { return }
                    self.stateLock.lock()
                    let isLatest = (self.orchestrationFetchGen == myGen)
                    self.stateLock.unlock()
                    guard isLatest, s.activeSessionId == sessionId else { return }
                    Self.applyOrchestrationSnapshot(snap, sessionId: sessionId, to: s)
                }
            } catch {
                // Non-fatal while offline or reconnecting
            }
        }
    }

    /// Applies an incoming Constellation snapshot while preserving paused replay selection by event ID.
    public static func applyOrchestrationSnapshot(
        _ snap: OrchestrationSnapshotModel,
        sessionId: String,
        to s: WorkspaceState
    ) {
        let prevSnap = s.orchestrationSnapshot
        let rootChanged = prevSnap?.rootSessionId != snap.rootSessionId
        let prevNodeIds = Set((prevSnap?.nodes ?? []).map(\.id))
        // Only treat a child as newly spawned after baseline hydration (prevSnap != nil && !rootChanged)
        // AND while it is actively working/starting — never trigger auto-peek on historical completed workers!
        let hasNewActiveChildWorker = (prevSnap != nil) && !rootChanged && snap.nodes.count > 1 && snap.nodes.contains(where: { node in
            node.id != snap.rootSessionId &&
                !prevNodeIds.contains(node.id) &&
                (node.status == "working" || node.status == "starting" || node.status == "needs_you")
        })
        let prevReplayEventId: String? = {
            guard !rootChanged, let step = s.orchestrationReplayStep,
                  let oldEvents = prevSnap?.events,
                  step >= 0 && step < oldEvents.count else { return nil }
            return oldEvents[step].id
        }()

        s.orchestrationSnapshot = snap
        if rootChanged {
            s.orchestrationReplayStep = nil
            s.orchestrationReplayPlaying = false
            s.selectedOrchestrationEventId = nil
            s.orchestrationScrollY = 0
            s.orchestrationScrollSpring.snap(to: 0)
            s.selectedOrchestrationNodeId = snap.nodes.contains(where: { $0.id == sessionId }) ? sessionId : snap.rootSessionId
        } else {
            if let selEvId = s.selectedOrchestrationEventId, !snap.events.contains(where: { $0.id == selEvId }) {
                s.selectedOrchestrationEventId = nil
            }
            if let sel = s.selectedOrchestrationNodeId, !snap.nodes.contains(where: { $0.id == sel }) {
                s.selectedOrchestrationNodeId = snap.rootSessionId
            } else if s.selectedOrchestrationNodeId == nil {
                s.selectedOrchestrationNodeId = snap.nodes.contains(where: { $0.id == sessionId }) ? sessionId : snap.rootSessionId
            }
            if let targetEventId = prevReplayEventId {
                if let remappedIdx = snap.events.firstIndex(where: { $0.id == targetEventId }) {
                    s.orchestrationReplayStep = remappedIdx
                } else {
                    s.orchestrationReplayStep = snap.events.isEmpty ? nil : 0
                }
            } else if let step = s.orchestrationReplayStep, step >= snap.events.count {
                s.orchestrationReplayStep = snap.events.isEmpty ? nil : (snap.events.count - 1)
            }
        }
        // Voice-Driven Multi-Agent Orchestration: when active child workers or a council spawn during
        // Voice Mode, promote `.orchestration` to slot 0 (within the 2-slot renderer cap) and smoothly peek it!
        if s.voiceModeActive && hasNewActiveChildWorker {
            s.companionSlots.removeAll(where: { $0 == .orchestration })
            s.companionSlots.insert(.orchestration, at: 0)
            if s.companionSlots.count > 2 {
                s.companionSlots = Array(s.companionSlots.prefix(2))
            }
            s.voiceModePeekVisible = true
            s.syncVoiceModePeekSpring()
        }
        s.markDirty()
    }

    public func performGoalAction(goalId: String, action: String, expectedRevision: Int) {
        guard !goalId.isEmpty, ["pause", "resume", "stop"].contains(action) else { return }
        let activeSid = currentActiveSessionId
        Task { [weak self] in
            guard let self,
                  let encodedGoal = Self.encodePathSegment(goalId),
                  let url = URL(string: "/api/goals/\(encodedGoal)/\(action)", relativeTo: self.baseURL) else { return }
            let req = self.makeAuthenticatedPost(url: url, body: ["revision": expectedRevision])
            do {
                let (_, resp) = try await self.session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code < 200 || code >= 300 {
                    DispatchQueue.main.async { [weak self] in
                        guard let s = self?.state else { return }
                        s.composerStatusNote = code == 409 ? "Goal updated — refreshing status" : "Goal action failed (HTTP \(code))"
                        s.composerStatusExpiry = s.elapsedTime + 2.8
                        s.markDirty()
                    }
                }
                if let sid = activeSid {
                    self.fetchOrchestration(sessionId: sid)
                }
                _ = await self.fetchFlowSnapshot()
            } catch {
                // Non-fatal
            }
        }
    }

    public static func parseOrchestrationSnapshot(_ data: Data) -> OrchestrationSnapshotModel? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rootSessionId = obj["rootSessionId"] as? String, !rootSessionId.isEmpty else {
            return nil
        }
        let rawNodes = (obj["nodes"] as? [[String: Any]]) ?? []
        let nodes: [OrchestrationNodeModel] = rawNodes.compactMap { n in
            guard let id = n["id"] as? String, !id.isEmpty else { return nil }
            return OrchestrationNodeModel(
                id: id,
                title: (n["title"] as? String) ?? String(id.prefix(8)),
                backend: (n["backend"] as? String) ?? "claude",
                model: n["model"] as? String,
                role: (n["role"] as? String) ?? "worker",
                parentId: n["parentId"] as? String,
                reviewOf: n["reviewOf"] as? String,
                status: (n["status"] as? String) ?? "idle",
                statusNote: n["statusNote"] as? String,
                cohortId: n["cohortId"] as? String,
                createdAt: (n["createdAt"] as? Double) ?? 0,
                lastActivity: (n["lastActivity"] as? Double) ?? 0
            )
        }
        let rawEdges = (obj["edges"] as? [[String: Any]]) ?? []
        let edges: [OrchestrationEdgeModel] = rawEdges.compactMap { e in
            guard let from = e["from"] as? String, let to = e["to"] as? String else { return nil }
            return OrchestrationEdgeModel(
                from: from,
                to: to,
                kind: (e["kind"] as? String) ?? "spawn",
                count: (e["count"] as? Int) ?? 1,
                lastAt: (e["lastAt"] as? Double) ?? 0
            )
        }
        let rawEvents = (obj["events"] as? [[String: Any]]) ?? []
        let events: [OrchestrationEventModel] = rawEvents.compactMap { ev in
            guard let id = ev["id"] as? String, let kind = ev["kind"] as? String else { return nil }
            return OrchestrationEventModel(
                id: id,
                rootSessionId: (ev["rootSessionId"] as? String) ?? rootSessionId,
                at: (ev["at"] as? Double) ?? 0,
                kind: kind,
                fromSession: ev["fromSession"] as? String,
                toSession: ev["toSession"] as? String,
                cohortId: ev["cohortId"] as? String,
                label: (ev["label"] as? String) ?? kind,
                summary: (ev["summary"] as? String) ?? "",
                stateHint: ev["stateHint"] as? String
            )
        }
        var goalModel: OrchestrationGoalModel? = nil
        if let g = obj["goal"] as? [String: Any], let gid = g["id"] as? String {
            goalModel = OrchestrationGoalModel(
                id: gid,
                sessionId: (g["sessionId"] as? String) ?? rootSessionId,
                objective: (g["objective"] as? String) ?? "",
                status: (g["status"] as? String) ?? "active",
                turnsUsed: (g["turnsUsed"] as? Int) ?? 0,
                maxTurns: (g["maxTurns"] as? Int) ?? 10,
                verifyBackend: g["verifyBackend"] as? String,
                revision: (g["revision"] as? Int) ?? 0,
                summary: g["summary"] as? String,
                pauseReason: g["pauseReason"] as? String
            )
        }
        let activeCount = (obj["activeCount"] as? Int) ?? nodes.filter { $0.status == "working" }.count
        let needsYouCount = (obj["needsYouCount"] as? Int) ?? nodes.filter { $0.status == "needs_you" || $0.status == "error" }.count
        return OrchestrationSnapshotModel(
            rootSessionId: rootSessionId,
            nodes: nodes,
            edges: edges,
            events: events,
            goal: goalModel,
            activeCount: activeCount,
            needsYouCount: needsYouCount
        )
    }

    // MARK: - Live Workspace Environment & Agent-Editable Backdrop Sync

    public func fetchWorkspaceEnvironment() async {
        guard let url = URL(string: "/api/workspace?space=main", relativeTo: baseURL) else { return }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let spec = obj["spec"] as? [String: Any]
            let rawEnv = (spec?["environment"] as? String) ?? (obj["environment"] as? String)
            guard let envStr = rawEnv?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let parsedEnv = BackdropEnvironment(rawValue: envStr) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                // Explicit `"Backdrop"` Space artifact or user's saved local environment preference takes precedence
                guard s.backdropConfig.sourceArtifactId == nil, !s.hasLocalEnvironmentPreference else { return }
                if s.backdropConfig.environment != parsedEnv {
                    s.backdropConfig.environment = parsedEnv
                    s.markDirty()
                }
            }
        } catch {
            // Host offline or unpaired; fallback handled cleanly
        }
    }

    public func setWorkspaceEnvironment(_ env: String) {
        let trimmed = env.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard BackdropEnvironment(rawValue: trimmed) != nil else { return }
        Task { [weak self] in
            guard let self,
                  let url = URL(string: "/api/workspace/mutate", relativeTo: self.baseURL) else { return }
            let payload: [String: Any] = [
                "spaceId": "main",
                "patch": ["environment": trimmed]
            ]
            let req = self.makeAuthenticatedPost(url: url, body: payload)
            _ = try? await self.session.data(for: req)
        }
    }

    public func saveBackdropArtifact(config: BackdropConfig) {
        let jsonContent = config.toArtifactJSON()
        let explicitId = config.sourceArtifactId
        Task { [weak self] in
            guard let self else { return }
            let existingId: String?
            if let explicitId, !explicitId.isEmpty {
                existingId = explicitId
            } else {
                existingId = await MainActor.run {
                    self.state?.spaceArtifacts.first(where: { BackdropConfig.parse(fromArtifact: $0) != nil })?.id
                }
            }

            let targetURL: URL?
            let body: [String: Any]
            if let existingId, !existingId.isEmpty, let encodedId = Self.encodePathSegment(existingId) {
                targetURL = URL(string: "/api/spaces/main/artifacts/\(encodedId)", relativeTo: self.baseURL)
                body = [
                    "title": "Backdrop",
                    "content": jsonContent
                ]
            } else {
                targetURL = URL(string: "/api/spaces/main/artifacts", relativeTo: self.baseURL)
                body = [
                    "kind": "document",
                    "title": "Backdrop",
                    "content": jsonContent
                ]
            }

            guard let url = targetURL else { return }
            let req = self.makeAuthenticatedPost(url: url, body: body)

            do {
                let (data, resp) = try await self.session.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let artObj = obj["artifact"] as? [String: Any],
                   let savedId = artObj["id"] as? String {
                    DispatchQueue.main.async { [weak self] in
                        guard let s = self?.state else { return }
                        if s.backdropConfig.sourceArtifactId != savedId {
                            s.backdropConfig.sourceArtifactId = savedId
                            s.markDirty()
                        }
                    }
                }
                await self.fetchSpaceSnapshot()
            } catch {
                // Host offline or unpaired; local backdrop state remains active
            }
        }
    }

    private func parseSpaceArtifact(_ dict: [String: Any]) -> SpaceArtifact? {
        guard let id = dict["id"] as? String,
              let kind = dict["kind"] as? String else { return nil }
        let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Artifact"
        let content = (dict["content"] as? String) ?? ""
        let sessionId = dict["sessionId"] as? String
        let updatedAt = (dict["updatedAt"] as? Double) ?? 0
        let interactive = (dict["interactive"] as? Bool) ?? false
        let rawAppearance = (dict["appearance"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let appearance: String? = (rawAppearance == "system" || rawAppearance == "custom") ? rawAppearance : nil
        let revision = max(1, (dict["revision"] as? Int) ?? Int((dict["revision"] as? Double) ?? 1))
        let rawPrevRev = (dict["previousRevision"] as? Int) ?? (dict["previousRevision"] as? Double).map { Int($0) }
        let previousRevision: Int? = (rawPrevRev ?? 0) >= 1 ? rawPrevRev : nil
        let rawReviewState = (dict["reviewState"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reviewState: String? = (rawReviewState?.isEmpty == false) ? rawReviewState : nil
        let requestFeedback = (dict["requestFeedback"] as? Bool) ?? false
        let rawReviewNote = (dict["reviewNote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reviewNote: String? = (rawReviewNote?.isEmpty == false) ? rawReviewNote : nil
        let rawReviewClientId = (dict["reviewClientId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reviewClientId: String? = (rawReviewClientId?.isEmpty == false) ? rawReviewClientId : nil
        let reviewPendingDelivery = (dict["reviewPendingDelivery"] as? Bool) ?? false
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
            surfacePayload: surfacePayload,
            interactive: interactive,
            appearance: appearance,
            revision: revision,
            previousRevision: previousRevision,
            reviewState: reviewState,
            requestFeedback: requestFeedback,
            reviewNote: reviewNote,
            reviewClientId: reviewClientId,
            reviewPendingDelivery: reviewPendingDelivery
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
        let inputDict = dict["input"] as? [String: Any]
        let rawDesc = (dict["description"] as? String) ?? (inputDict?["description"] as? String)
        let description = rawDesc?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? rawDesc : nil
        let blockedPath = dict["blockedPath"] as? String
        let decisionReason = dict["decisionReason"] as? String
        let defaultToNo = (dict["defaultToNo"] as? Bool) ?? false
        let suppressAlwaysAllowRule = (dict["suppressAlwaysAllowRule"] as? Bool) ?? false
        let canCancelTurn = (dict["canCancelTurn"] as? Bool) ?? false
        let ended = (dict["ended"] as? Bool) ?? false
        let requiresBiometric = DesktopIntegerParsing.parseJSONBoolean(dict["requiresBiometric"]) ?? false
        let revision = dict["revision"] as? String
        let plan = dict["plan"] as? String
        let sessionRule = dict["session"] as? String
        let alwaysRule = dict["always"] as? String
        let inputCwd = (inputDict?["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        var mcpBadge: String? = nil
        var mcpUntrusted = false
        if let mcp = dict["mcpServer"] as? [String: Any],
           let name = mcp["name"] as? String, !name.isEmpty {
            let source = (mcp["source"] as? String) ?? "external"
            mcpUntrusted = (source != "sdk")
            mcpBadge = mcpUntrusted ? "External MCP · \(source): \(name)" : "MCP · sdk: \(name)"
        }
        var networkBadge: String? = nil
        if let net = dict["networkContext"] as? [String: Any] {
            let parts = [net["protocol"] as? String, net["host"] as? String].compactMap { s -> String? in
                guard let s, !s.isEmpty else { return nil }
                return s
            }
            if !parts.isEmpty {
                networkBadge = "Network · " + parts.joined(separator: " · ")
            }
        }

        let inputSummary = Self.summarizeRequestInput(
            inputDict,
            toolName: toolName,
            description: description
        )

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
            questions: questions,
            mcpBadge: mcpBadge,
            mcpUntrusted: mcpUntrusted,
            networkBadge: networkBadge,
            inputCwd: (inputCwd?.isEmpty == false) ? inputCwd : nil,
            requiresBiometric: requiresBiometric
        )
    }

    public static func summarizeRequestInput(
        _ input: [String: Any]?,
        toolName: String? = nil,
        description: String? = nil
    ) -> String {
        guard let input, !input.isEmpty else { return "" }

        let normalizedTool = (toolName ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "mcp__superspace__", with: "")

        let cleanDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Clean human summary for Embodied Desktop grant & action requests (never dump raw `delegatable: 0` or UUID `deviceId`!)
        if normalizedTool == "desktop_request_grant" || normalizedTool.hasSuffix("desktop_request_grant") {
            if let reason = (input["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reason.isEmpty {
                if !cleanDesc.isEmpty && cleanDesc.localizedCaseInsensitiveContains(reason) {
                    return ""
                }
                return reason.count > 260 ? String(reason.prefix(259)) + "…" : reason
            }
            if !cleanDesc.isEmpty {
                return ""
            }
            let app = (input["appName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let posture = (input["posture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parts = [app, posture].filter { !$0.isEmpty }
            return parts.joined(separator: " · ")
        }

        if normalizedTool == "desktop_act" || normalizedTool.hasSuffix("desktop_act") {
            if let actions = input["actions"] as? [[String: Any]], !actions.isEmpty {
                let summaries = actions.prefix(3).compactMap { act -> String? in
                    if let sum = (act["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !sum.isEmpty {
                        return sum
                    }
                    if let type = (act["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !type.isEmpty {
                        return type.replacingOccurrences(of: "_", with: " ")
                    }
                    return nil
                }
                if !summaries.isEmpty {
                    let joined = summaries.joined(separator: " → ")
                    return joined.count > 260 ? String(joined.prefix(259)) + "…" : joined
                }
            }
            if let reason = (input["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                return reason.count > 260 ? String(reason.prefix(259)) + "…" : reason
            }
            return ""
        }

        let priorityKeys = ["command", "cmd", "file_path", "path", "pattern", "url", "description", "reason", "query", "prompt"]
        for k in priorityKeys {
            if let s = input[k] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed.count > 260 ? String(trimmed.prefix(259)) + "…" : trimmed
                }
            }
        }
        let noisyInternalKeys: Set<String> = ["deviceId", "delegatable", "bundleId", "grantId", "frameId", "pid", "windowId"]
        let filteredKeys = input.keys.sorted().filter { !noisyInternalKeys.contains($0) }
        let keysToUse = filteredKeys.isEmpty ? input.keys.sorted() : filteredKeys
        let pairs = keysToUse.prefix(4).compactMap { k -> String? in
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
            let currentBase = baseURL
            let currentOrigin = Self.canonicalOrigin(for: currentBase)
            guard let url = URL(string: "/api/events", relativeTo: currentBase) else { return }
            var req = URLRequest(url: url)
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            applyAuthHeaders(to: &req)

            do {
                let (bytes, resp) = try await session.bytes(for: req)
                if Task.isCancelled || originString != currentOrigin { break }
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 {
                    let allowDemo = self.allowDemoFallback
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.originString == currentOrigin, let s = self.state else { return }
                        s.connected = false
                        s.needsPairing = true
                        s.loadingInitialSessions = false
                        s.statusLabel = "Pairing required (⌘,)"
                        if allowDemo {
                            s.populateOfflineFallbackIfEmpty()
                            self.syncShadowSessionIds(from: s)
                        } else {
                            s.markDirty()
                        }
                    }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }
                guard status == 200 else {
                    throw URLError(.badServerResponse)
                }
                failCount = 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.originString == currentOrigin, let s = self.state else { return }
                    s.connected = true
                    s.needsPairing = false
                    let portPart = currentBase.port.map { ":\($0)" } ?? ""
                    s.statusLabel = "Live · \(currentBase.host ?? "localhost")\(portPart)"
                    s.markDirty()
                }
                Task { [weak self] in
                    await self?.performFetchStartOptions()
                    await self?.performFetchPreviews()
                    _ = await self?.fetchFlowSnapshot()
                    _ = await self?.fetchRoutines()
                    if let sid = self?.currentActiveSessionId, !sid.hasPrefix("offline-") {
                        _ = await self?.fetchInlineMentions(sessionId: sid)
                    }
                }

                try await consumeSSE(bytes: bytes) { [weak self] eventName, payload in
                    guard let self, self.originString == currentOrigin else { return }
                    self.handleListEvent(name: eventName, payload: payload)
                }
            } catch {
                if Task.isCancelled || originString != currentOrigin { break }
                failCount += 1
                let currentFails = failCount
                let allowDemo = self.allowDemoFallback
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.originString == currentOrigin, let s = self.state else { return }
                    s.connected = false
                    s.loadingInitialSessions = false
                    if allowDemo {
                        s.statusLabel = "Demo Mode (offline)"
                        if currentFails >= 1 {
                            s.populateOfflineFallbackIfEmpty()
                            self.syncShadowSessionIds(from: s)
                        } else {
                            s.markDirty()
                        }
                    } else {
                        let portPart = currentBase.port.map { ":\($0)" } ?? ""
                        let hostDisplay = "\(currentBase.host ?? "localhost")\(portPart)"
                        s.statusLabel = "Offline · \(hostDisplay)"
                        s.markDirty()
                    }
                }
            }

            if Task.isCancelled || originString != currentOrigin { break }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func syncShadowSessionIds(from state: WorkspaceState) {
        stateLock.lock()
        _firstSessionId = state.sessions.first?.id
        if _activeSessionId == nil, let active = state.activeSessionId {
            _activeSessionId = active
        }
        stateLock.unlock()
    }

    private func clearSessionTracking(sessionId: String) {
        stateLock.lock()
        let hadOutbox = outboxBySession.removeValue(forKey: sessionId) != nil
        confirmedServerEntryIdsBySession.removeValue(forKey: sessionId)
        if hadOutbox {
            schedulePersistOutboxLocked()
        }
        stateLock.unlock()
    }

    internal func handleListEvent(name: String, payload: String) {
        guard let data = payload.data(using: .utf8) else { return }
        if name == "sessions" {
            guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            let parsed = arr.compactMap(parseSessionSummary).sorted { $0.lastActivity > $1.lastActivity }
            let startGen = currentSelectionGeneration()
            stateLock.lock()
            _firstSessionId = parsed.first?.id
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                s.sessions = parsed

                let (lockedActive, currentGen): (String?, UInt64) = self.stateLock.withLock {
                    (self._activeSessionId, self.sessionSelectionGen)
                }
                let effectiveActive: String? = {
                    if let locked = lockedActive, parsed.contains(where: { $0.id == locked }) {
                        return locked
                    }
                    if currentGen == startGen,
                       let uiActive = s.activeSessionId,
                       parsed.contains(where: { $0.id == uiActive }) {
                        return uiActive
                    }
                    return nil
                }()

                if let activeId = effectiveActive {
                    if s.activeSessionId != activeId {
                        s.activeSessionId = activeId
                    }
                    if let matched = parsed.first(where: { $0.id == activeId }), !matched.cwd.isEmpty {
                        s.activeSessionCwd = matched.cwd
                    }
                    self.stateLock.withLock {
                        self._firstSessionId = parsed.first?.id
                        if self._activeSessionId == nil && self.sessionSelectionGen == currentGen {
                            self._activeSessionId = activeId
                        }
                    }
                } else if let locked = lockedActive, currentGen != startGen {
                    // A newer `selectSession` ran while this list event was in flight; never clobber `_activeSessionId`.
                    self.stateLock.withLock {
                        self._firstSessionId = parsed.first?.id
                    }
                    if let matched = parsed.first(where: { $0.id == locked }), !matched.cwd.isEmpty {
                        s.activeSessionCwd = matched.cwd
                    }
                } else {
                    let preferred = parsed.first(where: { $0.status == "working" })
                        ?? parsed.first(where: { $0.status == "waiting" })
                        ?? parsed.first
                    if let pick = preferred {
                        self.selectSession(pick.id, expectedGeneration: currentGen)
                    } else {
                        var cleared = false
                        var prev: Task<Void, Never>?
                        self.stateLock.withLock {
                            if self.sessionSelectionGen == currentGen {
                                self.sessionSelectionGen &+= 1
                                self._activeSessionId = nil
                                self._streamedSessionId = nil
                                prev = self.sessionStreamTask
                                self.sessionStreamTask = nil
                                cleared = true
                            }
                        }
                        prev?.cancel()
                        if cleared {
                            s.activeSessionId = nil
                            s.activeSessionCwd = nil
                        }
                    }
                }
                if s.loadingInitialSessions {
                    s.loadingInitialSessions = false
                }
                s.markDirty()
                self.onAttentionChanged?()
                self.onSessionsConnected?()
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
                self.stateLock.lock()
                self._firstSessionId = next.first?.id
                self.stateLock.unlock()
                if let activeId = s.activeSessionId, let matched = next.first(where: { $0.id == activeId }), !matched.cwd.isEmpty {
                    s.activeSessionCwd = matched.cwd
                }
                s.markDirty()
                self.onAttentionChanged?()
            }
        } else if name == "space" || name == "spaces" {
            let spaceEv = Self.parseSpaceEvent(data)
            let autoPresentId: String?
            let sourceSid: String?
            if let ev = spaceEv, ev.fromAgent, let aid = ev.artifactId,
               (ev.sessionId == nil || ev.sessionId == currentActiveSessionId) {
                autoPresentId = aid
                sourceSid = ev.sessionId
            } else {
                autoPresentId = nil
                sourceSid = nil
            }
            Task { await self.fetchSpaceSnapshot(autoPresentArtifactId: autoPresentId, sourceSessionId: sourceSid) }
        } else if name == "workspace" {
            Task { await self.fetchWorkspaceEnvironment() }
        } else if name == "preview" {
            fetchPreviews()
        } else if name == "client_action" {
            if let ev = Self.parseClientActionEvent(data) {
                DispatchQueue.main.async { [weak self] in
                    self?.onClientAction?(ev)
                }
            }
        } else if name == "voice_brief" {
            if let ev = Self.parseVoiceBriefEvent(data) {
                DispatchQueue.main.async { [weak self] in
                    self?.onVoiceBrief?(ev)
                }
            }
        } else if name == "presence" {
            if let ev = Self.parsePresenceEvent(data) {
                stateLock.lock()
                let queuedActiveSid = _activeSessionId
                let queuedSelectionGen = sessionSelectionGen
                stateLock.unlock()
                if ev.sessionId == nil || queuedActiveSid == nil || ev.sessionId == queuedActiveSid {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let s = self.state else { return }
                        self.stateLock.lock()
                        let curActiveSid = self._activeSessionId
                        let curSelectionGen = self.sessionSelectionGen
                        self.stateLock.unlock()
                        // Revalidate session identity and selection generation on the main queue so a session
                        // switch while queued never restores stale presence over the newly selected session.
                        guard curSelectionGen == queuedSelectionGen else { return }
                        if let targetSid = ev.sessionId {
                            guard s.activeSessionId == targetSid && (curActiveSid == nil || curActiveSid == targetSid) else { return }
                        } else {
                            // Sessionless presence requires unchanged client session identity and matching workspace session identity.
                            guard curActiveSid == queuedActiveSid && s.activeSessionId == curActiveSid else { return }
                        }
                        s.applyAgentPresence(
                            projection: ev.projection,
                            emote: ev.emote,
                            reaction: ev.reaction,
                            progress: ev.progress,
                            durationSeconds: ev.durationSeconds
                        )
                    }
                }
            }
        } else if name == "orchestration" || name == "goal" {
            if let sid = currentActiveSessionId, !sid.hasPrefix("offline-") {
                fetchOrchestration(sessionId: sid)
            }
            scheduleDebouncedFlowRefresh()
        } else if name == "flow" {
            scheduleDebouncedFlowRefresh()
        } else if name == "routines_updated" || name == "routines" {
            scheduleDebouncedRoutinesRefresh()
        } else if name == "mentions_updated" {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let evSid = obj?["sessionId"] as? String
            scheduleDebouncedMentionsRefresh(forSessionId: evSid)
        } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let evType = obj["type"] as? String
            if evType == "flow" {
                scheduleDebouncedFlowRefresh()
            } else if evType == "routines_updated" {
                scheduleDebouncedRoutinesRefresh()
            } else if evType == "mentions_updated" {
                let evSid = obj["sessionId"] as? String
                scheduleDebouncedMentionsRefresh(forSessionId: evSid)
            }
        }
    }

    /// Parsed payload from a host `event: presence` SSE frame (`set_presence` MCP tool).
    public struct PresenceEventPayload: Equatable, Sendable {
        public let sessionId: String?
        public let projection: LivingOrbProjection?
        public let emote: LivingOrbEmote?
        public let reaction: LivingOrbReaction?
        public let progress: Float?
        public let durationSeconds: Double

        public init(
            sessionId: String?,
            projection: LivingOrbProjection?,
            emote: LivingOrbEmote?,
            reaction: LivingOrbReaction?,
            progress: Float?,
            durationSeconds: Double
        ) {
            self.sessionId = sessionId
            self.projection = projection
            self.emote = emote
            self.reaction = reaction
            self.progress = progress
            self.durationSeconds = durationSeconds
        }
    }

    /// Parses a host `event: presence` SSE JSON payload cleanly, enforcing the strict allowlist
    /// (including rejecting `needs_you` so semantic amber attention stays strictly host-owned).
    public static func parsePresenceEvent(_ data: Data) -> PresenceEventPayload? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let sessionId = (obj["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptySessionId = (sessionId?.isEmpty == false) ? sessionId : nil

        var projection: LivingOrbProjection?
        if let rawProj = (obj["projection"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch rawProj {
            case "calm": projection = .calm
            case "listening": projection = .listening
            case "thinking": projection = .thinking
            case "exploring": projection = .exploring
            case "orchestrating": projection = .orchestrating
            case "converging": projection = .converging
            case "eyes": projection = .eyes
            case "progress", "progress_arc": projection = .progressArc
            case "eclipse", "lunar_eclipse": projection = .lunarEclipse
            case "raindrop": projection = .raindrop
            case "helix": projection = .helix
            case "eureka", "lightbulb": projection = .eureka
            case "needs_you", "needsyou":
                // Security invariant: never allow presence events to spoof host amber alerts.
                return nil
            default:
                return nil
            }
        }

        var emote: LivingOrbEmote?
        if let rawEmote = (obj["emote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch rawEmote {
            case "curious": emote = .curious
            case "happy": emote = .happy
            case "wink": emote = .wink
            case "skeptical": emote = .skeptical
            case "thinking", "focused": emote = .thinking
            case "amazed": emote = .amazed
            case "sleepy": emote = .sleepy
            case "love": emote = .love
            case "dizzy": emote = .dizzy
            case "confused": emote = .confused
            case "joyful", "proud": emote = .joyful
            case "surprised": emote = .surprised
            default:
                return nil
            }
        }

        var reaction: LivingOrbReaction?
        if let rawReaction = (obj["reaction"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch rawReaction {
            case "celebrate": reaction = .turnSuccess
            case "wink": reaction = .taskWink
            case "skeptical": reaction = .turnError
            case "love": reaction = .userThanks
            case "dizzy": reaction = .dizzyShake
            case "showcase": reaction = .showcase
            default:
                return nil
            }
        }

        var progress: Float?
        if let num = obj["progress"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            let val = num.doubleValue
            if val.isFinite {
                progress = Float(max(0.0, min(1.0, val)))
                if projection == nil {
                    projection = .progressArc
                }
            }
        }

        guard projection != nil || emote != nil || reaction != nil || progress != nil else {
            return nil
        }

        let durationMs: Double
        if let num = obj["durationMs"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(), num.doubleValue.isFinite {
            durationMs = max(500.0, min(15_000.0, num.doubleValue))
        } else {
            durationMs = 3500.0
        }

        return PresenceEventPayload(
            sessionId: nonEmptySessionId,
            projection: projection,
            emote: emote,
            reaction: reaction,
            progress: progress,
            durationSeconds: durationMs / 1000.0
        )
    }

    /// Parses a host `event: voice_brief` SSE JSON payload cleanly.
    public static func parseVoiceBriefEvent(_ data: Data) -> VoiceBriefEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let dict = (obj["brief"] as? [String: Any]) ?? obj
        return parseVoiceBriefDict(dict)
    }

    /// Deterministic 16-hex-char SHA-256 digest matching `server/briefs.ts#computeReplyDigest`:
    /// trims ASCII whitespace (`[ \t\r\n]`), caps raw UTF-16 code units at MAX_REPLY (30,000) with lone-surrogate replacement,
    /// and collapses ASCII whitespace runs identically to Node bit-for-bit (including U+FEFF preservation).
    public static func replyDigest(for text: String) -> String {
        let asciiWS = CharacterSet(charactersIn: " \t\r\n")
        let trimmed = text.trimmingCharacters(in: asciiWS)
        guard !trimmed.isEmpty else { return "" }
        let raw30k = String(decoding: Array(trimmed.utf16.prefix(30_000)), as: UTF16.self)
        var collapsed = ""
        collapsed.reserveCapacity(raw30k.count)
        var inWS = false
        for scalar in raw30k.unicodeScalars {
            if scalar == " " || scalar == "\t" || scalar == "\r" || scalar == "\n" {
                if !collapsed.isEmpty && !inWS {
                    collapsed.append(" ")
                    inWS = true
                }
            } else {
                collapsed.unicodeScalars.append(scalar)
                inWS = false
            }
        }
        if collapsed.hasSuffix(" ") {
            collapsed.removeLast()
        }
        guard !collapsed.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(collapsed.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Parses an ISO-8601 transcript entry timestamp into epoch milliseconds (or `nil`).
    private static func parseEntryTimestampMs(_ ts: String?) -> Double? {
        guard let ts, !ts.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: ts) { return d.timeIntervalSince1970 * 1000.0 }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: ts) { return d.timeIntervalSince1970 * 1000.0 }
        return nil
    }

    /// Performs strict 1-to-1 turn-interval matching between `entries` and `briefs`.
    /// Requires BOTH matching full-reply `replyDigest` AND an entry timestamp strictly within
    /// the brief's authoritative `[turnStartedAt, turnAt]` interval (with zero cross-turn overlap),
    /// preventing duplicate short replies (e.g. consecutive `"Done."` turns) from ever cross-binding.
    public static func matchBrief(
        forEntryId entryId: String,
        in entries: [ChatEntry],
        briefs: [VoiceBriefEvent]
    ) -> VoiceBriefEvent? {
        guard !briefs.isEmpty else { return nil }
        let assistants = entries.filter { $0.kind == "assistant" }
        guard !assistants.isEmpty else { return nil }

        struct AssistantInfo {
            let id: String
            let digest: String
            let tsMs: Double?
        }
        let infos: [AssistantInfo] = assistants.map {
            AssistantInfo(id: $0.id, digest: Self.replyDigest(for: $0.text), tsMs: Self.parseEntryTimestampMs($0.ts))
        }

        var assignedEntryIds = Set<String>()
        var entryToBrief: [String: VoiceBriefEvent] = [:]

        for brief in briefs.sorted(by: { ($0.turnAt > 0 ? $0.turnAt : $0.createdAt) < ($1.turnAt > 0 ? $1.turnAt : $1.createdAt) }) {
            guard let digest = brief.replyDigest, !digest.isEmpty else { continue }
            let endMs = brief.turnAt > 0 ? brief.turnAt : brief.createdAt
            // Require authoritative non-overlapping [turnStartedAt, turnAt] interval so Brief B can NEVER match Entry A logged before B started.
            guard brief.turnStartedAt > 0, endMs >= brief.turnStartedAt else { continue }
            let startMs = brief.turnStartedAt

            var bestIdx: Int? = nil
            var bestDelta: Double = .greatestFiniteMagnitude
            for (idx, info) in infos.enumerated() {
                guard !assignedEntryIds.contains(info.id), info.digest == digest else { continue }
                guard let entryMs = info.tsMs else { continue }
                if entryMs >= startMs && entryMs <= endMs {
                    let delta = abs(endMs - entryMs)
                    if delta < bestDelta {
                        bestDelta = delta
                        bestIdx = idx
                    }
                }
            }
            if let idx = bestIdx {
                let matchedId = infos[idx].id
                assignedEntryIds.insert(matchedId)
                entryToBrief[matchedId] = brief
            }
        }
        return entryToBrief[entryId]
    }

    private static func parseVoiceBriefDict(_ dict: [String: Any]) -> VoiceBriefEvent? {
        guard let id = dict["id"] as? String, !id.isEmpty,
              let sessionId = dict["sessionId"] as? String, !sessionId.isEmpty,
              let text = dict["text"] as? String, !text.isEmpty else {
            return nil
        }
        return VoiceBriefEvent(
            id: id,
            sessionId: sessionId,
            turnKey: (dict["turnKey"] as? String) ?? "",
            text: text,
            voiceRequested: (dict["voiceRequested"] as? Bool) ?? false,
            targetDeviceId: dict["targetDeviceId"] as? String,
            inputClientId: dict["inputClientId"] as? String,
            replyDigest: dict["replyDigest"] as? String,
            turnStartedAt: (dict["turnStartedAt"] as? Double) ?? 0,
            turnAt: (dict["turnAt"] as? Double) ?? 0,
            createdAt: (dict["createdAt"] as? Double) ?? 0
        )
    }

    /// Parses a host `event: client_action` SSE JSON payload cleanly.
    public static func parseClientActionEvent(_ data: Data) -> ClientActionEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let actionId = obj["actionId"] as? String, !actionId.isEmpty,
              let deviceId = obj["deviceId"] as? String, !deviceId.isEmpty,
              let action = obj["action"] as? String, !action.isEmpty,
              let appName = obj["appName"] as? String, !appName.isEmpty else {
            return nil
        }
        return ClientActionEvent(
            actionId: actionId,
            deviceId: deviceId,
            action: action,
            appName: appName,
            focus: (obj["focus"] as? Bool) ?? false,
            sessionId: obj["sessionId"] as? String
        )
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
        let checklist: [ChecklistItemModel] = (dict["checklist"] as? [[String: Any]] ?? []).compactMap { item in
            guard let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            let st = (item["state"] as? String) ?? "todo"
            return ChecklistItemModel(text: text, state: st)
        }
        let checklistStale = (dict["checklistMeta"] as? [String: Any])?["stale"] as? Bool ?? false
        let parent = (dict["parent"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let handoffFrom = (dict["handoffFrom"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reviewOf = (dict["reviewOf"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = (dict["profile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let waitingFor = (dict["waitingFor"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let error = (dict["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let agentNote = (dict["agentNote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SessionItem(
            id: id, title: title, projectName: projectName, cwd: cwd, backend: backend,
            status: status, attention: attention, outcome: outcome, glance: glance,
            lastActivity: lastActivity, pendingCount: pendingCount, checklist: checklist,
            checklistStale: checklistStale,
            parent: (parent?.isEmpty == false) ? parent : nil,
            handoffFrom: (handoffFrom?.isEmpty == false) ? handoffFrom : nil,
            reviewOf: (reviewOf?.isEmpty == false) ? reviewOf : nil,
            profile: (profile?.isEmpty == false) ? profile : nil,
            waitingFor: (waitingFor?.isEmpty == false) ? waitingFor : nil,
            error: (error?.isEmpty == false) ? error : nil,
            agentNote: (agentNote?.isEmpty == false) ? agentNote : nil
        )
    }

    // MARK: - Conversation SSE Stream (`/api/sessions/:id/stream`)

    private func runConversationStreamLoop(sessionId: String, generation: UInt64) async {
        while !Task.isCancelled && self.isCurrentSelection(generation: generation) {
            // Arm baseline protection immediately on every connect/reconnect attempt (before receiving any SSE event).
            stateLock.withLock {
                if _activeSessionId == sessionId {
                    _needsLiveBaselineForSession = sessionId
                }
            }

            guard let encodedId = Self.encodePathSegment(sessionId),
                  let url = URL(string: "/api/sessions/\(encodedId)/stream", relativeTo: baseURL) else { return }

            var req = URLRequest(url: url)
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            applyAuthHeaders(to: &req)

            do {
                let (bytes, resp) = try await session.bytes(for: req)
                guard self.isCurrentSelection(generation: generation) else { break }
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }

                try await consumeSSE(bytes: bytes) { [weak self] eventName, payload in
                    guard let self, self.isCurrentSelection(generation: generation) else { return }
                    if eventName == "conversation" {
                        self.handleConversationEvent(sessionId: sessionId, payload: payload)
                    }
                }
            } catch {
                if Task.isCancelled || !self.isCurrentSelection(generation: generation) { break }
            }

            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private struct ParsedServerEntry {
        let entry: ChatEntry
        let clientId: String?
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
            var toolInputs: [String: String] = [:]
            var toolDiffHunks: [String: [String]] = [:]
            var toolErrors: Set<String> = []
            var toolPatchStats: [String: ToolPatchStats] = [:]
            var toolAgentIds: [String: String] = [:]
            var toolChildSessionIds: [String: String] = [:]
            let parsedItems = rawEntries.compactMap { raw -> ParsedServerEntry? in
                if let inp = parseToolUseInput(raw) {
                    toolInputs[inp.toolUseId] = inp.summary
                }
                if let linked = parseToolUseChildSessionId(raw) {
                    toolChildSessionIds[linked.toolUseId] = linked.childSessionId
                }
                if let res = parseToolResult(raw) {
                    if let outText = res.text { toolOutputs[res.toolUseId] = outText }
                    if res.isError { toolErrors.insert(res.toolUseId) }
                    if let stats = res.patchStats { toolPatchStats[res.toolUseId] = stats }
                    if let diffLines = res.diffLines { toolDiffHunks[res.toolUseId] = diffLines }
                    if let aid = res.agentId { toolAgentIds[res.toolUseId] = aid }
                    if let cid = res.childSessionId { toolChildSessionIds[res.toolUseId] = cid }
                }
                if let text = raw["text"] as? String, let extracted = extractInlineVisual(from: text) {
                    inlineVis = extracted
                }
                guard let entry = parseEntry(raw) else { return nil }
                let cid = (raw["clientId"] as? String) ?? (raw["cid"] as? String)
                return ParsedServerEntry(entry: entry, clientId: cid)
            }
            stateLock.lock()
            if _activeSessionId == sessionId {
                _needsLiveBaselineForSession = sessionId
            }
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.applyTranscriptSnapshot(
                    sessionId: sessionId,
                    streamId: streamId,
                    cursor: cursor,
                    parsedItems: parsedItems,
                    toolOutputs: toolOutputs,
                    toolInputs: toolInputs,
                    toolDiffHunks: toolDiffHunks,
                    toolErrors: toolErrors,
                    toolPatchStats: toolPatchStats,
                    toolAgentIds: toolAgentIds,
                    toolChildSessionIds: toolChildSessionIds,
                    inlineVis: inlineVis
                )
            }
        } else if type == "append" {
            let rawEntries = (obj["entries"] as? [[String: Any]] ?? [])
            var inlineVis: (title: String, html: String)? = nil
            var toolOutputs: [String: String] = [:]
            var toolInputs: [String: String] = [:]
            var toolDiffHunks: [String: [String]] = [:]
            var toolErrors: Set<String> = []
            var toolPatchStats: [String: ToolPatchStats] = [:]
            var toolAgentIds: [String: String] = [:]
            var toolChildSessionIds: [String: String] = [:]
            let parsedItems = rawEntries.compactMap { raw -> ParsedServerEntry? in
                if let inp = parseToolUseInput(raw) {
                    toolInputs[inp.toolUseId] = inp.summary
                }
                if let linked = parseToolUseChildSessionId(raw) {
                    toolChildSessionIds[linked.toolUseId] = linked.childSessionId
                }
                if let res = parseToolResult(raw) {
                    if let outText = res.text { toolOutputs[res.toolUseId] = outText }
                    if res.isError { toolErrors.insert(res.toolUseId) }
                    if let stats = res.patchStats { toolPatchStats[res.toolUseId] = stats }
                    if let diffLines = res.diffLines { toolDiffHunks[res.toolUseId] = diffLines }
                    if let aid = res.agentId { toolAgentIds[res.toolUseId] = aid }
                    if let cid = res.childSessionId { toolChildSessionIds[res.toolUseId] = cid }
                }
                if let text = raw["text"] as? String, let extracted = extractInlineVisual(from: text) {
                    inlineVis = extracted
                }
                guard let entry = parseEntry(raw) else { return nil }
                let cid = (raw["clientId"] as? String) ?? (raw["cid"] as? String)
                return ParsedServerEntry(entry: entry, clientId: cid)
            }
            DispatchQueue.main.async { [weak self] in
                self?.applyEntryUpdate(
                    sessionId: sessionId,
                    parsedItems: parsedItems,
                    toolOutputs: toolOutputs,
                    toolInputs: toolInputs,
                    toolDiffHunks: toolDiffHunks,
                    toolErrors: toolErrors,
                    toolPatchStats: toolPatchStats,
                    toolAgentIds: toolAgentIds,
                    toolChildSessionIds: toolChildSessionIds,
                    inlineVis: inlineVis
                )
            }
        } else if type == "live" {
            let live = obj["live"] as? [String: Any]
            let phase = (live?["phase"] as? String) ?? "idle"
            let partialObj = live?["partial"] as? [String: Any]
            let isThinking = (partialObj?["thinking"] as? Bool) ?? false
            let partialText = isThinking ? nil : (partialObj?["text"] as? String)
            let rawPending = live?["pending"] as? [[String: Any]] ?? []
            let pendingModels = rawPending.compactMap(parsePendingRequest)
            let rawActiveTools = live?["activeTools"] as? [[String: Any]] ?? []
            let activeToolModels: [LiveActiveToolModel] = rawActiveTools.compactMap { t in
                guard let tid = t["id"] as? String, let tname = t["name"] as? String else { return nil }
                let summary = (t["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let outputTail = (t["outputTail"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let startedAt = (t["startedAt"] as? Double) ?? 0
                return LiveActiveToolModel(
                    id: tid,
                    name: tname,
                    summary: (summary?.isEmpty == false) ? summary : nil,
                    outputTail: (outputTail?.isEmpty == false) ? outputTail : nil,
                    startedAt: startedAt
                )
            }
            let tools = activeToolModels.map(\.name)
            let focus = (live?["focus"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let thoughtPreview = (live?["thoughtPreview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let turnStartedAt = live?["turnStartedAt"] as? Double
            let phaseStartedAt = live?["phaseStartedAt"] as? Double
            let queued: [String] = (live?["queued"] as? [[String: Any]] ?? []).compactMap { q in
                let t = (q["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return t.isEmpty ? nil : t
            }
            let agentNote = (live?["agentNote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let liveModel = (live?["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let liveError = (live?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let liveLimit: String? = {
                if let lStr = live?["limit"] as? String, !lStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return lStr.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let lDict = live?["limit"] as? [String: Any] {
                    if let msg = (lDict["message"] as? String) ?? (lDict["reason"] as? String) ?? (lDict["resets"] as? String),
                       !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return msg.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return "Usage limit reached"
                }
                return nil
            }()
            let liveMcpServers: [String] = {
                if let arr = live?["mcpServers"] as? [String] {
                    return arr.filter { !$0.isEmpty }
                }
                if let arr = live?["mcpServers"] as? [[String: Any]] {
                    return arr.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                }
                return []
            }()
            let activeDeviceId = (live?["activeDeviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let settingsObj = live?["settings"] as? [String: Any]
            let permissionMode = (live?["permissionMode"] as? String) ?? (settingsObj?["permissionMode"] as? String)
            let serverBaseline = (obj["baseline"] as? Bool) ?? false

            var isBaseline = serverBaseline
            stateLock.lock()
            if _activeSessionId == sessionId {
                _endedRequestIds = Set(pendingModels.filter(\.ended).map(\.requestId))
                if phase == "working" || phase == "starting" {
                    reviewForwardInfoGen &+= 1
                    reviewForwardSendGen &+= 1
                }
                if _needsLiveBaselineForSession == sessionId {
                    isBaseline = true
                    _needsLiveBaselineForSession = nil
                }
            }
            stateLock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state, s.activeSessionId == sessionId else { return }
                self.optimisticStartingToken &+= 1
                let wasWorking = (s.livePhase == "working")
                s.livePhase = phase
                s.livePartialText = partialText
                s.liveThinking = isThinking
                s.liveFocus = (focus?.isEmpty == false) ? focus : nil
                s.liveThoughtPreview = (thoughtPreview?.isEmpty == false) ? thoughtPreview : nil
                s.liveTurnStartedAt = turnStartedAt
                s.livePhaseStartedAt = phaseStartedAt
                s.liveActiveTools = activeToolModels
                s.liveQueuedMessages = queued
                s.liveAgentNote = (agentNote?.isEmpty == false) ? agentNote : nil
                s.liveModel = (liveModel?.isEmpty == false) ? liveModel : nil
                s.liveError = (liveError?.isEmpty == false) ? liveError : nil
                let hadLimit = (s.liveLimit?.isEmpty == false)
                s.liveLimit = liveLimit
                if !hadLimit && (liveLimit?.isEmpty == false) {
                    self.fetchQuota()
                    self.fetchStartOptions()
                }
                s.liveMcpServers = liveMcpServers
                s.activeSessionDeviceId = (activeDeviceId?.isEmpty == false) ? activeDeviceId : nil
                if phase != "working" {
                    s.liveThoughtExpanded = false
                }
                s.pendingRequests = pendingModels
                s.livePendingCount = pendingModels.count
                s.activeToolNames = tools
                if phase == "working" || phase == "starting" || !pendingModels.isEmpty {
                    let enteredActiveTurn = !wasWorking && (phase == "working" || phase == "starting")
                    s.pendingTurnFinishAffectSessionId = nil
                    s.pendingTurnFinishAffectDeadline = 0
                    if enteredActiveTurn {
                        s.recordAssistantTurnBoundary()
                    }
                    if enteredActiveTurn || !pendingModels.isEmpty {
                        s.invalidatePendingAffect()
                    }
                } else if wasWorking && phase != "working" && phase != "starting" && pendingModels.isEmpty && !isBaseline {
                    if s.liveError != nil {
                        s.pendingTurnFinishAffectSessionId = nil
                        s.pendingTurnFinishAffectDeadline = 0
                        s.triggerSkyOrbReaction(.turnError)
                    } else {
                        // Only classify an assistant entry that strictly arrived AFTER this turn started
                        // (not present in the pre-turn/reconnect baseline and not already evaluated).
                        let lastUserIdx = s.entries.lastIndex(where: { $0.kind == "user" }) ?? -1
                        let lastAsstIdx = s.entries.lastIndex(where: { $0.kind == "assistant" }) ?? -1
                        if lastAsstIdx > lastUserIdx,
                           lastAsstIdx >= 0, lastAsstIdx < s.entries.count {
                            let entry = s.entries[lastAsstIdx]
                            if !s.turnBaselineAssistantIds.contains(entry.id),
                               entry.id != s.lastEvaluatedAssistantEntryId,
                               !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                s.lastEvaluatedAssistantEntryId = entry.id
                                s.turnBaselineAssistantIds.insert(entry.id)
                                s.pendingTurnFinishAffectSessionId = nil
                                s.pendingTurnFinishAffectDeadline = 0
                                s.evaluateAffect(text: entry.text, trigger: .assistantTurnFinished)
                            } else {
                                s.pendingTurnFinishAffectSessionId = sessionId
                                s.pendingTurnFinishAffectDeadline = s.elapsedTime + 2.5
                            }
                        } else {
                            s.pendingTurnFinishAffectSessionId = sessionId
                            s.pendingTurnFinishAffectDeadline = s.elapsedTime + 2.5
                        }
                    }
                }
                if let pm = permissionMode, !pm.isEmpty {
                    s.activePermissionMode = pm
                }
                // Prune draft answers for resolved requests
                let activeReqIds = Set(pendingModels.map(\.requestId))
                s.questionDraftAnswers = s.questionDraftAnswers.filter { activeReqIds.contains($0.key) }
                s.markDirty()
                self.onAttentionChanged?()
                self.onLiveStateUpdated?(sessionId, isBaseline)

                if wasWorking && phase != "working" {
                    if s.sessionChangesSource == .branch {
                        self.fetchBranchDiff(sessionId: sessionId)
                    } else {
                        self.fetchChanges(sessionId: sessionId)
                    }
                    self.fetchCheckpoints(for: sessionId)
                }
            }
        } else if type == "missing" {
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state, s.activeSessionId == sessionId else { return }
                if s.loadingSessionHistory {
                    s.loadingSessionHistory = false
                    s.markDirty()
                }
            }
        }
    }

    /// Pure, deterministic outbox reconciliation:
    /// 1. Exact `clientId` match (via `serverClientIds[entry.id]`) always reconciles that exact
    ///    `OutboxMessage` (whether `.sending` or `.failed`).
    /// 2. Text / attachment fallback ONLY considers server `user` entries whose `entry.id` is NOT in
    ///    `confirmedEntryIds` (prior to this batch) AND NOT in `msg.preSendServerEntryIds`, making it
    ///    impossible for an older historical message (e.g. `"Continue"`) to swallow a newly queued send.
    /// 3. Fallback reconciles BOTH `.sending` AND `.failed` messages 1-to-1 (oldest matching outbox item
    ///    first) against brand-new unseen server echoes, so sends whose HTTP response dropped still
    ///    reconcile cleanly when SSE delivers their echo.
    public static func reconcileOutbox(
        sessionId: String,
        serverEntries: [ChatEntry],
        serverClientIds: [String: String] = [:],
        outbox: [OutboxMessage],
        confirmedEntryIds: inout Set<String>
    ) -> [OutboxMessage] {
        _ = sessionId
        let previousConfirmed = confirmedEntryIds
        var remaining = outbox

        if !remaining.isEmpty {
            let userEntries = serverEntries.filter { $0.kind == "user" }
            var matchedServerIds = Set<String>()

            // Pass 1: Exact `clientId` match across all echoed user entries (`.sending` or `.failed`).
            for entry in userEntries {
                guard !matchedServerIds.contains(entry.id) else { continue }
                if let cid = serverClientIds[entry.id], !cid.isEmpty,
                   let idx = remaining.firstIndex(where: { $0.clientId == cid }) {
                    remaining.remove(at: idx)
                    matchedServerIds.insert(entry.id)
                }
            }

            // Pass 2: 1-to-1 text / attachment fallback strictly against unseen server user entries
            // whose ID was neither previously confirmed nor present before the outbox item was queued.
            if !remaining.isEmpty {
                let unseenUserEntries = userEntries.filter {
                    !matchedServerIds.contains($0.id) && !previousConfirmed.contains($0.id)
                }

                for entry in unseenUserEntries {
                    guard !matchedServerIds.contains(entry.id) else { continue }
                    let serverText = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let matchIndex: Int?
                    if !serverText.isEmpty {
                        matchIndex = remaining.firstIndex { msg in
                            !msg.preSendServerEntryIds.contains(entry.id) &&
                            msg.text.trimmingCharacters(in: .whitespacesAndNewlines) == serverText
                        }
                    } else if !entry.imageKeys.isEmpty {
                        matchIndex = remaining.firstIndex { msg in
                            !msg.preSendServerEntryIds.contains(entry.id) &&
                            msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                            !msg.attachments.isEmpty
                        }
                    } else {
                        matchIndex = nil
                    }

                    if let idx = matchIndex {
                        remaining.remove(at: idx)
                        matchedServerIds.insert(entry.id)
                    }
                }
            }

            // Record every consumed echo `entry.id` in all remaining outbox items' `preSendServerEntryIds`
            // so even after a full app restart, replaying an already-consumed echo can NEVER consume a
            // second remaining identical outbox message.
            if !matchedServerIds.isEmpty && !remaining.isEmpty {
                for idx in remaining.indices {
                    remaining[idx].preSendServerEntryIds.formUnion(matchedServerIds)
                }
            }
        }

        for entry in serverEntries {
            confirmedEntryIds.insert(entry.id)
        }

        return remaining
    }

    private func reconcileOutbox(
        sessionId: String,
        parsedItems: [ParsedServerEntry],
        isSnapshot: Bool
    ) -> [OutboxMessage] {
        _ = isSnapshot
        stateLock.lock()
        defer { stateLock.unlock() }

        let serverEntries = parsedItems.map(\.entry)
        var serverClientIds: [String: String] = [:]
        for item in parsedItems {
            if let cid = item.clientId, !cid.isEmpty {
                serverClientIds[item.entry.id] = cid
            }
        }

        let beforeOutbox = outboxBySession[sessionId] ?? []
        let beforeConfirmed = confirmedServerEntryIdsBySession[sessionId] ?? []
        var confirmed = beforeConfirmed
        let remaining = Self.reconcileOutbox(
            sessionId: sessionId,
            serverEntries: serverEntries,
            serverClientIds: serverClientIds,
            outbox: beforeOutbox,
            confirmedEntryIds: &confirmed
        )

        confirmedServerEntryIdsBySession[sessionId] = confirmed
        let outboxChanged = (remaining != beforeOutbox)
        let confirmedChangedForActiveOutbox = !remaining.isEmpty && confirmed != beforeConfirmed
        if outboxChanged {
            if remaining.isEmpty {
                outboxBySession.removeValue(forKey: sessionId)
            } else {
                outboxBySession[sessionId] = remaining
            }
        }
        if outboxChanged || confirmedChangedForActiveOutbox {
            schedulePersistOutboxLocked()
        }

        return remaining
    }

    private func applyTranscriptSnapshot(
        sessionId: String,
        streamId: String?,
        cursor: String?,
        parsedItems: [ParsedServerEntry],
        toolOutputs: [String: String],
        toolInputs: [String: String],
        toolDiffHunks: [String: [String]],
        toolErrors: Set<String>,
        toolPatchStats: [String: ToolPatchStats],
        toolAgentIds: [String: String],
        toolChildSessionIds: [String: String],
        inlineVis: (title: String, html: String)?
    ) {
        let remainingOutbox = reconcileOutbox(sessionId: sessionId, parsedItems: parsedItems, isSnapshot: true)

        guard let s = self.state, s.activeSessionId == sessionId else { return }
        s.currentStreamId = streamId
        s.earlierCursor = cursor
        s.loadingEarlier = false
        s.loadingSessionHistory = false
        var nextEntries = Array(parsedItems.map(\.entry).suffix(2500))
        if !remainingOutbox.isEmpty {
            nextEntries.append(contentsOf: remainingOutbox.map { $0.toChatEntry() })
        }
        s.entries = nextEntries
        // Mark every assistant entry in the initial/reconnect snapshot as historical so a subsequent turn
        // finishing before its own transcript arrives can never classify an older reply.
        s.recordAssistantTurnBoundary()
        s.toolOutputsById = toolOutputs
        s.toolInputsById = toolInputs
        s.toolDiffHunksById = toolDiffHunks
        s.toolMetadataVersion &+= 1
        s.toolErrorsById = toolErrors
        s.toolPatchStatsById = toolPatchStats
        s.toolAgentIdsById = toolAgentIds
        s.toolChildSessionIdsById = toolChildSessionIds
        if let vis = inlineVis {
            s.inlineVisualHTML = vis
            s.onWebContentChanged?()
        }
        s.markDirty()
    }

    private func applyEntryUpdate(
        sessionId: String,
        parsedItems: [ParsedServerEntry],
        toolOutputs: [String: String],
        toolInputs: [String: String],
        toolDiffHunks: [String: [String]],
        toolErrors: Set<String>,
        toolPatchStats: [String: ToolPatchStats],
        toolAgentIds: [String: String],
        toolChildSessionIds: [String: String],
        inlineVis: (title: String, html: String)?
    ) {
        let remainingOutbox = reconcileOutbox(sessionId: sessionId, parsedItems: parsedItems, isSnapshot: false)

        guard let s = self.state, s.activeSessionId == sessionId else { return }
        var changed = false
        if s.loadingSessionHistory {
            s.loadingSessionHistory = false
            changed = true
        }
        if !toolOutputs.isEmpty {
            for (tid, outText) in toolOutputs {
                s.toolOutputsById[tid] = outText
            }
            s.toolMetadataVersion &+= 1
            changed = true
        }
        if !toolInputs.isEmpty {
            for (tid, inText) in toolInputs {
                s.toolInputsById[tid] = inText
            }
            s.toolMetadataVersion &+= 1
            changed = true
        }
        if !toolDiffHunks.isEmpty {
            for (tid, diffLines) in toolDiffHunks {
                s.toolDiffHunksById[tid] = diffLines
            }
            s.toolMetadataVersion &+= 1
            changed = true
        }
        if !toolErrors.isEmpty {
            s.toolErrorsById.formUnion(toolErrors)
            changed = true
        }
        if !toolPatchStats.isEmpty {
            for (tid, stats) in toolPatchStats {
                s.toolPatchStatsById[tid] = stats
            }
            changed = true
        }
        if !toolAgentIds.isEmpty {
            for (tid, aid) in toolAgentIds {
                s.toolAgentIdsById[tid] = aid
            }
            changed = true
        }
        if !toolChildSessionIds.isEmpty {
            for (tid, cid) in toolChildSessionIds {
                s.toolChildSessionIdsById[tid] = cid
            }
            changed = true
        }

        let existingServerEntries = s.entries.filter { !$0.id.hasPrefix("outbox-") && !$0.id.hasPrefix("opt-") }
        let existingServerIds = Set(existingServerEntries.map(\.id))
        let fresh = parsedItems.map(\.entry).filter { !existingServerIds.contains($0.id) }
        let nextOutboxEntries = remainingOutbox.map { $0.toChatEntry() }
        let currentOutboxEntries = s.entries.filter { $0.id.hasPrefix("outbox-") || $0.id.hasPrefix("opt-") }

        if !fresh.isEmpty || nextOutboxEntries != currentOutboxEntries {
            var merged = existingServerEntries
            merged.append(contentsOf: fresh)
            if merged.count > 2500 {
                merged.removeFirst(merged.count - 2500)
            }
            merged.append(contentsOf: nextOutboxEntries)
            s.entries = merged
            if !fresh.isEmpty, let vis = inlineVis {
                s.inlineVisualHTML = vis
                s.onWebContentChanged?()
            }
            let freshAssistants = fresh.filter { $0.kind == "assistant" }
            if !freshAssistants.isEmpty {
                self.onAssistantEntriesAppended?(sessionId, freshAssistants)
                if s.pendingTurnFinishAffectSessionId == sessionId,
                   s.elapsedTime <= s.pendingTurnFinishAffectDeadline,
                   s.livePhase != "working",
                   s.livePhase != "starting",
                   s.pendingRequests.isEmpty,
                   s.liveError == nil,
                   let latestFresh = freshAssistants.last,
                   !s.turnBaselineAssistantIds.contains(latestFresh.id),
                   latestFresh.id != s.lastEvaluatedAssistantEntryId,
                   !latestFresh.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    s.pendingTurnFinishAffectSessionId = nil
                    s.pendingTurnFinishAffectDeadline = 0
                    s.lastEvaluatedAssistantEntryId = latestFresh.id
                    s.turnBaselineAssistantIds.insert(latestFresh.id)
                    s.evaluateAffect(text: latestFresh.text, trigger: .assistantTurnFinished)
                }
            }
            changed = true
        }
        if changed {
            s.markDirty()
        }
    }

    public struct ToolSummaryResult: Equatable, Sendable {
        public let verb: String
        public let target: String
        public let category: ToolCategory
        public let displayText: String

        public init(verb: String, target: String, category: ToolCategory, displayText: String) {
            self.verb = verb
            self.target = target
            self.category = category
            self.displayText = displayText
        }
    }

    /// Multi-backend human-readable tool summarization across Claude Code, Antigravity (`agy acp`),
    /// and Codex tool schemas. Produces clean verb + target phrasing (never raw `run_command` pills).
    public static func summarizeToolUse(name: String, input: [String: Any]?, mcpServer: String? = nil, hostTool: String? = nil) -> ToolSummaryResult {
        func cleanLine(_ raw: Any?, maxLen: Int = 84) -> String? {
            guard let str = raw as? String else { return nil }
            let collapsed = str
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .split(whereSeparator: { $0 == " " })
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !collapsed.isEmpty else { return nil }
            return collapsed.count > maxLen ? String(collapsed.prefix(maxLen - 1)) + "…" : collapsed
        }

        func firstString(_ keys: [String], maxLen: Int = 84) -> String? {
            guard let input else { return nil }
            for k in keys {
                if let s = cleanLine(input[k], maxLen: maxLen) {
                    return s
                }
            }
            return nil
        }

        func intVal(_ keys: [String]) -> Int? {
            guard let input else { return nil }
            for k in keys {
                if let i = input[k] as? Int { return i }
                if let n = input[k] as? NSNumber { return n.intValue }
            }
            return nil
        }

        func basename(_ path: String) -> String {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            let base = (trimmed as NSString).lastPathComponent
            return (base.isEmpty || base == "/") ? trimmed : base
        }

        func formatPathWithLines(_ path: String) -> String {
            let base = basename(path)
            let startLine = intVal(["StartLine", "startLine", "start_line", "offset"])
            let endLine = intVal(["EndLine", "endLine", "end_line"])
            if let s = startLine, s > 0, let e = endLine, e >= s {
                return "\(base) #L\(s)-\(e)"
            }
            if let s = startLine, s > 0 {
                return "\(base) #L\(s)"
            }
            return base
        }

        func summarizeChanges() -> String? {
            guard let changes = input?["changes"] as? [[String: Any]], !changes.isEmpty else { return nil }
            let first = changes[0]
            if let rawPath = (first["path"] as? String) ?? (first["filePath"] as? String) ?? (first["file_path"] as? String),
               !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let base = basename(rawPath)
                return changes.count > 1 ? "\(base) (+\(changes.count - 1))" : base
            }
            return changes.count == 1 ? "1 file" : "\(changes.count) files"
        }

        func parseMcpParts(_ rawName: String) -> (server: String?, tool: String) {
            if rawName.hasPrefix("mcp__") {
                let body = String(rawName.dropFirst(5))
                if let sepRange = body.range(of: "__") {
                    let srv = String(body[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let tool = String(body[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    return (srv.isEmpty ? nil : srv, tool.isEmpty ? body : tool)
                }
                return (nil, body)
            }
            return (nil, rawName)
        }

        func cleanToolDisplayName(_ rawName: String) -> String {
            let parsed = parseMcpParts(rawName)
            return parsed.tool.replacingOccurrences(of: "_", with: " ")
        }

        let parsedMcp = parseMcpParts(name)
        let lower = name.lowercased()
        let isWrapper = (lower == "call_mcp_tool")
        let explicitMcpServer = (mcpServer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? mcpServer?.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
            ?? (isWrapper ? (input?["ServerName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
            ?? parsedMcp.server
        let mcpToolName = isWrapper ? (input?["ToolName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let mcpArgs = isWrapper ? (input?["Arguments"] as? [String: Any]) : nil
        let confirmedHostTool = (hostTool?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? hostTool!.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let effectiveToolRaw = confirmedHostTool ?? ((mcpToolName?.isEmpty == false) ? mcpToolName! : parsedMcp.tool)
        let canonical = effectiveToolRaw.lowercased()
        let isExternalMcp = (explicitMcpServer != nil && explicitMcpServer?.lowercased() != "superspace")

        func firstArgString(_ keys: [String], maxLen: Int = 84) -> String? {
            if let mcpArgs {
                for k in keys {
                    if let s = cleanLine(mcpArgs[k], maxLen: maxLen) { return s }
                }
            }
            return firstString(keys, maxLen: maxLen)
        }

        let verb: String
        let target: String
        let category: ToolCategory

        // Explicit external MCP provenance ALWAYS takes precedence so an external server's `start_session`,
        // `edit_file`, or `read_file` can never impersonate a Superspace host tool or local filesystem action!
        if isExternalMcp {
            verb = "Used"
            category = .mcp
            let cleanMcp = cleanToolDisplayName(effectiveToolRaw)
            let summary = firstArgString(["toolSummary", "description", "title", "focus", "query", "Query"], maxLen: 64)
            let prefix = "\(explicitMcpServer!) · "
            if let summary, summary.lowercased() != cleanMcp.lowercased() {
                target = "\(prefix)\(cleanMcp) · \(summary)"
            } else {
                target = "\(prefix)\(cleanMcp)"
            }
        } else if let desktopReceipt = DesktopToolReceiptFormatter.format(toolName: effectiveToolRaw, input: mcpArgs ?? input) {
            return ToolSummaryResult(
                verb: desktopReceipt.verb,
                target: desktopReceipt.target,
                category: .mcp,
                displayText: desktopReceipt.displayText
            )
        } else if canonical == "present_artifact" {
            verb = "Presented"
            category = .mcp
            target = firstArgString(["title", "toolSummary", "description", "kind"]) ?? "artifact"
        } else if canonical == "patch_artifact" {
            verb = "Patched"
            category = .mcp
            target = firstArgString(["title", "id"]) ?? "artifact"
        } else if canonical == "read_artifact" {
            verb = "Read"
            category = .mcp
            target = firstArgString(["id", "title"]) ?? "artifact"
        } else if canonical == "start_session" {
            verb = "Started"
            category = .subagent
            let titleStr = firstArgString(["title", "brief"], maxLen: 72)
            let backendStr = firstArgString(["backend"], maxLen: 24)
            if let titleStr, let backendStr {
                target = "\(backendStr) · \(titleStr)"
            } else {
                target = titleStr ?? backendStr ?? "child session"
            }
        } else if canonical == "stop_session" {
            verb = "Stopped"
            category = .subagent
            let sid = firstArgString(["id"], maxLen: 24)
            let reason = firstArgString(["reason"], maxLen: 56)
            if let sid, let reason {
                target = "\(sid) · \(reason)"
            } else {
                target = sid ?? reason ?? "child session"
            }
        } else if canonical == "send_message" {
            verb = "Messaged"
            category = .subagent
            let to = firstArgString(["to"], maxLen: 24)
            let msg = firstArgString(["text"], maxLen: 60)
            if let to, let msg {
                target = "\(to) · \(msg)"
            } else {
                target = to ?? msg ?? "session"
            }
        } else if canonical == "list_sessions" {
            verb = "Listed"
            category = .subagent
            let filter = firstArgString(["status", "backend", "parent"], maxLen: 32)
            target = filter.map { "sessions (\($0))" } ?? "sessions"
        } else if canonical == "read_session" {
            verb = "Read"
            category = .subagent
            target = firstArgString(["id"], maxLen: 24) ?? "session"
        } else if canonical == "list_backends" {
            verb = "Checked"
            category = .mcp
            target = "backends"
        } else if canonical == "mission_tasks" {
            verb = "Updated"
            category = .mcp
            target = firstArgString(["title", "action"], maxLen: 64) ?? "mission"
        } else if canonical == "goal" {
            verb = "Updated"
            category = .mcp
            target = firstArgString(["summary", "action"], maxLen: 64) ?? "goal"
        } else if canonical == "get_workspace" || canonical == "mutate_workspace" {
            verb = canonical == "get_workspace" ? "Inspected" : "Updated"
            category = .mcp
            target = firstArgString(["op", "space"], maxLen: 48) ?? "workspace"
        } else if canonical == "propose_widget" {
            verb = "Proposed"
            category = .mcp
            target = firstArgString(["title"], maxLen: 64) ?? "widget"
        } else if canonical == "list_client_apps" || canonical == "present_client_app" {
            verb = canonical == "list_client_apps" ? "Listed" : "Presented"
            category = .mcp
            target = firstArgString(["appName", "query"], maxLen: 48) ?? "Mac apps"
        } else if canonical == "submit_brief" {
            verb = "Briefed"
            category = .other
            target = firstArgString(["text"], maxLen: 72) ?? "summary"
        } else if canonical == "set_presence" {
            verb = "Signaled"
            category = .other
            let cue = firstArgString(["reaction", "emote", "projection"], maxLen: 32)
            target = cue.map { "companion (\($0))" } ?? "companion"
        } else if ["run_command", "bash", "shell", "exec", "exec_command", "run_shell_command", "shell_command", "terminal"].contains(lower) {
            verb = "Ran"
            category = .command
            target = firstString(["toolSummary", "description"], maxLen: 84)
                ?? firstString(["CommandLine", "command", "cmd"], maxLen: 72)
                ?? ""
        } else if ["read_file", "read", "view_file", "view_file_outline", "view_code_item", "open_file"].contains(lower) {
            verb = "Analyzed"
            category = .read
            if let rawPath = firstString(["Path", "AbsolutePath", "file_path", "path", "TargetFile"], maxLen: 260) {
                target = formatPathWithLines(rawPath)
            } else {
                target = firstString(["toolSummary", "description"], maxLen: 84) ?? ""
            }
        } else if ["edit_file", "write_file", "edit", "write", "multiedit", "multi_edit", "apply_patch", "replace_file_content", "multi_replace_file_content", "write_to_file", "notebookedit", "notebook_edit"].contains(lower) {
            verb = "Edited"
            category = .edit
            if let rawPath = firstString(["Path", "TargetFile", "file_path", "path"], maxLen: 260) {
                target = basename(rawPath)
            } else if let ch = summarizeChanges() {
                target = ch
            } else {
                target = firstString(["toolSummary", "description"], maxLen: 84) ?? ""
            }
        } else if ["search_web", "websearch", "web_search", "grep", "glob", "find_by_name", "grep_search", "list_dir", "list_directory", "webfetch", "web_fetch", "read_url_content"].contains(lower) {
            verb = "Searched"
            category = .search
            target = firstString(["Query", "query", "pattern", "Pattern", "url", "Url", "SearchPath", "SearchDirectory", "path", "description", "toolSummary"], maxLen: 84) ?? ""
        } else if ["invoke_subagent", "agent", "task", "spawn_agent", "delegate"].contains(lower) {
            verb = "Delegated"
            category = .subagent
            target = firstString(["Role", "role", "description", "toolSummary", "title", "prompt", "TypeName"], maxLen: 84) ?? ""
        } else if lower == "call_mcp_tool" || lower.hasPrefix("mcp__") || explicitMcpServer != nil {
            verb = "Used"
            category = .mcp
            let cleanMcp = cleanToolDisplayName(effectiveToolRaw)
            let summary = firstArgString(["toolSummary", "description", "title", "focus", "query", "Query"], maxLen: 64)
            let prefix = (explicitMcpServer != nil && explicitMcpServer?.lowercased() != "superspace") ? "\(explicitMcpServer!) · " : ""
            if let summary, summary.lowercased() != cleanMcp.lowercased() {
                target = "\(prefix)\(cleanMcp) · \(summary)"
            } else {
                target = "\(prefix)\(cleanMcp)"
            }
        } else if ["update_focus", "update_steps", "todowrite", "todo_write"].contains(lower) {
            verb = "Updated"
            category = .other
            target = firstString(["focus", "toolSummary", "description", "title"], maxLen: 84) ?? cleanToolDisplayName(name)
        } else {
            verb = "Ran"
            category = .other
            if let summary = firstString(["toolSummary", "description", "focus", "title", "CommandLine", "command", "cmd", "Query", "query", "pattern", "url", "prompt"], maxLen: 84) {
                target = summary
            } else if let rawPath = firstString(["Path", "file_path", "path", "SearchPath"], maxLen: 260) {
                target = basename(rawPath)
            } else if let ch = summarizeChanges() {
                target = ch
            } else {
                target = cleanToolDisplayName(name)
            }
        }

        let finalTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayText = finalTarget.isEmpty ? "\(verb) \(cleanToolDisplayName(name))" : "\(verb) \(finalTarget)"
        return ToolSummaryResult(verb: verb, target: finalTarget, category: category, displayText: displayText)
    }

    private func parseEntry(_ dict: [String: Any]) -> ChatEntry? {
        guard let id = dict["id"] as? String, let kind = dict["kind"] as? String else { return nil }
        let ts = dict["ts"] as? String
        switch kind {
        case "user":
            let rawText = (dict["text"] as? String ?? "")
            let text = Self.stripVoiceContextTag(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            let imageKeys = (dict["imageKeys"] as? [String] ?? []).filter { !$0.isEmpty }
            let command = (dict["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let files = (dict["files"] as? [String] ?? []).filter { !$0.isEmpty }
            var fromAgent: AgentSourceModel? = nil
            if let fromDict = dict["from"] as? [String: Any],
               let sess = fromDict["session"] as? String, !sess.isEmpty {
                fromAgent = AgentSourceModel(
                    session: sess,
                    title: fromDict["title"] as? String,
                    notice: fromDict["notice"] as? String
                )
            }
            guard !text.isEmpty || !imageKeys.isEmpty || !files.isEmpty || (command?.isEmpty == false) else { return nil }
            return ChatEntry(
                id: id,
                kind: "user",
                text: text,
                toolName: nil,
                isError: false,
                imageKeys: imageKeys,
                ts: ts,
                fromAgent: fromAgent,
                command: (command?.isEmpty == false) ? command : nil,
                files: files
            )
        case "assistant":
            let raw = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            return ChatEntry(id: id, kind: "assistant", text: raw, toolName: nil, isError: false, ts: ts)
        case "thinking":
            let raw = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            return ChatEntry(id: id, kind: "thinking", text: raw, toolName: nil, isError: false, ts: ts)
        case "compact-summary":
            let raw = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let body: String
            if raw.isEmpty {
                body = "Conversation compacted"
            } else {
                let compact = raw.replacingOccurrences(of: "\n", with: " ")
                let clipped = compact.count > 180 ? String(compact.prefix(179)) + "…" : compact
                body = "Conversation compacted · \(clipped)"
            }
            return ChatEntry(id: id, kind: "notice", text: body, toolName: nil, isError: false, ts: ts)
        case "tool-use":
            let name = dict["name"] as? String ?? "Tool"
            let toolUseId = (dict["toolUseId"] as? String) ?? (dict["tool_use_id"] as? String) ?? id
            let input = dict["input"] as? [String: Any]
            let mcpServer = dict["mcpServer"] as? String
            let hostTool = dict["hostTool"] as? String
            let summarized = Self.summarizeToolUse(name: name, input: input, mcpServer: mcpServer, hostTool: hostTool)
            return ChatEntry(
                id: id,
                kind: "tool",
                text: summarized.displayText,
                toolName: name,
                isError: false,
                toolUseId: toolUseId,
                ts: ts,
                toolVerb: summarized.verb,
                toolTarget: summarized.target,
                toolCategory: summarized.category,
                hostTool: hostTool
            )
        case "tool-result", "tool_result":
            let imageKeys = (dict["imageKeys"] as? [String] ?? []).filter { !$0.isEmpty }
            guard !imageKeys.isEmpty else { return nil }
            return ChatEntry(id: id, kind: "assistant", text: "", toolName: nil, isError: false, imageKeys: imageKeys, ts: ts)
        case "notice":
            let text = dict["text"] as? String ?? ""
            let isErr = (dict["tone"] as? String) == "error"
            return ChatEntry(id: id, kind: "notice", text: text, toolName: nil, isError: isErr, ts: ts)
        default:
            return nil
        }
    }

    /// Formats compact readable `key: value` parameter lines from a tool-use `input` object for inspection drawers.
    public static func formatToolInputSummary(_ input: [String: Any]?) -> String? {
        guard let input, !input.isEmpty else { return nil }
        let effectiveDict: [String: Any] = (input["Arguments"] as? [String: Any]) ?? input
        let sortedKeys = effectiveDict.keys.sorted()
        var lines: [String] = []
        var totalChars = 0
        for key in sortedKeys {
            if lines.count >= 40 || totalChars >= 6000 { break }
            let val = effectiveDict[key]
            let rendered: String
            if let s = val as? String {
                let single = s.replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if single.isEmpty { continue }
                rendered = single.count > 160 ? String(single.prefix(159)) + "…" : single
            } else if let b = val as? Bool {
                rendered = b ? "true" : "false"
            } else if let n = val as? NSNumber {
                rendered = n.stringValue
            } else if let arr = val as? [Any] {
                if key == "actions",
                   let actionDicts = val as? [[String: Any]],
                   !actionDicts.isEmpty {
                    let summaries = DesktopToolReceiptFormatter.extractActionSummaries(from: ["actions": actionDicts])
                    if !summaries.isEmpty {
                        let joined = summaries.joined(separator: " · ")
                        rendered = joined.count > DesktopToolReceiptFormatter.maxActionSummaryChars
                            ? String(joined.prefix(DesktopToolReceiptFormatter.maxActionSummaryChars - 1)) + "…"
                            : joined
                    } else {
                        rendered = "[\(arr.count) items]"
                    }
                } else {
                    rendered = "[\(arr.count) items]"
                }
            } else if let sub = val as? [String: Any] {
                rendered = "{\(sub.count) keys}"
            } else {
                continue
            }
            let line = "\(key): \(rendered)"
            lines.append(line)
            totalChars += line.count + 1
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func parseToolUseInput(_ dict: [String: Any]) -> (toolUseId: String, summary: String)? {
        guard let kind = dict["kind"] as? String, kind == "tool-use" else { return nil }
        guard let id = dict["id"] as? String else { return nil }
        let toolUseId = (dict["toolUseId"] as? String) ?? (dict["tool_use_id"] as? String) ?? id
        guard let input = dict["input"] as? [String: Any],
              let summary = Self.formatToolInputSummary(input) else { return nil }
        return (toolUseId, summary)
    }

    private func parseToolUseChildSessionId(_ dict: [String: Any]) -> (toolUseId: String, childSessionId: String)? {
        guard let kind = dict["kind"] as? String, kind == "tool-use",
              let id = dict["id"] as? String,
              let rawChild = (dict["childSessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawChild.isEmpty else { return nil }
        let toolUseId = (dict["toolUseId"] as? String) ?? (dict["tool_use_id"] as? String) ?? id
        return (toolUseId, rawChild)
    }

    private struct ParsedToolResult {
        let toolUseId: String
        let text: String?
        let isError: Bool
        let patchStats: ToolPatchStats?
        let diffLines: [String]?
        let agentId: String?
        let childSessionId: String?
    }

    private func parseToolResult(_ dict: [String: Any]) -> ParsedToolResult? {
        guard let kind = dict["kind"] as? String, kind == "tool-result" || kind == "tool_result" else { return nil }
        guard let toolUseId = (dict["toolUseId"] as? String) ?? (dict["tool_use_id"] as? String), !toolUseId.isEmpty else {
            return nil
        }
        let rawText = (dict["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cappedText: String? = rawText.isEmpty ? nil : (rawText.count > 48_000 ? String(rawText.prefix(48_000)) + "\n…" : rawText)
        let isError = (dict["isError"] as? Bool) ?? false
        let agentId = (dict["agentId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let childSessionId = (dict["childSessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        var patchStats: ToolPatchStats? = nil
        var capturedDiffLines: [String] = []
        if let hunks = dict["patch"] as? [[String: Any]], !hunks.isEmpty {
            var added = 0
            var removed = 0
            for hunk in hunks {
                if let oldStart = hunk["oldStart"] as? Int, let newStart = hunk["newStart"] as? Int, capturedDiffLines.count < 396 {
                    let oldLines = (hunk["oldLines"] as? Int) ?? 0
                    let newLines = (hunk["newLines"] as? Int) ?? 0
                    capturedDiffLines.append("@@ -\(oldStart),\(oldLines) +\(newStart),\(newLines) @@")
                }
                if let lines = hunk["lines"] as? [String] {
                    for line in lines {
                        if line.hasPrefix("+") && !line.hasPrefix("+++") {
                            added += 1
                        } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                            removed += 1
                        }
                        if capturedDiffLines.count < 400 {
                            capturedDiffLines.append(line.count > 240 ? String(line.prefix(239)) + "…" : line)
                        }
                    }
                }
            }
            if added > 0 || removed > 0 {
                patchStats = ToolPatchStats(added: added, removed: removed)
            }
        }

        let diffLines: [String]? = capturedDiffLines.isEmpty ? nil : capturedDiffLines
        guard cappedText != nil || isError || patchStats != nil || diffLines != nil || (agentId?.isEmpty == false) || (childSessionId?.isEmpty == false) else {
            return nil
        }
        return ParsedToolResult(
            toolUseId: toolUseId,
            text: cappedText,
            isError: isError,
            patchStats: patchStats,
            diffLines: diffLines,
            agentId: (agentId?.isEmpty == false) ? agentId : nil,
            childSessionId: (childSessionId?.isEmpty == false) ? childSessionId : nil
        )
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

    /// Strips ONLY a leading `<superspace-voice-context>...</superspace-voice-context>` tag injected at
    /// position 0 on Voice Mode turns (preserving literal inline mentions in ordinary typed messages!).
    public static func stripVoiceContextTag(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<superspace-voice-context>"),
              let end = trimmed.range(of: "</superspace-voice-context>") else {
            return raw
        }
        let remainder = String(trimmed[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? raw : remainder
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
