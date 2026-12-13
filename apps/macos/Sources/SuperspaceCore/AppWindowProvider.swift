import Foundation
import Metal

/// Metadata describing a live capturable macOS application window surfaced by ScreenCaptureKit.
public struct CapturedAppWindowInfo: Identifiable, Equatable, Hashable, Sendable {
    public let windowID: UInt32
    public let pid: Int32
    public let appName: String
    public let bundleID: String
    public let windowTitle: String
    public let widthPt: Double
    public let heightPt: Double

    public var id: UInt32 { windowID }

    public init(
        windowID: UInt32,
        pid: Int32,
        appName: String,
        bundleID: String,
        windowTitle: String,
        widthPt: Double,
        heightPt: Double
    ) {
        self.windowID = windowID
        self.pid = pid
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.widthPt = widthPt
        self.heightPt = heightPt
    }

    public var displayTitle: String {
        let t = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.isEmpty || t.caseInsensitiveCompare(appName) == .orderedSame) ? appName : "\(appName) — \(t)"
    }
}

/// Platform-agnostic live texture provider supplying a captured macOS app window's GPU texture
/// (e.g. ScreenCaptureKit `IOSurface` -> `MTLTexture`) to `SuperspaceCore.MetalRenderer`.
public protocol AppWindowTextureProvider: AnyObject {
    var latestTexture: MTLTexture? { get }
    var isCapturing: Bool { get }
    var permissionGranted: Bool { get }
    var capturedWindow: CapturedAppWindowInfo? { get }
    var frameCount: UInt64 { get }
    var statusNote: String { get }
}

/// Result of matching a user prompt for an explicit live macOS app-window intent.
public struct AppWindowIntentMatch: Equatable, Sendable {
    public let appName: String
    public let window: CapturedAppWindowInfo?
    public let isPureOpenIntent: Bool

    public init(appName: String, window: CapturedAppWindowInfo?, isPureOpenIntent: Bool) {
        self.appName = appName
        self.window = window
        self.isPureOpenIntent = isPureOpenIntent
    }
}

/// Strict natural-language intent matcher distinguishing explicit macOS app-open / app-channel
/// commands from ordinary coding prose (e.g. `"fix the signal handler in C"` or `"check notes in the code"`).
public enum AppWindowIntentMatcher {
    private static let wellKnownAliases: [String: String] = [
        "signal": "Signal",
        "messages": "Messages",
        "imessage": "Messages",
        "slack": "Slack",
        "linear": "Linear",
        "calendar": "Calendar",
        "notes": "Notes",
        "apple notes": "Notes",
        "safari": "Safari",
        "discord": "Discord",
        "whatsapp": "WhatsApp",
        "mail": "Mail",
        "apple mail": "Mail",
        "finder": "Finder",
        "spotify": "Spotify",
        "figma": "Figma"
    ]

    private static let excludedSelfAppNames: Set<String> = [
        "superspace",
        "superspace-metal",
        "superspacemetal"
    ]

    private static let politePrefixes: [String] = [
        "hey superspace",
        "hey space",
        "hey ari",
        "ari",
        "could you please",
        "can you please",
        "would you please",
        "could you",
        "can you",
        "would you",
        "please",
        "let's",
        "lets"
    ]

    private static let pureOpenVerbs: [String] = [
        "bring up",
        "pull up",
        "switch to",
        "show me",
        "open",
        "show",
        "view",
        "focus"
    ]

    private static let pureOpenTrailingSuffixes: [String] = [
        "in superspace",
        "in the space",
        "on the canvas",
        "in space",
        "for me",
        "please",
        "here"
    ]

    private static let actionVerbs: [String] = [
        "bring up",
        "pull up",
        "message",
        "draft",
        "reply",
        "check",
        "tell",
        "text",
        "send",
        "read",
        "open",
        "show",
        "dm"
    ]

    private static let channelPrepositions: [String] = [
        "using",
        "via",
        "on",
        "in"
    ]

    public static func match(prompt: String, availableWindows: [CapturedAppWindowInfo]) -> AppWindowIntentMatch? {
        let normalized = normalizeWhitespace(prompt)
        guard !normalized.isEmpty else { return nil }

        let lowered = normalized.lowercased()
        let cleanedForPure = stripTrailingSentencePunctuation(lowered)

        // 1. Check pure open intent first (e.g. "open Signal", "bring up Linear in the space")
        if let pure = matchPureOpenIntent(cleanedForPure, availableWindows: availableWindows) {
            return pure
        }

        // 2. Check action + live-view channel intent (e.g. "tell Alex on Signal I'm running 5 min late")
        if let actionMatch = matchActionChannelIntent(lowered, availableWindows: availableWindows) {
            return actionMatch
        }

        return nil
    }

    // MARK: - Pure Open Intent

