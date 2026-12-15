import Foundation

/// Pure-Swift audio DSP, locale fallback, and CoreAudio recycle-guard helpers for Voice Mode.
/// Strictly AppKit-free (`Foundation` only) so every invariant is deterministically unit-tested in `SuperspaceCoreTests`.
public enum VoiceAudioDSP {
    /// Result of analyzing a multi-channel PCM buffer.
    public struct ChannelEnergyAnalysis: Equatable, Sendable {
        /// Perceptually normalized `[0, 1]` RMS level across the loudest channel.
        public let normalizedRMS: Float
        /// 0-based channel index carrying the highest linear RMS energy (`0` when silent).
        public let activeChannel: Int

        public init(normalizedRMS: Float, activeChannel: Int) {
            self.normalizedRMS = normalizedRMS
            self.activeChannel = activeChannel
        }
    }

    /// Converts a linear RMS value (`[0, 1+]`) to perceptual normalized `[0, 1]` meter level.
    /// Returns `0` for silence below `-100 dBFS` (`rms <= 1e-5`).
    public static func normalizedRMS(fromLinearRMS rms: Double) -> Float {
        guard rms.isFinite, rms > 1e-5 else { return 0 }
        let db = 20.0 * log10(rms)
        let normalized = (db + 50.0) / 44.0
        return Float(min(max(normalized, 0.0), 1.0))
    }

    /// Selects the capture channel + RMS energy for a multi-channel input buffer.
    ///
    /// CRITICAL (macOS 9-channel VoiceProcessingIO):
    /// When `isHardwareAECActive == true`, Channel 0 carries the hardware-AEC-cleaned microphone signal
    /// while channels `1..8` carry raw/uncancelled mic-array or playback reference channels.
    /// We MUST ALWAYS pin capture and RMS metering strictly to Channel 0 when hardware AEC is active
    /// so Ari's own speech cancellation on Channel 0 NEVER causes channel-hopping to an uncancelled channel!
    public static func selectCaptureChannel(
        channelRMS: [Float],
        isHardwareAECActive: Bool,
        previousChannel: Int = 0
    ) -> ChannelEnergyAnalysis {
        guard !channelRMS.isEmpty else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        if isHardwareAECActive {
            return ChannelEnergyAnalysis(normalizedRMS: max(0, min(1, channelRMS[0])), activeChannel: 0)
        }
        var bestRMS: Float = 0
        var bestChannel = 0
        for (idx, rms) in channelRMS.enumerated() {
            if rms > bestRMS {
                bestRMS = rms
                bestChannel = idx
            }
        }
        let clampedRMS = max(0, min(1, bestRMS))
        if clampedRMS > 0.005 {
            return ChannelEnergyAnalysis(normalizedRMS: clampedRMS, activeChannel: bestChannel)
        }
        let safePrev = max(0, min(previousChannel, channelRMS.count - 1))
        return ChannelEnergyAnalysis(normalizedRMS: clampedRMS, activeChannel: safePrev)
    }

