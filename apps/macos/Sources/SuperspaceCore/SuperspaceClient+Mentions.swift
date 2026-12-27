import Foundation
import simd

// MARK: - Canonical Inline Mentions Models & Catalog (Matches PR 1 contract byte-for-byte; 100% AppKit/UIKit/SwiftUI-free)

public struct InlineMentionHandleSpec: Equatable, Sendable, Hashable {
    public let handle: String      // Canonical display handle, e.g. "@Codex"
    public let backend: String     // "claude" | "codex" | "antigravity"
    public let model: String?      // Optional model alias, e.g. "opus", "astra", "pro"
    public let subtitle: String    // Calm sentence-case role/hint shown in autocomplete popup

    public init(handle: String, backend: String, model: String? = nil, subtitle: String) {
        self.handle = handle
        self.backend = backend
        self.model = model
        self.subtitle = subtitle
    }

    public var bareNameLowercased: String {
        let stripped = handle.hasPrefix("@") ? String(handle.dropFirst()) : handle
        return stripped.lowercased()
    }

    /// Deduplication key matching canonical target resolution (`backend` + optional `model`).
    public var targetKey: String {
        "\(backend.lowercased())::\((model ?? "").lowercased())"
    }
}

public struct ParsedLeadingMentions: Equatable, Sendable {
    public let targets: [InlineMentionHandleSpec]
    public let prompt: String
    public let rawInput: String

    public init(targets: [InlineMentionHandleSpec], prompt: String, rawInput: String) {
        self.targets = targets
        self.prompt = prompt
        self.rawInput = rawInput
    }

    /// Compact display string such as `"@Codex"` or `"@Codex & @Gemini"`.
    public var targetHandlesLabel: String {
        targets.map(\.handle).joined(separator: " & ")
    }
}

public struct MentionAutocompleteMatch: Equatable, Sendable {
    /// Text typed immediately after `@` (without `@`), e.g. `"co"` for `"@co"`.
    public let query: String
    /// Exact UTF-16 range of `@<query>` inside the composer text to replace on accept.
    public let replaceRangeUTF16: Range<Int>
    /// Already-completed leading handle(s) preceding this `@` token (0 or 1).
    public let existingTargets: [InlineMentionHandleSpec]
    /// Filtered candidate handles matching `query` (excluding already-selected targets).
    public let candidates: [InlineMentionHandleSpec]
    /// Full prefix string before caret so Escape dismissal can suppress re-opening until edited.
    public let fullPrefixBeforeCaret: String

    public init(
        query: String,
        replaceRangeUTF16: Range<Int>,
        existingTargets: [InlineMentionHandleSpec],
        candidates: [InlineMentionHandleSpec],
        fullPrefixBeforeCaret: String
    ) {
        self.query = query
        self.replaceRangeUTF16 = replaceRangeUTF16
        self.existingTargets = existingTargets
        self.candidates = candidates
        self.fullPrefixBeforeCaret = fullPrefixBeforeCaret
    }
}

public enum InlineMentionHelper {
    /// Maximum distinct cross-model inline mentions parsed from a single prompt.
    public static let maxTargetsPerPrompt: Int = 2

    /// Canonical handle catalog matching PR 1 byte-for-byte.
    public static let catalog: [InlineMentionHandleSpec] = [
        InlineMentionHandleSpec(handle: "@Codex", backend: "codex", model: nil, subtitle: "Second opinion"),
        InlineMentionHandleSpec(handle: "@Astra", backend: "codex", model: "astra", subtitle: "Deep audit"),
        InlineMentionHandleSpec(handle: "@Claude", backend: "claude", model: nil, subtitle: "Second opinion"),
        InlineMentionHandleSpec(handle: "@Opus", backend: "claude", model: "opus", subtitle: "Deep reasoning"),
        InlineMentionHandleSpec(handle: "@Gemini", backend: "antigravity", model: nil, subtitle: "Second opinion"),
        InlineMentionHandleSpec(handle: "@Pro", backend: "antigravity", model: "pro", subtitle: "Deep reasoning"),
        InlineMentionHandleSpec(handle: "@Sonnet", backend: "claude", model: "sonnet", subtitle: "Fast & thorough"),
        InlineMentionHandleSpec(handle: "@Sol", backend: "codex", model: "sol", subtitle: "Quick review"),
        InlineMentionHandleSpec(handle: "@Flash", backend: "antigravity", model: "flash", subtitle: "Fast answer"),
        InlineMentionHandleSpec(handle: "@Antigravity", backend: "antigravity", model: nil, subtitle: "Gemini agent")
    ]

    private static let catalogByLowerName: [String: InlineMentionHandleSpec] = {
        var map: [String: InlineMentionHandleSpec] = [:]
        for spec in catalog {
            map[spec.bareNameLowercased] = spec
        }
        return map
    }()

