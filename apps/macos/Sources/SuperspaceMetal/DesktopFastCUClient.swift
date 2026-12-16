import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SuperspaceCore

/// Result of routing a voice utterance (or mid-speech streaming prefix) through Superspace's
/// 3-Stage OpenDive-style FastCU pipeline:
///   Stage 1: Streaming STT + Rule 0 (`DesktopAppFastPath`, 0 ms)
///   Stage 2: Trained `BiencWhen` (`all-MiniLM-L6-v2` 22.7M semantic gate, ~5 ms)
///   Stage 3: Post-trained `Valen-Decision-1.5-2B` Metal `/v1/decisions` (~35–55 ms, 0 output tokens)
enum DesktopFastCUOutcome: Sendable {
    /// Action executed immediately (mid-speech or end-of-speech).
    case executed(summary: String, elapsedMs: Double, stage: String)
    /// Already executed cleanly during mid-speech streaming — skip frontier turn completely.
    case alreadyExecutedMidSpeech(summary: String)
    /// High-consequence / destructive / outbound (`tier == .final`) — MUST pause for Touch ID / Ari approval!
    case requiresApproval(reason: String)
    /// Filler, room chatter, cancel, or trailing pleasantry — silently ignore (0 frontier turns!).
    case abstainedNone
    /// Complex question, coding, missing control, or service unavailable — escalate to Ari (remaining words).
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

/// Cached live desktop context (AX elements + real `AXMenuBar` + safe installed apps + tabs/system/routes).
struct DesktopFastCUScreenSnapshot: Sendable {
    let screenId: String
    let pid: Int32
    let appName: String
    let bundleId: String?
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
/// Enforces every `AGENTS.md` Hard Limit unconditionally:
/// - Fail-closed on `IsSecureEventInputEnabled()`, `DesktopTargetDenylist`, and `DesktopSelfImmunity`.
/// - `tier == .final` actions NEVER auto-execute (always return `.requiresApproval` for Touch ID / Ari).
/// - All synthetic events carry `executor.activeSyntheticEventTag` so physical cursor yield & Double-Esc work.
final class DesktopFastCUClient: @unchecked Sendable {
    private let session: URLSession
    private let redirectDelegate: FastCUNoRedirectDelegate

    private let lock = NSLock()
    private var cachedScreen: DesktopFastCUScreenSnapshot?
    private var serviceUnavailableUntilUptime: TimeInterval = 0

    // Streaming utterance cursor (1-in-flight + 1-waiting non-blocking queue, matching OpenDive WhenbigPolicy!)
    private var activeUtterancePrefixWords: [String] = []
    private var consumedWordCount: Int = 0
    private var midSpeechSummaries: [String] = []
    private var stepInFlight: Bool = false
    private var pendingTranscript: String?

    /// Fired on MainActor whenever a command executes mid-speech (before Apple SpeechAnalyzer silence wait!).
    var onMidSpeechExecuted: (@MainActor @Sendable (String, Double) -> Void)?

    enum FastCUBackend: Sendable {
        case localLoopback(baseURL: URL, token: String)
        case pairedHostRelay(baseURL: URL, pairingKey: String)
    }

    private static let pilotLogLock = NSLock()
    static func logPilot(_ message: String) {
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
        cfg.timeoutIntervalForRequest = 3.0
        cfg.timeoutIntervalForResource = 3.5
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

    func resolvedBackend(hostBaseURL: URL?, hostPairingKey: String?) -> FastCUBackend? {
        if let local = Self.configuredLoopbackEndpoint() {
            return .localLoopback(baseURL: local.baseURL, token: local.token)
        }
        guard let base = hostBaseURL,
              DesktopRemoteOriginValidator.isAllowed(base),
              let key = hostPairingKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return nil
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let coolingDown = lock.withLock { nowUptime < serviceUnavailableUntilUptime }
        guard !coolingDown else { return nil }
        return .pairedHostRelay(baseURL: base, pairingKey: key)
    }

    func isAvailable(hostBaseURL: URL?, hostPairingKey: String?) -> Bool {
        resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) != nil
    }

