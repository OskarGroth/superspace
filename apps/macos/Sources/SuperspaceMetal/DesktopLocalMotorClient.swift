import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import SuperspaceCore

/// Result of routing a voice utterance through the opt-in local Metal fast-motor (`Qwen3.5-4B-Q4_K_M`
/// streaming Stardive 1-line DSL via authenticated loopback `llama-server`).
enum DesktopLocalMotorRouteOutcome: Sendable {
    /// All permitted local action(s) executed immediately on the Mac.
    case executed(summary: String, elapsedMs: Double)
    /// One or more steps executed, but the batch stopped early (failed prerequisite, `ScreenTrust`
    /// truncation, or abort/yield) — surfaced honestly instead of claiming full completion.
    case partialExecuted(summary: String, remainingNote: String, elapsedMs: Double)
    /// Destructive/committing action caught by `DesktopLocalRiskGate` — must escalate to Touch ID / host approval!
    case requiresApproval(reason: String)
    /// Room chatter or incomplete fragment — silently ignored (0 frontier turns!).
    case abstainedNone
    /// Complex multi-step task or unavailable local motor — proceed normally to BYOS frontier session.
    case handoffToFrontier(reason: String)
}

/// Rejects ALL HTTP redirects on the loopback fast-motor client so prompts/AX trees never leave loopback.
private final class LocalMotorNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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

/// Opt-in, strictly loopback-only, bearer-authenticated local Metal fast-motor client for Superspace.
///
/// Activated ONLY when both `SUPERSPACE_LOCAL_CUA_URL` (validated by `DesktopLoopbackURLValidator`)
/// and `SUPERSPACE_LOCAL_CUA_TOKEN` (non-empty bearer token) are configured.
///
/// Safety invariants (`AGENTS.md` Hard Limits):
/// - Fail-closed on `IsSecureEventInputEnabled()`, Superspace own PID, and `DesktopTargetDenylist`.
/// - Every proposed action passes `DesktopActionLineParser` → `DesktopScreenTrust` → `DesktopLocalRiskGate`.
/// - Destructive/committing actions NEVER auto-execute (return `.requiresApproval` for Touch ID / host gate).
/// - All synthetic input events are tagged with `executor.activeSyntheticEventTag` so `DesktopInterruptGuard`
///   physical-yield and double-Esc emergency stop remain 100% effective.
final class DesktopLocalMotorClient: @unchecked Sendable {
    private let session: URLSession
    private let redirectDelegate: LocalMotorNoRedirectDelegate
    let glanceCache = DesktopGlanceCache()
    private let glanceInFlightLock = NSLock()
    private var glanceInFlight = false
    private let hostBackoffLock = NSLock()
    private var hostMotorUnavailableUntilUptime: TimeInterval = 0

    enum MotorBackend: Sendable {
        case localLoopback(url: URL, token: String)
        case pairedHostRelay(url: URL, pairingKey: String)
    }

    init() {
        let del = LocalMotorNoRedirectDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.5
        cfg.timeoutIntervalForResource = 3.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieAcceptPolicy = .never
        self.redirectDelegate = del
        self.session = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Returns validated `(endpointURL, bearerToken)` when the opt-in local fast motor is configured.
    static func configuredEndpoint() -> (url: URL, token: String)? {
        let env = ProcessInfo.processInfo.environment
        guard let rawURL = env["SUPERSPACE_LOCAL_CUA_URL"],
              let validURL = DesktopLoopbackURLValidator.validate(rawURL),
              let rawToken = env["SUPERSPACE_LOCAL_CUA_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawToken.isEmpty else {
            return nil
        }
        return (validURL, rawToken)
    }

    /// Resolves either a local loopback motor (`SUPERSPACE_LOCAL_CUA_URL` + `TOKEN`) or the
    /// connected paired Superspace host's private `/api/desktop/fast-motor` endpoint (localhost or
    /// Tailscale Serve only — enabling an MBP to use the Mac Studio's M5 Max Metal GPU seamlessly!).
    func resolvedBackend(hostBaseURL: URL?, hostPairingKey: String?) -> MotorBackend? {
        if let local = Self.configuredEndpoint() {
            return .localLoopback(url: local.url, token: local.token)
        }
        guard let base = hostBaseURL,
              DesktopRemoteOriginValidator.isAllowed(base),
              let key = hostPairingKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return nil
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let coolingDown: Bool = hostBackoffLock.withLock {
            nowUptime < hostMotorUnavailableUntilUptime
        }
        guard !coolingDown else { return nil }
        let relayURL = base.appendingPathComponent("api/desktop/fast-motor")
        return .pairedHostRelay(url: relayURL, pairingKey: key)
    }

    var isEnabled: Bool {
        Self.configuredEndpoint() != nil
    }

    func isAvailable(hostBaseURL: URL?, hostPairingKey: String?) -> Bool {
        resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) != nil
    }