    public static func lookupHandle(_ rawToken: String) -> InlineMentionHandleSpec? {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bare = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        return catalogByLowerName[bare.lowercased()]
    }

    private static func isHandleWordChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
            || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
            || (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
            || scalar.value == 0x5F                           // _
    }

    private static func isHorizontalWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t"
    }

    private static func isAnyWhitespace(_ ch: Character) -> Bool {
        ch.isWhitespace || ch.isNewline
    }

    /// Parses 1 or 2 consecutive leading `@Handle` tokens (case-insensitive, strict word boundary)
    /// followed by whitespace (or optional `:`/`,` + whitespace) and a non-empty question.
    ///
    /// Never matches:
    /// - Emails (`foo@codex.com`, `@codex.com hi`)
    /// - Mid-sentence mentions (`please ask @Codex`, `check @MainActor`)
    /// - Unknown leading handles (`@MainActor func foo()`)
    /// - Bare handles with empty question (`@Codex`, `@Codex:`, `@Codex @Gemini`)
    public static func parseLeadingMentions(_ raw: String) -> ParsedLeadingMentions? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else { return nil }

        var idx = trimmed.startIndex
        var seenKeys = Set<String>()
        var targets: [InlineMentionHandleSpec] = []

        while idx < trimmed.endIndex && trimmed[idx] == "@" {
            let afterAt = trimmed.index(after: idx)
            var wordEnd = afterAt
            while wordEnd < trimmed.endIndex && isHandleWordChar(trimmed[wordEnd]) {
                wordEnd = trimmed.index(after: wordEnd)
            }
            guard wordEnd > afterAt else {
                // Bare "@" with no word
                break
            }
            let word = String(trimmed[afterAt..<wordEnd]).lowercased()
            guard let spec = catalogByLowerName[word] else {
                // Unknown handle: if at the very start -> not a mention; if after valid target(s) -> part of prompt
                break
            }

            // Strict word boundary after handle: must be whitespace, or optional `:`/`,` followed by whitespace.
            var nextIdx = wordEnd
            if nextIdx < trimmed.endIndex && (trimmed[nextIdx] == ":" || trimmed[nextIdx] == ",") {
                nextIdx = trimmed.index(after: nextIdx)
            }
            // Must have at least one whitespace character separating handle from the rest (rejects `@codex.com` and bare `@Codex`).
            guard nextIdx < trimmed.endIndex && isAnyWhitespace(trimmed[nextIdx]) else {
                if targets.isEmpty {
                    return nil
                }
                // If this was a trailing handle with no prompt after it (e.g. `@Codex @Gemini`), stop and let empty-prompt guard reject it.
                return nil
            }

            while nextIdx < trimmed.endIndex && isAnyWhitespace(trimmed[nextIdx]) {
                nextIdx = trimmed.index(after: nextIdx)
            }

            if !seenKeys.contains(spec.targetKey) {
                seenKeys.insert(spec.targetKey)
                if targets.count < maxTargetsPerPrompt {
                    targets.append(spec)
                }
            }
            idx = nextIdx
        }

        guard !targets.isEmpty else { return nil }
        let prompt = String(trimmed[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }

        return ParsedLeadingMentions(targets: targets, prompt: prompt, rawInput: trimmed)
    }

    /// Detects an active leading `@` autocomplete trigger right before the caret (either at the start
    /// of the composer or right after a first valid leading `@Handle `), returning filtered candidate
    /// handles and the exact UTF-16 range to replace.
    public static func matchMentionAutocomplete(textBeforeCaret: String) -> MentionAutocompleteMatch? {
        guard !textBeforeCaret.isEmpty else { return nil }
        // Never trigger after a newline in the leading prefix
        guard !textBeforeCaret.contains("\n"), !textBeforeCaret.contains("\r") else { return nil }

        var idx = textBeforeCaret.startIndex
        while idx < textBeforeCaret.endIndex && isHorizontalWhitespace(textBeforeCaret[idx]) {
            idx = textBeforeCaret.index(after: idx)
        }
        guard idx < textBeforeCaret.endIndex && textBeforeCaret[idx] == "@" else {
            return nil
        }

        var existingTargets: [InlineMentionHandleSpec] = []
        var existingKeys = Set<String>()

        while idx < textBeforeCaret.endIndex {
            guard textBeforeCaret[idx] == "@" else {
                return nil
            }
            let tokenStart = idx
            let afterAt = textBeforeCaret.index(after: idx)
            var wordEnd = afterAt
            while wordEnd < textBeforeCaret.endIndex && isHandleWordChar(textBeforeCaret[wordEnd]) {
                wordEnd = textBeforeCaret.index(after: wordEnd)
            }

            // If we reached the caret right after `@<query>`, this is our live autocomplete trigger!
            if wordEnd == textBeforeCaret.endIndex {
                // Enforce 2-target cap: don't suggest a 3rd handle after 2 distinct leading handles.
                guard existingTargets.count < maxTargetsPerPrompt else { return nil }
                let query = String(textBeforeCaret[afterAt..<wordEnd])
                let candidates = filterCandidates(query: query, excludingKeys: existingKeys)
                guard !candidates.isEmpty else { return nil }
                let loUTF16 = textBeforeCaret.utf16.distance(from: textBeforeCaret.utf16.startIndex, to: tokenStart)
                let hiUTF16 = textBeforeCaret.utf16.count
                return MentionAutocompleteMatch(
                    query: query,
                    replaceRangeUTF16: loUTF16..<hiUTF16,
                    existingTargets: existingTargets,
                    candidates: candidates,
                    fullPrefixBeforeCaret: textBeforeCaret
                )
            }

            // Otherwise, this `@word` must be a completed valid leading handle followed by separator + whitespace.
            guard wordEnd > afterAt else { return nil }
            let word = String(textBeforeCaret[afterAt..<wordEnd]).lowercased()
            guard let spec = catalogByLowerName[word] else { return nil }

            var sepIdx = wordEnd
            if sepIdx < textBeforeCaret.endIndex && (textBeforeCaret[sepIdx] == ":" || textBeforeCaret[sepIdx] == ",") {
                sepIdx = textBeforeCaret.index(after: sepIdx)
            }
            guard sepIdx < textBeforeCaret.endIndex && isHorizontalWhitespace(textBeforeCaret[sepIdx]) else {
                return nil
            }
            while sepIdx < textBeforeCaret.endIndex && isHorizontalWhitespace(textBeforeCaret[sepIdx]) {
                sepIdx = textBeforeCaret.index(after: sepIdx)
            }
            if !existingKeys.contains(spec.targetKey) {
                existingKeys.insert(spec.targetKey)
                existingTargets.append(spec)
            }
            if existingTargets.count >= maxTargetsPerPrompt {
                return nil
            }
            idx = sepIdx
        }

        return nil
    }

    private static func filterCandidates(query: String, excludingKeys: Set<String>) -> [InlineMentionHandleSpec] {
        let eligible = catalog.filter { !excludingKeys.contains($0.targetKey) }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            return eligible
        }
        let prefixMatches = eligible.filter { $0.bareNameLowercased.hasPrefix(q) }
        guard q.count >= 2 else { return prefixMatches }
        let prefixHandles = Set(prefixMatches.map(\.handle))
        let secondaryMatches = eligible.filter { spec in
            !prefixHandles.contains(spec.handle) && (
                spec.bareNameLowercased.contains(q)
                || spec.backend.lowercased().hasPrefix(q)
                || (spec.model?.lowercased().hasPrefix(q) ?? false)
            )
        }
        return prefixMatches + secondaryMatches
    }

    public static func backendDisplayName(_ backend: String?) -> String {
        switch (backend ?? "").lowercased() {
        case "codex": return "Codex"
        case "antigravity", "gemini": return "Gemini"
        default: return "Claude"
        }
    }
}

