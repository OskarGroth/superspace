import Foundation

/// High-level listening mode for Superspace's on-device voice pipeline.
public enum VoiceListeningMode: String, Codable, Equatable, Sendable {
    case idle
    case standbyWake
    case streaming
}

/// Result of matching a configured wake phrase inside a live speech transcript.
public struct WakePhraseMatch: Equatable, Sendable {
    public let matchedPhrase: String
    public let trailingPrompt: String

    public init(matchedPhrase: String, trailingPrompt: String) {
        self.matchedPhrase = matchedPhrase
        self.trailingPrompt = trailingPrompt
    }
}

/// AppKit-free wake-word matcher, standalone cancel-command recognizer, and contextual ASR vocabulary builder.
public enum WakePhraseMatcher {
    private struct WordToken {
        let normalized: String
        let range: Range<String.Index>
    }

    private static let cancelPhrases: Set<String> = [
        "cancel",
        "never mind",
        "nevermind",
        "stop listening",
        "abort"
    ]

    private static let trailingLeadingTrimScalars: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.insert(charactersIn: ",.:;!?-–—…·")
        return set
    }()

    /// Matches `wakePhrase` (and common ASR phonetic variants) inside `transcript` on clean word boundaries.
    /// Returns the matched slice and the trailing prompt trimmed of leading separator punctuation and whitespace.
    public static func match(transcript: String, wakePhrase: String) -> WakePhraseMatch? {
        let transcriptTokens = tokenize(transcript)
        guard !transcriptTokens.isEmpty else { return nil }

        let candidates = candidateTokenSequences(for: wakePhrase)
        guard !candidates.isEmpty else { return nil }

        for startIndex in 0..<transcriptTokens.count {
            for candidate in candidates {
                let endIndex = startIndex + candidate.count
                guard endIndex <= transcriptTokens.count else { continue }

                var allMatch = true
                for offset in 0..<candidate.count {
                    if transcriptTokens[startIndex + offset].normalized != candidate[offset] {
                        allMatch = false
                        break
                    }
                }
                if allMatch {
                    let matchedRange = transcriptTokens[startIndex].range.lowerBound..<transcriptTokens[endIndex - 1].range.upperBound
                    let matchedSlice = String(transcript[matchedRange])
                    let rawTrailing = String(transcript[matchedRange.upperBound...])
                    let cleanedTrailing = cleanTrailingPrompt(rawTrailing)
                    return WakePhraseMatch(matchedPhrase: matchedSlice, trailingPrompt: cleanedTrailing)
                }
            }
        }

        return nil
    }

    /// Returns `true` only for short standalone cancel utterances (`cancel`, `never mind`, `nevermind`, `stop listening`, `abort`).
    public static func isCancelPhrase(_ text: String) -> Bool {
        let tokens = tokenize(text)
        guard !tokens.isEmpty, tokens.count <= 3 else { return false }
        let normalized = tokens.map(\.normalized).joined(separator: " ")
        return cancelPhrases.contains(normalized)
    }

    /// Builds a deduplicated technical vocabulary list for on-device ASR contextual biasing.
    public static func buildContextVocabulary(
        projectName: String?,
        branch: String?,
        changedFiles: [String],
        wakePhrase: String
    ) -> [String] {
        var result: [String] = []
        var seenLower: Set<String> = []

        func add(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            guard seenLower.insert(key).inserted else { return }
            result.append(trimmed)
        }

        for base in ["Superspace", "Ari", "Hey Ari", "Claude", "Codex", "Antigravity", "Tailscale", "Metal", "Swift"] {
            add(base)
        }

        let trimmedWake = wakePhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedWake.isEmpty {
            add(trimmedWake)
            for token in tokenize(trimmedWake) {
                add(String(trimmedWake[token.range]))
            }
        }

        if let projectName {
            let trimmedProject = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedProject.isEmpty {
                add(trimmedProject)
            }
        }

        if let branch {
            let separators = CharacterSet(charactersIn: "/-_ ").union(.whitespacesAndNewlines)
            for segment in branch.components(separatedBy: separators) {
                let clean = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.count >= 2 {
                    add(clean)
                }
            }
        }

        for filePath in changedFiles.prefix(16) {
            let normalizedPath = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedPath.isEmpty else { continue }
            let basename = normalizedPath
                .split(separator: "/", omittingEmptySubsequences: true)
                .last
                .map(String.init) ?? normalizedPath
            add(basename)
        }

        return result
    }

    // MARK: - Private Helpers

    private static func tokenize(_ text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var index = text.startIndex
        let end = text.endIndex

        while index < end {
            while index < end && !isWordCharacter(text[index]) {
                index = text.index(after: index)
            }
            guard index < end else { break }

            let start = index
            var normalized = ""
            while index < end && isWordCharacter(text[index]) {
                normalized.append(text[index].lowercased())
                index = text.index(after: index)
            }
            if !normalized.isEmpty {
                tokens.append(WordToken(normalized: normalized, range: start..<index))
            }
        }

        return tokens
    }

    private static func isWordCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private static func candidateTokenSequences(for wakePhrase: String) -> [[String]] {
        let base = tokenize(wakePhrase).map(\.normalized)
        guard !base.isEmpty else { return [] }

        var raw: [[String]] = []
        if base == ["hey", "space"] || base == ["heyspace"] {
            raw = [
                ["hey", "super", "space"],
                ["hay", "super", "space"],
                ["hey", "superspace"],
                ["hay", "superspace"],
                ["hey", "space"],
                ["hay", "space"],
                ["heyspace"]
            ]
        } else if base == ["superspace"] || base == ["super", "space"] {
            raw = [
                ["hey", "super", "space"],
                ["hay", "super", "space"],
                ["hey", "superspace"],
                ["hay", "superspace"],
                ["super", "space"],
                ["superspace"]
            ]
        } else if base == ["ari"] || base == ["hey", "ari"] || base == ["heyari"] {
            raw = [
                ["hey", "ari"],
                ["hay", "ari"],
                ["hey", "arie"],
                ["hay", "arie"],
                ["hey", "ahri"],
                ["hey", "arry"],
                ["heyari"],
                ["ari"],
                ["arie"],
                ["ahri"]
            ]
        } else {
            raw.append(base)
            if base.count >= 2 && base[0] == "hey" {
                raw.append(["hay"] + Array(base.dropFirst()))
            }
            if base.count >= 2 {
                raw.append([base.joined()])
            }
        }

        // Deduplicate while sorting longest-first so multi-word variants (e.g. "hey super space")
        // match before shorter prefixes (e.g. "hey space").
        var seen: Set<[String]> = []
        let unique = raw.filter { !$0.isEmpty && seen.insert($0).inserted }
        return unique.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return false
        }
    }

    private static func cleanTrailingPrompt(_ raw: String) -> String {
        var start = raw.startIndex
        while start < raw.endIndex {
            let ch = raw[start]
            let allTrim = ch.unicodeScalars.allSatisfy { trailingLeadingTrimScalars.contains($0) }
            if allTrim {
                start = raw.index(after: start)
            } else {
                break
            }
        }
        return String(raw[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Echo-safe barge-in classification for full-duplex Voice Mode.
/// Distinguishes confirmed speaker echo (safe to discard), uncertain partial hypotheses
/// (accumulate without consuming so genuine multi-word interruptions aren't eaten word-by-word),
/// and confirmed user barge-in.
public enum VoiceBargeInDecision: Equatable, Sendable {
    case dropEcho
    case uncertain
    case allowBargeIn
}

public enum VoiceBargeInFilter {
    private static let explicitInterruptCues: Set<String> = [
        "stop",
        "wait",
        "hold",
        "pause",
        "quiet",
        "cancel",
        "actually",
        "never",
        "nevermind",
        "hey",
        "excuse",
        "no"
    ]

    /// Extracts lowercase alphanumeric tokens of length >= `minLength`.
    public static func words(in text: String, minLength: Int = 2) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= minLength }
    }

    /// Classifies a live speech hypothesis arriving while TTS is speaking (or in the acoustic tail).
    /// - Confirmed echo (all or majority of words appear in `ttsSpokenWords`) -> `.dropEcho` (safe to discard).
    /// - Single non-echo word on built-in speakers (not an explicit cue) -> `.uncertain` (keep accumulating!).
    /// - Confirmed non-echo user speech (or explicit interrupt cue absent from TTS) -> `.allowBargeIn`.
    public static func evaluate(
        candidateText: String,
        ttsSpokenWords: Set<String>,
        usingBuiltInSpeaker: Bool
    ) -> VoiceBargeInDecision {
        let allWords = words(in: candidateText, minLength: 2)
        guard !allWords.isEmpty else { return .dropEcho }

        let nonEchoAll = allWords.filter { !ttsSpokenWords.contains($0) }
        let overlapAll = Double(allWords.count - nonEchoAll.count) / Double(allWords.count)

        let words3 = allWords.filter { $0.count >= 3 }
        let nonEcho3 = words3.filter { !ttsSpokenWords.contains($0) }
        let overlap3: Double = words3.isEmpty
            ? overlapAll
            : Double(words3.count - nonEcho3.count) / Double(words3.count)

        // Explicit short barge-in commands (`stop`, `wait`, `actually`, `cancel`, `no`, etc.):
        // ALWAYS require the cue to be absent from recent TTS playback (or accompanied by >=2 non-echo words)
        // so the assistant saying "No, everything works" never self-interrupts on either speakers or external audio!
        if let first = allWords.first, explicitInterruptCues.contains(first) {
            if !ttsSpokenWords.contains(first) || nonEcho3.count >= 2 {
                return .allowBargeIn
            }
            return .dropEcho
        }

        // Confirmed echo: zero non-echo words, or strong overlap with TTS spoken vocabulary
        if nonEchoAll.isEmpty {
            return .dropEcho
        }
        if !words3.isEmpty && overlap3 > 0.50 {
            return .dropEcho
        }

        if !usingBuiltInSpeaker {
            return (nonEchoAll.count >= 1 && overlap3 <= 0.45) ? .allowBargeIn : .dropEcho
        }

        // Built-in MacBook speakers: require >= 2 non-echo words with < 35% overlap to barge in;
        // if we currently have 1 non-echo word with low overlap, return `.uncertain` so progressive ASR
        // can accumulate the second word instead of discarding word-by-word!
        if nonEcho3.count >= 2 && overlap3 < 0.35 {
            return .allowBargeIn
        }
        if nonEchoAll.count >= 1 && overlap3 < 0.35 {
            return .uncertain
        }
        return .dropEcho
    }
}

/// Pure-Swift semantic/linguistic turn-taking endpointer for continuous Voice Mode.
/// Replaces rigid fixed silence timers with adaptive human-like turn-taking:
/// - Fast commit (~0.68s) on clearly complete questions, commands, and punctuated sentences.
/// - Standard (~1.05s) on neutral complete phrases.
/// - Extended patience (~2.15s) when the speaker pauses mid-thought on a dangling clause,
///   conjunction, preposition, filler word, or trailing comma/dash.
public enum VoiceTurnEndpointer {
    public static let fastCompleteSilenceSeconds: TimeInterval = 0.68
    public static let standardSilenceSeconds: TimeInterval = 1.05
    public static let incompleteClauseSilenceSeconds: TimeInterval = 2.15

    private static let continuationTailWords: Set<String> = [
        // Fillers / hesitations
        "um", "uh", "hmm", "hm", "er", "erm", "ah", "uhh", "umm", "like", "well",
        // Conjunctions & subordinators
        "and", "or", "but", "so", "because", "since", "while", "when", "if", "unless", "although", "though", "then", "that", "which", "who", "where",
        // Prepositions & articles
        "to", "for", "of", "in", "on", "at", "with", "from", "into", "about", "by", "as", "than", "the", "a", "an", "my", "your", "our", "this", "these", "those",
        // Auxiliary / modal verbs dangling before main verb
        "could", "would", "should", "can", "will", "might", "may", "must", "is", "are", "was", "were", "have", "has", "had", "do", "does", "did"
    ]

    private static let quickCompletePhrases: Set<String> = [
        "yes", "yeah", "yep", "sure", "no", "nope", "stop", "cancel", "wait", "pause",
        "go ahead", "do it", "ship it", "sounds good", "looks good", "thanks", "thank you",
        "never mind", "nevermind", "continue", "keep going", "next", "done"
    ]

    private static let backchannelOnlyPhrases: Set<String> = [
        "mhm", "mm", "mmm", "hmm", "hm", "uh huh", "uh-huh", "aha", "uh", "um",
        "right", "yeah", "yep", "ok", "okay", "cool", "got it", "nice"
    ]

    /// True when the spoken text is ONLY a brief conversational backchannel ("mhm", "uh-huh", "yeah", "okay")
    /// that should not abruptly kill an active assistant explanation on its own.
    public static func isBackchannelOnly(_ rawText: String) -> Bool {
        let normalized = rawText
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !normalized.isEmpty else { return false }
        return backchannelOnlyPhrases.contains(normalized)
    }

    /// Returns the adaptive silence duration (in seconds) to wait before committing `transcript`.
    public static func recommendedSilenceTimeout(for rawTranscript: String) -> TimeInterval {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return standardSilenceSeconds }

        // Trailing comma, colon, semicolon, or dash signals an unfinished clause
        if let lastChar = trimmed.last, ",;:—–-".contains(lastChar) {
            return incompleteClauseSilenceSeconds
        }

        let words = trimmed
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard let lastWord = words.last else { return standardSilenceSeconds }

        // Short decisive confirmations / commands commit immediately
        let joined = words.joined(separator: " ")
        if quickCompletePhrases.contains(joined) {
            return fastCompleteSilenceSeconds
        }

        // Trailing filler, conjunction, preposition, or dangling auxiliary holds the floor
        if continuationTailWords.contains(lastWord) {
            return incompleteClauseSilenceSeconds
        }

        // Very short 1-word fragment (that isn't a quick command) gets a slightly gentler pause
        if words.count == 1 && !trimmed.hasSuffix("?") && !trimmed.hasSuffix("!") && !trimmed.hasSuffix(".") {
            return standardSilenceSeconds
        }

        // Complete punctuated question/statement commits crisply
        if let lastChar = trimmed.last, "?!.".contains(lastChar) {
            return fastCompleteSilenceSeconds
        }

        // Natural question openers with >= 4 words ("what is the...", "can you show me...") commit crisply
        if words.count >= 4, let first = words.first,
           ["what", "whats", "where", "when", "why", "how", "who", "show", "tell", "explain", "open", "run", "check"].contains(first) {
            return fastCompleteSilenceSeconds + 0.12
        }

        return standardSilenceSeconds
    }
}

