import Foundation

/// Pure-Foundation session title sanitization, eligibility checks, and compact fallback formatting.
///
/// Strictly zero `AppKit`, `SwiftUI`, or `FoundationModels` imports so `SuperspaceCore` stays
/// headless-testable and compiles identically on macOS 14–27.
public enum SessionTitleFormatter {
    public static let maxTitleWords = 6
    public static let maxTitleChars = 48
    public static let maxModelPromptChars = 500
    public static let fallbackPromptLengthThreshold = 52

    private static let placeholderTitles: Set<String> = [
        "new session",
        "superspace thread",
        "session",
        "untitled",
        "untitled session"
    ]

    private static let leadingLabelPrefixes: [String] = [
        "session title:",
        "thread title:",
        "chat title:",
        "title:",
        "summary:",
        "heading:",
        "subject:",
        "name:"
    ]

    private static let refusalPrefixes: [String] = [
        "i cannot",
        "i can't",
        "i'm sorry",
        "i am sorry",
        "sorry,",
        "i apologize",
        "as an ai",
        "unable to",
        "cannot generate",
        "cannot create",
        "cannot provide"
    ]

    private static let fillerPrefixes: [String] = [
        "hey ari",
        "hi ari",
        "hello ari",
        "hey there",
        "ari",
        "hey",
        "hi",
        "hello",
        "could you please",
        "can you please",
        "would you please",
        "will you please",
        "please could you",
        "please can you",
        "please",
        "could you",
        "can you",
        "would you",
        "will you",
        "i would like you to",
        "i'd like you to",
        "i want you to",
        "i need you to",
        "help me to",
        "help me",
        "let's",
        "lets",
        "do a quick check of",
        "do a quick check on",
        "do a check of",
        "do a check on",
        "do a quick review of",
        "do a review of",
        "take a quick look at",
        "take a look at",
        "have a look at",
        "check out",
        "look into"
    ]

    private static let trailingStopWords: Set<String> = [
        "a", "an", "and", "at", "by", "for", "from", "in", "of", "on", "or", "the", "to", "with"
    ]

    private static let wrapperCharacters = CharacterSet(charactersIn: "\"'`“”‘’#-*•_ \t\r\n")
    private static let trailingPunctuation = CharacterSet(charactersIn: ".!?:;,")

    /// Collapses arbitrary whitespace/newlines to single spaces and trims both ends.
    public static func collapseWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Sanitizes raw model output into a clean 1–6 word, <= 48 char title, or `nil` if empty or gibberish.
    public static func sanitizeModelTitle(_ raw: String) -> String? {
        // Pick the first non-empty line so multi-line explanations never pollute the title.
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var candidate = lines.first else { return nil }

        // Iteratively strip markdown/quote wrappers and label prefixes like "Title:".
        for _ in 0..<5 {
            let before = candidate
            candidate = candidate.trimmingCharacters(in: wrapperCharacters)
            let lowered = candidate.lowercased()
            for prefix in leadingLabelPrefixes {
                if lowered.hasPrefix(prefix) {
                    candidate = String(candidate.dropFirst(prefix.count))
                    break
                }
            }
            candidate = candidate.trimmingCharacters(in: wrapperCharacters)
            if candidate == before { break }
        }

        // Strip trailing sentence punctuation and stray wrappers.
        while let last = candidate.unicodeScalars.last,
              trailingPunctuation.contains(last) || wrapperCharacters.contains(last) {
            candidate.removeLast()
        }
        candidate = collapseWhitespace(candidate)
        guard !candidate.isEmpty else { return nil }

        // Reject refusals / meta-chatter.
        let lower = candidate.lowercased()
        for refusal in refusalPrefixes {
            if lower.hasPrefix(refusal) {
                return nil
            }
        }

        // Reject placeholder echoes.
        if placeholderTitles.contains(lower) {
            return nil
        }

        // Validate against gibberish: must contain letters/digits, reasonable signal ratio,
        // and no long repeated-character runs (e.g. "aaaaaa", "??????").
        if isGibberish(candidate) {
            return nil
        }

        // Enforce 1–6 words and <= 48 characters on clean word boundaries.
        let words = candidate.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return nil }

        var boundedWords = Array(words.prefix(maxTitleWords))
        if words.count > maxTitleWords {
            trimTrailingStopWords(&boundedWords)
        }