    /// Analyzes non-interleaved multi-channel Float32 pointers.
    /// When `pinToChannelZero == true` (hardware AEC active), strictly measures ONLY Channel 0.
    public static func analyzeFloat32(
        channelPointers: [UnsafePointer<Float>],
        frameCount: Int,
        pinToChannelZero: Bool = false
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, !channelPointers.isEmpty else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        let limit = pinToChannelZero ? 1 : channelPointers.count
        var bestRMS: Double = 0
        var bestChannel = 0
        let invCount = 1.0 / Double(frameCount)
        for ch in 0..<limit {
            let ptr = channelPointers[ch]
            var sumSq: Double = 0
            for i in 0..<frameCount {
                let s = Double(ptr[i])
                sumSq += s * s
            }
            let rms = sqrt(sumSq * invCount)
            if rms > bestRMS {
                bestRMS = rms
                bestChannel = ch
            }
        }
        let level = normalizedRMS(fromLinearRMS: bestRMS)
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: (pinToChannelZero || level == 0) ? 0 : bestChannel)
    }

    /// Analyzes interleaved multi-channel Float32 samples.
    /// When `pinToChannelZero == true` (hardware AEC active), strictly measures ONLY Channel 0.
    public static func analyzeInterleavedFloat32(
        _ samples: UnsafePointer<Float>,
        frameCount: Int,
        channelCount: Int,
        pinToChannelZero: Bool = false
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, channelCount > 0 else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        if pinToChannelZero {
            var sumSq: Double = 0
            for frame in 0..<frameCount {
                let s = Double(samples[frame * channelCount])
                sumSq += s * s
            }
            let level = normalizedRMS(fromLinearRMS: sqrt(sumSq / Double(frameCount)))
            return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: 0)
        }
        var sumSq = Array(repeating: 0.0, count: channelCount)
        for frame in 0..<frameCount {
            let base = frame * channelCount
            for ch in 0..<channelCount {
                let s = Double(samples[base + ch])
                sumSq[ch] += s * s
            }
        }
        return finishChannelSums(sumSq, frameCount: frameCount)
    }

    /// Analyzes non-interleaved multi-channel Int16 pointers.
    public static func analyzeInt16(
        channelPointers: [UnsafePointer<Int16>],
        frameCount: Int,
        pinToChannelZero: Bool = false
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, !channelPointers.isEmpty else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        let limit = pinToChannelZero ? 1 : channelPointers.count
        var bestRMS: Double = 0
        var bestChannel = 0
        let invScale = 1.0 / 32768.0
        let invCount = 1.0 / Double(frameCount)
        for ch in 0..<limit {
            let ptr = channelPointers[ch]
            var sumSq: Double = 0
            for i in 0..<frameCount {
                let s = Double(ptr[i]) * invScale
                sumSq += s * s
            }
            let rms = sqrt(sumSq * invCount)
            if rms > bestRMS {
                bestRMS = rms
                bestChannel = ch
            }
        }
        let level = normalizedRMS(fromLinearRMS: bestRMS)
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: (pinToChannelZero || level == 0) ? 0 : bestChannel)
    }

    /// Analyzes interleaved multi-channel Int16 samples.
    public static func analyzeInterleavedInt16(
        _ samples: UnsafePointer<Int16>,
        frameCount: Int,
        channelCount: Int,
        pinToChannelZero: Bool = false
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, channelCount > 0 else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        let invScale = 1.0 / 32768.0
        if pinToChannelZero {
            var sumSq: Double = 0
            for frame in 0..<frameCount {
                let s = Double(samples[frame * channelCount]) * invScale
                sumSq += s * s
            }
            let level = normalizedRMS(fromLinearRMS: sqrt(sumSq / Double(frameCount)))
            return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: 0)
        }
        var sumSq = Array(repeating: 0.0, count: channelCount)
        for frame in 0..<frameCount {
            let base = frame * channelCount
            for ch in 0..<channelCount {
                let s = Double(samples[base + ch]) * invScale
                sumSq[ch] += s * s
            }
        }
        return finishChannelSums(sumSq, frameCount: frameCount)
    }

    /// Analyzes non-interleaved multi-channel Int32 pointers.
    public static func analyzeInt32(
        channelPointers: [UnsafePointer<Int32>],
        frameCount: Int,
        pinToChannelZero: Bool = false
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, !channelPointers.isEmpty else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        let limit = pinToChannelZero ? 1 : channelPointers.count
        var bestRMS: Double = 0
        var bestChannel = 0
        let invScale = 1.0 / 2_147_483_648.0
        let invCount = 1.0 / Double(frameCount)
        for ch in 0..<limit {
            let ptr = channelPointers[ch]
            var sumSq: Double = 0
            for i in 0..<frameCount {
                let s = Double(ptr[i]) * invScale
                sumSq += s * s
            }
            let rms = sqrt(sumSq * invCount)
            if rms > bestRMS {
                bestRMS = rms
                bestChannel = ch
            }
        }
        let level = normalizedRMS(fromLinearRMS: bestRMS)
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: (pinToChannelZero || level == 0) ? 0 : bestChannel)
    }

    /// Analyzes interleaved multi-channel Int32 samples.
    public static func analyzeInterleavedInt32(
        _ samples: UnsafePointer<Int32>,
        frameCount: Int,
        channelCount: Int,
        pinToChannelZero: Bool = false
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, channelCount > 0 else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        let invScale = 1.0 / 2_147_483_648.0
        if pinToChannelZero {
            var sumSq: Double = 0
            for frame in 0..<frameCount {
                let s = Double(samples[frame * channelCount]) * invScale
                sumSq += s * s
            }
            let level = normalizedRMS(fromLinearRMS: sqrt(sumSq / Double(frameCount)))
            return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: 0)
        }
        var sumSq = Array(repeating: 0.0, count: channelCount)
        for frame in 0..<frameCount {
            let base = frame * channelCount
            for ch in 0..<channelCount {
                let s = Double(samples[base + ch]) * invScale
                sumSq[ch] += s * s
            }
        }
        return finishChannelSums(sumSq, frameCount: frameCount)
    }

    /// Pure-Swift array overload for unit testing non-interleaved Float32 channel buffers.
    public static func analyzeFloat32Channels(
        _ channels: [[Float]],
        pinToChannelZero: Bool = false
    ) -> ChannelEnergyAnalysis {
        guard let frameCount = channels.first?.count, frameCount > 0 else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        let limit = pinToChannelZero ? 1 : channels.count
        var bestRMS: Double = 0
        var bestChannel = 0
        let invCount = 1.0 / Double(frameCount)
        for ch in 0..<limit {
            let samples = channels[ch]
            let count = min(frameCount, samples.count)
            guard count > 0 else { continue }
            var sumSq: Double = 0
            for i in 0..<count {
                let s = Double(samples[i])
                sumSq += s * s
            }
            let rms = sqrt(sumSq * invCount)
            if rms > bestRMS {
                bestRMS = rms
                bestChannel = ch
            }
        }
        let level = normalizedRMS(fromLinearRMS: bestRMS)
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: (pinToChannelZero || level == 0) ? 0 : bestChannel)
    }

    /// Pure-Swift array overload for unit testing interleaved Float32 samples.
    public static func analyzeInterleavedFloat32Samples(_ samples: [Float], channelCount: Int) -> ChannelEnergyAnalysis {
        guard channelCount > 0 else { return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
        let frameCount = samples.count / channelCount
        guard frameCount > 0 else { return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else {
                return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
            }
            return analyzeInterleavedFloat32(base, frameCount: frameCount, channelCount: channelCount)
        }
    }

    /// Pure-Swift array overload for unit testing interleaved Int16 samples.
    public static func analyzeInterleavedInt16Samples(_ samples: [Int16], channelCount: Int) -> ChannelEnergyAnalysis {
        guard channelCount > 0 else { return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
        let frameCount = samples.count / channelCount
        guard frameCount > 0 else { return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else {
                return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
            }
            return analyzeInterleavedInt16(base, frameCount: frameCount, channelCount: channelCount)
        }
    }

    /// Pure-Swift array overload for unit testing interleaved Int32 samples.
    public static func analyzeInterleavedInt32Samples(_ samples: [Int32], channelCount: Int) -> ChannelEnergyAnalysis {
        guard channelCount > 0 else { return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
        let frameCount = samples.count / channelCount
        guard frameCount > 0 else { return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else {
                return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
            }
            return analyzeInterleavedInt32(base, frameCount: frameCount, channelCount: channelCount)
        }
    }

    /// Deterministically resolves the best speech locale from `supported` BEFORE falling back to
    /// `SpeechTranscriber.supportedLocale(equivalentTo:)`, which can pick non-deterministic English
    /// dialects (e.g., `en_IN` or `en_ZA` from an unordered set) when `Locale.current` is an unsupported
    /// English region like `en_SE`.
    ///
    /// Priority:
    /// 1. Exact `(language, region)` match in `supported` (e.g. `en_US`, `en_GB`, `sv_SE`).
    /// 2. If `preferred` is English (`en_*`) without an exact region match, deterministically pick
    ///    `en_US`, then `en_GB`, then the lexicographically first supported `en_*` locale.
    /// 3. Otherwise returns `nil` so callers can fall back to `SpeechTranscriber.supportedLocale(equivalentTo:)`.
    public static func resolveDeterministicSpeechLocale<S: Sequence>(
        preferred: Locale,
        supported: S
    ) -> Locale? where S.Element == Locale {
        let supportedList = Array(supported)
        guard !supportedList.isEmpty else { return nil }

        let langRegion: (Locale) -> (lang: String, region: String?) = { loc in
            let parts = loc.identifier
                .replacingOccurrences(of: "-", with: "_")
                .lowercased()
                .split(separator: "_")
                .map(String.init)
            let lang = loc.language.languageCode?.identifier.lowercased() ?? (parts.first ?? "")
            let rawRegion = loc.region?.identifier.lowercased()
            let region: String?
            if let rawRegion, !rawRegion.isEmpty {
                region = rawRegion
            } else if parts.count >= 2 {
                // Skip script subtags (4 chars like "latn") when falling back to identifier parsing
                region = parts.dropFirst().first(where: { $0.count == 2 || $0.count == 3 })
            } else {
                region = nil
            }
            return (lang, region)
        }

        let pref = langRegion(preferred)
        if !pref.lang.isEmpty, let prefRegion = pref.region, !prefRegion.isEmpty {
            if let exact = supportedList.first(where: {
                let c = langRegion($0)
                return c.lang == pref.lang && c.region == prefRegion
            }) {
                return exact
            }
        }

        if pref.lang == "en" {
            if let enUS = supportedList.first(where: {
                let c = langRegion($0)
                return c.lang == "en" && c.region == "us"
            }) {
                return enUS
            }
            if let enGB = supportedList.first(where: {
                let c = langRegion($0)
                return c.lang == "en" && c.region == "gb"
            }) {
                return enGB
            }
            let sortedEnglish = supportedList
                .filter { langRegion($0).lang == "en" }
                .sorted { $0.identifier < $1.identifier }
            if let firstEn = sortedEnglish.first {
                return firstEn
            }
        }

        return nil
    }

    /// Picks the best fallback locale identifier from already-reserved / already-installed locales
    /// when `AssetInventory.reserve(locale:)` throws (e.g. 5-locale system cap reached).
    public static func pickPreferredFallbackLocale(
        from candidates: [Locale],
        preferred: Locale
    ) -> Locale? {
        guard !candidates.isEmpty else { return nil }
        let normalizedId: (Locale) -> String = {
            $0.identifier.replacingOccurrences(of: "-", with: "_").lowercased()
        }
        let prefNorm = normalizedId(preferred)
        if let exact = candidates.first(where: { normalizedId($0) == prefNorm }) {
            return exact
        }
        let prefLang = prefNorm.split(separator: "_").first.map(String.init) ?? ""
        if !prefLang.isEmpty,
           let sameLang = candidates.first(where: { normalizedId($0).hasPrefix(prefLang + "_") || normalizedId($0) == prefLang }) {
            return sameLang
        }
        if let enUS = candidates.first(where: { normalizedId($0) == "en_us" }) {
            return enUS
        }
        if let enGB = candidates.first(where: { normalizedId($0) == "en_gb" }) {
            return enGB
        }
        if let anyEnglish = candidates.first(where: {
            let id = normalizedId($0)
            return id == "en" || id.hasPrefix("en_")
        }) {
            return anyEnglish
        }
        return candidates.first
    }

    private static func finishChannelSums(_ sumSq: [Double], frameCount: Int) -> ChannelEnergyAnalysis {
        let invCount = 1.0 / Double(frameCount)
        var bestRMS: Double = 0
        var bestChannel = 0
        for ch in 0..<sumSq.count {
            let rms = sqrt(sumSq[ch] * invCount)
            if rms > bestRMS {
                bestRMS = rms
                bestChannel = ch
            }
        }
        let level = normalizedRMS(fromLinearRMS: bestRMS)
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: level > 0 ? bestChannel : 0)
    }
}

/// Deterministic CoreAudio configuration-change & VoiceProcessingIO recycle guard.
/// Tolerates 1–2 benign macOS VPIO startup config notifications without prematurely disabling Hardware AEC,
/// while breaking genuine rapid recycle loops (>= 3 within 4s) and hard-capping runaway flaps (> 4 in 8s).
public struct VoiceConfigChangeGuard: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case recycle(enableHardwareAEC: Bool)
        case abort(message: String)
    }

    public static let aecLoopWindowSeconds: Double = 4.0
    public static let aecLoopDisableCount: Int = 3
    public static let recycleCapWindowSeconds: Double = 8.0
    public static let maxConsecutiveRecyclesInWindow: Int = 4
    public static let deviceFlapErrorMessage: String = "Audio device kept changing — tap mic to retry"

    public private(set) var recycleTimes: [Double] = []

    public init() {}

    public mutating func reset() {
        recycleTimes.removeAll(keepingCapacity: true)
    }

    /// Evaluates a CoreAudio configuration-change recycle at `now`.
    /// Returns the recycle/abort decision and whether Hardware AEC must remain disabled for this session.
    public mutating func evaluateRecycle(
        at now: Double,
        isHardwareAECActive: Bool,
        aecDisabledForSession: Bool
    ) -> (decision: Decision, disableAECForSession: Bool) {
        recycleTimes.removeAll { (now - $0) > Self.recycleCapWindowSeconds }
        recycleTimes.append(now)

        let recentLoopCount = recycleTimes.filter { (now - $0) <= Self.aecLoopWindowSeconds }.count
        let shouldDisableAEC = aecDisabledForSession || (isHardwareAECActive && recentLoopCount >= Self.aecLoopDisableCount)

        if recycleTimes.count > Self.maxConsecutiveRecyclesInWindow {
            return (.abort(message: Self.deviceFlapErrorMessage), shouldDisableAEC)
        }

        return (.recycle(enableHardwareAEC: !shouldDisableAEC), shouldDisableAEC)
    }
}