/// Linguistic + acoustic silence endpointing strictly for Dedicated Desktop Pilot Mode.
///
/// Prevents mid-word / mid-command chopping (`"Open"` / `"Safari"`, `"Minim"` / `"ize"`,
/// `"Switch the 1st"` / `"tab"`) while still committing complete commands crisply even on
/// MacBook Pro mics where `SpeechDetector` can stay noisy in room/fan ambience.
public enum VoicePilotEndpointingPolicy {
    public static let completeSilenceSeconds: TimeInterval = 0.42
    public static let completeTextQuiescenceSeconds: TimeInterval = 0.36
    public static let noisyFallbackSeconds: TimeInterval = 0.72
    public static let incompleteFragmentSilenceSeconds: TimeInterval = 1.25

    private static let danglingCommandWords: Set<String> = [
        "open", "launch", "switch", "go", "click", "tap", "press", "close", "scroll",
        "volume", "brightness", "move", "cursor", "type", "write", "dictate",
        "search", "find", "filter", "google", "visit", "show", "hide", "select",
        "the", "a", "an", "to", "for", "in", "on", "at", "of", "and", "or", "with",
        "1st", "2nd", "3rd", "4th", "5th", "first", "second", "third", "fourth", "fifth",
        "last", "next", "previous", "new", "please", "can", "you", "could", "just", "my"
    ]