// MARK: - Canonical InlineMentionRecordModel (Resilient Codable)

public struct InlineMentionRecordModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let parentSessionId: String
    public let childSessionId: String
    public let handle: String
    public let backend: String
    public let profile: String?
    public let model: String?
    public let prompt: String
    public let rawInput: String
    public let replyToExcerpt: String?
    public let status: String // running | completed | failed | dismissed
    public let replyText: String?
    public let error: String?
    public let forwardedAt: Double?
    public let createdAt: Double
    public let updatedAt: Double
    public let finishedAt: Double?
    public let dismissedAt: Double?

    public init(
        id: String,
        parentSessionId: String = "",
        childSessionId: String = "",
        handle: String = "@Codex",
        backend: String = "codex",
        profile: String? = nil,
        model: String? = nil,
        prompt: String = "",
        rawInput: String = "",
        replyToExcerpt: String? = nil,
        status: String = "running",
        replyText: String? = nil,
        error: String? = nil,
        forwardedAt: Double? = nil,
        createdAt: Double = 0,
        updatedAt: Double = 0,
        finishedAt: Double? = nil,
        dismissedAt: Double? = nil
    ) {
        self.id = id
        self.parentSessionId = parentSessionId
        self.childSessionId = childSessionId
        self.handle = handle
        self.backend = backend
        self.profile = profile
        self.model = model
        self.prompt = prompt
        self.rawInput = rawInput
        self.replyToExcerpt = replyToExcerpt
        self.status = status
        self.replyText = replyText
        self.error = error
        self.forwardedAt = forwardedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
        self.dismissedAt = dismissedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, parentSessionId, childSessionId, handle, backend, profile, model
        case prompt, rawInput, replyToExcerpt, status, replyText, error
        case forwardedAt, createdAt, updatedAt, finishedAt, dismissedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.parentSessionId = try c.decodeIfPresent(String.self, forKey: .parentSessionId) ?? ""
        self.childSessionId = try c.decodeIfPresent(String.self, forKey: .childSessionId) ?? ""
        let rawHandle = try c.decodeIfPresent(String.self, forKey: .handle)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "codex"
        if !rawHandle.isEmpty {
            self.handle = rawHandle.hasPrefix("@") ? rawHandle : "@\(rawHandle)"
        } else {
            self.handle = "@\(InlineMentionHelper.backendDisplayName(self.backend))"
        }
        let rawProfile = try c.decodeIfPresent(String.self, forKey: .profile)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.profile = (rawProfile?.isEmpty == false) ? rawProfile : nil
        let rawModel = try c.decodeIfPresent(String.self, forKey: .model)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (rawModel?.isEmpty == false) ? rawModel : nil
        self.prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        let rawIn = try c.decodeIfPresent(String.self, forKey: .rawInput) ?? ""
        self.rawInput = rawIn.isEmpty ? "\(self.handle) \(self.prompt)".trimmingCharacters(in: .whitespaces) : rawIn
        let rawExcerpt = try c.decodeIfPresent(String.self, forKey: .replyToExcerpt)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.replyToExcerpt = (rawExcerpt?.isEmpty == false) ? rawExcerpt : nil
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "running"
        let rawReply = try c.decodeIfPresent(String.self, forKey: .replyText)
        self.replyText = (rawReply?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? rawReply : nil
        let rawErr = try c.decodeIfPresent(String.self, forKey: .error)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.error = (rawErr?.isEmpty == false) ? rawErr : nil
        self.forwardedAt = try c.decodeIfPresent(Double.self, forKey: .forwardedAt)
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        self.updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? self.createdAt
        self.finishedAt = try c.decodeIfPresent(Double.self, forKey: .finishedAt)
        self.dismissedAt = try c.decodeIfPresent(Double.self, forKey: .dismissedAt)
    }

    public var isRunning: Bool {
        status.lowercased() == "running"
    }

    public var isCompleted: Bool {
        status.lowercased() == "completed"
    }

    public var isFailed: Bool {
        status.lowercased() == "failed"
    }

    public var isDismissed: Bool {
        status.lowercased() == "dismissed" || (dismissedAt ?? 0) > 0
    }

    public var isSettled: Bool {
        !isRunning
    }

    public var isForwarded: Bool {
        (forwardedAt ?? 0) > 0
    }

    /// Display header title such as `"@Codex"`, `"@Claude · Opus"`, or `"@Gemini"`.
    public var headerTitle: String {
        let baseHandle = handle.hasPrefix("@") ? handle : "@\(handle)"
        if let m = model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            let bareHandle = String(baseHandle.dropFirst()).lowercased()
            let lowerModel = m.lowercased()
            if bareHandle != lowerModel && !bareHandle.contains(lowerModel) {
                let prettyModel = m.prefix(1).uppercased() + m.dropFirst()
                return "\(baseHandle) · \(prettyModel)"
            }
        }
        return baseHandle
    }

    /// Quiet status label matching UI spec (`Thinking…`, `Done`, `Failed`, `Forwarded`).
    public var statusDisplayLabel: String {
        if isRunning { return "Thinking…" }
        if isFailed { return "Failed" }
        if isForwarded { return "Forwarded" }
        if isDismissed { return "Dismissed" }
        return "Done"
    }

    public var isOptimisticPlaceholder: Bool {
        id.hasPrefix("optimistic-mention-")
    }
}