/// Fail-closed classifier for spoken utterances arriving while a runtime approval card is pending in Voice Mode.
///
/// HARD SECURITY INVARIANT:
/// - Spoken approval attempts (`"yes"`, `"allow"`, `"approve"`, `"ok"`, `"sure"`, `"go ahead"`, etc.)
///   ALWAYS classify as `.approvalAttempt` and NEVER grant permission automatically.
/// - Explicit declines (`"no"`, `"deny"`, `"cancel"`, `"stop"`, `"reject"`, `"never mind"`, etc.)
///   classify as `.decline` (fail-closed safe to deny).
/// - Conversational questions or redirects (e.g. `"why can't you change yourself to super mode"`)
///   classify as `.followUpMessage(trimmed)` (fail-closed safe to deny with user feedback so the agent
///   unblocks and answers immediately without ever executing the unapproved action).
public enum VoicePendingApprovalClassifier {
    public enum Intent: Equatable, Sendable {
        case approvalAttempt
        case decline
        case followUpMessage(String)
    }

    private static let declinePhrases: Set<String> = [
        "no", "nope", "nah", "deny", "decline", "reject", "cancel", "stop", "abort",
        "dont", "do not", "never mind", "nevermind", "skip", "dismiss", "no thanks",
        "no thank you", "dont do that", "do not do that", "dont do it", "do not do it",
        "dont allow", "do not allow", "dont approve", "do not approve",
        "never allow", "never approve", "dont confirm", "do not confirm",
        "dont accept", "do not accept", "dont grant", "do not grant",
        "not now", "no way", "no dont", "no deny", "no cancel", "no stop",
        "deny it", "reject it", "cancel it", "cancel that", "stop that", "skip it"
    ]

