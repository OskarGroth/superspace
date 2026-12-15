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

    /// Analyzes non-interleaved multi-channel Float32 pointers and returns the max RMS across channels + loudest channel index.
    public static func analyzeFloat32(
        channelPointers: [UnsafePointer<Float>],
        frameCount: Int
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, !channelPointers.isEmpty else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        var bestRMS: Double = 0
        var bestChannel = 0
        let invCount = 1.0 / Double(frameCount)
        for ch in 0..<channelPointers.count {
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
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: level > 0 ? bestChannel : 0)
    }

    /// Analyzes interleaved multi-channel Float32 samples and returns the max RMS across channels + loudest channel index.
    public static func analyzeInterleavedFloat32(
        _ samples: UnsafePointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, channelCount > 0 else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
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

    /// Analyzes non-interleaved multi-channel Int16 pointers and returns max RMS across channels + loudest channel index.
    public static func analyzeInt16(
        channelPointers: [UnsafePointer<Int16>],
        frameCount: Int
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, !channelPointers.isEmpty else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        var bestRMS: Double = 0
        var bestChannel = 0
        let invScale = 1.0 / 32768.0
        let invCount = 1.0 / Double(frameCount)
        for ch in 0..<channelPointers.count {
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
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: level > 0 ? bestChannel : 0)
    }

    /// Analyzes interleaved multi-channel Int16 samples and returns max RMS across channels + loudest channel index.
    public static func analyzeInterleavedInt16(
        _ samples: UnsafePointer<Int16>,
        frameCount: Int,
        channelCount: Int
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, channelCount > 0 else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        let invScale = 1.0 / 32768.0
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

    /// Analyzes non-interleaved multi-channel Int32 pointers and returns max RMS across channels + loudest channel index.
    public static func analyzeInt32(
        channelPointers: [UnsafePointer<Int32>],
        frameCount: Int
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, !channelPointers.isEmpty else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        var bestRMS: Double = 0
        var bestChannel = 0
        let invScale = 1.0 / 2_147_483_648.0
        let invCount = 1.0 / Double(frameCount)
        for ch in 0..<channelPointers.count {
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
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: level > 0 ? bestChannel : 0)
    }

    /// Analyzes interleaved multi-channel Int32 samples and returns max RMS across channels + loudest channel index.
    public static func analyzeInterleavedInt32(
        _ samples: UnsafePointer<Int32>,
        frameCount: Int,
        channelCount: Int
    ) -> ChannelEnergyAnalysis {
        guard frameCount > 0, channelCount > 0 else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        let invScale = 1.0 / 2_147_483_648.0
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
    public static func analyzeFloat32Channels(_ channels: [[Float]]) -> ChannelEnergyAnalysis {
        guard let frameCount = channels.first?.count, frameCount > 0 else {
            return ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        var bestRMS: Double = 0
        var bestChannel = 0
        let invCount = 1.0 / Double(frameCount)
        for (ch, samples) in channels.enumerated() {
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
        return ChannelEnergyAnalysis(normalizedRMS: level, activeChannel: level > 0 ? bestChannel : 0)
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
/// Breaks macOS `VoiceProcessingIO` 0.35s infinite config-change loops by disabling Hardware AEC
/// on the 2nd recycle within 5s and hard-capping consecutive recycles (max 3 in 8s).
public struct VoiceConfigChangeGuard: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case recycle(enableHardwareAEC: Bool)
        case abort(message: String)
    }

    public static let aecLoopWindowSeconds: Double = 5.0
    public static let recycleCapWindowSeconds: Double = 8.0
    public static let maxConsecutiveRecyclesInWindow: Int = 3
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

        let recent5sCount = recycleTimes.filter { (now - $0) <= Self.aecLoopWindowSeconds }.count
        let shouldDisableAEC = aecDisabledForSession || (isHardwareAECActive && recent5sCount > 1)

        if recycleTimes.count > Self.maxConsecutiveRecyclesInWindow {
            return (.abort(message: Self.deviceFlapErrorMessage), shouldDisableAEC)
        }

        return (.recycle(enableHardwareAEC: !shouldDisableAEC), shouldDisableAEC)
    }
}

/// Pure-Swift watchdog policy for dead microphone taps (2.0s) and AEC-silent-ASR self-healing (2.0s cumulative >= 0.08).
public enum VoiceAudioWatchdogPolicy {
    public static let deadTapTimeoutSeconds: Double = 2.0
    public static let deadTapErrorMessage: String = "No microphone input detected — check input device"
    public static let aecSilentSpeechLevelThreshold: Float = 0.08
    public static let aecSilentASRTimeoutSeconds: Double = 2.0

    public enum DeadTapAction: Equatable, Sendable {
        case none
        case fallbackDisableAEC
        case failNoInput(message: String)
    }

    public static func evaluateDeadTap(
        elapsedSinceEngineStart: Double,
        buffersReceivedCount: Int,
        isHardwareAECActive: Bool,
        aecDisabledForSession: Bool
    ) -> DeadTapAction {
        guard buffersReceivedCount == 0, elapsedSinceEngineStart >= deadTapTimeoutSeconds else {
            return .none
        }
        if isHardwareAECActive && !aecDisabledForSession {
            return .fallbackDisableAEC
        }
        return .failNoInput(message: deadTapErrorMessage)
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