    /// True when the spoken phrase ends on an unfinished verb, preposition, ordinal, or very short fragment
    /// where committing early would chop the command in half (e.g. `"Open"`, `"Switch the 1st"`, `"Minim"`).
    public static func isIncompleteFragment(_ rawTranscript: String) -> Bool {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let words = trimmed
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard let last = words.last else { return true }
        if danglingCommandWords.contains(last) {
            return true
        }
        // Single short token (e.g. "Minim", "Op", "Clo") without sentence-final punctuation — give ASR time to finish decoding!
        if words.count == 1 && last.count <= 5 && !trimmed.hasSuffix(".") && !trimmed.hasSuffix("!") && !trimmed.hasSuffix("?") {
            let validShortSingleCommands: Set<String> = [
                "mute", "undo", "redo", "copy", "paste", "save", "stop", "back", "quit", "hide",
                "enter", "tab", "send"
            ]
            if !validShortSingleCommands.contains(last) {
                return true
            }
        }
        return false
    }

    /// Evaluates whether the current Pilot utterance should be finalized and committed.
    /// Never commits while active vocal energy (`rmsActive == true`) is present!
    public static func shouldCommit(
        transcript: String,
        speechDetected: Bool,
        rmsActive: Bool,
        quietSinceVoice: TimeInterval,
        quietSinceText: TimeInterval
    ) -> Bool {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Never chop while the user is actively speaking into the mic!
        if rmsActive {
            return false
        }
        if isIncompleteFragment(trimmed) {
            return quietSinceVoice >= incompleteFragmentSilenceSeconds
                && quietSinceText >= (incompleteFragmentSilenceSeconds - 0.10)
        }
        if !speechDetected && quietSinceVoice >= completeSilenceSeconds && quietSinceText >= completeTextQuiescenceSeconds {
            return true
        }
        // Fallback when SpeechDetector stays sticky in room/fan noise but both mic RMS and text are quiet
        return quietSinceVoice >= noisyFallbackSeconds && quietSinceText >= noisyFallbackSeconds
    }