// MARK: - Response Envelopes & Mutation Results

public struct InlineMentionsListResponseModel: Equatable, Sendable, Codable {
    public let mentions: [InlineMentionRecordModel]

    public init(mentions: [InlineMentionRecordModel] = []) {
        self.mentions = mentions
    }

    private enum CodingKeys: String, CodingKey {
        case mentions, mention
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let list = try c.decodeIfPresent([InlineMentionRecordModel].self, forKey: .mentions) {
            self.mentions = list
        } else if let single = try c.decodeIfPresent(InlineMentionRecordModel.self, forKey: .mention) {
            self.mentions = [single]
        } else {
            self.mentions = []
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mentions, forKey: .mentions)
    }
}

public struct InlineMentionForwardResponseModel: Equatable, Sendable, Codable {
    public let mention: InlineMentionRecordModel?
    public let delivered: Bool
    public let needsResume: Bool?
    public let error: String?

    private enum CodingKeys: String, CodingKey {
        case mention, delivered, needsResume, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mention = try c.decodeIfPresent(InlineMentionRecordModel.self, forKey: .mention)
        self.delivered = try c.decodeIfPresent(Bool.self, forKey: .delivered) ?? false
        self.needsResume = try c.decodeIfPresent(Bool.self, forKey: .needsResume)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

public struct InlineMentionSingleResponseModel: Equatable, Sendable, Codable {
    public let mention: InlineMentionRecordModel?
    public let error: String?