    /// Resolves the target desktop app for fast local CUA:
    /// - If a non-Superspace app is frontmost, returns it directly (`needsActivation: false`).
    /// - If Superspace itself is frontmost (e.g. user clicked the floating Ambient Pill or pressed
    ///   Space on the HUD), resolves the topmost visible normal app window directly behind the HUD
    ///   (`kCGWindowLayer == 0`, `ownerPID != ownPid`, >= 200×120) so desktop voice commands target
    ///   Safari/Chrome/Notes right behind the pill in ~200 ms instead of falling back to 10s Codex!
    private static func resolveTargetApp(ownPid: Int32) -> (pid: Int32, appName: String, bundleId: String?, needsActivation: Bool)? {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier > 0,
           front.processIdentifier != ownPid {
            return (
                pid: front.processIdentifier,
                appName: front.localizedName ?? "Desktop",
                bundleId: front.bundleIdentifier,
                needsActivation: false
            )
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in list {
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            guard let ownerPid = w[kCGWindowOwnerPID as String] as? Int32,
                  ownerPid > 0,
                  ownerPid != ownPid else { continue }
            guard let bounds = w[kCGWindowBounds as String] as? [String: Any],
                  let bw = bounds["Width"] as? Double,
                  let bh = bounds["Height"] as? Double,
                  bw >= 200, bh >= 120 else { continue }
            guard let app = NSRunningApplication(processIdentifier: ownerPid),
                  app.activationPolicy == .regular else { continue }
            let name = app.localizedName ?? (w[kCGWindowOwnerName as String] as? String) ?? "App"
            let bid = app.bundleIdentifier
            // Skip permanently denied apps when scanning behind the HUD.
            if DesktopTargetDenylist.isDenied(bundleId: bid, appName: name) { continue }
            return (pid: ownerPid, appName: name, bundleId: bid, needsActivation: true)
        }
        return nil
    }

    /// Idle speculative `Glance`: pre-captures the frontmost (or behind-HUD) safe app's live AX tree
    /// on the first `volatile` partial speech word so observation latency drops to ~0 ms at commit.
    func triggerSpeculativeGlanceIfIdle(
        inspector: DesktopAXInspector,
        deviceId: String,
        hostBaseURL: URL? = nil,
        hostPairingKey: String? = nil
    ) {
        guard isAvailable(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) else { return }
        guard !DesktopAXInspector.isSecureEventInputActive() else {
            glanceCache.invalidate()
            return
        }
        let ownPid = ProcessInfo.processInfo.processIdentifier
        guard let target = Self.resolveTargetApp(ownPid: ownPid) else { return }
        let pid = target.pid
        guard !DesktopTargetDenylist.isDenied(bundleId: target.bundleId, appName: target.appName) else {
            glanceCache.invalidate()
            return
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if glanceCache.freshSnapshot(forPid: pid, nowUptime: nowUptime) != nil {
            return
        }
        let shouldStart: Bool = glanceInFlightLock.withLock {
            if glanceInFlight { return false }
            glanceInFlight = true
            return true
        }
        guard shouldStart else { return }

        let appName = target.appName
        let bundleId = target.bundleId
        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                self?.glanceInFlightLock.withLock {
                    self?.glanceInFlight = false
                }
            }
            guard let self else { return }
            guard !DesktopAXInspector.isSecureEventInputActive() else {
                self.glanceCache.invalidate()
                return
            }
            let winId = DesktopAXInspector.resolveAuthoritativeWindowID(pid: pid)
            guard let observed = try? await inspector.observeAsync(
                grantId: "local-glance-\(pid)",
                pid: pid,
                windowId: winId,
                deviceId: deviceId,
                bundleId: bundleId,
                appName: appName,
                scaleFactor: 2.0,
                maxElements: 300
            ) else {
                return
            }
            let snap = DesktopGlanceSnapshot(
                pid: pid,
                appName: appName,
                bundleId: bundleId,
                windowId: observed.fence.windowId,
                frameId: observed.fence.frameId,
                elements: observed.elements,
                finishedUptime: ProcessInfo.processInfo.systemUptime
            )
            self.glanceCache.store(snap)
        }
    }