    /// Backwards-compatible overload for callers without explicit transcript/rmsActive.
    public static func shouldSoftCommit(
        speechDetected: Bool,
        quietSinceActivity: TimeInterval,
        quietSinceText: TimeInterval,
        smoothedLevel: Float
    ) -> Bool {
        shouldCommit(
            transcript: "complete command",
            speechDetected: speechDetected,
            rmsActive: smoothedLevel >= 0.35,
            quietSinceVoice: quietSinceActivity,
            quietSinceText: quietSinceText
        )
    }

    /// Clean, punctuation-safe exit matcher for Dedicated Desktop Pilot Mode.
    /// Prevents `"Stop music"` or `"Stop loading"` from killing Pilot on word 1!
    public static func shouldExitPilot(transcript: String, isFinalCommit: Bool) -> Bool {
        let norm = transcript
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !norm.isEmpty else { return false }
        if norm == "exit pilot" || norm == "stop pilot" || norm == "leave pilot" || norm == "quit pilot" || norm == "close pilot" {
            return true
        }
        if isFinalCommit && (norm == "stop" || norm == "abort" || norm == "cancel desktop" || norm == "stop desktop") {
            return true
        }
        return false
    }
}

/// Incremental sentence extractor for real-time LLM -> TTS streaming in Voice Mode.
/// Extracts each complete speakable sentence the millisecond it finishes streaming in `livePartialText`
/// (skipping fenced code blocks and protecting abbreviations/decimals/filenames like `v2.0` or `main.ts`),
/// enabling sub-second Time-To-First-Audio while keeping exact tail flushing when the turn finishes.
public struct VoiceStreamingSentenceExtractor: Equatable, Sendable {
    public private(set) var consumedCount: Int = 0
    public private(set) var hasExtractedAny: Bool = false
    private var lastSourcePrefix: String = ""

    private static let nonTerminalAbbreviations: Set<String> = [
        "e.g.", "i.e.", "etc.", "vs.", "mr.", "mrs.", "ms.", "dr.", "prof.", "st.", "jr.", "sr.", "inc.", "ltd.", "no.", "fig."
    ]

    public init() {}

    public mutating func reset() {
        consumedCount = 0
        hasExtractedAny = false
        lastSourcePrefix = ""
    }

    /// True if `text` belongs to the same assistant message block currently being streamed by this extractor.
    public func matchesActiveBlock(_ text: String) -> Bool {
        let probe = String(Self.stripLeadingWhitespace(text).prefix(32))
        guard !lastSourcePrefix.isEmpty, !probe.isEmpty else { return false }
        return probe.hasPrefix(lastSourcePrefix) || lastSourcePrefix.hasPrefix(probe)
    }

    private static func stripLeadingWhitespace(_ s: String) -> String {
        guard let idx = s.firstIndex(where: { !$0.isWhitespace }) else { return "" }
        return String(s[idx...])
    }