    private static let approvalPhrases: Set<String> = [
        "yes", "yep", "yeah", "yup", "ya", "ok", "okay", "sure", "fine", "alright", "all right",
        "allow", "approve", "approved", "confirm", "confirmed", "accept", "accepted", "grant",
        "permit", "authorize", "go ahead", "do it", "proceed", "continue", "go for it",
        "sounds good", "allow it", "allow once", "allow always", "approve it", "confirm it",
        "yes please", "yes allow", "yes approve", "yes do it", "yes go ahead", "ok allow",
        "okay allow", "sure allow", "please allow", "please approve", "go ahead and allow"
    ]

    private static let approvalKeywords: Set<String> = [
        "allow", "allowed", "approve", "approved", "permit", "grant", "authorize", "confirm", "accept"
    ]

    private static let declineLeadTokens: Set<String> = [
        "no", "nope", "nah", "dont", "not", "never", "deny", "decline", "reject", "cancel", "stop"
    ]

    public static func classify(_ utterance: String) -> Intent {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .followUpMessage("") }

        let cleanedForNormalize = trimmed
            .lowercased()
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "'", with: "")
        let tokens = cleanedForNormalize
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return .followUpMessage(trimmed) }

        let normalized = tokens.joined(separator: " ")
        let isQuestion = trimmed.hasSuffix("?") || [
            "why", "what", "how", "where", "when", "who", "which", "can", "could", "would", "should"
        ].contains(tokens[0])

        let hasNegation: Bool = {
            if declineLeadTokens.contains(tokens[0]) { return true }
            if tokens.contains("dont") || tokens.contains("never") || tokens.contains("not") {
                return true
            }
            return false
        }()

        // 1. Explicit decline / negated approval ("no", "deny", "do not approve", "don't allow", "never approve")
        //    ALWAYS checked BEFORE positive approval keywords so negations fail closed as `.decline`!
        if !isQuestion && tokens.count <= 5 {
            if declinePhrases.contains(normalized) {
                return .decline
            }
            if hasNegation && (tokens.count <= 3 || tokens.contains(where: { approvalKeywords.contains($0) })) {
                return .decline
            }
        }

        // 2. Spoken approval attempts (HARD SECURITY INVARIANT: NEVER auto-approve!)
        if !isQuestion && !hasNegation && tokens.count <= 5 {
            if approvalPhrases.contains(normalized) {
                return .approvalAttempt
            }
            if tokens.contains(where: { approvalKeywords.contains($0) }) {
                return .approvalAttempt
            }
            if VoicePulseCommand.isDisallowedApprovalUtterance(trimmed) {
                return .approvalAttempt
            }
        }

        // 3. Real conversational question / redirect -> fail-closed deny with user's exact utterance as feedback
        return .followUpMessage(trimmed)
    }
}