    private static func matchPureOpenIntent(
        _ cleanedLower: String,
        availableWindows: [CapturedAppWindowInfo]
    ) -> AppWindowIntentMatch? {
        var remainder = cleanedLower

        // Strip optional polite lead-in (at most twice, e.g. "hey space, can you ...")
        for _ in 0..<2 {
            var stripped = false
            for prefix in politePrefixes {
                if let after = stripLeadingPhrase(remainder, phrase: prefix) {
                    remainder = after
                    stripped = true
                    break
                }
            }
            if !stripped { break }
        }

        // Must begin with an explicit pure-open verb phrase
        var afterVerb: String? = nil
        for verb in pureOpenVerbs {
            if let after = stripLeadingPhrase(remainder, phrase: verb) {
                afterVerb = after
                break
            }
        }
        guard var target = afterVerb, !target.isEmpty else { return nil }

        // Strip optional trailing space/location suffixes (e.g. "in the space", "in superspace", "here")
        for _ in 0..<3 {
            var stripped = false
            for suffix in pureOpenTrailingSuffixes {
                if let before = stripTrailingPhrase(target, phrase: suffix) {
                    target = before
                    stripped = true
                    break
                }
            }
            if !stripped { break }
        }

        // Strip optional trailing "app" or "window" (e.g. "open Signal window", "open the Slack app")
        if let before = stripTrailingPhrase(target, phrase: "window") {
            target = before
        } else if let before = stripTrailingPhrase(target, phrase: "app") {
            target = before
        }
        if let afterThe = stripLeadingPhrase(target, phrase: "the") {
            target = afterThe
        }

        target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }

        guard let resolved = resolveAppCandidate(targetLower: target, availableWindows: availableWindows) else {
            return nil
        }