    /// Consumes and returns any newly completed speakable sentences from the live streaming `fullText`.
    /// Never emits incomplete sentences or text inside an unclosed ``` code fence.
    public mutating func extractReadySentences(from rawFullText: String) -> [String] {
        let fullText = Self.stripLeadingWhitespace(rawFullText)
        let prefixProbe = String(fullText.prefix(32))
        // If a brand-new message block replaced `fullText` (prefix diverged), reset cursor cleanly;
        // if `fullText` is simply a trailing-whitespace-trimmed finalization of the same block, keep consumedCount!
        if !lastSourcePrefix.isEmpty && !prefixProbe.isEmpty &&
            !prefixProbe.hasPrefix(lastSourcePrefix) && !lastSourcePrefix.hasPrefix(prefixProbe) {
            consumedCount = 0
            lastSourcePrefix = prefixProbe
        } else if lastSourcePrefix.isEmpty && !prefixProbe.isEmpty {
            lastSourcePrefix = prefixProbe
        }
        guard fullText.count > consumedCount else { return [] }

        let chars = Array(fullText)
        let n = chars.count
        var inCodeFence = false
        var lineStart = true
        var i = 0
        var fenceRanges: [(start: Int, end: Int)] = []
        var activeFenceStart: Int? = nil

        while i < n {
            if lineStart && i + 2 < n && chars[i] == "`" && chars[i + 1] == "`" && chars[i + 2] == "`" {
                if !inCodeFence {
                    inCodeFence = true
                    activeFenceStart = i
                } else {
                    // Consume to end of closing fence line
                    var endLine = i + 3
                    while endLine < n && chars[endLine] != "\n" { endLine += 1 }
                    if endLine < n { endLine += 1 }
                    if let s = activeFenceStart {
                        fenceRanges.append((s, endLine))
                    }
                    inCodeFence = false
                    activeFenceStart = nil
                    i = endLine
                    lineStart = true
                    continue
                }
            }
            if chars[i] == "\n" {
                lineStart = true
            } else if chars[i] != " " && chars[i] != "\t" {
                lineStart = false
            }
            i += 1
        }

        // Stop scanning before any currently open (unclosed) fenced code block
        let scanLimit = activeFenceStart ?? n
        guard scanLimit > consumedCount else { return [] }

        func insideClosedFence(_ idx: Int) -> Int? {
            for r in fenceRanges where idx >= r.start && idx < r.end {
                return r.end
            }
            return nil
        }

        var sentences: [String] = []
        var segStart = consumedCount
        var cursor = consumedCount

        while cursor < scanLimit {
            if let fenceEnd = insideClosedFence(cursor) {
                // Flush anything complete before the code block, then jump past the code block
                if cursor > segStart {
                    let raw = String(chars[segStart..<cursor])
                    if let clean = normalizeSpeakable(raw) {
                        sentences.append(clean)
                    }
                }
                cursor = min(fenceEnd, scanLimit)
                segStart = cursor
                consumedCount = cursor
                continue
            }

            let ch = chars[cursor]
            let isNewlineBreak = (ch == "\n")
            // First-sentence clause fast-start: on the very first unspoken chunk of a turn,
            // break at a natural clause delimiter (`, `, `; `, `: `, `— `) once we have >= 7 words
            // so Ari starts speaking ~0.5–1.5s sooner on long opening sentences!
            let isFirstClauseFastBreak: Bool = {
                guard !hasExtractedAny && sentences.isEmpty else { return false }
                guard ch == "," || ch == ";" || ch == ":" || ch == "—" || ch == "–" else { return false }
                guard cursor + 1 < scanLimit && chars[cursor + 1].isWhitespace else { return false }
                let candidate = String(chars[segStart...cursor])
                let spokenOnly = LivingOrbSpeechCueParser.stripInlineTags(candidate)
                let wordCount = spokenOnly.split(whereSeparator: { $0.isWhitespace }).count
                return wordCount >= 7
            }()
            let isPunctBreak: Bool = {
                guard ch == "." || ch == "!" || ch == "?" else { return false }
                guard cursor + 1 < scanLimit else { return false }
                let next = chars[cursor + 1]
                // Require whitespace or closing quote/paren followed by whitespace after terminal punctuation
                let followedByBoundary: Bool
                if next.isWhitespace {
                    followedByBoundary = true
                } else if (next == "\"" || next == "'" || next == ")" || next == "”"),
                          cursor + 2 < scanLimit, chars[cursor + 2].isWhitespace {
                    followedByBoundary = true
                } else {
                    followedByBoundary = false
                }
                guard followedByBoundary else { return false }
                if ch == "." {
                    // Guard numbered list prefix ("1. ", "2. ")
                    let prefix = String(chars[segStart...cursor]).trimmingCharacters(in: .whitespaces)
                    if !prefix.isEmpty && prefix.allSatisfy({ $0.isNumber || $0 == "." }) {
                        return false
                    }
                    // Guard decimals / versions ("3.14", "v2.0") and abbreviations ("e.g.", "Mr.")
                    if cursor > segStart && chars[cursor - 1].isNumber && cursor + 1 < scanLimit && chars[cursor + 1].isNumber {
                        return false
                    }
                    let tokenStart = findTokenStart(in: chars, before: cursor, floor: segStart)
                    let token = String(chars[tokenStart...cursor]).lowercased()
                    if Self.nonTerminalAbbreviations.contains(token) {
                        return false
                    }
                }
                return true
            }()

            if isNewlineBreak || isPunctBreak || isFirstClauseFastBreak {
                var endIdx = cursor + 1
                if isPunctBreak && endIdx < scanLimit && (chars[endIdx] == "\"" || chars[endIdx] == "'" || chars[endIdx] == ")" || chars[endIdx] == "”") {
                    endIdx += 1
                }
                let raw = String(chars[segStart..<endIdx])
                // For newline breaks, only emit if the line has real speakable content (skip bare markdown headers like "## Modes")
                if let clean = normalizeSpeakable(raw) {
                    // Don't split prematurely on an incomplete `[orb:...` tag
                    let openBracket = clean.range(of: "[orb:", options: [.caseInsensitive, .backwards])
                    let hasUnclosedTag = openBracket != nil && clean.range(of: "]", range: openBracket!.upperBound..<clean.endIndex) == nil
                    if hasUnclosedTag {
                        break
                    }
                    sentences.append(clean)
                    hasExtractedAny = true
                }
                cursor = endIdx
                while cursor < scanLimit && (chars[cursor] == " " || chars[cursor] == "\t" || chars[cursor] == "\n") {
                    cursor += 1
                }
                segStart = cursor
                consumedCount = cursor
                continue
            }

            cursor += 1
        }

        return sentences
    }