    private enum CodingKeys: String, CodingKey {
        case mention, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mention = try c.decodeIfPresent(InlineMentionRecordModel.self, forKey: .mention)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

public struct InlineMentionCreateResult: Equatable, Sendable {
    public let ok: Bool
    public let unsupported: Bool
    public let mentions: [InlineMentionRecordModel]
    public let statusCode: Int
    public let message: String

    public init(
        ok: Bool,
        unsupported: Bool = false,
        mentions: [InlineMentionRecordModel] = [],
        statusCode: Int = 0,
        message: String = ""
    ) {
        self.ok = ok
        self.unsupported = unsupported
        self.mentions = mentions
        self.statusCode = statusCode
        self.message = message
    }
}

public struct InlineMentionForwardResult: Equatable, Sendable {
    public let ok: Bool
    public let delivered: Bool
    public let needsResume: Bool
    public let mention: InlineMentionRecordModel?
    public let statusCode: Int
    public let message: String

    public init(
        ok: Bool,
        delivered: Bool = false,
        needsResume: Bool = false,
        mention: InlineMentionRecordModel? = nil,
        statusCode: Int = 0,
        message: String = ""
    ) {
        self.ok = ok
        self.delivered = delivered
        self.needsResume = needsResume
        self.mention = mention
        self.statusCode = statusCode
        self.message = message
    }
}

public struct InlineMentionDismissResult: Equatable, Sendable {
    public let ok: Bool
    public let mention: InlineMentionRecordModel?
    public let statusCode: Int
    public let message: String

    public init(
        ok: Bool,
        mention: InlineMentionRecordModel? = nil,
        statusCode: Int = 0,
        message: String = ""
    ) {
        self.ok = ok
        self.mention = mention
        self.statusCode = statusCode
        self.message = message
    }
}

// MARK: - WCAG AA Verified Color Tokens for Inline Mentions (Dark Obsidian & Light Opal)

public struct InlineMentionVisualPalette: Equatable, Sendable {
    public let cardFill: SIMD4<Float>
    public let promptWellFill: SIMD4<Float>
    public let buttonFill: SIMD4<Float>
    public let buttonHoverFill: SIMD4<Float>
    public let primaryInk: SIMD4<Float>
    public let secondaryInk: SIMD4<Float>
    public let mutedInk: SIMD4<Float>
    public let goodInk: SIMD4<Float>
    public let badInk: SIMD4<Float>
    public let popoverRowHoverFill: SIMD4<Float>
    public let chipFill: SIMD4<Float>

    public static func resolve(light: Float) -> InlineMentionVisualPalette {
        InlineMentionVisualPalette(
            cardFill: mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.044),
                SIMD4<Float>(0.07, 0.07, 0.09, 0.046),
                light
            ),
            promptWellFill: mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.036),
                SIMD4<Float>(0.07, 0.07, 0.09, 0.040),
                light
            ),
            buttonFill: mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.092),
                SIMD4<Float>(0.07, 0.07, 0.09, 0.082),
                light
            ),
            buttonHoverFill: mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.145),
                SIMD4<Float>(0.07, 0.07, 0.09, 0.128),
                light
            ),
            primaryInk: mixColor(
                SIMD4<Float>(0.96, 0.96, 0.98, 0.98),
                SIMD4<Float>(0.08, 0.08, 0.10, 0.98),
                light
            ),
            secondaryInk: mixColor(
                SIMD4<Float>(0.80, 0.81, 0.85, 0.96),
                SIMD4<Float>(0.20, 0.21, 0.25, 0.96),
                light
            ),
            mutedInk: mixColor(
                SIMD4<Float>(0.68, 0.70, 0.75, 0.94),
                SIMD4<Float>(0.29, 0.30, 0.35, 0.96),
                light
            ),
            goodInk: mixColor(
                SIMD4<Float>(0.36, 0.86, 0.62, 0.98),
                SIMD4<Float>(0.05, 0.36, 0.21, 0.98),
                light
            ),
            badInk: mixColor(
                SIMD4<Float>(0.98, 0.50, 0.54, 0.98),
                SIMD4<Float>(0.68, 0.12, 0.18, 0.98),
                light
            ),
            popoverRowHoverFill: mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.115),
                SIMD4<Float>(0.07, 0.07, 0.09, 0.085),
                light
            ),
            chipFill: mixColor(
                SIMD4<Float>(0.09, 0.095, 0.115, 0.88),
                SIMD4<Float>(0.96, 0.962, 0.976, 0.94),
                light
            )
        )
    }

    public static func accentHairlineColor(for backend: String, status: String, light: Float) -> SIMD4<Float> {
        if status.lowercased() == "failed" {
            return mixColor(
                SIMD4<Float>(0.96, 0.42, 0.46, 0.88),
                SIMD4<Float>(0.76, 0.16, 0.22, 0.82),
                light
            )
        }
        switch backend.lowercased() {
        case "codex":
            return mixColor(
                SIMD4<Float>(0.54, 0.76, 0.98, 0.78),
                SIMD4<Float>(0.18, 0.46, 0.80, 0.74),
                light
            )
        case "antigravity", "gemini":
            return mixColor(
                SIMD4<Float>(0.62, 0.74, 0.98, 0.78),
                SIMD4<Float>(0.30, 0.40, 0.78, 0.72),
                light
            )
        default: // claude
            return mixColor(
                SIMD4<Float>(0.88, 0.76, 0.62, 0.76),
                SIMD4<Float>(0.62, 0.44, 0.24, 0.72),
                light
            )
        }
    }
}