/// Pure-Swift watchdog policy for dead/stalled microphone taps and AEC-silent-ASR self-healing (2.0s cumulative >= 0.08).
public enum VoiceAudioWatchdogPolicy {
    public static let deadTapTimeoutSeconds: Double = 4.0
    public static let stalledTapTimeoutSeconds: Double = 3.5
    public static let deadTapErrorMessage: String = "No mic input · tap to retry"
    public static let aecSilentSpeechLevelThreshold: Float = 0.08
    public static let aecSilentASRTimeoutSeconds: Double = 2.0

    public enum DeadTapAction: Equatable, Sendable {
        case none
        case fallbackDisableAEC
        case recycleEngine
        case failNoInput(message: String)
    }

    public static func evaluateDeadTap(
        elapsedSinceEngineStart: Double,
        buffersReceivedCount: Int,
        isHardwareAECActive: Bool,
        aecDisabledForSession: Bool,
        plainRetryAttemptedForSession: Bool = true
    ) -> DeadTapAction {
        evaluateTapHealth(
            elapsedSinceEngineStart: elapsedSinceEngineStart,
            buffersReceivedCount: buffersReceivedCount,
            elapsedSinceLastBuffer: nil,
            isHardwareAECActive: isHardwareAECActive,
            aecDisabledForSession: aecDisabledForSession,
            plainRetryAttemptedForSession: plainRetryAttemptedForSession
        )
    }