        return AppWindowIntentMatch(
            appName: resolved.appName,
            window: resolved.window,
            isPureOpenIntent: true
        )
    }

    // MARK: - Action + Channel Intent

    private static func matchActionChannelIntent(
        _ lowered: String,
        availableWindows: [CapturedAppWindowInfo]
    ) -> AppWindowIntentMatch? {
        guard containsAnyWordPhrase(lowered, phrases: actionVerbs) else {
            return nil
        }

        let candidates = buildCandidateAppKeys(availableWindows: availableWindows)
        guard !candidates.isEmpty else { return nil }

        // Scan for `(<preposition>) <app>` with strict token boundaries so code identifiers
        // like `in signal.c`, `on signal_handler`, or `in notes.md` never false-trigger.
        var bestMatch: (location: Int, length: Int, appName: String, window: CapturedAppWindowInfo?)? = nil

        for prep in channelPrepositions {
            for cand in candidates {
                let phrase = "\(prep) \(cand.keyLower)"
                guard let range = findStandaloneAppPhrase(in: lowered, phrase: phrase) else {
                    continue
                }
                let startOffset = lowered.distance(from: lowered.startIndex, to: range.lowerBound)
                let matchLen = cand.keyLower.count
                if let current = bestMatch {
                    // Prefer longer app name match, then earlier occurrence in prompt
                    if matchLen > current.length || (matchLen == current.length && startOffset < current.location) {
                        bestMatch = (startOffset, matchLen, cand.canonicalName, cand.window)
                    }
                } else {
                    bestMatch = (startOffset, matchLen, cand.canonicalName, cand.window)
                }
            }
        }

        guard let best = bestMatch else { return nil }
        return AppWindowIntentMatch(
            appName: best.appName,
            window: best.window,
            isPureOpenIntent: false
        )
    }

    // MARK: - Candidate & Window Resolution

    private struct AppCandidate {
        let keyLower: String
        let canonicalName: String
        let window: CapturedAppWindowInfo?
    }

    private static func buildCandidateAppKeys(availableWindows: [CapturedAppWindowInfo]) -> [AppCandidate] {
        var seen: Set<String> = []
        var result: [AppCandidate] = []

        // 1. Live running apps from availableWindows (largest window per app)
        for win in availableWindows {
            let trimmed = win.appName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            guard !key.isEmpty, !excludedSelfAppNames.contains(key), !seen.contains(key) else { continue }
            seen.insert(key)
            let largest = largestWindow(matchingAppName: trimmed, in: availableWindows)
            result.append(AppCandidate(
                keyLower: key,
                canonicalName: largest?.appName ?? trimmed,
                window: largest
            ))
        }

        // 2. Well-known macOS app aliases
        for (aliasKey, canonical) in wellKnownAliases {
            guard !seen.contains(aliasKey) else { continue }
            seen.insert(aliasKey)
            let largest = largestWindow(matchingAppName: canonical, in: availableWindows)
            result.append(AppCandidate(
                keyLower: aliasKey,
                canonicalName: largest?.appName ?? canonical,
                window: largest
            ))
        }

        // Longest keys first so multi-word app names ("Apple Notes", "Google Chrome") win over shorter prefixes
        result.sort { lhs, rhs in
            if lhs.keyLower.count != rhs.keyLower.count {
                return lhs.keyLower.count > rhs.keyLower.count
            }
            return lhs.keyLower < rhs.keyLower
        }
        return result
    }

    private static func resolveAppCandidate(
        targetLower: String,
        availableWindows: [CapturedAppWindowInfo]
    ) -> (appName: String, window: CapturedAppWindowInfo?)? {
        guard !excludedSelfAppNames.contains(targetLower) else { return nil }

        // Exact case-insensitive match against available windows first
        if let largest = largestWindow(matchingAppName: targetLower, in: availableWindows) {
            return (largest.appName, largest)
        }

        // Fallback to well-known macOS app aliases
        if let canonical = wellKnownAliases[targetLower] {
            let largest = largestWindow(matchingAppName: canonical, in: availableWindows)
            return (largest?.appName ?? canonical, largest)
        }

        return nil
    }

    private static func largestWindow(
        matchingAppName target: String,
        in availableWindows: [CapturedAppWindowInfo]
    ) -> CapturedAppWindowInfo? {
        var best: CapturedAppWindowInfo? = nil
        var bestArea: Double = -1
        for win in availableWindows {
            guard win.appName.caseInsensitiveCompare(target) == .orderedSame else { continue }
            let area = max(0, win.widthPt) * max(0, win.heightPt)
            if best == nil || area > bestArea {
                best = win
                bestArea = area
            }
        }
        return best
    }

    // MARK: - String & Boundary Helpers

    private static func normalizeWhitespace(_ input: String) -> String {
        let parts = input.split(whereSeparator: { $0.isWhitespace })
        return parts.joined(separator: " ")
    }

    private static func stripTrailingSentencePunctuation(_ s: String) -> String {
        var out = s
        while let last = out.last, last == "." || last == "!" || last == "?" || last == "," {
            out.removeLast()
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripLeadingPhrase(_ text: String, phrase: String) -> String? {
        guard text.hasPrefix(phrase) else { return nil }
        let idx = text.index(text.startIndex, offsetBy: phrase.count)
        guard idx < text.endIndex else { return nil }
        let next = text[idx]
        if next == " " || next == "," || next == ":" {
            return String(text[idx...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,:"))
        }
        return nil
    }

    private static func stripTrailingPhrase(_ text: String, phrase: String) -> String? {
        guard text.hasSuffix(phrase), text.count > phrase.count else { return nil }
        let idx = text.index(text.endIndex, offsetBy: -phrase.count)
        let prevIdx = text.index(before: idx)
        if text[prevIdx] == " " {
            return String(text[..<prevIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func containsAnyWordPhrase(_ text: String, phrases: [String]) -> Bool {
        for phrase in phrases {
            if findWordPhrase(in: text, phrase: phrase) != nil {
                return true
            }
        }
        return false
    }

    private static func findWordPhrase(in text: String, phrase: String) -> Range<String.Index>? {
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: phrase, options: [], range: searchStart..<text.endIndex) {
            let leftOK: Bool = {
                guard range.lowerBound > text.startIndex else { return true }
                return !isWordChar(text[text.index(before: range.lowerBound)])
            }()
            let rightOK: Bool = {
                guard range.upperBound < text.endIndex else { return true }
                return !isWordChar(text[range.upperBound])
            }()
            if leftOK && rightOK {
                return range
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return nil
    }

    /// Finds `<preposition> <appName>` ensuring code tokens like `in signal.c`, `in notes_v2`,
    /// `in src/notes`, or `on slack-bot` never match as a macOS app reference.
    private static func findStandaloneAppPhrase(in text: String, phrase: String) -> Range<String.Index>? {
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: phrase, options: [], range: searchStart..<text.endIndex) {
            let leftOK: Bool = {
                guard range.lowerBound > text.startIndex else { return true }
                let prev = text[text.index(before: range.lowerBound)]
                return !isWordChar(prev) && prev != "/" && prev != "-" && prev != "."
            }()

            let rightOK: Bool = {
                guard range.upperBound < text.endIndex else { return true }
                let next = text[range.upperBound]
                if isWordChar(next) || next == "/" || next == "-" {
                    return false
                }
                // Reject code filenames like `signal.c` or `notes.md`, while allowing sentence-ending period `on Signal.`
                if next == "." {
                    let afterDot = text.index(after: range.upperBound)
                    if afterDot < text.endIndex && isWordChar(text[afterDot]) {
                        return false
                    }
                }
                return true
            }()

            if leftOK && rightOK {
                return range
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return nil
    }
}
