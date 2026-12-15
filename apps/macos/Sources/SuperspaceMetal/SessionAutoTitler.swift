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
    /// - Calls `currentTitleProvider` right before applying to ensure a manual user rename is never overwritten.
    /// - Enforces an 8s timeout so model inference can never hang or block the UI.
    func scheduleAutoTitle(
        sessionId: String,
        firstPrompt: String,
        initialTitle: String?,
        currentTitleProvider: @escaping @MainActor () -> String?,
        onTitle: @escaping @MainActor (String, String) -> Void
    ) {
        let trimmedPrompt = SessionTitleFormatter.collapseWhitespace(firstPrompt)
        guard !sessionId.isEmpty,
              !sessionId.hasPrefix("offline-"),
              !trimmedPrompt.isEmpty,
              SessionTitleFormatter.needsAutoTitle(currentTitle: initialTitle, firstPrompt: trimmedPrompt) else {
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
                // Never overwrite if the user manually renamed the session while generation was in flight.
                let latestTitle = currentTitleProvider()
                guard SessionTitleFormatter.needsAutoTitle(currentTitle: latestTitle, firstPrompt: trimmedPrompt) else {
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

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func runOnDeviceModelWithTimeout(prompt: String, timeoutSeconds: Double) async -> String? {
        let timeoutNs = UInt64(max(0.5, timeoutSeconds) * 1_000_000_000)
        return await withTaskGroup(of: String?.self) { group in
            group.addTask {
                do {
                    let session = LanguageModelSession(instructions: Self.instructions)
                    let response = try await session.respond(to: prompt)
                    return response.content
                } catch {
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNs)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
    #endif
}