        var result = fitWords(boundedWords, maxChars: maxTitleChars)
        while let last = result.unicodeScalars.last,
              trailingPunctuation.contains(last) || wrapperCharacters.contains(last) {
            result.removeLast()
        }
        result = collapseWhitespace(result)
        guard !result.isEmpty, !isGibberish(result) else { return nil }
        return result
    }

    /// Returns `true` when `title` is nil, empty/whitespace-only, or a built-in placeholder title.
    public static func isPlaceholderTitle(_ title: String?) -> Bool {
        let normalized = collapseWhitespace(title ?? "")
        if normalized.isEmpty {
            return true
        }
        return placeholderTitles.contains(normalized.lowercased())
    }

    /// Returns `true` ONLY when the session has no custom user-chosen title:
    /// `currentTitle` is nil/empty, a default placeholder (`"New session"`, `"Superspace Thread"`),
    /// or literally equals `firstPrompt` / a host-truncated prefix of `firstPrompt`.
    ///
    /// Short manual renames (e.g. `"Fix login"` when `firstPrompt` starts with `"Fix login timeout…"`)
    /// intentionally return `false` so user-chosen titles are never overwritten.
    public static func needsAutoTitle(currentTitle: String?, firstPrompt: String?) -> Bool {
        if isPlaceholderTitle(currentTitle) {
            return true
        }
        let normalizedTitle = collapseWhitespace(currentTitle ?? "")
        return isHostFirstPromptTitle(normalizedTitle, firstPrompt: firstPrompt)
    }

    /// Returns `true` when it is still safe to apply an auto-generated title, requiring BOTH:
    /// 1. `needsAutoTitle(currentTitle: currentTitle, firstPrompt: firstPrompt)` is `true`, AND
    /// 2. `currentTitle` has not been manually changed since `initialTitleSnapshot` was captured
    ///    (it is still a placeholder, still equals `initialTitleSnapshot`, or only transitioned
    ///    from nil/placeholder to the host's initial raw `firstPrompt` echo).
    public static func canApplyAutoTitle(
        initialTitleSnapshot: String?,
        currentTitle: String?,
        firstPrompt: String?
    ) -> Bool {
        guard needsAutoTitle(currentTitle: currentTitle, firstPrompt: firstPrompt) else {
            return false
        }
        if isPlaceholderTitle(currentTitle) {
            return true
        }
        let normInitial = collapseWhitespace(initialTitleSnapshot ?? "")
        let normCurrent = collapseWhitespace(currentTitle ?? "")
        if normCurrent == normInitial {
            return true
        }
        if isPlaceholderTitle(initialTitleSnapshot) {
            return isHostFirstPromptTitle(normCurrent, firstPrompt: firstPrompt)
        }
        return false
    }

    private static func isHostFirstPromptTitle(_ normalizedTitle: String, firstPrompt: String?) -> Bool {
        guard let rawPrompt = firstPrompt else { return false }
        let normalizedPrompt = collapseWhitespace(rawPrompt)
        guard !normalizedPrompt.isEmpty else { return false }

        let lowerTitle = normalizedTitle.lowercased()
        let lowerPrompt = normalizedPrompt.lowercased()
        if lowerTitle == lowerPrompt {
            return true
        }

        // Match exact host raw-prompt slices (server/driver.ts slices at 120, messaging at 80, handoff at 160).
        let trimmedRaw = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        for sliceLen in [80, 120, 160] where trimmedRaw.count > sliceLen {
            let sliced = collapseWhitespace(String(trimmedRaw.prefix(sliceLen))).lowercased()
            if !sliced.isEmpty && lowerTitle == sliced {
                return true
            }
        }

        // Detect host/UI-truncated prefixes of a longer first prompt without misclassifying short manual renames.
        var hadEllipsis = false
        var base = lowerTitle
        if base.hasSuffix("…") {
            base.removeLast()
            hadEllipsis = true
        } else if base.hasSuffix("...") {
            base.removeLast(3)
            hadEllipsis = true
        }
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, lowerPrompt.count > base.count, lowerPrompt.hasPrefix(base) else {
            return false
        }

        if hadEllipsis {
            return base.count >= 24
        }
        return base.count >= 60
    }

    /// Produces a clean short fallback title (<= 48 chars) by stripping conversational filler
    /// and extracting the clean first clause. Used ONLY when on-device Apple Intelligence is unavailable.
    public static func compactFallbackTitle(for prompt: String) -> String {
        let rawFirstLine = prompt
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { collapseWhitespace(String($0)) }
            .first(where: { !$0.isEmpty }) ?? ""

        let originalNormalized = collapseWhitespace(rawFirstLine)
        guard !originalNormalized.isEmpty else { return "New session" }

        var cleaned = stripLeadingFiller(originalNormalized)
        cleaned = extractFirstClause(cleaned)
        cleaned = cleaned.trimmingCharacters(in: wrapperCharacters)
        while let last = cleaned.unicodeScalars.last, trailingPunctuation.contains(last) {
            cleaned.removeLast()
        }
        cleaned = collapseWhitespace(cleaned)

        if cleaned.isEmpty {
            cleaned = extractFirstClause(originalNormalized)
            while let last = cleaned.unicodeScalars.last, trailingPunctuation.contains(last) {
                cleaned.removeLast()
            }
            cleaned = collapseWhitespace(cleaned)
        }
        guard !cleaned.isEmpty else { return "New session" }

        let capitalized = capitalizeLeadingLetterIfNeeded(cleaned)
        let words = capitalized.split(separator: " ").map(String.init)
        let fitted = fitWords(words, maxChars: maxTitleChars)
        return fitted.isEmpty ? String(capitalized.prefix(maxTitleChars)) : fitted
    }

    /// Bounds the prompt excerpt passed to the on-device language model.
    public static func boundedModelPrompt(_ prompt: String, maxChars: Int = maxModelPromptChars) -> String {
        let normalized = collapseWhitespace(prompt)
        guard normalized.count > maxChars else { return normalized }
        let prefix = String(normalized.prefix(maxChars))
        if let lastSpace = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: lastSpace) > maxChars / 2 {
            return String(prefix[..<lastSpace])
        }
        return prefix
    }

    // MARK: - Helpers

    private static func isGibberish(_ text: String) -> Bool {
        var letterCount = 0
        var alnumCount = 0
        var nonSpaceCount = 0
        var maxRepeatRun = 1
        var currentRun = 1
        var prevChar: Character? = nil

        for ch in text {
            if ch == prevChar {
                currentRun += 1
                if currentRun > maxRepeatRun { maxRepeatRun = currentRun }
            } else {
                currentRun = 1
                prevChar = ch
            }
            if ch.isWhitespace { continue }
            nonSpaceCount += 1
            if ch.isLetter {
                letterCount += 1
                alnumCount += 1
            } else if ch.isNumber {
                alnumCount += 1
            }
        }

        // Must contain at least 2 letters (rejects "---", "12345", "???", single stray char).
        if letterCount < 2 { return true }
        // Reject long single-character runs like "aaaaaaa" or "zzzzzz".
        if maxRepeatRun >= 6 { return true }
        // Reject symbol soup where less than half of non-whitespace chars are alphanumeric.
        if nonSpaceCount > 0 && Double(alnumCount) / Double(nonSpaceCount) < 0.5 { return true }
        return false
    }

    private static func stripLeadingFiller(_ text: String) -> String {
        var s = text
        let sepChars = CharacterSet(charactersIn: " ,:;-—–")
        for _ in 0..<5 {
            let before = s
            s = s.trimmingCharacters(in: sepChars)
            let lowered = s.lowercased()
            var matched = false
            for filler in fillerPrefixes {
                guard lowered.hasPrefix(filler) else { continue }
                let afterIdx = s.index(s.startIndex, offsetBy: filler.count)
                if afterIdx == s.endIndex {
                    s = ""
                    matched = true
                    break
                }
                let nextScalar = s[afterIdx].unicodeScalars.first
                if let nextScalar, sepChars.contains(nextScalar) || nextScalar == "?" || nextScalar == "!" {
                    s = String(s[afterIdx...]).trimmingCharacters(in: sepChars)
                    matched = true
                    break
                }
            }
            if !matched || s == before { break }
        }
        return s.trimmingCharacters(in: sepChars)
    }

    private static func extractFirstClause(_ text: String) -> String {
        // Split on explicit clause separators (" — ", " - ", "; ") or sentence boundaries (". ", "? ", "! ")
        // only after at least 2 words so abbreviations/version numbers like "v2.0" stay intact.
        let scalars = Array(text.unicodeScalars)
        var wordCount = 0
        var inWord = false

        for i in 0..<scalars.count {
            let sc = scalars[i]
            let isSpace = CharacterSet.whitespaces.contains(sc)
            if !isSpace && !inWord {
                wordCount += 1
                inWord = true
            } else if isSpace {
                inWord = false
            }

            if wordCount >= 2 {
                if (sc == "." || sc == "?" || sc == "!" || sc == ";"),
                   i + 1 < scalars.count,
                   CharacterSet.whitespaces.contains(scalars[i + 1]) {
                    let prevIsDigit = i > 0 && CharacterSet.decimalDigits.contains(scalars[i - 1])
                    if !(sc == "." && prevIsDigit) {
                        return String(String.UnicodeScalarView(scalars[0..<i]))
                    }
                }
                if sc == "—", i > 0, CharacterSet.whitespaces.contains(scalars[i - 1]) {
                    return String(String.UnicodeScalarView(scalars[0..<i]))
                }
            }
        }
        return text
    }

    private static func capitalizeLeadingLetterIfNeeded(_ text: String) -> String {
        guard let first = text.first, first.isASCII, first.isLowercase else { return text }
        return first.uppercased() + text.dropFirst()
    }

    private static func trimTrailingStopWords(_ words: inout [String]) {
        while words.count > 1 {
            let lastClean = words.last!.lowercased().trimmingCharacters(in: trailingPunctuation)
            if trailingStopWords.contains(lastClean) {
                words.removeLast()
            } else {
                break
            }
        }
    }

    private static func fitWords(_ words: [String], maxChars: Int) -> String {
        guard !words.isEmpty else { return "" }
        var kept: [String] = []
        var length = 0
        for word in words {
            let added = kept.isEmpty ? word.count : word.count + 1
            if length + added <= maxChars {
                kept.append(word)
                length += added
            } else {
                break
            }
        }
        if kept.isEmpty {
            return String(words[0].prefix(maxChars))
        }
        if kept.count < words.count {
            trimTrailingStopWords(&kept)
        }
        return kept.joined(separator: " ")
    }
}