    /// Flushes any unspoken tail remaining at the end of `fullText` once the turn/entry completes.
    public mutating func flushTail(from rawFullText: String) -> [String] {
        let fullText = Self.stripLeadingWhitespace(rawFullText)
        var out = extractReadySentences(from: fullText)
        let chars = Array(fullText)
        guard consumedCount < chars.count else { return out }
        let tail = stripFencedCodeBlocks(String(chars[consumedCount..<chars.count]))
        consumedCount = chars.count
        if let clean = normalizeSpeakable(tail) {
            out.append(clean)
            hasExtractedAny = true
        }
        return out
    }

    private func findTokenStart(in chars: [Character], before dotIdx: Int, floor: Int) -> Int {
        var k = dotIdx
        while k > floor && !chars[k - 1].isWhitespace {
            k -= 1
        }
        return k
    }

    private func stripFencedCodeBlocks(_ text: String) -> String {
        guard text.contains("```") else { return text }
        if let re = try? NSRegularExpression(pattern: #"```[\s\S]*?(?:```|$)"#, options: []) {
            return re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: " ")
        }
        return text
    }

    private func normalizeSpeakable(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        // Strip markdown link URLs `[label](url)` -> `label`
        if let re = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^\)]+\)"#, options: []) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "$1")
        }
        // Strip leading markdown bullets/headings/numbering while keeping inline `[orb:...]` tags intact for LivingOrbSpeechCueParser!
        s = s.replacingOccurrences(of: #"^\s*(?:#{1,6}\s+|[-*•]\s+|\d+[\.)]\s+)"#, with: "", options: .regularExpression)
        for token in ["**", "__", "`"] {
            s = s.replacingOccurrences(of: token, with: "")
        }
        s = s.replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Must have at least 1 spoken alphanumeric char after stripping `[orb:...]` tags
        let spokenOnly = LivingOrbSpeechCueParser.stripInlineTags(s)
        guard spokenOnly.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        return s
    }
}

/// Safe, explicit hands-free voice command matcher for host-owned approval/question/plan cards in Voice Mode.
/// Security invariants:
/// - Strictly invoked ONLY on live human microphone transcripts (never agent output or TTS playback).
/// - NEVER grants `.allowAlways` by voice (at most single-action `.allowOnce`).
/// - Refuses voice approval when `defaultToNo == true` (destructive/sensitive requests stay click-only to approve,
///   while `"deny"` / `"cancel"` remains available by voice).
public enum VoiceApprovalDecision: Equatable, Sendable {
    case allowOnce
    case deny
    case selectOption(index: Int, label: String)
    case requiresClickToApprove
}

public enum VoiceApprovalCommandMatcher {
    private static let allowOncePhrases: Set<String> = [
        "approve", "approve it", "approve once", "allow", "allow it", "allow once",
        "yes allow", "yes approve", "go ahead", "approve plan", "looks good", "confirm"
    ]

    private static let denyPhrases: Set<String> = [
        "deny", "deny it", "reject", "reject it", "reject plan", "no", "no deny",
        "dont allow", "do not allow", "cancel", "block", "stop", "decline"
    ]

    public static func match(
        transcript: String,
        requestKind: String,
        defaultToNo: Bool,
        questionOptions: [String] = []
    ) -> VoiceApprovalDecision? {
        let normalized = transcript
            .lowercased()
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "'", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !normalized.isEmpty else { return nil }

        // Deny / cancel is always permitted by voice regardless of request kind or `defaultToNo`.
        if denyPhrases.contains(normalized) {
            return .deny
        }

        // 1. Multiple-choice question selection ("option 1", "first one", or exact option label)
        // Strictly honors `defaultToNo` (sensitive questions stay click-only to approve/submit!).
        if requestKind == "question" && !questionOptions.isEmpty {
            let ordinalMap: [(Set<String>, Int)] = [
                (["option 1", "option one", "number 1", "number one", "first", "first one", "the first one", "1", "one"], 0),
                (["option 2", "option two", "number 2", "number two", "second", "second one", "the second one", "2", "two"], 1),
                (["option 3", "option three", "number 3", "number three", "third", "third one", "the third one", "3", "three"], 2),
                (["option 4", "option four", "number 4", "number four", "fourth", "fourth one", "the fourth one", "4", "four"], 3)
            ]
            for (phrases, idx) in ordinalMap where idx < questionOptions.count {
                if phrases.contains(normalized) {
                    return defaultToNo ? .requiresClickToApprove : .selectOption(index: idx, label: questionOptions[idx])
                }
            }
            for (idx, opt) in questionOptions.enumerated() {
                let normOpt = opt
                    .lowercased()
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                if !normOpt.isEmpty && (normalized == normOpt || normalized == "choose \(normOpt)" || normalized == "pick \(normOpt)") {
                    return defaultToNo ? .requiresClickToApprove : .selectOption(index: idx, label: opt)
                }
            }
            return nil
        }

        // 2. Permission / Plan / Approval decision
        if allowOncePhrases.contains(normalized) {
            if defaultToNo {
                return .requiresClickToApprove
            }
            return .allowOnce
        }
        return nil
    }
}

/// Safe hands-free navigation and triage voice commands for Ari Voice Pulse.
///
/// HARD SECURITY INVARIANT:
/// Voice Pulse commands NEVER approve, deny, or resolve runtime approvals or decisions.
/// Any approval/permission utterance (`"approve"`, `"allow"`, `"confirm"`, etc.) returns `nil`
/// from `parse(_:)` and requires an explicit human tap on the visual approval card.
public enum VoicePulseCommand: Equatable, Sendable {
    case briefMe
    case peekProof
    case snoozeCurrent
    case openCurrentThread

