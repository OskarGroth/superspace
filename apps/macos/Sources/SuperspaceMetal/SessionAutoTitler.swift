import Foundation
import SuperspaceCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// On-device Apple Silicon neural thread namer powered by Apple Intelligence (`FoundationModels`),
/// with deterministic local fallback when Apple Intelligence is unavailable.
///
/// Strictly local-only (zero external network/API calls). Compiles cleanly with zero warnings
/// on both macOS 26+ (with `FoundationModels`) and macOS 15 CI runners.
final class SessionAutoTitler: @unchecked Sendable {
    enum LiveTitleSnapshot: Sendable {
        case title(String?)
        case abort
    }

    static let instructions =
        "Generate a concise 3 to 5 word title summarizing the user's request. Output ONLY the plain title with no quotes, no markdown, and no trailing punctuation."

    private let lock = NSLock()
    private var claimedSessionIds: Set<String> = []
    private let timeoutSeconds: Double

    init(timeoutSeconds: Double = 8.0) {
        self.timeoutSeconds = timeoutSeconds
    }

    /// Returns `true` when Apple Intelligence (`SystemLanguageModel.default`) is available on this Mac.
    static var isAppleIntelligenceAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    /// Asynchronously generates a clean short title for an untitled session and invokes `onTitle(sessionId, title)`.
    ///
    /// - Deduplicates by `sessionId` so each session is auto-titled at most once.
    /// - Snapshots `initialTitleSnapshot` and re-verifies via `SessionTitleFormatter.canApplyAutoTitle(...)`
    ///   before applying so manual renames or host switches are never clobbered.
    /// - Uses a non-blocking 8s timeout race so uncooperative model inference never stalls completion.
    func scheduleAutoTitle(
        sessionId: String,
        firstPrompt: String,
        initialTitleSnapshot: String?,
        currentTitleProvider: @escaping @MainActor () -> LiveTitleSnapshot,
        onTitle: @escaping @MainActor (String, String) -> Void
    ) {
        let trimmedPrompt = SessionTitleFormatter.collapseWhitespace(firstPrompt)
        guard !sessionId.isEmpty,
              !sessionId.hasPrefix("offline-"),
              !trimmedPrompt.isEmpty,
              SessionTitleFormatter.needsAutoTitle(currentTitle: initialTitleSnapshot, firstPrompt: trimmedPrompt) else {
            return
        }

        lock.lock()
        let inserted = claimedSessionIds.insert(sessionId).inserted
        lock.unlock()
        guard inserted else { return }

        let timeout = timeoutSeconds
        Task.detached(priority: .utility) {
            let generated = await Self.generateTitle(for: trimmedPrompt, timeoutSeconds: timeout)
            guard let cleanTitle = generated, !cleanTitle.isEmpty else { return }

            await MainActor.run {
                let snapshot = currentTitleProvider()
                guard case let .title(latestTitle) = snapshot else { return }
                guard SessionTitleFormatter.canApplyAutoTitle(
                    initialTitleSnapshot: initialTitleSnapshot,
                    currentTitle: latestTitle,
                    firstPrompt: trimmedPrompt
                ) else {
                    return
                }
                if let latestTitle, SessionTitleFormatter.collapseWhitespace(latestTitle) == cleanTitle {
                    return
                }
                onTitle(sessionId, cleanTitle)
            }
        }
    }

    /// Generates a sanitized title directly using on-device `FoundationModels` when available,
    /// falling back to `SessionTitleFormatter.compactFallbackTitle(for:)` only for long prompts (> 52 chars).
    static func generateTitle(for prompt: String, timeoutSeconds: Double = 8.0) async -> String? {
        let normalizedPrompt = SessionTitleFormatter.collapseWhitespace(prompt)
        guard !normalizedPrompt.isEmpty else { return nil }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), SystemLanguageModel.default.availability == .available {
            let boundedPrompt = SessionTitleFormatter.boundedModelPrompt(normalizedPrompt)
            if let raw = await runOnDeviceModelWithTimeout(prompt: boundedPrompt, timeoutSeconds: timeoutSeconds),
               let clean = SessionTitleFormatter.sanitizeModelTitle(raw) {
                return clean
            }
        }
        #endif

        // Fallback cleanly ONLY when the raw prompt is long (> 52 chars) so long queries
        // never turn into unwieldy 120-char thread titles when Apple Intelligence is unavailable.
        guard normalizedPrompt.count > SessionTitleFormatter.fallbackPromptLengthThreshold else {
            return nil
        }
        return SessionTitleFormatter.compactFallbackTitle(for: normalizedPrompt)
    }

    /// Atomic once-guard for racing an async inference task against a deadline without blocking
    /// on structured `withTaskGroup` cancellation wait.
    private final class TimeoutRaceGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var cancelHandler: (() -> Void)?

        init(_ continuation: CheckedContinuation<T, Never>) {
            self.continuation = continuation
        }

        func setCancelHandler(_ handler: @escaping () -> Void) {
            lock.lock()
            let alreadyFinished = (continuation == nil)
            if !alreadyFinished {
                cancelHandler = handler
            }
            lock.unlock()
            if alreadyFinished {
                handler()
            }
        }

        func resumeOnce(returning value: T) {
            lock.lock()
            let cont = continuation
            let cancel = cancelHandler
            continuation = nil
            cancelHandler = nil
            lock.unlock()
            cancel?()
            cont?.resume(returning: value)
        }
    }

    static func raceWithTimeout<T: Sendable>(
        timeoutSeconds: Double,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        let timeoutNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
        return await withCheckedContinuation { continuation in
            let gate = TimeoutRaceGate<T?>(continuation)
            let workTask = Task.detached(priority: .utility) {
                let result = await operation()
                gate.resumeOnce(returning: result)
            }
            let timerTask = Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: timeoutNs)
                gate.resumeOnce(returning: nil)
            }
            gate.setCancelHandler {
                workTask.cancel()
                timerTask.cancel()
            }
        }
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func runOnDeviceModelWithTimeout(prompt: String, timeoutSeconds: Double) async -> String? {
        await raceWithTimeout(timeoutSeconds: timeoutSeconds) {
            do {
                let session = LanguageModelSession(instructions: Self.instructions)
                let response = try await session.respond(to: prompt)
                return response.content
            } catch {
                return nil
            }
        }
    }
    #endif
}
