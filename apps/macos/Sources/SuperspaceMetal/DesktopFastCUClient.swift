import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
import SuperspaceCore
import UniformTypeIdentifiers

/// Typed transport error distinguishing host drift (404), auth failure (401), offline sidecar (503),
/// and network/timeout errors so Pilot UI NEVER disguises broken plumbing as `"No control"`.
enum FastCUTransportError: Error, Sendable, Equatable {
    case unconfigured
    case hostRouteNotFound
    case unauthorized
    case serviceOffline(String)
    case upstreamError(Int)
    case timeout
    case networkError(String)

    var userSummary: String {
        switch self {
        case .unconfigured:
            return "Host not paired for Pilot"
        case .hostRouteNotFound:
            return "Host needs update for Pilot (404)"
        case .unauthorized:
            return "Host pairing rejected (401)"
        case .serviceOffline:
            return "FastCU service offline on host"
        case .upstreamError(let code):
            return "FastCU host error (\(code))"
        case .timeout:
            return "FastCU timed out"
        case .networkError:
            return "Mac Studio unreachable"
        }
    }

    var logTag: String {
        switch self {
        case .unconfigured: return "unconfigured"
        case .hostRouteNotFound: return "http_404_host_missing_fastcu"
        case .unauthorized: return "http_401_unauthorized"
        case .serviceOffline(let d): return "http_503_\(d)"
        case .upstreamError(let c): return "http_\(c)"
        case .timeout: return "timeout"
        case .networkError(let d): return "network_\(d)"
        }
    }
}

/// Result of routing a voice utterance through Superspace's 3-Stage FastCU pipeline.
enum DesktopFastCUOutcome: Sendable {
    /// Action executed immediately (mid-speech or end-of-speech).
    case executed(summary: String, elapsedMs: Double, stage: String)
    /// Already executed cleanly during mid-speech streaming — zero extra work needed.
    case alreadyExecutedMidSpeech(summary: String)
    /// High-consequence / destructive / outbound (`tier == .final`) — MUST pause for explicit confirmation!
    case requiresApproval(reason: String)
    /// Filler, room chatter, cancel, or trailing pleasantry — silently ignore.
    case abstainedNone
    /// Host / sidecar transport error — surface actionable status in pill (NEVER say "No control"!).
    case transportError(FastCUTransportError)
    /// Matched a real control, but macOS execution was blocked or failed (e.g. emergency stop, secure input, target unsafe).
    case executionFailed(reason: String)
    /// Complex question, coding, or genuinely no matching on-screen control.
    case handoffToFrontier(remainder: String, reason: String)
}

private final class FastCUNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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

/// Cached live desktop context (AX elements + fair-budget `AXMenuBar` + safe installed apps + tabs/system/routes).
struct DesktopFastCUScreenSnapshot: Sendable {
    let screenId: String
    let grantId: String
    let frameId: String?
    let pid: Int32
    let windowId: UInt32?
    let appName: String
    let bundleId: String?
    let windowFramePt: CGRect?
    let needsActivation: Bool
    let elementsByRef: [Int: DesktopElementInfo]
    let candidates: [DesktopFastCandidate]
    let candidatesById: [String: DesktopFastCandidate]
    let installedApps: [DesktopInstalledAppInfo]
    let capturedUptime: TimeInterval
    var registeredOnServer: Bool
}

/// 3-Stage Streaming FastCU client for Superspace macOS (works over localhost OR paired Tailscale host).
///
/// Architectural guarantees:
/// - Single-flight per-utterance serialization (`activeStreamingTask` awaited before commit — zero 120 ms spin-wait race!).
/// - Typed `FastCUTransportError` + `/health` preflight (never disguises 404/401/503 as `"No control"`).
/// - All execution routed through `executor.runSerializedLocalMotor(...)` so `serialLock`, Double-Esc emergency stop,
///   physical cursor/keyboard yield monitoring, `IsSecureEventInputEnabled()`, `DesktopTargetDenylist`,
///   `DesktopSelfImmunity`, and topmost-window point verification are unconditionally enforced.
final class DesktopFastCUClient: @unchecked Sendable {
    private let session: URLSession
    private let redirectDelegate: FastCUNoRedirectDelegate

    private let lock = NSLock()
    private var cachedScreen: DesktopFastCUScreenSnapshot?
    private var serviceUnavailableUntilUptime: TimeInterval = 0

    private struct UtteranceStreamState {
        var prefixWords: [String] = []
        var consumedWordCount: Int = 0
        var midSpeechSummaries: [String] = []
        var activeTask: Task<Void, Never>? = nil
        var pendingText: String? = nil
    }

    // Per-utterance streaming state keyed by `utteranceId` so Utterance N+1 starting early while
    // Utterance N is queued in FIFO commit order can NEVER clobber N's consumed cursor or task!
    private var utteranceStreams: [UInt64: UtteranceStreamState] = [:]
    private var latestStreamUtteranceId: UInt64 = 0
    private var lastCommittedExec: (normalized: String, uptime: TimeInterval)?

    /// Fired on MainActor whenever a command executes mid-speech.
    var onMidSpeechExecuted: (@MainActor @Sendable (String, Double) -> Void)?
    /// Fired on MainActor whenever Pilot clicks a target element/coordinate (drives subtle target ring pulse + audio tick).
    var onTargetClicked: (@MainActor @Sendable (CGRect, String) -> Void)?

    private let visionPointer = DesktopVisionPointer()

    enum FastCUBackend: Sendable {
        case localLoopback(baseURL: URL, token: String)
        case pairedHostRelay(baseURL: URL, pairingKey: String)
    }