    /// Evaluates a committed voice utterance against the frontmost safe app using the authenticated
    /// local Metal fast motor, enforcing `DesktopScreenTrust`, `DesktopLocalRiskGate`,
    /// `DesktopTargetDenylist`, and continuous utterance freshness (`isContextStillCurrent`).
    func routeAndExecute(
        utterance: String,
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        deviceId: String,
        selfImmunity: DesktopSelfImmunitySnapshot,
        hostBaseURL: URL? = nil,
        hostPairingKey: String? = nil,
        isContextStillCurrent: @escaping @Sendable () -> Bool = { true }
    ) async -> DesktopLocalMotorRouteOutcome {
        let startMs = Date().timeIntervalSince1970 * 1000.0
        guard isContextStillCurrent(), !Task.isCancelled else {
            return .abstainedNone
        }
        guard let backend = resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) else {
            return .handoffToFrontier(reason: "local_motor_unconfigured")
        }
        guard !DesktopAXInspector.isSecureEventInputActive() else {
            glanceCache.invalidate()
            return .handoffToFrontier(reason: "secure_input_active")
        }
        // NOTE: Do NOT swallow committed Voice Mode utterances via `isIncompleteFragment`!
        // SpeechAnalyzer already waited for end-of-utterance silence; anything that isn't a clear
        // desktop action MUST hand off to Ari instead of making Ari go dead silent.
        if DesktopTranscriptGuard.shouldBypassDirectlyToFrontier(utterance) {
            return .handoffToFrontier(reason: "conversational_bypass")
        }

        // Multi-turn local fast loop (up to 3 turns):
        // - Turn 1 handles single-step & focus->type->enter bursts in ~150-250 ms.
        // - If Turn 1 completes a screen-transitioning step (`truncated == true` or `open <App>`),
        //   briefly settle (150 ms), re-observe the live frontmost safe app, and finish remaining
        //   steps locally in ~0.8-1.4 s total without falling back to a 15s frontier turn!
        let maxTurns = 3
        var completedHistory: [String] = []
        var lastTruncated = false