    /// Evaluates both initial dead-tap (0 buffers after 4.0s) AND post-start tap stall (> 3.5s since last buffer).
    /// Attempts hardware-AEC fallback first, then one clean plain-engine restart, before surfacing a concise error.
    public static func evaluateTapHealth(
        elapsedSinceEngineStart: Double,
        buffersReceivedCount: Int,
        elapsedSinceLastBuffer: Double?,
        isHardwareAECActive: Bool,
        aecDisabledForSession: Bool,
        plainRetryAttemptedForSession: Bool = false
    ) -> DeadTapAction {
        let initialDead = (buffersReceivedCount == 0 && elapsedSinceEngineStart >= deadTapTimeoutSeconds)
        let postStartStalled: Bool = {
            guard buffersReceivedCount > 0, let sinceLast = elapsedSinceLastBuffer else { return false }
            return sinceLast > stalledTapTimeoutSeconds
        }()
        guard initialDead || postStartStalled else {
            return .none
        }
        if isHardwareAECActive && !aecDisabledForSession {
            return .fallbackDisableAEC
        }
        if !plainRetryAttemptedForSession {
            return .recycleEngine
        }
        return .failNoInput(message: deadTapErrorMessage)
    }

    /// True if a running engine has received a live audio buffer recently enough to treat a
    /// CoreAudio configuration-change notification as benign (not stalled).
    public static func isCaptureBufferFresh(
        buffersReceivedCount: Int,
        elapsedSinceLastBuffer: Double
    ) -> Bool {
        buffersReceivedCount > 0 && elapsedSinceLastBuffer >= 0 && elapsedSinceLastBuffer <= stalledTapTimeoutSeconds
    }