    private static let pilotLogLock = NSLock()
    /// Debug-only Pilot trace log (`SUPERSPACE_PILOT_DEBUG=1`). Never logs verbatim spoken transcripts in production.
    static func logPilot(_ message: String, containsTranscript: Bool = true) {
        if containsTranscript && ProcessInfo.processInfo.environment["SUPERSPACE_PILOT_DEBUG"] != "1" {
            return
        }
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        pilotLogLock.withLock {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/Superspace", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("pilot.log")
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            if let fh = try? FileHandle(forWritingTo: url) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                if let data = line.data(using: .utf8) {
                    try? fh.write(contentsOf: data)
                }
            }
        }
    }

    init() {
        let del = FastCUNoRedirectDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        // Strictly > server's 4.0s upstream timeout (> Valen's 3.2s timeout) so no timeout inversion!
        cfg.timeoutIntervalForRequest = 5.0
        cfg.timeoutIntervalForResource = 5.5
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieAcceptPolicy = .never
        self.redirectDelegate = del
        self.session = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    static func configuredLoopbackEndpoint() -> (baseURL: URL, token: String)? {
        let env = ProcessInfo.processInfo.environment
        guard let rawURL = env["SUPERSPACE_FASTCU_URL"],
              let validURL = DesktopLoopbackURLValidator.validate(rawURL),
              let rawToken = env["SUPERSPACE_FASTCU_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawToken.isEmpty else {
            return nil
        }
        return (validURL, rawToken)
    }

    func resolvedBackend(hostBaseURL: URL?, hostPairingKey: String?, ignoreCooldown: Bool = false) -> Result<FastCUBackend, FastCUTransportError> {
        if let local = Self.configuredLoopbackEndpoint() {
            return .success(.localLoopback(baseURL: local.baseURL, token: local.token))
        }
        guard let base = hostBaseURL,
              DesktopRemoteOriginValidator.isAllowed(base),
              let key = hostPairingKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return .failure(.unconfigured)
        }
        if !ignoreCooldown {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let coolingDown = lock.withLock { nowUptime < serviceUnavailableUntilUptime }
            if coolingDown {
                return .failure(.serviceOffline("cooldown"))
            }
        }
        return .success(.pairedHostRelay(baseURL: base, pairingKey: key))
    }

    func isAvailable(hostBaseURL: URL?, hostPairingKey: String?) -> Bool {
        if case .success = resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) {
            return true
        }
        return false
    }

    func clearCooldownAndCache() {
        lock.withLock {
            serviceUnavailableUntilUptime = 0
            cachedScreen = nil
        }
    }

    func invalidateScreenCache() {
        lock.withLock { cachedScreen = nil }
    }

    func resetUtteranceCursor() {
        let tasksToCancel: [Task<Void, Never>] = lock.withLock {
            let tasks = utteranceStreams.values.compactMap(\.activeTask)
            utteranceStreams.removeAll(keepingCapacity: false)
            latestStreamUtteranceId = 0
            return tasks
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    // MARK: - Startup Health Preflight

    func preflightHealth(hostBaseURL: URL?, hostPairingKey: String?) async -> Result<Void, FastCUTransportError> {
        clearCooldownAndCache()
        let backend: FastCUBackend
        switch resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey, ignoreCooldown: true) {
        case .success(let b): backend = b
        case .failure(let err):
            Self.logPilot("preflight_fail err=\(err.logTag)")
            return .failure(err)
        }

        let req: URLRequest
        switch backend {
        case .localLoopback(let base, _):
            guard DesktopLoopbackURLValidator.isValid(base) else { return .failure(.unconfigured) }
            var r = URLRequest(url: base.appendingPathComponent("health"))
            r.httpMethod = "GET"
            r.timeoutInterval = 2.5
            req = r
        case .pairedHostRelay(let base, let key):
            guard DesktopRemoteOriginValidator.isAllowed(base) else { return .failure(.unconfigured) }
            var r = URLRequest(url: base.appendingPathComponent("api/desktop/fast-cu/health"))
            r.httpMethod = "GET"
            r.setValue(key, forHTTPHeaderField: "x-superspace-key")
            r.timeoutInterval = 3.0
            req = r
        }

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.networkError("non_http"))
            }
            switch http.statusCode {
            case 200..<300:
                Self.logPilot("preflight_ok")
                return .success(())
            case 401, 403:
                Self.logPilot("preflight_fail err=http_\(http.statusCode)")
                return .failure(.unauthorized)
            case 404:
                Self.logPilot("preflight_fail err=http_404_host_missing_fastcu")
                return .failure(.hostRouteNotFound)
            case 503:
                let detail = Self.extractErrorTag(from: data) ?? "503"
                Self.logPilot("preflight_fail err=http_503_\(detail)")
                return .failure(.serviceOffline(detail))
            default:
                Self.logPilot("preflight_fail err=http_\(http.statusCode)")
                return .failure(.upstreamError(http.statusCode))
            }
        } catch let urlErr as URLError {
            let err: FastCUTransportError = (urlErr.code == .timedOut) ? .timeout : .networkError("\(urlErr.code.rawValue)")
            Self.logPilot("preflight_fail err=\(err.logTag)")
            return .failure(err)
        } catch {
            Self.logPilot("preflight_fail err=unknown_\(error.localizedDescription)")
            return .failure(.networkError(error.localizedDescription))
        }
    }

    // MARK: - Stage 1: Streaming Mid-Speech Entry (Utterance-Scoped Single-Flight)

    func handleStreamingTranscript(
        utteranceId: UInt64 = 0,
        _ rawText: String,
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        deviceId: String,
        selfImmunity: DesktopSelfImmunitySnapshot,
        hostBaseURL: URL?,
        hostPairingKey: String?,
        isStillArmed: @escaping @Sendable () -> Bool
    ) {
        let words = tokenizeWords(rawText)
        guard !words.isEmpty else { return }
        guard !DesktopAXInspector.isSecureEventInputActive() else {
            invalidateScreenCache()
            return
        }

        let (effUttId, remainingWords): (UInt64, [String]) = lock.withLock {
            let key: UInt64 = utteranceId > 0 ? utteranceId : latestStreamUtteranceId
            if utteranceId > 0 {
                latestStreamUtteranceId = max(latestStreamUtteranceId, utteranceId)
            }
            var st = utteranceStreams[key] ?? UtteranceStreamState()
            if words.count < st.consumedWordCount {
                st.consumedWordCount = 0
                st.midSpeechSummaries = []
            } else if st.consumedWordCount > 0 && st.prefixWords.count >= st.consumedWordCount {
                let oldPrefix = st.prefixWords.prefix(st.consumedWordCount).map {
                    $0.lowercased().trimmingCharacters(in: .punctuationCharacters)
                }
                let newPrefix = words.prefix(st.consumedWordCount).map {
                    $0.lowercased().trimmingCharacters(in: .punctuationCharacters)
                }
                if oldPrefix != newPrefix {
                    st.consumedWordCount = 0
                    st.midSpeechSummaries = []
                }
            }
            st.prefixWords = words
            utteranceStreams[key] = st
            // Keep map bounded if an older utterance never got committed
            if utteranceStreams.count > 8 {
                let sortedKeys = utteranceStreams.keys.sorted()
                for staleKey in sortedKeys.prefix(utteranceStreams.count - 8) where staleKey != key {
                    utteranceStreams[staleKey]?.activeTask?.cancel()
                    utteranceStreams.removeValue(forKey: staleKey)
                }
            }
            return (key, Array(words.dropFirst(st.consumedWordCount)))
        }

        guard !remainingWords.isEmpty else { return }
        let remainingText = remainingWords.joined(separator: " ")

        if DesktopTranscriptGuard.shouldBypassDirectlyToFrontier(remainingText) {
            return
        }
        if DesktopAppFastPath.deniedTargetReason(in: remainingText) != nil {
            return
        }

        // Create and store `activeTask` ATOMICALLY inside a single lock so `processStreamingLoop`
        // cannot exit and nil `activeTask` before assignment (eliminates TOCTOU wedge!).
        lock.withLock {
            var st = utteranceStreams[effUttId] ?? UtteranceStreamState()
            if st.activeTask != nil {
                st.pendingText = rawText
                utteranceStreams[effUttId] = st
                return
            }
            st.pendingText = nil
            st.activeTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.processStreamingLoop(
                    utteranceId: effUttId,
                    initialText: rawText,
                    inspector: inspector,
                    executor: executor,
                    deviceId: deviceId,
                    selfImmunity: selfImmunity,
                    hostBaseURL: hostBaseURL,
                    hostPairingKey: hostPairingKey,
                    isStillArmed: isStillArmed
                )
            }
            utteranceStreams[effUttId] = st
        }
    }

    private func processStreamingLoop(
        utteranceId: UInt64,
        initialText: String,
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        deviceId: String,
        selfImmunity: DesktopSelfImmunitySnapshot,
        hostBaseURL: URL?,
        hostPairingKey: String?,
        isStillArmed: @escaping @Sendable () -> Bool
    ) async {
        var currentText: String? = initialText
        while let text = currentText {
            if Task.isCancelled {
                lock.withLock {
                    if var st = utteranceStreams[utteranceId] {
                        st.pendingText = nil
                        st.activeTask = nil
                        utteranceStreams[utteranceId] = st
                    }
                }
                return
            }
            let streamExists = lock.withLock { utteranceStreams[utteranceId] != nil }
            if streamExists, isStillArmed(), !DesktopAXInspector.isSecureEventInputActive() {
                await evaluateOneStreamingStep(
                    utteranceId: utteranceId,
                    rawText: text,
                    inspector: inspector,
                    executor: executor,
                    deviceId: deviceId,
                    selfImmunity: selfImmunity,
                    hostBaseURL: hostBaseURL,
                    hostPairingKey: hostPairingKey,
                    isStillArmed: isStillArmed
                )
            }
            currentText = lock.withLock {
                guard var st = utteranceStreams[utteranceId] else { return nil }
                if let next = st.pendingText {
                    st.pendingText = nil
                    utteranceStreams[utteranceId] = st
                    return next
                }
                st.pendingText = nil
                st.activeTask = nil
                utteranceStreams[utteranceId] = st
                return nil
            }
        }
    }

    private func evaluateOneStreamingStep(
        utteranceId: UInt64,
        rawText: String,
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        deviceId: String,
        selfImmunity: DesktopSelfImmunitySnapshot,
        hostBaseURL: URL?,
        hostPairingKey: String?,
        isStillArmed: @escaping @Sendable () -> Bool
    ) async {
        let t0 = CFAbsoluteTimeGetCurrent()
        let allWords = tokenizeWords(rawText)
        let (stillCurrent, consumed, remainingWords): (Bool, Int, [String]) = lock.withLock {
            guard let st = utteranceStreams[utteranceId] else { return (false, 0, []) }
            let c = min(st.consumedWordCount, allWords.count)
            return (true, c, Array(allWords.dropFirst(c)))
        }
        guard stillCurrent, !remainingWords.isEmpty else { return }
        let remainingText = remainingWords.joined(separator: " ")

        // Rule 0 (0 ms): Instant app switch on "[and] open <safe app>" BEFORE any network call!
        let installedApps = DesktopInstalledAppScanner.shared.snapshot()
        if let appHit = DesktopAppFastPath.matchInstalled(words: remainingText, apps: installedApps) {
            let launched = await executeSafeAppLaunch(appHit.app, executor: executor, isStillArmed: isStillArmed)
            if case .executed(let summary) = launched {
                let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                Self.logPilot("mid_rule0 words=\(remainingText) -> OK(\(summary)) \(Int(elapsed))ms")
                let accepted: Bool = lock.withLock {
                    guard var st = utteranceStreams[utteranceId] else { return false }
                    st.consumedWordCount = consumed + appHit.consumedWords
                    st.midSpeechSummaries.append(summary)
                    utteranceStreams[utteranceId] = st
                    cachedScreen = nil
                    return true
                }
                if accepted, let cb = onMidSpeechExecuted {
                    await cb(summary, elapsed)
                }
                try? await Task.sleep(nanoseconds: 140_000_000)
                return
            }
        }

        guard case .success(let backend) = resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) else {
            return
        }

        guard remainingWords.count >= 2 else {
            _ = await ensureFreshScreen(
                backend: backend,
                inspector: inspector,
                deviceId: deviceId,
                installedApps: installedApps
            )
            return
        }

        guard let screen = await ensureFreshScreen(
            backend: backend,
            inspector: inspector,
            deviceId: deviceId,
            installedApps: installedApps
        ) else {
            return
        }

        guard isStillArmed(),
              case .success(let resp) = await queryStepWithCacheRecovery(
                backend: backend,
                screen: screen,
                words: remainingText,
                endHere: false,
                profile: "balanced"
              ) else {
            return
        }

        let actionId = resp.action
        guard !DesktopFastSpecials.isSpecial(actionId),
              let cand = screen.candidatesById[actionId] else {
            return
        }

        guard !cand.takesFreeText else { return }
        guard cand.tier != .final else { return }
        if cand.kind == .app && !DesktopAppFastPath.utteranceMentionsApp(utterance: remainingText, appName: cand.title) {
            Self.logPilot("mid_app_mismatch words=\(remainingText) rejected=\(cand.id)")
            return
        }
        // Verify the transcript was NOT superseded while awaiting inference before executing mid-speech!
        let stillLatestTranscript: Bool = lock.withLock {
            guard let st = utteranceStreams[utteranceId] else { return false }
            return st.prefixWords == allWords && st.pendingText == nil
        }
        guard stillLatestTranscript, isStillArmed(), !DesktopAXInspector.isSecureEventInputActive() else { return }

        let execResult = await executeCandidate(
            cand,
            utterance: remainingText,
            screen: screen,
            inspector: inspector,
            executor: executor,
            selfImmunity: selfImmunity,
            isStillArmed: isStillArmed
        )
        switch execResult {
        case .executed(let summary):
            let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            Self.logPilot("mid_exec app=\(screen.appName) words=\(remainingText) action=\(actionId) p=\(String(format: "%.2f", resp.confidence)) -> OK(\(summary)) \(Int(elapsed))ms")
            let accepted: Bool = lock.withLock {
                guard var st = utteranceStreams[utteranceId] else { return false }
                st.consumedWordCount = allWords.count
                st.midSpeechSummaries.append(summary)
                utteranceStreams[utteranceId] = st
                cachedScreen = nil
                return true
            }
            if accepted, let cb = onMidSpeechExecuted {
                await cb(summary, elapsed)
            }
        case .requiresApproval(let reason):
            Self.logPilot("mid_approval app=\(screen.appName) words=\(remainingText) action=\(actionId) reason=\(reason)")
        case .failed(let reason):
            Self.logPilot("mid_exec_fail app=\(screen.appName) words=\(remainingText) action=\(actionId) reason=\(reason)")
        }
    }

    // MARK: - End-of-Speech Commit (Strict Single-Flight Await, Typed Errors)

    func handleCommittedUtterance(
        utteranceId: UInt64 = 0,
        _ rawText: String,
        inspector: DesktopAXInspector,
        observer: DesktopObserver? = nil,
        executor: DesktopActionExecutor,
        deviceId: String,
        selfImmunity: DesktopSelfImmunitySnapshot,
        hostBaseURL: URL?,
        hostPairingKey: String?,
        isContextStillCurrent: @escaping @Sendable () -> Bool = { true }
    ) async -> DesktopFastCUOutcome {
        let t0 = CFAbsoluteTimeGetCurrent()
        let allWords = tokenizeWords(rawText)

        // Cancel queued streaming partial and cleanly AWAIT ONLY this utterance's in-flight streaming
        // task — leaving any newer Utterance N+1 stream completely untouched!
        let (streamKey, inFlightTask): (UInt64, Task<Void, Never>?) = lock.withLock {
            let key: UInt64 = utteranceId > 0 ? utteranceId : latestStreamUtteranceId
            if var st = utteranceStreams[key] {
                st.pendingText = nil
                utteranceStreams[key] = st
                return (key, st.activeTask)
            }
            return (key, nil)
        }
        if let inFlightTask {
            _ = await inFlightTask.value
        }

        let (priorSummaries, remainingWords): ([String], [String]) = lock.withLock {
            let st = utteranceStreams.removeValue(forKey: streamKey)
            // Also prune any older abandoned entries (< streamKey) without touching > streamKey!
            if streamKey > 0 {
                for k in Array(utteranceStreams.keys) where k < streamKey {
                    utteranceStreams[k]?.activeTask?.cancel()
                    utteranceStreams.removeValue(forKey: k)
                }
            }
            let c = min(st?.consumedWordCount ?? 0, allWords.count)
            let rem = Array(allWords.dropFirst(c))
            return (st?.midSpeechSummaries ?? [], rem)
        }

        var remainingWordsWork = remainingWords
        var combinedSummaries = priorSummaries
        let initialRemaining = remainingWordsWork.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)

        if initialRemaining.isEmpty {
            if !combinedSummaries.isEmpty {
                return .alreadyExecutedMidSpeech(summary: combinedSummaries.joined(separator: " → "))
            }
            return .abstainedNone
        }

        // Defense-in-depth dedup for identical committed utterance arriving within 1.0s
        let normCommit = initialRemaining.lowercased().trimmingCharacters(in: .punctuationCharacters)
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let isRecentDup: Bool = lock.withLock {
            if let prev = lastCommittedExec, prev.normalized == normCommit, (nowUptime - prev.uptime) < 1.0 {
                return true
            }
            return false
        }
        if isRecentDup {
            Self.logPilot("commit_dedup words=\(initialRemaining)")
            return .abstainedNone
        }

        let trailingOnly: Set<String> = ["please", "thanks", "thank", "you", "now", "okay", "ok", "alright", "and", "then"]
        if !combinedSummaries.isEmpty && remainingWordsWork.allSatisfy({ trailingOnly.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }) {
            return .alreadyExecutedMidSpeech(summary: combinedSummaries.joined(separator: " → "))
        }

        guard isContextStillCurrent(), !Task.isCancelled else { return .abstainedNone }
        guard !DesktopAXInspector.isSecureEventInputActive() else {
            invalidateScreenCache()
            return .executionFailed(reason: "Secure input active (password field)")
        }
        if DesktopTranscriptGuard.shouldBypassDirectlyToFrontier(initialRemaining) {
            return .handoffToFrontier(remainder: initialRemaining, reason: "conversational_bypass")
        }
        if let deniedReason = DesktopAppFastPath.deniedTargetReason(in: initialRemaining) {
            Self.logPilot("commit_denylist_refused words=\(initialRemaining) reason=\(deniedReason)")
            return .executionFailed(reason: deniedReason)
        }

        // Rule 0 (0 ms) at commit — supports BOTH standalone ("Open Safari") AND compound ("Open Safari and close tab")!
        let installedApps = DesktopInstalledAppScanner.shared.snapshot()
        if let appHit = DesktopAppFastPath.matchInstalled(words: initialRemaining, apps: installedApps) {
            let launched = await executeSafeAppLaunch(appHit.app, executor: executor, isStillArmed: isContextStillCurrent)
            if case .executed(let summary) = launched {
                invalidateScreenCache()
                combinedSummaries.append(summary)
                remainingWordsWork = Array(remainingWordsWork.dropFirst(min(appHit.consumedWords, remainingWordsWork.count)))
                let tailText = remainingWordsWork.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if tailText.isEmpty || remainingWordsWork.allSatisfy({ trailingOnly.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }) {
                    let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    lock.withLock { lastCommittedExec = (normCommit, ProcessInfo.processInfo.systemUptime) }
                    Self.logPilot("commit_rule0 words=\(initialRemaining) -> OK(\(combinedSummaries.joined(separator: " → "))) \(Int(elapsed))ms")
                    return .executed(summary: combinedSummaries.joined(separator: " → "), elapsedMs: elapsed, stage: "rule0_app")
                }
                // Let newly foregrounded app settle before executing the trailing command ("and close tab")
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
        }

        let remainingText = remainingWordsWork.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainingText.isEmpty else {
            return .abstainedNone
        }

        // Rule 0.5 (0 ms at commit): Direct explicit dictation ("Type, why don't you love me?" / "Write, ...")
        // Bypasses Valen ambiguity on question marks/clauses while enforcing all executor keyboard safety checks!
        if let directText = DesktopRouteSlotExtractor.extractDirectDictation(utterance: remainingText) {
            if let front = await MainActor.run(body: { DesktopAXInspector.resolveFrontmostApplication() }),
               !DesktopTargetDenylist.isDenied(bundleId: front.bundleId, appName: front.appName),
               front.pid != ProcessInfo.processInfo.processIdentifier {
                executor.clearStalePhysicalYieldFlag()
                let typedResult: ExecResult
                do {
                    typedResult = try await executor.runSerializedLocalMotor(
                        requireAllowDesktopMode: false,
                        isStillCurrent: isContextStillCurrent
                    ) { ctx in
                        do {
                            try await executor.assertLocalMotorTargetSafe(expectedPid: front.pid, forKeyboard: true)
                        } catch {
                            return .failed("target_unsafe:\(error.localizedDescription)")
                        }
                        let typed = await executor.postTaggedTypingSequenceForLocalMotor(
                            directText,
                            expectedPid: front.pid,
                            magicTag: ctx.syntheticTag,
                            isStillPermitted: ctx.isStillPermitted
                        )
                        if case .completed = typed {
                            return .executed("Typed \"\(directText.prefix(32))\"")
                        }
                        return .failed("type_failed")
                    }
                } catch {
                    typedResult = .failed("blocked:\(error.localizedDescription)")
                }

                switch typedResult {
                case .executed(let summary):
                    let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    invalidateScreenCache()
                    combinedSummaries.append(summary)
                    lock.withLock { lastCommittedExec = (normCommit, ProcessInfo.processInfo.systemUptime) }
                    Self.logPilot("commit_rule0_type app=\(front.appName) words=\(remainingText) -> OK(\(summary)) \(Int(elapsed))ms")
                    return .executed(summary: combinedSummaries.joined(separator: " → "), elapsedMs: elapsed, stage: "rule0_type")
                case .requiresApproval(let reason):
                    return .requiresApproval(reason: reason)
                case .failed(let reason):
                    // Never fall through to Valen after a typing attempt failed or was interrupted mid-dispatch
                    // (prevents partial dictation from being replayed a second time!).
                    Self.logPilot("commit_rule0_type_fail app=\(front.appName) reason=\(reason)", containsTranscript: false)
                    return .executionFailed(reason: reason)
                }
            }
        }

        let backend: FastCUBackend
        switch resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) {
        case .success(let b): backend = b
        case .failure(let err):
            Self.logPilot("commit_transport_err words=\(remainingText) err=\(err.logTag)")
            return .transportError(err)
        }

        guard let screen = await ensureFreshScreen(
            backend: backend,
            inspector: inspector,
            deviceId: deviceId,
            installedApps: installedApps
        ) else {
            Self.logPilot("commit_no_target words=\(remainingText)")
            return .executionFailed(reason: "No permitted target app")
        }

        let stepResult = await queryStepWithCacheRecovery(
            backend: backend,
            screen: screen,
            words: remainingText,
            endHere: true,
            profile: "balanced"
        )
        let resp: StepResponse
        switch stepResult {
        case .success(let r): resp = r
        case .failure(let err):
            Self.logPilot("commit_transport_err app=\(screen.appName) words=\(remainingText) err=\(err.logTag)")
            return .transportError(err)
        }

        let actionId = resp.action
        if actionId == DesktopFastSpecials.none {
            if !combinedSummaries.isEmpty {
                return .alreadyExecutedMidSpeech(summary: combinedSummaries.joined(separator: " → "))
            }
            return .abstainedNone
        }
        if actionId == DesktopFastSpecials.handOff || actionId == DesktopFastSpecials.notYet {
            Self.logPilot("commit_valen_handoff app=\(screen.appName) words=\(remainingText) action=\(actionId) p=\(String(format: "%.2f", resp.confidence))")
            if let visualOutcome = await attemptVisualFallback(
                utterance: remainingText,
                screen: screen,
                observer: observer,
                executor: executor,
                selfImmunity: selfImmunity,
                backend: backend,
                startedAt: t0,
                combinedSummaries: combinedSummaries,
                normCommit: normCommit,
                isStillArmed: isContextStillCurrent
            ) {
                return visualOutcome
            }
            return .handoffToFrontier(remainder: remainingText, reason: "valen_handoff")
        }
        guard let cand = screen.candidatesById[actionId] else {
            return .handoffToFrontier(remainder: remainingText, reason: "unknown_candidate")
        }

        // Prevent semantic-synonym app misfires (e.g. "Send." -> app:Transmit!) by requiring lexical
        // overlap with the app name whenever Valen proposes launching an app.
        if cand.kind == .app && !DesktopAppFastPath.utteranceMentionsApp(utterance: remainingText, appName: cand.title) {
            Self.logPilot("commit_app_mismatch app=\(screen.appName) words=\(remainingText) rejected=\(cand.id) p=\(String(format: "%.2f", resp.confidence))")
            if let visualOutcome = await attemptVisualFallback(
                utterance: remainingText,
                screen: screen,
                observer: observer,
                executor: executor,
                selfImmunity: selfImmunity,
                backend: backend,
                startedAt: t0,
                combinedSummaries: combinedSummaries,
                normCommit: normCommit,
                isStillArmed: isContextStillCurrent
            ) {
                return visualOutcome
            }
            return .handoffToFrontier(remainder: remainingText, reason: "app_name_mismatch")
        }

        // HARD LIMIT (`AGENTS.md`): `.final` tier destructive/outbound actions ALWAYS pause for explicit confirmation!
        if cand.tier == .final {
            Self.logPilot("commit_final_confirm app=\(screen.appName) words=\(remainingText) cand=\(cand.title)")
            return .requiresApproval(reason: "\"\(cand.title)\" requires explicit confirmation.")
        }

        guard isContextStillCurrent(), !DesktopAXInspector.isSecureEventInputActive() else {
            return .executionFailed(reason: "Secure input active")
        }

        let execResult = await executeCandidate(
            cand,
            utterance: remainingText,
            screen: screen,
            inspector: inspector,
            executor: executor,
            selfImmunity: selfImmunity,
            isStillArmed: isContextStillCurrent
        )
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        switch execResult {
        case .executed(let summary):
            invalidateScreenCache()
            lock.withLock { lastCommittedExec = (normCommit, ProcessInfo.processInfo.systemUptime) }
            let fullSummary = combinedSummaries.isEmpty ? summary : (combinedSummaries + [summary]).joined(separator: " → ")
            Self.logPilot("commit_exec app=\(screen.appName) words=\(remainingText) action=\(actionId) p=\(String(format: "%.2f", resp.confidence)) -> OK(\(fullSummary)) \(Int(elapsed))ms")
            return .executed(summary: fullSummary, elapsedMs: elapsed, stage: resp.stage)
        case .requiresApproval(let reason):
            Self.logPilot("commit_approval app=\(screen.appName) words=\(remainingText) action=\(actionId) reason=\(reason)")
            return .requiresApproval(reason: reason)
        case .failed(let reason):
            Self.logPilot("commit_exec_fail app=\(screen.appName) words=\(remainingText) action=\(actionId) reason=\(reason)")
            return .executionFailed(reason: reason)
        }
    }

    // MARK: - Unified Screen Capture & Server Caching

    func ensureFreshScreen(
        backend: FastCUBackend,
        inspector: DesktopAXInspector,
        deviceId: String,
        installedApps: [DesktopInstalledAppInfo]
    ) async -> DesktopFastCUScreenSnapshot? {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        guard let target = await MainActor.run(body: { Self.resolveTargetApp(ownPid: ownPid) }) else {
            return nil
        }
        guard !DesktopTargetDenylist.isDenied(bundleId: target.bundleId, appName: target.appName) else {
            return nil
        }

        let winId = DesktopAXInspector.resolveAuthoritativeWindowID(pid: target.pid)
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = lock.withLock({ cachedScreen }),
           cached.pid == target.pid,
           cached.windowId == winId,
           (now - cached.capturedUptime) <= 1.2 {
            return cached
        }

        let grantId = "fastcu-\(target.pid)"
        let elements: [DesktopElementInfo]
        let frameId: String?
        let windowFramePt: CGRect?
        if let observed = try? await inspector.observeAsync(
            grantId: grantId,
            pid: target.pid,
            windowId: winId,
            deviceId: deviceId,
            bundleId: target.bundleId,
            appName: target.appName,
            scaleFactor: 2.0,
            maxElements: 220
        ) {
            elements = observed.elements
            frameId = observed.fence.frameId
            windowFramePt = observed.windowFramePt
        } else {
            elements = []
            frameId = nil
            windowFramePt = nil
        }

        let menus = DesktopMenuBarInspector.captureMenuBar(pid: target.pid, maxItems: 140, maxPerMenu: 22)
        let candidates = DesktopFastCandidateCatalog.buildCandidates(
            appName: target.appName,
            bundleId: target.bundleId,
            elements: elements,
            menus: menus,
            installedApps: installedApps,
            maxElements: 180,
            maxMenus: 140
        )

        var hasher = Hasher()
        hasher.combine(target.pid)
        hasher.combine(winId ?? 0)
        hasher.combine(candidates.count)
        for c in candidates {
            hasher.combine(c.id)
            hasher.combine(c.title)
        }
        let screenId = "\(target.pid):\(winId ?? 0):\(UInt64(bitPattern: Int64(hasher.finalize())))"

        var snap = DesktopFastCUScreenSnapshot(
            screenId: screenId,
            grantId: grantId,
            frameId: frameId,
            pid: target.pid,
            windowId: winId,
            appName: target.appName,
            bundleId: target.bundleId,
            windowFramePt: windowFramePt,
            needsActivation: target.needsActivation,
            elementsByRef: Dictionary(uniqueKeysWithValues: elements.map { ($0.n, $0) }),
            candidates: candidates,
            candidatesById: Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) }),
            installedApps: installedApps,
            capturedUptime: ProcessInfo.processInfo.systemUptime,
            registeredOnServer: false
        )

        let regRes = await registerScreenOnServer(backend: backend, screen: snap)
        snap.registeredOnServer = (try? regRes.get()) ?? false
        lock.withLock { cachedScreen = snap }
        return snap
    }

    @MainActor
    private static func resolveTargetApp(ownPid: Int32) -> (pid: Int32, appName: String, bundleId: String?, needsActivation: Bool)? {
        if let front = DesktopAXInspector.resolveFrontmostApplication(),
           front.pid > 0,
           front.pid != ownPid {
            return (
                pid: front.pid,
                appName: front.appName,
                bundleId: front.bundleId,
                needsActivation: false
            )
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in list {
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard layer == 0,
                  alpha > 0.01,
                  let ownerPid = w[kCGWindowOwnerPID as String] as? Int32,
                  ownerPid > 0, ownerPid != ownPid,
                  let bounds = w[kCGWindowBounds as String] as? [String: Any],
                  let bw = bounds["Width"] as? Double,
                  let bh = bounds["Height"] as? Double,
                  bw >= 200, bh >= 120,
                  let app = NSRunningApplication(processIdentifier: ownerPid),
                  app.activationPolicy == .regular else {
                continue
            }
            let name = app.localizedName ?? (w[kCGWindowOwnerName as String] as? String) ?? "App"
            let bid = app.bundleIdentifier
            if DesktopTargetDenylist.isDenied(bundleId: bid, appName: name) { continue }
            return (pid: ownerPid, appName: name, bundleId: bid, needsActivation: true)
        }
        return nil
    }

    // MARK: - Typed HTTP Client (Loopback / Tailscale Paired Relay)

    struct StepResponse: Sendable {
        let action: String
        let stage: String
        let confidence: Double
        let error: String?
    }

    private func encodeCandidatesJSON(_ cands: [DesktopFastCandidate]) -> [[String: Any]] {
        cands.map { c in
            [
                "id": c.id,
                "kind": c.kind.rawValue,
                "title": c.title,
                "detail": c.detail,
                "role": c.role ?? "",
                "tier": c.tier.rawValue,
                "slots": c.slots,
                "rendered": c.render()
            ]
        }
    }

    private func makeRequest(backend: FastCUBackend, path: String, body: [String: Any]) -> URLRequest? {
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        switch backend {
        case .localLoopback(let base, let token):
            guard DesktopLoopbackURLValidator.isValid(base) else { return nil }
            let url = base.appendingPathComponent("v1/\(path)")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = payload
            req.timeoutInterval = 5.0
            return req

        case .pairedHostRelay(let base, let pairingKey):
            guard DesktopRemoteOriginValidator.isAllowed(base) else { return nil }
            let url = base.appendingPathComponent("api/desktop/fast-cu/\(path)")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(pairingKey, forHTTPHeaderField: "x-superspace-key")
            req.httpBody = payload
            req.timeoutInterval = 5.0
            return req
        }
    }

    private static func extractErrorTag(from data: Data) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let err = json["error"] as? String, !err.isEmpty else {
            return nil
        }
        return err
    }

    private func registerScreenOnServer(backend: FastCUBackend, screen: DesktopFastCUScreenSnapshot) async -> Result<Bool, FastCUTransportError> {
        let body: [String: Any] = [
            "screenId": screen.screenId,
            "appName": screen.appName,
            "candidates": encodeCandidatesJSON(screen.candidates)
        ]
        guard let req = makeRequest(backend: backend, path: "screen", body: body) else {
            return .failure(.unconfigured)
        }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return .failure(.networkError("non_http")) }
            switch http.statusCode {
            case 200..<300:
                return .success(true)
            case 401, 403:
                return .failure(.unauthorized)
            case 404:
                return .failure(.hostRouteNotFound)
            case 503:
                lock.withLock { serviceUnavailableUntilUptime = ProcessInfo.processInfo.systemUptime + 12.0 }
                return .failure(.serviceOffline(Self.extractErrorTag(from: data) ?? "503"))
            default:
                return .failure(.upstreamError(http.statusCode))
            }
        } catch let urlErr as URLError {
            return .failure(urlErr.code == .timedOut ? .timeout : .networkError("\(urlErr.code.rawValue)"))
        } catch {
            return .failure(.networkError(error.localizedDescription))
        }
    }

    private func queryStepWithCacheRecovery(
        backend: FastCUBackend,
        screen: DesktopFastCUScreenSnapshot,
        words: String,
        endHere: Bool,
        profile: String
    ) async -> Result<StepResponse, FastCUTransportError> {
        let first = await queryStep(
            backend: backend,
            screen: screen,
            words: words,
            endHere: endHere,
            profile: profile,
            includeCandidatesInline: !screen.registeredOnServer
        )
        if case .success(let r) = first, r.error == "screen_not_cached" {
            // Sidecar restarted or LRU-evicted screenId: transparently retry with inline candidates once!
            Self.logPilot("cache_miss_retry screenId=\(screen.screenId)")
            return await queryStep(
                backend: backend,
                screen: screen,
                words: words,
                endHere: endHere,
                profile: profile,
                includeCandidatesInline: true
            )
        }
        return first
    }

    private func queryStep(
        backend: FastCUBackend,
        screen: DesktopFastCUScreenSnapshot,
        words: String,
        endHere: Bool,
        profile: String,
        includeCandidatesInline: Bool
    ) async -> Result<StepResponse, FastCUTransportError> {
        var body: [String: Any] = [
            "screenId": screen.screenId,
            "appName": screen.appName,
            "words": words,
            "endHere": endHere,
            "profile": profile
        ]
        if includeCandidatesInline {
            body["candidates"] = encodeCandidatesJSON(screen.candidates)
        }
        guard let req = makeRequest(backend: backend, path: "step", body: body) else {
            return .failure(.unconfigured)
        }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.networkError("non_http"))
            }
            switch http.statusCode {
            case 200..<300:
                guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let action = json["action"] as? String else {
                    return .failure(.upstreamError(502))
                }
                let stage = (json["stage"] as? String) ?? "valen_2b"
                let conf = (json["confidence"] as? Double) ?? 0.0
                let errStr = json["error"] as? String
                return .success(StepResponse(action: action, stage: stage, confidence: conf, error: errStr))
            case 401, 403:
                return .failure(.unauthorized)
            case 404:
                return .failure(.hostRouteNotFound)
            case 503:
                lock.withLock { serviceUnavailableUntilUptime = ProcessInfo.processInfo.systemUptime + 12.0 }
                return .failure(.serviceOffline(Self.extractErrorTag(from: data) ?? "503"))
            default:
                return .failure(.upstreamError(http.statusCode))
            }
        } catch let urlErr as URLError {
            return .failure(urlErr.code == .timedOut ? .timeout : .networkError("\(urlErr.code.rawValue)"))
        } catch {
            return .failure(.networkError(error.localizedDescription))
        }
    }

    // MARK: - Serialized, Safety-Enforced Native Execution

    enum ExecResult: Sendable {
        case executed(String)
        case requiresApproval(String)
        case failed(String)
    }

    private func executeSafeAppLaunch(
        _ app: DesktopInstalledAppInfo,
        executor: DesktopActionExecutor,
        isStillArmed: @escaping @Sendable () -> Bool
    ) async -> ExecResult {
        executor.clearStalePhysicalYieldFlag()
        do {
            return try await executor.runSerializedLocalMotor(
                requireAllowDesktopMode: false,
                isStillCurrent: isStillArmed
            ) { _ in
                let ok = await self.launchSafeApp(app)
                return ok ? .executed("Opened \(app.name)") : .failed("app_launch_failed")
            }
        } catch {
            return .failed("blocked:\(error.localizedDescription)")
        }
    }

    func executeCandidate(
        _ cand: DesktopFastCandidate,
        utterance: String,
        screen: DesktopFastCUScreenSnapshot,
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        selfImmunity: DesktopSelfImmunitySnapshot,
        isStillArmed: @escaping @Sendable () -> Bool = { true }
    ) async -> ExecResult {
        if cand.tier == .final {
            return .requiresApproval("Action \"\(cand.title)\" requires explicit confirmation.")
        }
        executor.clearStalePhysicalYieldFlag()
        do {
            return try await executor.runSerializedLocalMotor(
                requireAllowDesktopMode: false,
                isStillCurrent: isStillArmed
            ) { ctx in
                executor.interruptGuard?.syncSyntheticEventTag(ctx.syntheticTag)
                return await self.executeCandidateSerialized(
                    cand,
                    utterance: utterance,
                    screen: screen,
                    inspector: inspector,
                    executor: executor,
                    selfImmunity: selfImmunity,
                    ctx: ctx
                )
            }
        } catch {
            return .failed("blocked:\(error.localizedDescription)")
        }
    }

    private func executeCandidateSerialized(
        _ cand: DesktopFastCandidate,
        utterance: String,
        screen: DesktopFastCUScreenSnapshot,
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        selfImmunity: DesktopSelfImmunitySnapshot,
        ctx: DesktopLocalMotorExecutionContext
    ) async -> ExecResult {
        let syntheticTag = ctx.syntheticTag

        switch cand.kind {
        case .app:
            let appMatch = screen.installedApps.first { $0.name.lowercased() == cand.title.lowercased() }
            if let appMatch {
                let ok = await self.launchSafeApp(appMatch)
                return ok ? .executed("Opened \(appMatch.name)") : .failed("app_launch_failed")
            }
            return .failed("app_not_found")

        case .menu:
            guard let path = cand.menuPath, path.count >= 2 else { return .failed("invalid_menu_path") }
            if screen.needsActivation {
                await activateApp(pid: screen.pid)
            }
            do {
                try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)
            } catch {
                return .failed("target_unsafe:\(error.localizedDescription)")
            }
            if DesktopMenuBarInspector.pressMenuItem(pid: screen.pid, path: path) {
                return .executed(path.last ?? cand.title)
            }
            guard ctx.isStillPermitted(), !Task.isCancelled else {
                return .failed("cancelled_before_shortcut")
            }
            if let sc = cand.shortcut, postTaggedShortcut(sc, tag: syntheticTag) {
                return .executed(path.last ?? cand.title)
            }
            return .failed("menu_press_failed")

        case .element:
            if screen.needsActivation {
                await activateApp(pid: screen.pid)
            }
            do {
                try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: false)
            } catch {
                return .failed("target_unsafe:\(error.localizedDescription)")
            }
            // 1. O(1) direct AXPress on exact cached AXUIElement handle (works even >220 nodes deep in Web DOM!)
            if let ref = cand.elementRef, let frameId = screen.frameId,
               inspector.pressCachedElement(grantId: screen.grantId, frameId: frameId, ref: ref) {
                let pulseRect: CGRect? = inspector.liveRectForCachedElement(grantId: screen.grantId, frameId: frameId, ref: ref)
                    ?? screen.elementsByRef[ref].map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
                if let pulseRect, let cb = onTargetClicked {
                    await cb(pulseRect, cand.title)
                }
                return .executed("Clicked \(cand.title)")
            }
            // 2. Fallback direct AXPress by title/role (skip for non-pressable AXStaticText / AXImage tiles)
            if cand.role != "AXStaticText" && cand.role != "AXImage",
               DesktopMenuBarInspector.pressElementDirectly(pid: screen.pid, title: cand.title, role: cand.role) {
                if let ref = cand.elementRef, let el = screen.elementsByRef[ref], let cb = onTargetClicked {
                    await cb(CGRect(x: el.x, y: el.y, width: el.w, height: el.h), cand.title)
                }
                return .executed("Clicked \(cand.title)")
            }
            // 3. Coordinate click fallback — REQUIRE live AX rect (never blindly click stale historical geometry!)
            guard let ref = cand.elementRef,
                  let frameId = screen.frameId,
                  let liveRect = inspector.liveRectForCachedElement(grantId: screen.grantId, frameId: frameId, ref: ref),
                  liveRect.width >= 4, liveRect.height >= 4 else {
                return .failed("stale_element_rect")
            }
            let clickPt = CGPoint(x: liveRect.midX, y: liveRect.midY)
            guard !DesktopSelfImmunity.isPointBlockedBySuperspace(
                pointPt: clickPt,
                ownPid: selfImmunity.ownPid,
                targetPid: screen.pid,
                ambientInteractiveRectsPt: selfImmunity.ambientInteractiveRectsPt,
                approvalCardRectsPt: selfImmunity.approvalCardRectsPt,
                visibleStandardWindowFramePt: selfImmunity.visibleStandardWindowFramePt
            ) else {
                return .failed("blocked_by_superspace_surface")
            }
            guard executor.assertPointHitsExpectedApp(pointPt: clickPt, expectedPid: screen.pid) else {
                return .failed("point_occluded_by_other_window")
            }
            executor.interruptGuard?.recordSyntheticPointerLocation(clickPt)
            let ok = await postTaggedClick(at: clickPt, tag: syntheticTag, isStillPermitted: ctx.isStillPermitted)
            if ok, let cb = onTargetClicked {
                await cb(liveRect, cand.title)
            }
            return ok ? .executed("Clicked \(cand.title)") : .failed("click_failed")

        case .tab:
            if screen.needsActivation {
                await activateApp(pid: screen.pid)
            }
            do {
                try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)
            } catch {
                return .failed("target_unsafe:\(error.localizedDescription)")
            }
            let indexedTabIds: Set<String> = ["tab:first", "tab:second", "tab:third", "tab:fourth", "tab:fifth", "tab:last"]
            if DesktopMenuBarInspector.selectBrowserTab(pid: screen.pid, tabId: cand.id) {
                return .executed(cand.title)
            }
            // NEVER fall back to cmd+1..cmd+9 in Safari (opens Favorites bookmarks instead of tabs!)
            let isSafari = (screen.bundleId?.lowercased().contains("safari") == true) || screen.appName.lowercased() == "safari"
            if isSafari && indexedTabIds.contains(cand.id) {
                return .failed("safari_tab_not_found")
            }
            guard let sc = cand.shortcut else { return .failed("missing_tab_shortcut") }
            return postTaggedShortcut(sc, tag: syntheticTag)
                ? .executed(cand.title)
                : .failed("shortcut_failed")

        case .system:
            return await executeSystemAction(cand, screen: screen, executor: executor, tag: syntheticTag)

        case .route:
            return await executeRoute(cand, utterance: utterance, screen: screen, executor: executor, ctx: ctx)
        }
    }

    private func executeSystemAction(
        _ cand: DesktopFastCandidate,
        screen: DesktopFastCUScreenSnapshot,
        executor: DesktopActionExecutor,
        tag: Int64
    ) async -> ExecResult {
        switch cand.id {
        case "sys:cursor_center":
            // Compute center in Quartz global coordinates (top-left origin) on the target window's display!
            let displayBounds: CGRect = {
                if let win = screen.windowFramePt, win.width > 10, win.height > 10 {
                    var count: UInt32 = 0
                    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
                    if CGGetActiveDisplayList(16, &displays, &count) == .success {
                        let winCenter = CGPoint(x: win.midX, y: win.midY)
                        for i in 0..<Int(count) {
                            let b = CGDisplayBounds(displays[i])
                            if b.contains(winCenter) { return b }
                        }
                    }
                }
                return CGDisplayBounds(CGMainDisplayID())
            }()
            let center = CGPoint(x: displayBounds.midX, y: displayBounds.midY)
            guard let source = CGEventSource(stateID: .privateState),
                  let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) else {
                return .failed("cursor_move_failed")
            }
            source.userData = tag
            move.setIntegerValueField(.eventSourceUserData, value: tag)
            executor.interruptGuard?.recordSyntheticPointerLocation(center)
            move.post(tap: .cghidEventTap)
            return .executed("Centered cursor")

        case "sys:scroll_down", "sys:scroll_up":
            if screen.needsActivation { await activateApp(pid: screen.pid) }
            do {
                try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: false)
            } catch {
                return .failed("target_unsafe:\(error.localizedDescription)")
            }
            // Anchor scroll over the target window if the physical cursor is currently outside it (e.g. over the Pilot pill!)
            if let win = screen.windowFramePt, win.width > 40, win.height > 40 {
                let currentCursor = CGEvent(source: nil)?.location ?? .zero
                if !win.insetBy(dx: 16, dy: 44).contains(currentCursor) {
                    let anchor = CGPoint(x: win.midX, y: win.midY)
                    if executor.assertPointHitsExpectedApp(pointPt: anchor, expectedPid: screen.pid),
                       let src = CGEventSource(stateID: .privateState),
                       let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: anchor, mouseButton: .left) {
                        src.userData = tag
                        mv.setIntegerValueField(.eventSourceUserData, value: tag)
                        executor.interruptGuard?.recordSyntheticPointerLocation(anchor)
                        mv.post(tap: .cghidEventTap)
                    }
                }
            }
            let dy: Int32 = (cand.id == "sys:scroll_down") ? -420 : 420
            guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else {
                return .failed("scroll_failed")
            }
            ev.setIntegerValueField(.eventSourceUserData, value: tag)
            ev.post(tap: .cghidEventTap)
            return .executed(cand.id == "sys:scroll_down" ? "Scrolled down" : "Scrolled up")

        case "sys:volume_up":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_SOUND_UP, tag: tag) }
            return .executed("Volume up")
        case "sys:volume_down":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_SOUND_DOWN, tag: tag) }
            return .executed("Volume down")
        case "sys:mute":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_MUTE, tag: tag) }
            return .executed("Toggled mute")
        case "sys:brightness_up":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_BRIGHTNESS_UP, tag: tag) }
            return .executed("Brightness up")
        case "sys:brightness_down":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_BRIGHTNESS_DOWN, tag: tag) }
            return .executed("Brightness down")
        case "sys:play_pause":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_PLAY, tag: tag) }
            return .executed("Play / Pause")
        case "sys:next_track":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_NEXT, tag: tag) }
            return .executed("Next track")
        case "sys:previous_track":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_PREVIOUS, tag: tag) }
            return .executed("Previous track")

        case "sys:dark_mode":
            let ok = await runOsascriptChecked("tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode")
            return ok ? .executed("Toggled dark mode") : .failed("dark_mode_denied")

        case "sys:mission_control":
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-a", "Mission Control"]
            do {
                try proc.run()
                return .executed("Mission Control")
            } catch {
                return .failed("mission_control_failed")
            }

        case "sys:spotlight":
            return postTaggedKey(keyCode: CGKeyCode(kVK_Space), flags: .maskCommand, tag: tag)
                ? .executed("Spotlight")
                : .failed("spotlight_failed")

        case "sys:minimize":
            if screen.needsActivation { await activateApp(pid: screen.pid) }
            do {
                try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: false)
            } catch {
                return .failed("target_unsafe:\(error.localizedDescription)")
            }
            if DesktopMenuBarInspector.minimizeFrontWindow(pid: screen.pid) {
                return .executed("Minimized window")
            }
            if DesktopMenuBarInspector.pressMenuItem(pid: screen.pid, path: ["Window", "Minimize"]) {
                return .executed("Minimized window")
            }
            return postTaggedShortcut("cmd+m", tag: tag)
                ? .executed("Minimized window")
                : .failed("minimize_failed")

        case "sys:switch_app":
            return postTaggedKey(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand, tag: tag)
                ? .executed("Switched app")
                : .failed("switch_app_failed")

        default:
            if let sc = cand.shortcut {
                if screen.needsActivation { await activateApp(pid: screen.pid) }
                do {
                    try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)
                } catch {
                    return .failed("target_unsafe:\(error.localizedDescription)")
                }
                return postTaggedShortcut(sc, tag: tag) ? .executed(cand.title) : .failed("sys_shortcut_failed")
            }
            return .failed("unsupported_system_action")
        }
    }

    private func executeRoute(
        _ cand: DesktopFastCandidate,
        utterance: String,
        screen: DesktopFastCUScreenSnapshot,
        executor: DesktopActionExecutor,
        ctx: DesktopLocalMotorExecutionContext
    ) async -> ExecResult {
        let tag = ctx.syntheticTag
        switch cand.id {
        case "route:page.search":
            guard let query = DesktopRouteSlotExtractor.extractQuery(forRoute: cand.id, utterance: utterance) else {
                return .failed("empty_search_query")
            }
            if screen.needsActivation { await activateApp(pid: screen.pid) }
            do {
                try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)
            } catch {
                return .failed("target_unsafe:\(error.localizedDescription)")
            }
            guard postTaggedShortcut("cmd+f", tag: tag) else { return .failed("cmd_f_failed") }
            try? await Task.sleep(nanoseconds: 70_000_000)
            let typed = await executor.postTaggedTypingSequenceForLocalMotor(
                query,
                expectedPid: screen.pid,
                magicTag: tag,
                isStillPermitted: ctx.isStillPermitted
            )
            guard case .completed = typed else { return .failed("type_failed") }
            _ = postTaggedKey(keyCode: CGKeyCode(kVK_Return), flags: [], tag: tag)
            return .executed("Searched \"\(query)\"")

        case "route:web.search":
            guard let query = DesktopRouteSlotExtractor.extractQuery(forRoute: cand.id, utterance: utterance),
                  let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://www.google.com/search?q=\(encoded)") else {
                return .failed("invalid_web_search")
            }
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            return opened ? .executed("Searched web for \"\(query)\"") : .failed("open_url_failed")

        case "route:web.open":
            guard let urlStr = DesktopRouteSlotExtractor.extractQuery(forRoute: cand.id, utterance: utterance),
                  let url = URL(string: urlStr),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "https" || scheme == "http") else {
                return .failed("invalid_url")
            }
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            return opened ? .executed("Opened \(url.host ?? url.absoluteString)") : .failed("open_url_failed")

        case "route:type":
            guard let text = DesktopRouteSlotExtractor.extractQuery(forRoute: cand.id, utterance: utterance) else {
                return .failed("empty_dictation")
            }
            if screen.needsActivation { await activateApp(pid: screen.pid) }
            do {
                try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)
            } catch {
                return .failed("target_unsafe:\(error.localizedDescription)")
            }
            let typed = await executor.postTaggedTypingSequenceForLocalMotor(
                text,
                expectedPid: screen.pid,
                magicTag: tag,
                isStillPermitted: ctx.isStillPermitted
            )
            if case .completed = typed {
                return .executed("Typed \"\(text.prefix(32))\"")
            }
            return .failed("type_failed")

        default:
            return .failed("unknown_route")
        }
    }

    // MARK: - Low-Level Safe Input & Media Key Helpers

    private func runOsascriptChecked(_ script: String) async -> Bool {
        await withCheckedContinuation { cont in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            proc.terminationHandler = { p in
                cont.resume(returning: p.terminationStatus == 0)
            }
            do {
                try proc.run()
            } catch {
                cont.resume(returning: false)
            }
        }
    }

    private func activateApp(pid: Int32) async {
        let bundleURL: URL? = await MainActor.run {
            let app = NSRunningApplication(processIdentifier: pid)
            _ = app?.activate(options: [.activateAllWindows])
            return app?.bundleURL
        }
        if let appURL = bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.hidesOthers = false
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
        }
        for _ in 0..<14 {
            let currentFront: Int32 = await MainActor.run {
                DesktopAXInspector.resolveFrontmostApplication()?.pid ?? 0
            }
            if currentFront == pid { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func launchSafeApp(_ info: DesktopInstalledAppInfo) async -> Bool {
        guard !DesktopTargetDenylist.isDenied(bundleId: info.bundleId, appName: info.name) else {
            return false
        }
        let resolvedURL: URL? = await MainActor.run {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: info.bundleId)
                ?? NSWorkspace.shared.runningApplications.first(where: {
                    $0.activationPolicy == .regular && ($0.bundleIdentifier?.lowercased() == info.bundleId.lowercased())
                })?.bundleURL
                ?? (!info.path.isEmpty ? URL(fileURLWithPath: info.path) : nil)
        }

        if let appURL = resolvedURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.hidesOthers = false
            if (try? await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)) != nil {
                let wantBid = info.bundleId.lowercased()
                for _ in 0..<20 {
                    let frontBid: String? = await MainActor.run {
                        DesktopAXInspector.resolveFrontmostApplication()?.bundleId?.lowercased()
                    }
                    if frontBid == wantBid { return true }
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
                // Fail closed if the app did not actually come to foreground (prevents compound dictation into wrong app!)
                return false
            }
        }
        return await MainActor.run {
            if let running = NSWorkspace.shared.runningApplications.first(where: {
                $0.activationPolicy == .regular && ($0.bundleIdentifier?.lowercased() == info.bundleId.lowercased())
            }) {
                return running.activate(options: [.activateAllWindows])
            }
            return false
        }
    }

    @MainActor
    private func postMediaKey(_ keyType: Int32, tag: Int64) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((keyType << 16) | (down ? 0xa00 : 0xb00))
            if let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )?.cgEvent {
                ev.setIntegerValueField(.eventSourceUserData, value: tag)
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    private func postTaggedClick(
        at pt: CGPoint,
        tag: Int64,
        isStillPermitted: (@Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard !Task.isCancelled, (isStillPermitted?() ?? true) else { return false }
        guard let source = CGEventSource(stateID: .privateState),
              let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) else {
            return false
        }
        source.userData = tag
        for ev in [move, down, up] { ev.setIntegerValueField(.eventSourceUserData, value: tag) }
        move.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 20_000_000)
        // Re-check permission & cancellation right before mouseDown so Esc/cancel during pre-click sleep aborts cleanly!
        guard !Task.isCancelled, (isStillPermitted?() ?? true) else { return false }
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 22_000_000)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postTaggedKey(keyCode: CGKeyCode, flags: CGEventFlags, tag: Int64) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        source.userData = tag
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: tag)
        up.setIntegerValueField(.eventSourceUserData, value: tag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postTaggedShortcut(_ raw: String, tag: Int64) -> Bool {
        // Safely handle literal trailing "+" (e.g. "cmd++") without collapsing it via split(separator: "+")!
        let normalized = raw.lowercased().trimmingCharacters(in: .whitespaces)
        let parts: [String]
        if normalized.hasSuffix("++") {
            let prefix = String(normalized.dropLast(2))
            parts = prefix.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) } + ["+"]
        } else {
            parts = normalized.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard let keyPart = parts.last else { return false }
        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "alt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }
        let keyMap: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "plus": kVK_ANSI_Equal, "+": kVK_ANSI_Equal, "=": kVK_ANSI_Equal,
            "minus": kVK_ANSI_Minus, "-": kVK_ANSI_Minus,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
            "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "`": kVK_ANSI_Grave,
            "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
            "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9, "0": kVK_ANSI_0,
            "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape, "space": kVK_Space,
            "return": kVK_Return, "enter": kVK_Return, "delete": kVK_Delete, "backspace": kVK_Delete,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow
        ]
        guard let code = keyMap[keyPart] else { return false }
        return postTaggedKey(keyCode: CGKeyCode(code), flags: flags, tag: tag)
    }

    // MARK: - Tier 2 Visual Fallback (2a: On-Device Apple Vision OCR -> 2b: Valen-1.5 Vision Bbox)

    private struct VisionBboxResponse: Sendable {
        let found: Bool
        let x: Double
        let y: Double
        let bbox: [Double]?
        let confidence: Double
        let presentProb: Double
        let valenMs: Double
    }

    private func attemptVisualFallback(
        utterance: String,
        screen: DesktopFastCUScreenSnapshot,
        observer: DesktopObserver?,
        executor: DesktopActionExecutor,
        selfImmunity: DesktopSelfImmunitySnapshot,
        backend: FastCUBackend,
        startedAt: CFAbsoluteTime,
        combinedSummaries: [String],
        normCommit: String,
        isStillArmed: @escaping @Sendable () -> Bool
    ) async -> DesktopFastCUOutcome? {
        guard let observer else { return nil }
        guard let targetQuery = DesktopVisualFallbackMatcher.extractTargetQuery(from: utterance) else { return nil }
        if DesktopFastCandidateCatalog.classifyTier(label: targetQuery, defaultTier: .change) == .final {
            Self.logPilot("visual_final_confirm app=\(screen.appName) target=\(targetQuery)")
            return .requiresApproval(reason: "\"\(targetQuery)\" requires explicit confirmation.")
        }
        guard isStillArmed(), !DesktopAXInspector.isSecureEventInputActive() else { return nil }

        let frame: DesktopRawCapturedFrame
        do {
            frame = try await observer.captureMaskedCGImage(
                pid: screen.pid,
                windowId: nil,
                bundleId: screen.bundleId,
                appName: screen.appName,
                posture: "app",
                maxWidthPx: 1024
            )
        } catch {
            Self.logPilot("visual_capture_skip app=\(screen.appName) err=\(error.localizedDescription)")
            return nil
        }

        // Tier 2a (~40-90 ms, 100% on-device Apple Vision OCR): catches custom SwiftUI / Electron text labels AX hid!
        if let ocrCands = try? visionPointer.recognizeTextCandidates(in: frame.cgImage, targetFramePt: frame.targetFramePt),
           let ocrMatch = DesktopPointerGrounding.bestOCRMatch(instruction: targetQuery, candidates: ocrCands),
           ocrMatch.score >= 0.65 {
            let label = ocrMatch.candidate.text
            if DesktopFastCandidateCatalog.classifyTier(label: label, defaultTier: .change) == .final {
                Self.logPilot("ocr_final_confirm app=\(screen.appName) target=\(label)")
                return .requiresApproval(reason: "\"\(label)\" requires explicit confirmation.")
            }
            let clickRect = CGRect(
                x: ocrMatch.candidate.centerX - max(14, ocrMatch.candidate.width * 0.5),
                y: ocrMatch.candidate.centerY - max(12, ocrMatch.candidate.height * 0.5),
                width: max(28, ocrMatch.candidate.width),
                height: max(24, ocrMatch.candidate.height)
            )
            let clickOutcome = await clickVisualPoint(
                rect: clickRect,
                label: label,
                screen: screen,
                executor: executor,
                selfImmunity: selfImmunity,
                isStillArmed: isStillArmed
            )
            if case .executed(let summary) = clickOutcome {
                let elapsed = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0
                invalidateScreenCache()
                lock.withLock { lastCommittedExec = (normCommit, ProcessInfo.processInfo.systemUptime) }
                let full = combinedSummaries.isEmpty ? summary : (combinedSummaries + [summary]).joined(separator: " → ")
                Self.logPilot("commit_vision_ocr app=\(screen.appName) words=\(utterance) match=\(label) score=\(String(format: "%.2f", ocrMatch.score)) -> OK \(Int(elapsed))ms")
                return .executed(summary: full, elapsedMs: elapsed, stage: "vision_ocr")
            }
        }

        // Tier 2b (~250-500 ms, Mac Studio Valen-1.5 Vision bbox): handles unlabeled icons & pure-image cards!
        guard isStillArmed(), !DesktopAXInspector.isSecureEventInputActive() else { return nil }
        guard let jpegData = Self.encodeJPEG(frame.cgImage, quality: 0.72),
              let vResp = await postVisionGrounding(
                backend: backend,
                imageBase64: jpegData.base64EncodedString(),
                instruction: targetQuery,
                appName: screen.appName
              ),
              vResp.found,
              vResp.confidence >= 0.62,
              vResp.presentProb >= 0.55 else {
            return nil
        }

        let wf = frame.targetFramePt
        let cx = wf.minX + vResp.x * wf.width
        let cy = wf.minY + vResp.y * wf.height
        let pulseRect: CGRect
        if let bb = vResp.bbox, bb.count == 4 {
            let rx = wf.minX + bb[0] * wf.width
            let ry = wf.minY + bb[1] * wf.height
            let rw = max(28, (bb[2] - bb[0]) * wf.width)
            let rh = max(24, (bb[3] - bb[1]) * wf.height)
            pulseRect = CGRect(x: rx, y: ry, width: rw, height: rh)
        } else {
            pulseRect = CGRect(x: cx - 22, y: cy - 18, width: 44, height: 36)
        }
        let clickOutcome = await clickVisualPoint(
            rect: pulseRect,
            label: targetQuery,
            screen: screen,
            executor: executor,
            selfImmunity: selfImmunity,
            isStillArmed: isStillArmed
        )
        if case .executed(let summary) = clickOutcome {
            let elapsed = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0
            invalidateScreenCache()
            lock.withLock { lastCommittedExec = (normCommit, ProcessInfo.processInfo.systemUptime) }
            let full = combinedSummaries.isEmpty ? summary : (combinedSummaries + [summary]).joined(separator: " → ")
            Self.logPilot("commit_valen_vision app=\(screen.appName) words=\(utterance) target=\(targetQuery) conf=\(String(format: "%.2f", vResp.confidence)) present=\(String(format: "%.2f", vResp.presentProb)) valen=\(Int(vResp.valenMs))ms -> OK \(Int(elapsed))ms")
            return .executed(summary: full, elapsedMs: elapsed, stage: "valen_vision")
        }
        return nil
    }

    private func clickVisualPoint(
        rect: CGRect,
        label: String,
        screen: DesktopFastCUScreenSnapshot,
        executor: DesktopActionExecutor,
        selfImmunity: DesktopSelfImmunitySnapshot,
        isStillArmed: @escaping @Sendable () -> Bool
    ) async -> ExecResult {
        executor.clearStalePhysicalYieldFlag()
        do {
            return try await executor.runSerializedLocalMotor(
                requireAllowDesktopMode: false,
                isStillCurrent: isStillArmed
            ) { ctx in
                if screen.needsActivation {
                    await self.activateApp(pid: screen.pid)
                }
                do {
                    try await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: false)
                } catch {
                    return .failed("target_unsafe:\(error.localizedDescription)")
                }
                let pt = CGPoint(x: rect.midX, y: rect.midY)
                guard !DesktopSelfImmunity.isPointBlockedBySuperspace(
                    pointPt: pt,
                    ownPid: selfImmunity.ownPid,
                    targetPid: screen.pid,
                    ambientInteractiveRectsPt: selfImmunity.ambientInteractiveRectsPt,
                    approvalCardRectsPt: selfImmunity.approvalCardRectsPt,
                    visibleStandardWindowFramePt: selfImmunity.visibleStandardWindowFramePt
                ) else {
                    return .failed("blocked_by_superspace_surface")
                }
                guard executor.assertPointHitsExpectedApp(pointPt: pt, expectedPid: screen.pid) else {
                    return .failed("point_occluded_by_other_window")
                }
                executor.interruptGuard?.recordSyntheticPointerLocation(pt)
                let ok = await self.postTaggedClick(at: pt, tag: ctx.syntheticTag, isStillPermitted: ctx.isStillPermitted)
                if ok, let cb = self.onTargetClicked {
                    await cb(rect, label)
                }
                return ok ? .executed("Clicked \(label.prefix(28))") : .failed("visual_click_failed")
            }
        } catch {
            return .failed("blocked:\(error.localizedDescription)")
        }
    }

    private func postVisionGrounding(
        backend: FastCUBackend,
        imageBase64: String,
        instruction: String,
        appName: String
    ) async -> VisionBboxResponse? {
        let payload: [String: Any] = [
            "imageBase64": imageBase64,
            "instruction": instruction,
            "appName": appName
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var req: URLRequest
        switch backend {
        case .localLoopback(let baseURL, let token):
            req = URLRequest(url: baseURL.appendingPathComponent("v1/vision"))
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .pairedHostRelay(let baseURL, let key):
            req = URLRequest(url: baseURL.appendingPathComponent("api/desktop/fast-cu/vision"))
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        req.httpMethod = "POST"
        req.timeoutInterval = 5.2
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return nil
            }
            let found = (json["found"] as? Bool) ?? false
            let x = (json["x"] as? Double) ?? 0
            let y = (json["y"] as? Double) ?? 0
            let bbox = json["bbox"] as? [Double]
            let conf = (json["confidence"] as? Double) ?? 0
            let present = (json["presentProb"] as? Double) ?? 0
            let valenMs = (json["valenMs"] as? Double) ?? 0
            return VisionBboxResponse(found: found, x: x, y: y, bbox: bbox, confidence: conf, presentProb: present, valenMs: valenMs)
        } catch {
            return nil
        }
    }

    private static func encodeJPEG(_ cgImage: CGImage, quality: CGFloat) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private func tokenizeWords(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
}