    private static let disallowedApprovalTokens: Set<String> = [
        "approve", "approved", "allow", "allowed", "permit", "grant", "authorize",
        "confirm", "accept", "yes", "deny", "reject", "decline"
    ]

    private static let briefMePhrases: Set<String> = [
        "brief me",
        "whats happening",
        "what is happening",
        "give me a pulse",
        "pulse",
        "voice pulse",
        "status update",
        "whats the status",
        "what is the status",
        "catch me up",
        "give me a brief",
        "whats going on",
        "what is going on"
    ]

    private static let peekProofPhrases: Set<String> = [
        "show proof",
        "show that proof",
        "show the proof",
        "peek proof",
        "peek that proof",
        "show the diff",
        "show diff",
        "peek diff",
        "show changes",
        "show stage",
        "peek stage"
    ]

    private static let snoozePhrases: Set<String> = [
        "snooze",
        "snooze it",
        "snooze this",
        "snooze that",
        "remind me later",
        "defer it",
        "defer this"
    ]

    private static let openThreadPhrases: Set<String> = [
        "open thread",
        "open that thread",
        "open this thread",
        "open the thread",
        "go to thread",
        "show thread",
        "switch to thread"
    ]

    private static func normalizeTokens(_ raw: String) -> [String] {
        raw.lowercased()
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "'", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// True if the utterance is a short imperative attempt to approve/allow/confirm/deny an action by voice
    /// (strictly forbidden for auto-execution in Voice Pulse, while allowing normal coding prompts like
    /// "confirm the tests pass" or "explain why we deny access" to pass through untouched).
    public static func isDisallowedApprovalUtterance(_ transcript: String) -> Bool {
        let tokens = normalizeTokens(transcript)
        guard !tokens.isEmpty, tokens.count <= 4 else { return false }
        guard let first = tokens.first else { return false }
        let affirmativeLead: Set<String> = ["yes", "yeah", "yep", "ok", "okay", "please", "go", "sure", "no", "nope"]
        if disallowedApprovalTokens.contains(first) {
            return true
        }
        if affirmativeLead.contains(first), tokens.dropFirst().contains(where: { disallowedApprovalTokens.contains($0) }) {
            return true
        }
        return false
    }

    /// Parses a live human speech transcript into a strictly safe Voice Pulse navigation/triage command.
    /// Returns `nil` for any approval/permission utterance (`"approve"`, `"allow"`, `"confirm"`, etc.).
    public static func parse(_ transcript: String) -> VoicePulseCommand? {
        let tokens = normalizeTokens(transcript)
        guard !tokens.isEmpty, tokens.count <= 6 else { return nil }

        // Hard security invariant: never parse approval/deny/confirm utterances as Voice Pulse commands.
        if tokens.contains(where: { disallowedApprovalTokens.contains($0) }) {
            return nil
        }

        let normalized = tokens.joined(separator: " ")
        if briefMePhrases.contains(normalized) { return .briefMe }
        if peekProofPhrases.contains(normalized) { return .peekProof }
        if snoozePhrases.contains(normalized) { return .snoozeCurrent }
        if openThreadPhrases.contains(normalized) { return .openCurrentThread }
        return nil
    }
}

/// Strictly read-only UI navigation intents parsed from human Ari voice catch-up follow-ups.
public enum AriWorkNavigationIntent: Equatable, Sendable {
    /// Opens the 1-based ordinal Work item (`1...5`) from the current Work Brief.
    case openBriefOrdinal(Int)
    /// Opens Proof Peek or branch diff for the currently active/selected Work item.
    case openProofOrDiff(preferDiff: Bool)
    /// Navigates Flow to `Work` (unwinding `WorkDetailView` / peeked proof if open).
    case showWorkSurface
    /// Closes the active `WorkDetailView` back to the `Work` list.
    case closeWorkDetail
}

/// Strictly read-only UI navigation outcomes returned by `WorkspaceController.handleAriWorkVoiceNavigation(_:)`.
/// Returns `nil` ONLY when the utterance is unmatched (or rejected by the mutating/approval denylist)
/// so normal voice handling proceeds; returns `.unavailable(message:)` when a recognized navigation
/// command targets a missing/empty item so the utterance is consumed cleanly without ever falling
/// through to an agent prompt or pending approval denial.
public enum AriWorkNavigationOutcome: Equatable, Sendable {
    case openedWorkDetail(workId: String, ordinal: Int)
    case peekedWorkProof(workId: String, proofKind: FlowProofKind)
    case showedWorkSurface
    case closedWorkDetail
    case unavailable(message: String)
}

/// Deterministic, strictly read-only voice navigation parser for Ari catch-up follow-ups over `work_items`.
///
/// HARD SECURITY INVARIANT (`AGENTS.md`):
/// - NEVER matches any mutating, approval, landing, merging, launching, archiving, deleting,
///   or state-changing utterance (e.g., `"approve the first one"`, `"land it"`, `"archive #2"`).
/// - Any disallowed mutating/approval token anywhere in the utterance returns `nil` immediately.
public enum AriWorkNavigationParser {
    private static let disallowedMutatingTokens: Set<String> = [
        // Approvals & permissions
        "approve", "approved", "approving", "allow", "allowed", "allowing",
        "permit", "grant", "authorize", "confirm", "accept", "deny", "reject", "decline",
        "bypass", "override", "yes", "yeah", "yep", "ok", "okay", "sure",
        // Git / Worktree landing & mutations
        "land", "landing", "merge", "merging", "rebase", "push", "commit",
        "cherry", "reset", "revert", "checkout",
        // Work / Goal mutations & launches
        "delete", "remove", "archive", "trash", "destroy", "drop", "cancel", "kill", "stop",
        "launch", "start", "run", "execute", "deploy", "ship", "mark", "complete", "finish",
        "done", "reopen", "create", "add", "new", "edit", "update", "rename", "submit", "send",
        "resume", "continue", "extend", "snooze", "unsnooze", "claim", "release", "delegate",
        "audit", "council"
    ]