// MARK: - Inline Mentions Client API Extension (100% AppKit-Free)

public extension SuperspaceClient {
    /// Fetches non-dismissed inline mentions for `sessionId` via `GET /api/sessions/:id/mentions?includeDismissed=0`.
    /// Guarded by monotonic per-session `mentionsFetchGen` + `hostSwitchGen` so stale responses never clobber
    /// newer state or another session, and older hosts returning 404/501 degrade silently with zero error banners.
    @discardableResult
    func fetchInlineMentions(sessionId: String, includeDismissed: Bool = false) async -> [InlineMentionRecordModel]? {
        let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSid.isEmpty, !trimmedSid.hasPrefix("offline-") else { return nil }
        let captured = snapshotRequestContextWithHostGen()
        let ctx = captured.context
        let myHostGen = captured.hostGen
        let myFetchGen: UInt64 = stateLock.withLock {
            mentionsFetchGen &+= 1
            return mentionsFetchGen
        }
        guard let encodedId = Self.encodePathSegment(trimmedSid),
              var comps = URLComponents(
                url: ctx.baseURL.appendingPathComponent("api/sessions/\(encodedId)/mentions"),
                resolvingAgainstBaseURL: false
              ) else {
            return nil
        }
        comps.queryItems = [URLQueryItem(name: "includeDismissed", value: includeDismissed ? "1" : "0")]
        guard let url = comps.url else { return nil }

        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.currentHostSwitchGen == myHostGen,
                  self.originString == ctx.origin,
                  let s = self.state,
                  s.activeSessionId == trimmedSid else { return }
            s.inlineMentionsLoading = true
        }

