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

        for base in ["Superspace", "Claude", "Codex", "Antigravity", "Tailscale", "Metal", "Swift"] {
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