    func invalidateScreenCache() {
        lock.withLock { cachedScreen = nil }
    }

    func resetUtteranceCursor() {
        lock.withLock {
            activeUtterancePrefixWords = []
            consumedWordCount = 0
            midSpeechSummaries = []
            pendingTranscript = nil
        }
    }

    // MARK: - Stage 1: Streaming Mid-Speech Entry (`onLiveTranscript`, ~80–120 ms cadence)

    /// Called on every live partial word from `RealtimeVoiceEngine.onLiveTranscript`.
    /// Runs Rule 0 (`0 ms` instant app open) + async Stage 2 (`~5 ms`) -> Stage 3 (`~40 ms`) mid-speech firing!
    func handleStreamingTranscript(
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

        // Compute remaining unconsumed words; if Apple STT revised the beginning of the sentence
        // completely (new utterance started without reset), reset consumedWordCount cleanly.
        let remainingWords: [String] = lock.withLock {
            if words.count < consumedWordCount {
                consumedWordCount = 0
                midSpeechSummaries = []
            } else if consumedWordCount > 0 && activeUtterancePrefixWords.count >= consumedWordCount {
                let oldPrefix = activeUtterancePrefixWords.prefix(consumedWordCount).map {
                    $0.lowercased().trimmingCharacters(in: .punctuationCharacters)
                }
                let newPrefix = words.prefix(consumedWordCount).map {
                    $0.lowercased().trimmingCharacters(in: .punctuationCharacters)
                }
                if oldPrefix != newPrefix {
                    // STT started a brand new utterance
                    consumedWordCount = 0
                    midSpeechSummaries = []
                }
            }
            activeUtterancePrefixWords = words
            return Array(words.dropFirst(consumedWordCount))
        }

        guard !remainingWords.isEmpty else { return }
        let remainingText = remainingWords.joined(separator: " ")

        // Never run mid-speech execution on clear conversational questions ("how do I...", "why did...")
        if DesktopTranscriptGuard.shouldBypassDirectlyToFrontier(remainingText) {
            return
        }

        // Queue with 1-in-flight + 1-waiting discipline (exact OpenDive WhenbigPolicy!)
        let shouldLaunch: Bool = lock.withLock {
            if stepInFlight {
                pendingTranscript = rawText
                return false
            }
            stepInFlight = true
            pendingTranscript = nil
            return true
        }
        guard shouldLaunch else { return }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.processStreamingLoop(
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
    }

    private func processStreamingLoop(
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
        while let raw = currentText {
            if isStillArmed(), !DesktopAXInspector.isSecureEventInputActive() {
                await evaluateOneStreamingStep(
                    rawText: raw,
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
                if let next = pendingTranscript {
                    pendingTranscript = nil
                    return next
                }
                stepInFlight = false
                return nil
            }
        }
    }

    private func evaluateOneStreamingStep(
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
        let (consumed, remainingWords): (Int, [String]) = lock.withLock {
            let c = min(consumedWordCount, allWords.count)
            return (c, Array(allWords.dropFirst(c)))
        }
        guard !remainingWords.isEmpty else { return }
        let remainingText = remainingWords.joined(separator: " ")

        // Rule 0 (0 ms): Instant app switch on "[and] open <safe app>" BEFORE any network call!
        let installedApps = await MainActor.run { DesktopInstalledAppScanner.shared.snapshot() }
        if let appHit = DesktopAppFastPath.matchInstalled(words: remainingText, apps: installedApps) {
            let ok = await self.launchSafeApp(appHit.app)
            if ok {
                let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                let summary = "Opened \(appHit.app.name)"
                lock.withLock {
                    consumedWordCount = consumed + appHit.consumedWords
                    midSpeechSummaries.append(summary)
                    cachedScreen = nil
                }
                if let cb = onMidSpeechExecuted {
                    await cb(summary, elapsed)
                }
                // Let the newly activated app settle briefly so any trailing words ("and go to the last tab")
                // capture the new app's fresh AX + menu context!
                try? await Task.sleep(nanoseconds: 140_000_000)
                return
            }
        }

        guard let backend = resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) else {
            return
        }

        // Need at least 2 words for Stage 2/3 mid-speech firing (avoids misfiring on single ambiguous word like "open")
        guard remainingWords.count >= 2 else {
            // Still pre-warm the screen on word 1 so Stage 2 cache is hot by word 2!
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
              let resp = await queryStep(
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

        // Hold free-text routes until end-of-speech!
        guard !cand.takesFreeText else { return }
        // HARD LIMIT: NEVER auto-execute `.final` tier (Delete / Send / Pay / Quit / Empty Bin) mid-speech!
        guard cand.tier != .final else { return }

        guard isStillArmed(), !DesktopAXInspector.isSecureEventInputActive() else { return }
        let execResult = await executeCandidate(
            cand,
            utterance: remainingText,
            screen: screen,
            executor: executor,
            selfImmunity: selfImmunity
        )
        switch execResult {
        case .executed(let summary):
            let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            Self.logPilot("mid_exec app=\(screen.appName) words=\(remainingText) action=\(actionId) p=\(String(format: "%.2f", resp.confidence)) -> OK(\(summary)) \(Int(elapsed))ms")
            lock.withLock {
                consumedWordCount = allWords.count
                midSpeechSummaries.append(summary)
                cachedScreen = nil
            }
            if let cb = onMidSpeechExecuted {
                await cb(summary, elapsed)
            }
        case .requiresApproval(let reason):
            Self.logPilot("mid_approval app=\(screen.appName) words=\(remainingText) action=\(actionId) reason=\(reason)")
        case .failed(let reason):
            Self.logPilot("mid_exec_fail app=\(screen.appName) words=\(remainingText) action=\(actionId) reason=\(reason)")
        }
    }

    // MARK: - End-of-Speech Commit (`onCommitTranscript`, `endHere = true`)

    func handleCommittedUtterance(
        _ rawText: String,
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        deviceId: String,
        selfImmunity: DesktopSelfImmunitySnapshot,
        hostBaseURL: URL?,
        hostPairingKey: String?,
        isContextStillCurrent: @escaping @Sendable () -> Bool = { true }
    ) async -> DesktopFastCUOutcome {
        let t0 = CFAbsoluteTimeGetCurrent()
        let allWords = tokenizeWords(rawText)

        // Wait briefly if a mid-speech step is actively finishing (max 120 ms) so we never double-execute!
        for _ in 0..<8 {
            let busy = lock.withLock { stepInFlight }
            if !busy { break }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }

        let (priorSummaries, remainingWords): ([String], [String]) = lock.withLock {
            let c = min(consumedWordCount, allWords.count)
            let rem = Array(allWords.dropFirst(c))
            let summaries = midSpeechSummaries
            // Reset cursor for next utterance!
            activeUtterancePrefixWords = []
            consumedWordCount = 0
            midSpeechSummaries = []
            pendingTranscript = nil
            return (summaries, rem)
        }

        let remainingText = remainingWords.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)

        // If everything was ALREADY executed mid-speech, we're done with ZERO frontier latency!
        if remainingText.isEmpty {
            if !priorSummaries.isEmpty {
                return .alreadyExecutedMidSpeech(summary: priorSummaries.joined(separator: " → "))
            }
            return .abstainedNone
        }

        // If only a trailing pleasantry remained after a mid-speech fire ("please", "thanks", "now") -> done!
        let trailingOnly: Set<String> = ["please", "thanks", "thank", "you", "now", "okay", "ok", "alright", "and", "then"]
        if !priorSummaries.isEmpty && remainingWords.allSatisfy({ trailingOnly.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }) {
            return .alreadyExecutedMidSpeech(summary: priorSummaries.joined(separator: " → "))
        }

        guard isContextStillCurrent(), !Task.isCancelled else { return .abstainedNone }
        guard !DesktopAXInspector.isSecureEventInputActive() else {
            invalidateScreenCache()
            return .handoffToFrontier(remainder: remainingText, reason: "secure_input_active")
        }
        if DesktopTranscriptGuard.shouldBypassDirectlyToFrontier(remainingText) {
            return .handoffToFrontier(remainder: remainingText, reason: "conversational_bypass")
        }

        // Rule 0 (0 ms) check at commit too
        let installedApps = await MainActor.run { DesktopInstalledAppScanner.shared.snapshot() }
        if let appHit = DesktopAppFastPath.matchInstalled(words: remainingText, apps: installedApps),
           appHit.consumedWords >= remainingWords.count {
            let ok = await self.launchSafeApp(appHit.app)
            if ok {
                invalidateScreenCache()
                let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                return .executed(summary: "Opened \(appHit.app.name)", elapsedMs: elapsed, stage: "rule0_app")
            }
        }

        guard let backend = resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) else {
            return .handoffToFrontier(remainder: remainingText, reason: "fastcu_unconfigured")
        }

        guard let screen = await ensureFreshScreen(
            backend: backend,
            inspector: inspector,
            deviceId: deviceId,
            installedApps: installedApps
        ) else {
            return .handoffToFrontier(remainder: remainingText, reason: "no_safe_target_app")
        }

        guard let resp = await queryStep(
            backend: backend,
            screen: screen,
            words: remainingText,
            endHere: true,
            profile: "balanced"
        ) else {
            return .handoffToFrontier(remainder: remainingText, reason: "fastcu_unreachable")
        }

        let actionId = resp.action
        if actionId == DesktopFastSpecials.none {
            if !priorSummaries.isEmpty {
                return .alreadyExecutedMidSpeech(summary: priorSummaries.joined(separator: " → "))
            }
            return .abstainedNone
        }
        if actionId == DesktopFastSpecials.handOff || actionId == DesktopFastSpecials.notYet {
            return .handoffToFrontier(remainder: remainingText, reason: "valen_handoff")
        }
        guard let cand = screen.candidatesById[actionId] else {
            return .handoffToFrontier(remainder: remainingText, reason: "unknown_candidate")
        }

        // HARD LIMIT (`AGENTS.md`): `.final` tier destructive/outbound actions ALWAYS require Touch ID / explicit confirmation!
        if cand.tier == .final {
            return .requiresApproval(reason: "High-consequence action \"\(cand.title)\" requires explicit confirmation.")
        }

        guard isContextStillCurrent(), !DesktopAXInspector.isSecureEventInputActive() else {
            return .abstainedNone
        }

        let execResult = await executeCandidate(
            cand,
            utterance: remainingText,
            screen: screen,
            executor: executor,
            selfImmunity: selfImmunity
        )
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        switch execResult {
        case .executed(let summary):
            invalidateScreenCache()
            let fullSummary = priorSummaries.isEmpty ? summary : (priorSummaries + [summary]).joined(separator: " → ")
            Self.logPilot("commit_exec app=\(screen.appName) words=\(remainingText) action=\(actionId) p=\(String(format: "%.2f", resp.confidence)) -> OK(\(fullSummary)) \(Int(elapsed))ms")
            return .executed(summary: fullSummary, elapsedMs: elapsed, stage: resp.stage)
        case .requiresApproval(let reason):
            Self.logPilot("commit_approval app=\(screen.appName) words=\(remainingText) action=\(actionId) reason=\(reason)")
            return .requiresApproval(reason: reason)
        case .failed(let reason):
            Self.logPilot("commit_exec_fail app=\(screen.appName) words=\(remainingText) action=\(actionId) reason=\(reason)")
            return .handoffToFrontier(remainder: remainingText, reason: reason)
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

        let now = ProcessInfo.processInfo.systemUptime
        if let cached = lock.withLock({ cachedScreen }),
           cached.pid == target.pid,
           (now - cached.capturedUptime) <= 2.5 {
            return cached
        }

        let winId = DesktopAXInspector.resolveAuthoritativeWindowID(pid: target.pid)
        let elements: [DesktopElementInfo]
        if let observed = try? await inspector.observeAsync(
            grantId: "fastcu-\(target.pid)",
            pid: target.pid,
            windowId: winId,
            deviceId: deviceId,
            bundleId: target.bundleId,
            appName: target.appName,
            scaleFactor: 2.0,
            maxElements: 220
        ) {
            elements = observed.elements
        } else {
            elements = []
        }

        let menus = DesktopMenuBarInspector.captureMenuBar(pid: target.pid, maxItems: 80)
        let candidates = DesktopFastCandidateCatalog.buildCandidates(
            appName: target.appName,
            bundleId: target.bundleId,
            elements: elements,
            menus: menus,
            installedApps: installedApps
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
            pid: target.pid,
            appName: target.appName,
            bundleId: target.bundleId,
            needsActivation: target.needsActivation,
            elementsByRef: Dictionary(uniqueKeysWithValues: elements.map { ($0.n, $0) }),
            candidates: candidates,
            candidatesById: Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) }),
            installedApps: installedApps,
            capturedUptime: ProcessInfo.processInfo.systemUptime,
            registeredOnServer: false
        )