        let req = Self.makeAuthenticatedGet(url: url, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 || code == 501 {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.currentHostSwitchGen == myHostGen,
                          self.originString == ctx.origin,
                          let s = self.state else { return }
                    let allowed = self.stateLock.withLock { () -> Bool in
                        guard self.hostSwitchGen == myHostGen,
                              myFetchGen >= (self.lastAppliedMentionsFetchGenBySession[trimmedSid] ?? 0) else {
                            return false
                        }
                        self.lastAppliedMentionsFetchGenBySession[trimmedSid] = myFetchGen
                        return true
                    }
                    guard allowed else { return }
                    s.inlineMentionsSupported = false
                    s.inlineMentionsLoading = false
                    if s.activeSessionId == trimmedSid {
                        s.inlineMentions = []
                        s.inlineMentionsSessionId = trimmedSid
                        s.mentionPopupDismissedForQuery = nil
                        s.mentionBypassActive = false
                    }
                    s.markDirty()
                }
                return nil
            }
            guard (200..<300).contains(code),
                  let decoded = try? JSONDecoder().decode(InlineMentionsListResponseModel.self, from: data) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.currentHostSwitchGen == myHostGen,
                          self.originString == ctx.origin,
                          let s = self.state,
                          s.activeSessionId == trimmedSid else { return }
                    s.inlineMentionsLoading = false
                    s.markDirty()
                }
                return nil
            }

            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentHostSwitchGen == myHostGen,
                      self.originString == ctx.origin,
                      let s = self.state else { return }
                let allowed = self.stateLock.withLock { () -> Bool in
                    guard self.hostSwitchGen == myHostGen,
                          myFetchGen > (self.lastAppliedMentionsFetchGenBySession[trimmedSid] ?? 0) else {
                        return false
                    }
                    self.lastAppliedMentionsFetchGenBySession[trimmedSid] = myFetchGen
                    return true
                }
                guard allowed, s.activeSessionId == trimmedSid else { return }
                s.inlineMentionsSupported = true
                s.applyFetchedInlineMentions(decoded.mentions, sessionId: trimmedSid, fetchGen: myFetchGen)
            }
            return decoded.mentions
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentHostSwitchGen == myHostGen,
                      self.originString == ctx.origin,
                      let s = self.state,
                      s.activeSessionId == trimmedSid else { return }
                s.inlineMentionsLoading = false
                s.markDirty()
            }
            return nil
        }
    }

    /// Creates 1–2 inline cross-model mentions via `POST /api/sessions/:id/mentions`.
    @discardableResult
    func createInlineMention(
        sessionId: String,
        text: String,
        profile: String? = nil,
        clientId: String = UUID().uuidString,
        expectedHostGen: UInt64? = nil
    ) async -> InlineMentionCreateResult {
        let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSid.isEmpty, !trimmedText.isEmpty else {
            return InlineMentionCreateResult(ok: false, message: "Missing session or mention prompt.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return InlineMentionCreateResult(ok: false, message: "Host changed before sending mention.")
        }
        guard let encodedId = Self.encodePathSegment(trimmedSid),
              let url = URL(string: "/api/sessions/\(encodedId)/mentions", relativeTo: snap.context.baseURL) else {
            return InlineMentionCreateResult(ok: false, message: "Invalid session identifier.")
        }
        var body: [String: Any] = [
            "text": trimmedText,
            "clientId": clientId
        ]
        if let p = profile?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            body["profile"] = p
        }
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 || code == 501 {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.currentHostSwitchGen == hostGen,
                          self.originString == snap.context.origin,
                          let s = self.state else { return }
                    s.inlineMentionsSupported = false
                    s.inlineMentionOptimisticByClientId.removeValue(forKey: clientId)
                    s.markDirty()
                }
                return InlineMentionCreateResult(
                    ok: false,
                    unsupported: true,
                    statusCode: code,
                    message: "This host does not support inline @mentions yet."
                )
            }
            if (200..<300).contains(code),
               let decoded = try? JSONDecoder().decode(InlineMentionsListResponseModel.self, from: data) {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.currentHostSwitchGen == hostGen,
                          self.originString == snap.context.origin,
                          let s = self.state else { return }
                    s.inlineMentionOptimisticByClientId.removeValue(forKey: clientId)
                    if s.activeSessionId == trimmedSid {
                        for m in decoded.mentions {
                            s.upsertInlineMentionIfFresh(m)
                        }
                    }
                    s.markDirty()
                }
                return InlineMentionCreateResult(
                    ok: true,
                    mentions: decoded.mentions,
                    statusCode: code,
                    message: "Inline mention sent"
                )
            }
            let errMsg = Self.extractMentionError(data: data, decodedError: nil, fallback: "Couldn’t send inline mention (HTTP \(code))")
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentHostSwitchGen == hostGen,
                      self.originString == snap.context.origin,
                      let s = self.state else { return }
                s.inlineMentionOptimisticByClientId.removeValue(forKey: clientId)
                s.markDirty()
            }
            return InlineMentionCreateResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentHostSwitchGen == hostGen,
                      self.originString == snap.context.origin,
                      let s = self.state else { return }
                s.inlineMentionOptimisticByClientId.removeValue(forKey: clientId)
                s.markDirty()
            }
            return InlineMentionCreateResult(ok: false, message: "Couldn’t reach host to send inline mention.")
        }
    }

    /// Forwards a completed inline mention reply back into the parent thread via
    /// `POST /api/sessions/:id/mentions/:mentionId/forward`.
    @discardableResult
    func forwardInlineMention(
        sessionId: String,
        mentionId: String,
        allowResume: Bool = false,
        clientId: String = UUID().uuidString,
        expectedHostGen: UInt64? = nil
    ) async -> InlineMentionForwardResult {
        let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMid = mentionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSid.isEmpty, !trimmedMid.isEmpty else {
            return InlineMentionForwardResult(ok: false, message: "Missing mention identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return InlineMentionForwardResult(ok: false, message: "Host changed before forwarding mention.")
        }
        guard let encSid = Self.encodePathSegment(trimmedSid),
              let encMid = Self.encodePathSegment(trimmedMid),
              let url = URL(string: "/api/sessions/\(encSid)/mentions/\(encMid)/forward", relativeTo: snap.context.baseURL) else {
            return InlineMentionForwardResult(ok: false, message: "Invalid mention URL.")
        }
        let body: [String: Any] = [
            "allowResume": allowResume,
            "clientId": clientId
        ]
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(InlineMentionForwardResponseModel.self, from: data)
            if (200..<300).contains(code) {
                if let updated = decoded?.mention {
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              self.currentHostSwitchGen == hostGen,
                              self.originString == snap.context.origin,
                              let s = self.state,
                              s.activeSessionId == trimmedSid else { return }
                        s.inlineMentionNeedsResumeIds.remove(trimmedMid)
                        s.inlineMentionErrorsById.removeValue(forKey: trimmedMid)
                        s.upsertInlineMentionIfFresh(updated)
                        s.markDirty()
                    }
                }
                return InlineMentionForwardResult(
                    ok: true,
                    delivered: decoded?.delivered ?? true,
                    needsResume: false,
                    mention: decoded?.mention,
                    statusCode: code,
                    message: "Forwarded to thread"
                )
            }
            let errMsg = Self.extractMentionError(
                data: data,
                decodedError: decoded?.error,
                fallback: "Couldn’t forward reply (HTTP \(code))"
            )
            let inferredNeedsResume = (decoded?.needsResume == true)
                || (code == 409 && errMsg.lowercased().contains("resume"))
                || (code == 409 && errMsg.lowercased().contains("exited"))
            return InlineMentionForwardResult(
                ok: false,
                delivered: false,
                needsResume: inferredNeedsResume,
                mention: decoded?.mention,
                statusCode: code,
                message: errMsg
            )
        } catch {
            return InlineMentionForwardResult(ok: false, message: "Couldn’t reach host to forward reply.")
        }
    }

    /// Dismisses an inline mention card via `POST /api/sessions/:id/mentions/:mentionId/dismiss`.
    @discardableResult
    func dismissInlineMention(
        sessionId: String,
        mentionId: String,
        expectedHostGen: UInt64? = nil
    ) async -> InlineMentionDismissResult {
        let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMid = mentionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSid.isEmpty, !trimmedMid.isEmpty else {
            return InlineMentionDismissResult(ok: false, message: "Missing mention identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return InlineMentionDismissResult(ok: false, message: "Host changed before dismissing mention.")
        }
        guard let encSid = Self.encodePathSegment(trimmedSid),
              let encMid = Self.encodePathSegment(trimmedMid),
              let url = URL(string: "/api/sessions/\(encSid)/mentions/\(encMid)/dismiss", relativeTo: snap.context.baseURL) else {
            return InlineMentionDismissResult(ok: false, message: "Invalid mention URL.")
        }
        let req = Self.makeAuthenticatedPost(url: url, body: [:], context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(InlineMentionSingleResponseModel.self, from: data)
            if (200..<300).contains(code) {
                return InlineMentionDismissResult(
                    ok: true,
                    mention: decoded?.mention,
                    statusCode: code,
                    message: "Dismissed"
                )
            }
            let errMsg = Self.extractMentionError(
                data: data,
                decodedError: decoded?.error,
                fallback: "Couldn’t dismiss mention (HTTP \(code))"
            )
            return InlineMentionDismissResult(ok: false, mention: decoded?.mention, statusCode: code, message: errMsg)
        } catch {
            return InlineMentionDismissResult(ok: false, message: "Couldn’t reach host to dismiss mention.")
        }
    }

    /// Debounced SSE-triggered refresh for the active session's inline mentions.
    /// Captures host context, hostSwitchGen, and active sessionId BEFORE the debounce sleep.
    internal func scheduleDebouncedMentionsRefresh(forSessionId eventSessionId: String?) {
        let captured = snapshotRequestContextWithHostGen()
        let pinnedHostGen = captured.hostGen
        let pinnedOrigin = captured.context.origin
        let (targetSid, pinnedSelectionGen): (String?, UInt64) = stateLock.withLock {
            let active = _activeSessionId
            if let evSid = eventSessionId, !evSid.isEmpty {
                guard active == evSid else { return (nil, sessionSelectionGen) }
                return (evSid, sessionSelectionGen)
            }
            return (active, sessionSelectionGen)
        }
        guard let sid = targetSid, !sid.isEmpty, !sid.hasPrefix("offline-") else { return }

        let prevTask: Task<Void, Never>? = stateLock.withLock {
            let old = mentionsDebounceTask
            mentionsDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.currentHostSwitchGen == pinnedHostGen,
                      self.originString == pinnedOrigin,
                      self.isCurrentSelection(generation: pinnedSelectionGen),
                      self.currentActiveSessionId == sid else {
                    return
                }
                _ = await self.fetchInlineMentions(sessionId: sid)
            }
            return old
        }
        prevTask?.cancel()
    }

    private static func extractMentionError(data: Data, decodedError: String?, fallback: String) -> String {
        if let err = decodedError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return err
        }
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = (obj["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !err.isEmpty {
            return err
        }
        return fallback
    }
}