    /// Accumulates cumulative speech energy while `smoothedLevel >= 0.08` with NO decay between words.
    /// Returns `true` once cumulative duration reaches `2.0s` without any ASR transcript.
    public static func accumulateAECSilentSpeech(
        currentCumulativeSeconds: inout Double,
        smoothedLevel: Float,
        tickSeconds: Double
    ) -> Bool {
        if smoothedLevel >= aecSilentSpeechLevelThreshold {
            currentCumulativeSeconds += max(0, tickSeconds)
        }
        return currentCumulativeSeconds >= aecSilentASRTimeoutSeconds
    }
}

/// Pure-Swift policy determining whether Voice Mode must hard-gate microphone buffers, delayed ASR callbacks,
/// and watchdog auto-commit while TTS is speaking without active Shared-AEC cancellation.
public enum VoiceEchoGatePolicy {
    public static let acousticTailSeconds: Double = 0.65

    public static func isNonAECHardGateActive(
        continuousMode: Bool,
        isTTSPlaybackActive: Bool,
        now: Double,
        ttsAcousticTailUntil: Double,
        isHardwareAECActive: Bool,
        ttsUsingSharedAEC: Bool
    ) -> Bool {
        guard continuousMode else { return false }
        let ttsGuarded = isTTSPlaybackActive || now < ttsAcousticTailUntil
        return ttsGuarded && (!isHardwareAECActive || !ttsUsingSharedAEC)
    }

    /// Computes the acoustic tail expiry timestamp when TTS playback ends (`active == false`).
    /// After a genuine Shared-AEC barge-in (`bargeInFired && isHardwareAECActive && ttsUsingSharedAEC`),
    /// returns `0` so zero milliseconds of the user's interrupting sentence are muted.
    public static func tailExpiryOnPlaybackEnd(
        now: Double,
        bargeInFiredForUtterance: Bool,
        isHardwareAECActive: Bool,
        ttsUsingSharedAEC: Bool
    ) -> Double {
        if bargeInFiredForUtterance && isHardwareAECActive && ttsUsingSharedAEC {
            return 0
        }
        return now + acousticTailSeconds
    }
}