        // Proactively register the screen on Mac Studio so Stage 2 BiencWhen caches all candidate vectors!
        let registered = await registerScreenOnServer(backend: backend, screen: snap)
        snap.registeredOnServer = registered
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
            guard layer == 0,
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

    // MARK: - HTTP Client (Loopback / Tailscale Paired Relay)

    private struct StepResponse {
        let action: String
        let stage: String
        let confidence: Double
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
            req.timeoutInterval = 3.0
            return req

        case .pairedHostRelay(let base, let pairingKey):
            guard DesktopRemoteOriginValidator.isAllowed(base) else { return nil }
            let url = base.appendingPathComponent("api/desktop/fast-cu/\(path)")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(pairingKey, forHTTPHeaderField: "x-superspace-key")
            req.httpBody = payload
            req.timeoutInterval = 3.5
            return req
        }
    }

    private func registerScreenOnServer(backend: FastCUBackend, screen: DesktopFastCUScreenSnapshot) async -> Bool {
        let body: [String: Any] = [
            "screenId": screen.screenId,
            "appName": screen.appName,
            "candidates": encodeCandidatesJSON(screen.candidates)
        ]
        guard let req = makeRequest(backend: backend, path: "screen", body: body) else { return false }
        do {
            let (_, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return false }
            if http.statusCode == 503 {
                lock.withLock { serviceUnavailableUntilUptime = ProcessInfo.processInfo.systemUptime + 20.0 }
                return false
            }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    private func queryStep(
        backend: FastCUBackend,
        screen: DesktopFastCUScreenSnapshot,
        words: String,
        endHere: Bool,
        profile: String
    ) async -> StepResponse? {
        var body: [String: Any] = [
            "screenId": screen.screenId,
            "appName": screen.appName,
            "words": words,
            "endHere": endHere,
            "profile": profile
        ]
        if !screen.registeredOnServer {
            body["candidates"] = encodeCandidatesJSON(screen.candidates)
        }
        guard let req = makeRequest(backend: backend, path: "step", body: body) else { return nil }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 503 {
                lock.withLock { serviceUnavailableUntilUptime = ProcessInfo.processInfo.systemUptime + 20.0 }
                return nil
            }
            guard (200..<300).contains(http.statusCode),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let action = json["action"] as? String else {
                return nil
            }
            let stage = (json["stage"] as? String) ?? "valen_2b"
            let conf = (json["confidence"] as? Double) ?? 0.0
            return StepResponse(action: action, stage: stage, confidence: conf)
        } catch {
            return nil
        }
    }

    // MARK: - Native Execution (`AXPress`-first, MenuBar, Tabs, System, Apps, Routes)

    struct AudioChunkResponse: Sendable {
        let text: String
        let pendingText: String
        let guess: String
        let action: String
        let stage: String
        let firedMid: Bool
        let confidence: Double
        let earlybirdMs: Double
        let biencMs: Double
        let valenMs: Double
        let totalMs: Double
    }

    func sendAudioChunk(
        backend: FastCUBackend,
        sessionId: String,
        screen: DesktopFastCUScreenSnapshot?,
        pcm16Data: Data,
        endOfUtterance: Bool,
        reset: Bool = false,
        profile: String = "balanced"
    ) async -> AudioChunkResponse? {
        var body: [String: Any] = [
            "sessionId": sessionId,
            "endOfUtterance": endOfUtterance,
            "reset": reset,
            "profile": profile
        ]
        if let screen {
            body["screenId"] = screen.screenId
            body["appName"] = screen.appName
            if !screen.registeredOnServer {
                body["candidates"] = encodeCandidatesJSON(screen.candidates)
            }
        }
        if !pcm16Data.isEmpty {
            body["pcm16Base64"] = pcm16Data.base64EncodedString()
        }
        guard let req = makeRequest(backend: backend, path: "audio", body: body) else { return nil }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 503 {
                lock.withLock { serviceUnavailableUntilUptime = ProcessInfo.processInfo.systemUptime + 15.0 }
                return nil
            }
            guard (200..<300).contains(http.statusCode),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return nil
            }
            return AudioChunkResponse(
                text: (json["text"] as? String) ?? "",
                pendingText: (json["pendingText"] as? String) ?? "",
                guess: (json["guess"] as? String) ?? "",
                action: (json["action"] as? String) ?? "@not_yet",
                stage: (json["stage"] as? String) ?? "earlybird_only",
                firedMid: (json["firedMid"] as? Bool) ?? false,
                confidence: (json["confidence"] as? Double) ?? 0.0,
                earlybirdMs: (json["earlybirdMs"] as? Double) ?? 0.0,
                biencMs: (json["biencMs"] as? Double) ?? 0.0,
                valenMs: (json["valenMs"] as? Double) ?? 0.0,
                totalMs: (json["totalMs"] as? Double) ?? 0.0
            )
        } catch {
            return nil
        }
    }