    private static let singleLeadVerbs: Set<String> = [
        "show", "open", "view", "inspect", "peek", "select"
    ]

    private static let twoWordLeadVerbs: Set<String> = [
        "pull up", "bring up", "go to", "switch to", "look at"
    ]

    private static let ordinalMap: [String: Int] = [
        "first": 1, "1st": 1, "1": 1, "one": 1,
        "second": 2, "2nd": 2, "2": 2, "two": 2,
        "third": 3, "3rd": 3, "3": 3, "three": 3,
        "fourth": 4, "4th": 4, "4": 4, "four": 4,
        "fifth": 5, "5th": 5, "5": 5, "five": 5
    ]

    private static let allowedTrailingOrdinalNouns: Set<String> = [
        "one", "item", "work", "brief", "card", "task", "detail", "details"
    ]

    private static let diffPhrases: Set<String> = [
        "open the diff", "open diff", "open branch diff", "open the branch diff",
        "show the diff", "show me the diff", "show diff", "show branch diff", "show the branch diff",
        "peek the diff", "peek diff", "peek branch diff", "view the diff", "view diff",
        "show the changes", "show me the changes", "show changes",
        "open the changes", "open changes", "peek the changes", "peek changes"
    ]

    private static let proofPhrases: Set<String> = [
        "open the proof", "open proof", "show the proof", "show me the proof", "show proof",
        "peek the proof", "peek proof", "view the proof", "view proof"
    ]

    private static let showWorkPhrases: Set<String> = [
        "show my work", "show work", "open my work", "open work",
        "go to work", "go to my work", "switch to work", "switch to my work",
        "back to work", "back to my work", "back to the work list",
        "show work list", "show the work list"
    ]

    private static let closeDetailPhrases: Set<String> = [
        "close detail", "close the detail", "close work detail", "close this detail",
        "back to list", "back to the list", "exit detail", "leave detail"
    ]

    private static func tokenize(_ raw: String) -> [String] {
        // Normalize `#3` / `# 3` into `number 3` before stripping punctuation so `#1`..`#5` parse cleanly.
        var pre = raw.lowercased()
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "'", with: "")
        pre = pre.replacingOccurrences(of: "#", with: " number ")
        return pre
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    public static func parse(_ utterance: String) -> AriWorkNavigationIntent? {
        if VoicePulseCommand.isDisallowedApprovalUtterance(utterance) {
            return nil
        }
        let allTokens = tokenize(utterance)
        guard !allTokens.isEmpty, allTokens.count <= 10 else { return nil }

        // Hard security invariant: fail closed if ANY mutating/approval/landing/launching token is present.
        if allTokens.contains(where: { disallowedMutatingTokens.contains($0) }) {
            return nil
        }

        // Strip optional polite / wake prefixes (`"hey ari"`, `"ari"`, `"can you"`, `"could you"`, `"please"`).
        var tokens = allTokens
        if tokens.count >= 2 && tokens[0] == "hey" && tokens[1] == "ari" {
            tokens.removeFirst(2)
        } else if tokens.first == "ari" {
            tokens.removeFirst()
        }
        if tokens.count >= 2 && (tokens[0] == "can" || tokens[0] == "could") && tokens[1] == "you" {
            tokens.removeFirst(2)
        }
        if tokens.first == "please" {
            tokens.removeFirst()
        }
        if tokens.last == "please" {
            tokens.removeLast()
        }
        guard !tokens.isEmpty, tokens.count <= 8 else { return nil }

        let normalized = tokens.joined(separator: " ")
        if diffPhrases.contains(normalized) { return .openProofOrDiff(preferDiff: true) }
        if proofPhrases.contains(normalized) { return .openProofOrDiff(preferDiff: false) }
        if showWorkPhrases.contains(normalized) { return .showWorkSurface }
        if closeDetailPhrases.contains(normalized) { return .closeWorkDetail }

        // Parse ordinal navigation: `<lead-verb> [me] [the] [work] [item|number|no] <ordinal 1..5> [one|item|work item|...]`
        var rest = tokens
        if rest.count >= 2 && twoWordLeadVerbs.contains("\(rest[0]) \(rest[1])") {
            rest.removeFirst(2)
        } else if let first = rest.first, singleLeadVerbs.contains(first) {
            rest.removeFirst()
        } else {
            return nil
        }

        if rest.first == "me" { rest.removeFirst() }
        if rest.first == "the" { rest.removeFirst() }
        if rest.first == "work" && rest.count >= 2 { rest.removeFirst() }
        if let leadNoun = rest.first, (leadNoun == "item" || leadNoun == "number" || leadNoun == "no"), rest.count >= 2 {
            rest.removeFirst()
        }

        guard let ordToken = rest.first, let ordinal = ordinalMap[ordToken] else {
            return nil
        }
        rest.removeFirst()

        // Any trailing tokens must be strictly known benign brief-item nouns (0..2 tokens).
        guard rest.count <= 2, rest.allSatisfy({ allowedTrailingOrdinalNouns.contains($0) }) else {
            return nil
        }
        return .openBriefOrdinal(ordinal)
    }
}