        for turn in 1...maxTurns {
            guard isContextStillCurrent(), !Task.isCancelled else {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(
                        summary: completedHistory.joined(separator: " → "),
                        remainingNote: "stopped early",
                        elapsedMs: elapsedMs
                    )
                }
                return .abstainedNone
            }
            guard !DesktopAXInspector.isSecureEventInputActive() else {
                glanceCache.invalidate()
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(
                        summary: completedHistory.joined(separator: " → "),
                        remainingNote: "secure input active",
                        elapsedMs: elapsedMs
                    )
                }
                return .handoffToFrontier(reason: "secure_input_active")
            }

            let ownPid = ProcessInfo.processInfo.processIdentifier
            let resolvedTarget = Self.resolveTargetApp(ownPid: ownPid)
            let pid = resolvedTarget?.pid ?? ownPid
            let appName = resolvedTarget?.appName ?? "Desktop"
            let bundleId = resolvedTarget?.bundleId
            let targetNeedsActivation = resolvedTarget?.needsActivation ?? false

            let snapshot: DesktopGlanceSnapshot?
            if pid > 0 && pid != ownPid && !DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) {
                let nowUptime = ProcessInfo.processInfo.systemUptime
                if turn == 1, let cached = glanceCache.freshSnapshot(forPid: pid, nowUptime: nowUptime) {
                    snapshot = cached
                } else {
                    let winId = DesktopAXInspector.resolveAuthoritativeWindowID(pid: pid)
                    if let observed = try? await inspector.observeAsync(
                        grantId: "local-motor-\(pid)",
                        pid: pid,
                        windowId: winId,
                        deviceId: deviceId,
                        bundleId: bundleId,
                        appName: appName,
                        scaleFactor: 2.0,
                        maxElements: 300
                    ) {
                        snapshot = DesktopGlanceSnapshot(
                            pid: pid,
                            appName: appName,
                            bundleId: bundleId,
                            windowId: observed.fence.windowId,
                            frameId: observed.fence.frameId,
                            elements: observed.elements,
                            finishedUptime: ProcessInfo.processInfo.systemUptime
                        )
                    } else {
                        snapshot = nil
                    }
                }
            } else if pid != ownPid {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(summary: completedHistory.joined(separator: " → "), remainingNote: "target denied", elapsedMs: elapsedMs)
                }
                return .handoffToFrontier(reason: "frontmost_target_denied")
            } else {
                // No safe external window behind Superspace — only handle explicit app-launch commands locally.
                let lowUtt = utterance.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let isExplicitAppLaunch = lowUtt.hasPrefix("open ") || lowUtt.hasPrefix("launch ") || lowUtt.hasPrefix("switch to ")
                if !isExplicitAppLaunch && completedHistory.isEmpty {
                    return .handoffToFrontier(reason: "superspace_frontmost_chat")
                }
                snapshot = nil
            }

            let rawElements = snapshot?.elements ?? []
            let shortlisted = DesktopAXShortlister.shortlist(utterance: utterance, elements: rawElements, limit: 28)
            let elementsByRef = Dictionary(uniqueKeysWithValues: shortlisted.map { ($0.n, $0) })

            guard let rawModelText = await queryMotorBackend(
                backend: backend,
                appName: snapshot?.appName ?? appName,
                utterance: utterance,
                shortlisted: shortlisted,
                completedHistory: completedHistory
            ) else {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(summary: completedHistory.joined(separator: " → "), remainingNote: "local motor unavailable", elapsedMs: elapsedMs)
                }
                return .handoffToFrontier(reason: "local_motor_unavailable")
            }

            guard isContextStillCurrent(), !Task.isCancelled else {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(summary: completedHistory.joined(separator: " → "), remainingNote: "stopped early", elapsedMs: elapsedMs)
                }
                return .abstainedNone
            }

            let parsed = DesktopActionLineParser.parseResponse(rawModelText, maxActions: 5)
            guard !parsed.isEmpty else {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(summary: completedHistory.joined(separator: " → "), remainingNote: "next step unclear", elapsedMs: elapsedMs)
                }
                return .handoffToFrontier(reason: "empty_parse")
            }
            if parsed.contains(.handoff) {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(summary: completedHistory.joined(separator: " → "), remainingNote: "remaining work needs frontier", elapsedMs: elapsedMs)
                }
                return .handoffToFrontier(reason: "model_handoff")
            }
            if parsed.allSatisfy({ $0 == .abstain }) {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .executed(summary: completedHistory.joined(separator: " → "), elapsedMs: elapsedMs)
                }
                // On Turn 1 of a committed Voice Mode utterance, NEVER silently swallow speech —
                // hand off cleanly to Ari so Voice Mode never feels dead/unresponsive!
                return .handoffToFrontier(reason: "model_abstained_to_ari")
            }

            let (permitted, screenTrustTruncated) = DesktopScreenTrust.filterPermitted(parsed, elementsByRef: elementsByRef)
            guard !permitted.isEmpty else {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(summary: completedHistory.joined(separator: " → "), remainingNote: "screen changed", elapsedMs: elapsedMs)
                }
                return .handoffToFrontier(reason: "screen_trust_filtered")
            }

            switch DesktopLocalRiskGate.evaluate(utterance: utterance, actions: permitted, elementsByRef: elementsByRef) {
            case .allow:
                break
            case .requireApproval(let reason):
                return .requiresApproval(reason: reason)
            case .rejectInjection(let reason):
                return .handoffToFrontier(reason: reason)
            case .denyTarget(let reason):
                return .handoffToFrontier(reason: reason)
            }

            // If the user triggered the floating Ambient Pill (making Superspace frontmost),
            // bring the resolved target app (e.g. Safari right behind the pill) to the foreground
            // ONLY when we are actually about to execute a verified non-`open` action on it!
            let needsTargetFocus = targetNeedsActivation && pid != ownPid && permitted.contains { act in
                switch act {
                case .tap, .type, .enter, .key, .scroll: return true
                case .open, .confirm, .handoff, .abstain: return false
                }
            }
            if needsTargetFocus,
               !DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName),
               let targetApp = NSRunningApplication(processIdentifier: pid) {
                _ = targetApp.activate()
                for _ in 0..<8 {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
                    try? await Task.sleep(nanoseconds: 15_000_000)
                }
            }

            let batchOutcome: DesktopFastBatchOutcome
            do {
                batchOutcome = try await executor.runSerializedLocalMotor(isStillCurrent: isContextStillCurrent) { ctx in
                    await DesktopFastBatchRunner.execute(
                        permitted: permitted,
                        screenTrustTruncated: screenTrustTruncated,
                        isPermittedToContinue: ctx.isStillPermitted
                    ) { action in
                        await self.dispatchSingleAction(
                            action,
                            executor: executor,
                            elementsByRef: elementsByRef,
                            targetPid: pid,
                            selfImmunity: selfImmunity,
                            syntheticTag: ctx.syntheticTag,
                            isStillPermitted: ctx.isStillPermitted
                        )
                    }
                }
            } catch {
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(summary: completedHistory.joined(separator: " → "), remainingNote: "stopped early", elapsedMs: elapsedMs)
                }
                if !isContextStillCurrent() || Task.isCancelled {
                    return .abstainedNone
                }
                return .handoffToFrontier(reason: "local_executor_blocked")
            }

            switch batchOutcome {
            case .completed(let executedLabels):
                completedHistory.append(contentsOf: executedLabels)
                let openedApp = permitted.contains { if case .open = $0 { return true }; return false }
                // If Turn 1 finished cleanly without ScreenTrust truncation and didn't just launch an app
                // for a compound command, we're done right now!
                if !openedApp || turn == maxTurns {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .executed(summary: completedHistory.joined(separator: " → "), elapsedMs: elapsedMs)
                }
                // App was opened — settle briefly and check if the utterance had follow-up steps inside the app!
                try? await Task.sleep(nanoseconds: 220_000_000)

            case .partial(let executedLabels, let failedIdx, let truncated, let aborted):
                completedHistory.append(contentsOf: executedLabels)
                lastTruncated = truncated
                // If truncated cleanly by ScreenTrust (no failure/abort) and we still have turns left,
                // settle briefly and continue on the updated live screen!
                if truncated && failedIdx == nil && !aborted && turn < maxTurns {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                var notes: [String] = []
                if aborted { notes.append("stopped early") }
                if let idx = failedIdx { notes.append("step \(idx + 1) incomplete") }
                if truncated { notes.append("remaining steps need fresh screen") }
                let remainingNote = notes.isEmpty ? "incomplete batch" : notes.joined(separator: ", ")
                return .partialExecuted(
                    summary: completedHistory.joined(separator: " → "),
                    remainingNote: remainingNote,
                    elapsedMs: elapsedMs
                )

            case .noneExecuted(let reason):
                if !completedHistory.isEmpty {
                    let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
                    return .partialExecuted(summary: completedHistory.joined(separator: " → "), remainingNote: reason, elapsedMs: elapsedMs)
                }
                if !isContextStillCurrent() || Task.isCancelled {
                    return .abstainedNone
                }
                return .handoffToFrontier(reason: reason)
            }
        }

        let elapsedMs = (Date().timeIntervalSince1970 * 1000.0) - startMs
        if lastTruncated {
            return .partialExecuted(
                summary: completedHistory.joined(separator: " → "),
                remainingNote: "max local turns reached",
                elapsedMs: elapsedMs
            )
        }
        return .executed(summary: completedHistory.joined(separator: " → "), elapsedMs: elapsedMs)
    }

    private func dispatchSingleAction(
        _ action: DesktopFastActionLine,
        executor: DesktopActionExecutor,
        elementsByRef: [Int: DesktopElementInfo],
        targetPid: Int32,
        selfImmunity: DesktopSelfImmunitySnapshot,
        syntheticTag: Int64,
        isStillPermitted: () -> Bool
    ) async -> DesktopFastStepResult {
        guard isStillPermitted() else { return .failed }
        switch action {
        case .open(let targetApp):
            guard launchSafeApp(named: targetApp) else { return .failed }
            glanceCache.markDesktopMutated(at: ProcessInfo.processInfo.systemUptime)
            return .completed("Opened \(targetApp)")

        case .tap(let ref):
            guard let el = elementsByRef[ref] else { return .failed }
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: targetPid, forKeyboard: false)) != nil else {
                return .failed
            }
            let pt = CGPoint(x: el.x + el.w * 0.5, y: el.y + el.h * 0.5)
            guard !DesktopSelfImmunity.isPointBlockedBySuperspace(
                pointPt: pt,
                ownPid: selfImmunity.ownPid,
                targetPid: targetPid,
                ambientInteractiveRectsPt: selfImmunity.ambientInteractiveRectsPt,
                approvalCardRectsPt: selfImmunity.approvalCardRectsPt,
                visibleStandardWindowFramePt: selfImmunity.visibleStandardWindowFramePt
            ) else {
                return .failed
            }
            guard await postTaggedClick(at: pt, tag: syntheticTag) else { return .failed }
            glanceCache.markDesktopMutated(at: ProcessInfo.processInfo.systemUptime)
            try? await Task.sleep(nanoseconds: 75_000_000)
            return .completed("Clicked \(el.name)")

        case .type(let text):
            let res = await executor.postTaggedTypingSequenceForLocalMotor(
                text,
                expectedPid: targetPid,
                magicTag: syntheticTag,
                isStillPermitted: isStillPermitted
            )
            if case .completed = res {
                glanceCache.markDesktopMutated(at: ProcessInfo.processInfo.systemUptime)
                try? await Task.sleep(nanoseconds: 35_000_000)
            } else if case .partial = res {
                glanceCache.markDesktopMutated(at: ProcessInfo.processInfo.systemUptime)
            }
            return res

        case .enter:
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: targetPid, forKeyboard: true)) != nil else {
                return .failed
            }
            guard postTaggedKey(keyCode: CGKeyCode(kVK_Return), flags: [], tag: syntheticTag) else { return .failed }
            glanceCache.markDesktopMutated(at: ProcessInfo.processInfo.systemUptime)
            return .completed("Pressed Return")

        case .key(let shortcut):
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: targetPid, forKeyboard: true)) != nil else {
                return .failed
            }
            guard postTaggedShortcut(shortcut, tag: syntheticTag) else { return .failed }
            glanceCache.markDesktopMutated(at: ProcessInfo.processInfo.systemUptime)
            return .completed("Pressed \(shortcut)")

        case .scroll(let dir):
            guard (try? await executor.assertLocalMotorTargetSafe(expectedPid: targetPid, forKeyboard: false)) != nil else {
                return .failed
            }
            guard let cursorPt = CGEvent(source: nil)?.location,
                  !DesktopSelfImmunity.isPointBlockedBySuperspace(
                    pointPt: cursorPt,
                    ownPid: selfImmunity.ownPid,
                    targetPid: targetPid,
                    ambientInteractiveRectsPt: selfImmunity.ambientInteractiveRectsPt,
                    approvalCardRectsPt: selfImmunity.approvalCardRectsPt,
                    visibleStandardWindowFramePt: selfImmunity.visibleStandardWindowFramePt
                  ) else {
                return .failed
            }
            let dy: Int32 = (dir == .down) ? -360 : 360
            guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else {
                return .failed
            }
            ev.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            ev.location = cursorPt
            ev.post(tap: .cghidEventTap)
            glanceCache.markDesktopMutated(at: ProcessInfo.processInfo.systemUptime)
            return .completed(dir == .down ? "Scrolled down" : "Scrolled up")

        case .confirm, .handoff, .abstain:
            return .failed
        }
    }

    // MARK: - Authenticated Local Loopback / Paired Host Relay Inference Call

    private func queryMotorBackend(
        backend: MotorBackend,
        appName: String,
        utterance: String,
        shortlisted: [DesktopElementInfo],
        completedHistory: [String] = []
    ) async -> String? {
        let userContent = DesktopFastMotorPrompt.userPrompt(
            appName: appName,
            utterance: utterance,
            shortlisted: shortlisted,
            completedHistory: completedHistory
        )
        let systemPrompt = completedHistory.isEmpty
            ? DesktopFastMotorPrompt.systemPrompt
            : DesktopFastMotorPrompt.multiTurnSystemPrompt

        switch backend {
        case .localLoopback(let url, let token):
            guard DesktopLoopbackURLValidator.isValid(url) else { return nil }
            let body: [String: Any] = [
                "model": "local-cua",
                "temperature": 0.0,
                "max_tokens": 48,
                "stream": false,
                "chat_template_kwargs": ["enable_thinking": false],
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": userContent]
                ]
            ]
            guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = payload
            req.timeoutInterval = 2.5
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    return nil
                }
                guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let first = choices.first,
                      let msg = first["message"] as? [String: Any],
                      let content = msg["content"] as? String else {
                    return nil
                }
                return content
            } catch {
                return nil
            }

        case .pairedHostRelay(let url, let pairingKey):
            guard DesktopRemoteOriginValidator.isAllowed(url) else { return nil }
            let body: [String: Any] = [
                "systemPrompt": systemPrompt,
                "userPrompt": userContent,
                "maxTokens": 48,
                "appName": appName
            ]
            guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(pairingKey, forHTTPHeaderField: "x-superspace-key")
            req.httpBody = payload
            req.timeoutInterval = 3.0
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else { return nil }
                if http.statusCode == 503 {
                    // Host motor is not currently running — cool down 30s so Voice Mode has zero overhead!
                    hostBackoffLock.withLock {
                        hostMotorUnavailableUntilUptime = ProcessInfo.processInfo.systemUptime + 30.0
                    }
                    return nil
                }
                guard (200..<300).contains(http.statusCode) else { return nil }
                guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let content = json["content"] as? String else {
                    return nil
                }
                return content
            } catch {
                return nil
            }
        }
    }

    // MARK: - Tagged Synthetic Input Helpers

    private func postTaggedClick(at pt: CGPoint, tag: Int64) async -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) else {
            return false
        }
        source.userData = tag
        for ev in [move, down, up] {
            ev.setIntegerValueField(.eventSourceUserData, value: tag)
        }
        move.post(tap: .cghidEventTap)
        // Brief hover settle so WebKit/Safari/Chrome hit-testing registers the cursor before mousedown!
        try? await Task.sleep(nanoseconds: 22_000_000)
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 24_000_000)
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
            "w": kVK_ANSI_W, "t": kVK_ANSI_T, "r": kVK_ANSI_R, "l": kVK_ANSI_L,
            "f": kVK_ANSI_F, "n": kVK_ANSI_N, "c": kVK_ANSI_C, "v": kVK_ANSI_V,
            "z": kVK_ANSI_Z, "s": kVK_ANSI_S, "plus": kVK_ANSI_Equal, "=": kVK_ANSI_Equal,
            "minus": kVK_ANSI_Minus, "-": kVK_ANSI_Minus, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
            "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9, "0": kVK_ANSI_0,
            "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow
        ]
        guard let code = keyMap[keyPart] else { return false }
        return postTaggedKey(keyCode: CGKeyCode(code), flags: flags, tag: tag)
    }

    private func launchSafeApp(named name: String) -> Bool {
        guard !DesktopTargetDenylist.isDenied(bundleId: nil, appName: name) else { return false }
        let targetLower = name.lowercased()
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular && ($0.localizedName?.lowercased() == targetLower)
        }) {
            guard let bid = running.bundleIdentifier, !bid.isEmpty,
                  !DesktopTargetDenylist.isDenied(bundleId: bid, appName: running.localizedName) else {
                return false
            }
            return running.activate()
        }
        for dir in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"] {
            let candidate = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("\(name).app", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.path),
               let bundle = Bundle(url: candidate),
               let bid = bundle.bundleIdentifier, !bid.isEmpty {
                let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? name
                guard !DesktopTargetDenylist.isDenied(bundleId: bid, appName: displayName),
                      !DesktopTargetDenylist.isDenied(bundleId: bid, appName: name) else {
                    return false
                }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: candidate, configuration: config, completionHandler: nil)
                return true
            }
        }
        return false
    }
}