    enum ExecResult: Sendable {
        case executed(String)
        case requiresApproval(String)
        case failed(String)
    }

    func executeCandidate(
        _ cand: DesktopFastCandidate,
        utterance: String,
        screen: DesktopFastCUScreenSnapshot,
        executor: DesktopActionExecutor,
        selfImmunity: DesktopSelfImmunitySnapshot
    ) async -> ExecResult {
        if cand.tier == .final {
            return .requiresApproval("Action \"\(cand.title)\" requires explicit confirmation.")
        }
        let syntheticTag = executor.activeSyntheticEventTag
        executor.interruptGuard?.syncSyntheticEventTag(syntheticTag)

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
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)) != nil else {
                return .failed("target_unsafe")
            }
            // Direct AXPress on menu item — zero mouse hijack!
            if DesktopMenuBarInspector.pressMenuItem(pid: screen.pid, path: path) {
                return .executed(path.last ?? cand.title)
            }
            // Fallback to its shortcut if AXPress didn't trigger
            if let sc = cand.shortcut, postTaggedShortcut(sc, tag: syntheticTag) {
                return .executed(path.last ?? cand.title)
            }
            return .failed("menu_press_failed")

        case .element:
            if screen.needsActivation {
                await activateApp(pid: screen.pid)
            }
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: false)) != nil else {
                return .failed("target_unsafe")
            }
            // 1. AXPress-first (exact OpenDive hands.py pattern: zero cursor hijack!)
            if DesktopMenuBarInspector.pressElementDirectly(pid: screen.pid, title: cand.title, role: cand.role) {
                return .executed("Clicked \(cand.title)")
            }
            // 2. Fallback to tagged coordinate click on verified bounding box
            guard let ref = cand.elementRef, let el = screen.elementsByRef[ref] else {
                return .failed("element_not_found")
            }
            let clickPt = CGPoint(x: el.x + el.w * 0.5, y: el.y + el.h * 0.5)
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
            executor.interruptGuard?.recordSyntheticPointerLocation(clickPt)
            let ok = await postTaggedClick(at: clickPt, tag: syntheticTag)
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
            // Prefer direct AXTabButton/AXTabGroup tab selection (works in Safari even when ⌘1..⌘9 open Favorites!)
            if DesktopMenuBarInspector.selectBrowserTab(pid: screen.pid, tabId: cand.id) {
                return .executed(cand.title)
            }
            guard let sc = cand.shortcut else { return .failed("missing_tab_shortcut") }
            return postTaggedShortcut(sc, tag: syntheticTag)
                ? .executed(cand.title)
                : .failed("shortcut_failed")

        case .system:
            return await executeSystemAction(cand, screen: screen, executor: executor, selfImmunity: selfImmunity, tag: syntheticTag)

        case .route:
            return await executeRoute(cand, utterance: utterance, screen: screen, executor: executor, tag: syntheticTag)
        }
    }

    private func executeSystemAction(
        _ cand: DesktopFastCandidate,
        screen: DesktopFastCUScreenSnapshot,
        executor: DesktopActionExecutor,
        selfImmunity: DesktopSelfImmunitySnapshot,
        tag: Int64
    ) async -> ExecResult {
        switch cand.id {
        case "sys:cursor_center":
            let center: CGPoint = await MainActor.run {
                let frame = (NSScreen.main ?? NSScreen.screens.first)?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
                return CGPoint(x: frame.midX, y: frame.midY)
            }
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
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: false)) != nil else {
                return .failed("target_unsafe")
            }
            let dy: Int32 = (cand.id == "sys:scroll_down") ? -420 : 420
            guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else {
                return .failed("scroll_failed")
            }
            ev.setIntegerValueField(.eventSourceUserData, value: tag)
            ev.post(tap: .cghidEventTap)
            return .executed(cand.id == "sys:scroll_down" ? "Scrolled down" : "Scrolled up")

        case "sys:volume_up":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_SOUND_UP) }
            return .executed("Volume up")
        case "sys:volume_down":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_SOUND_DOWN) }
            return .executed("Volume down")
        case "sys:mute":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_MUTE) }
            return .executed("Toggled mute")
        case "sys:brightness_up":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_BRIGHTNESS_UP) }
            return .executed("Brightness up")
        case "sys:brightness_down":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_BRIGHTNESS_DOWN) }
            return .executed("Brightness down")
        case "sys:play_pause":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_PLAY) }
            return .executed("Play / Pause")
        case "sys:next_track":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_NEXT) }
            return .executed("Next track")
        case "sys:previous_track":
            await MainActor.run { self.postMediaKey(NX_KEYTYPE_PREVIOUS) }
            return .executed("Previous track")

        case "sys:dark_mode":
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode"]
            try? proc.run()
            return .executed("Toggled dark mode")

        case "sys:mission_control":
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-a", "Mission Control"]
            try? proc.run()
            return .executed("Mission Control")

        case "sys:spotlight":
            return postTaggedKey(keyCode: CGKeyCode(kVK_Space), flags: .maskCommand, tag: tag)
                ? .executed("Spotlight")
                : .failed("spotlight_failed")

        case "sys:switch_app":
            return postTaggedKey(keyCode: CGKeyCode(kVK_Tab), flags: .maskCommand, tag: tag)
                ? .executed("Switched app")
                : .failed("switch_app_failed")

        default:
            if let sc = cand.shortcut {
                if screen.needsActivation { await activateApp(pid: screen.pid) }
                guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)) != nil else {
                    return .failed("target_unsafe")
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
        tag: Int64
    ) async -> ExecResult {
        switch cand.id {
        case "route:page.search":
            guard let query = DesktopRouteSlotExtractor.extractQuery(forRoute: cand.id, utterance: utterance) else {
                return .failed("empty_search_query")
            }
            if screen.needsActivation { await activateApp(pid: screen.pid) }
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)) != nil else {
                return .failed("target_unsafe")
            }
            guard postTaggedShortcut("cmd+f", tag: tag) else { return .failed("cmd_f_failed") }
            try? await Task.sleep(nanoseconds: 70_000_000)
            guard postTaggedText(query, tag: tag) else { return .failed("type_failed") }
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
                  let url = URL(string: urlStr) else {
                return .failed("invalid_url")
            }
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            return opened ? .executed("Opened \(url.host ?? url.absoluteString)") : .failed("open_url_failed")

        case "route:type":
            guard let text = DesktopRouteSlotExtractor.extractQuery(forRoute: cand.id, utterance: utterance) else {
                return .failed("empty_dictation")
            }
            if screen.needsActivation { await activateApp(pid: screen.pid) }
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: screen.pid, forKeyboard: true)) != nil else {
                return .failed("target_unsafe")
            }
            return postTaggedText(text, tag: tag)
                ? .executed("Typed \"\(text.prefix(32))\"")
                : .failed("type_failed")

        default:
            return .failed("unknown_route")
        }
    }

    // MARK: - Low-Level Safe Input & Media Key Helpers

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
        // Poll briefly until macOS finishes foreground activation (avoids false self_immunity_blocked!)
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
        // On macOS 14/15/27, `NSRunningApplication.activate()` from a non-active floating pill is
        // silently ignored by cooperative activation. `NSWorkspace.shared.openApplication(at:)`
        // reliably foregrounds BOTH running and closed apps (including Cryptex Safari.app!) and
        // reopens a window if all windows were closed.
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
                // Poll briefly (up to 300ms) for macOS window server to finish foregrounding
                for _ in 0..<15 {
                    let frontBid: String? = await MainActor.run {
                        DesktopAXInspector.resolveFrontmostApplication()?.bundleId?.lowercased()
                    }
                    if frontBid == wantBid { break }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                return true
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
    private func postMediaKey(_ keyType: Int32) {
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
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    private func postTaggedClick(at pt: CGPoint, tag: Int64) async -> Bool {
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
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 22_000_000)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postTaggedKey(keyCode: CGKeyCode, flags: CGEventFlags, tag: Int64) -> Bool {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: tag)
        up.setIntegerValueField(.eventSourceUserData, value: tag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postTaggedText(_ text: String, tag: Int64) -> Bool {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return false }
        var idx = 0
        while idx < utf16.count {
            let chunk = Array(utf16[idx..<min(idx + 18, utf16.count)])
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                return false
            }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            down.setIntegerValueField(.eventSourceUserData, value: tag)
            up.setIntegerValueField(.eventSourceUserData, value: tag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            idx += chunk.count
        }
        return true
    }

    private func postTaggedShortcut(_ raw: String, tag: Int64) -> Bool {
        let parts = raw.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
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
            "plus": kVK_ANSI_Equal, "=": kVK_ANSI_Equal, "minus": kVK_ANSI_Minus, "-": kVK_ANSI_Minus,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
            "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
            "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9, "0": kVK_ANSI_0,
            "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape, "space": kVK_Space,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow
        ]
        guard let code = keyMap[keyPart] else { return false }
        return postTaggedKey(keyCode: CGKeyCode(code), flags: flags, tag: tag)
    }

    private func tokenizeWords(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
}
