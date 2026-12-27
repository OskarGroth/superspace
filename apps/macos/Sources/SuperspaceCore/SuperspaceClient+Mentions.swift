import Foundation
import simd

// MARK: - Canonical Inline Mentions Models & Catalog (Matches shared/mentions.ts byte-for-byte; 100% AppKit/UIKit/SwiftUI-free)

public struct InlineMentionHandleSpec: Equatable, Sendable, Hashable {
    public let handle: String      // Canonical display handle, e.g. "@Codex"
    public let backend: String     // "claude" | "codex" | "antigravity"
    public let model: String?      // Optional model hint, e.g. "opus", "astra", "pro"
    public let subtitle: String    // Canonical human-readable description matching shared/mentions.ts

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

    /// Deduplication key matching canonical target resolution (`backend` + optional `modelHint`).
    public var targetKey: String {
        "\(backend.lowercased()):\((model ?? "").lowercased())"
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
    /// Filtered candidate handles matching `query` (excluding already-selected target).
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

    /// Canonical handle catalog matching `shared/mentions.ts` byte-for-byte in order, aliases, backends, model hints, and descriptions.
    public static let catalog: [InlineMentionHandleSpec] = [
        InlineMentionHandleSpec(handle: "@Claude", backend: "claude", model: nil, subtitle: "Claude Code · default model"),
        InlineMentionHandleSpec(handle: "@Opus", backend: "claude", model: "opus", subtitle: "Claude Opus"),
        InlineMentionHandleSpec(handle: "@Sonnet", backend: "claude", model: "sonnet", subtitle: "Claude Sonnet"),
        InlineMentionHandleSpec(handle: "@Codex", backend: "codex", model: nil, subtitle: "Codex · default model"),
        InlineMentionHandleSpec(handle: "@Astra", backend: "codex", model: "astra", subtitle: "Codex Astra"),
        InlineMentionHandleSpec(handle: "@Sol", backend: "codex", model: "sol", subtitle: "Codex Sol"),
        InlineMentionHandleSpec(handle: "@Gemini", backend: "antigravity", model: nil, subtitle: "Gemini · Antigravity"),
        InlineMentionHandleSpec(handle: "@Antigravity", backend: "antigravity", model: nil, subtitle: "Antigravity · Gemini"),
        InlineMentionHandleSpec(handle: "@Pro", backend: "antigravity", model: "pro", subtitle: "Gemini Pro"),
        InlineMentionHandleSpec(handle: "@Flash", backend: "antigravity", model: "flash", subtitle: "Gemini Flash")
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

    private static func isAsciiLetter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
            || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
    }

    private static func isHandleBodyChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
            || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
            || (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
            || scalar.value == 0x5F                           // _
            || scalar.value == 0x2D                           // -
    }

    private static func isAnyWhitespace(_ ch: Character) -> Bool {
        ch.isWhitespace || ch.isNewline
    }

    /// Matches `LEADING_HANDLE_RE = /^@([A-Za-z][A-Za-z0-9_-]*)(?:[:,])?(?:\s+|$)/` at `start` of `str`.
    /// Returns the matched lowercase alias and the index immediately after the consumed match, or `nil`.
    private static func matchLeadingHandleToken(in str: String, from start: String.Index) -> (alias: String, nextIndex: String.Index)? {
        guard start < str.endIndex, str[start] == "@" else { return nil }
        let afterAt = str.index(after: start)
        guard afterAt < str.endIndex, isAsciiLetter(str[afterAt]) else { return nil }

        var wordEnd = str.index(after: afterAt)
        while wordEnd < str.endIndex && isHandleBodyChar(str[wordEnd]) {
            wordEnd = str.index(after: wordEnd)
        }

        var idx = wordEnd
        if idx < str.endIndex && (str[idx] == ":" || str[idx] == ",") {
            idx = str.index(after: idx)
        }

        // Must be followed by `\s+` or `$` (end of string)
        if idx < str.endIndex {
            guard isAnyWhitespace(str[idx]) else { return nil }
            while idx < str.endIndex && isAnyWhitespace(str[idx]) {
                idx = str.index(after: idx)
            }
        }

        let alias = String(str[afterAt..<wordEnd]).lowercased()
        return (alias, idx)
    }

    /// Parses 1 or 2 consecutive leading `@Handle` tokens matching `shared/mentions.ts:parseLeadingMentions` 1-to-1.
    ///
    /// - Stops consuming handles cleanly on any non-handle token after >=1 valid target and preserves the rest
    ///   as the question (e.g. `@Codex @Gemini.com check` -> target `@Codex`, prompt `@Gemini.com check`;
    ///   `@Codex @Gemini-test compare` -> target `@Codex`, prompt `@Gemini-test compare`).
    /// - Rejects emails (`foo@codex.com`), dotted domains (`@codex.com`), mid-sentence mentions, unknown
    ///   first handles (`@MainActor`), and bare handles with no question (`@Codex`, `@Codex @Gemini`).
    /// - Deduplicates by `(backend, model)` and caps at 2 targets per prompt.
    public static func parseLeadingMentions(_ raw: String) -> ParsedLeadingMentions? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else { return nil }

        var targets: [InlineMentionHandleSpec] = []
        var seenKeys = Set<String>()
        var pos = trimmed.startIndex

        while pos < trimmed.endIndex {
            guard let matched = matchLeadingHandleToken(in: trimmed, from: pos) else {
                break
            }
            guard let spec = catalogByLowerName[matched.alias] else {
                // Unknown leading handle: reject completely if no valid target matched yet;
                // otherwise stop consuming handles so `@MainActor` / `@Gemini-test` remains part of the question.
                if targets.isEmpty { return nil }
                break
            }

            if !seenKeys.contains(spec.targetKey) && targets.count < maxTargetsPerPrompt {
                seenKeys.insert(spec.targetKey)
                targets.append(spec)
            }
            pos = matched.nextIndex
        }

        guard !targets.isEmpty else { return nil }
        let question = String(trimmed[pos...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return nil }

        return ParsedLeadingMentions(targets: targets, prompt: question, rawInput: raw)
    }

    /// Matches a live `@` model autocomplete query right before the caret, matching `shared/mentions.ts:matchMentionQuery` 1-to-1:
    /// - `FIRST_QUERY_RE = /^(\s*)@([A-Za-z0-9_-]*)$/`
    /// - `SECOND_QUERY_RE = /^(\s*@([A-Za-z][A-Za-z0-9_-]*)(?:[:,])?\s+)@([A-Za-z0-9_-]*)$/`
    /// Note: `\s` matches horizontal whitespace AND newlines (so `@Codex\n@ge` triggers cleanly),
    /// while 2 completed handles (`@Codex @Codex @` or `@Codex @Gemini @`) never trigger.
    public static func matchMentionAutocomplete(textBeforeCaret: String) -> MentionAutocompleteMatch? {
        guard !textBeforeCaret.isEmpty, textBeforeCaret.contains("@") else { return nil }

        // 1. Check FIRST_QUERY_RE: `^(\s*)@([A-Za-z0-9_-]*)$`
        var idx = textBeforeCaret.startIndex
        while idx < textBeforeCaret.endIndex && isAnyWhitespace(textBeforeCaret[idx]) {
            idx = textBeforeCaret.index(after: idx)
        }
        guard idx < textBeforeCaret.endIndex, textBeforeCaret[idx] == "@" else {
            return nil
        }

        let firstAtIdx = idx
        let afterFirstAt = textBeforeCaret.index(after: firstAtIdx)
        var firstWordEnd = afterFirstAt
        while firstWordEnd < textBeforeCaret.endIndex && isHandleBodyChar(textBeforeCaret[firstWordEnd]) {
            firstWordEnd = textBeforeCaret.index(after: firstWordEnd)
        }

        if firstWordEnd == textBeforeCaret.endIndex {
            let query = String(textBeforeCaret[afterFirstAt..<firstWordEnd])
            let candidates = filterCandidates(query: query, excludeKey: nil)
            guard !candidates.isEmpty else { return nil }
            let loUTF16 = textBeforeCaret.utf16.distance(from: textBeforeCaret.utf16.startIndex, to: firstAtIdx)
            return MentionAutocompleteMatch(
                query: query,
                replaceRangeUTF16: loUTF16..<textBeforeCaret.utf16.count,
                existingTargets: [],
                candidates: candidates,
                fullPrefixBeforeCaret: textBeforeCaret
            )
        }

        // 2. Check SECOND_QUERY_RE: `^(\s*@([A-Za-z][A-Za-z0-9_-]*)(?:[:,])?\s+)@([A-Za-z0-9_-]*)$`
        guard afterFirstAt < firstWordEnd, isAsciiLetter(textBeforeCaret[afterFirstAt]) else {
            return nil
        }
        let firstAlias = String(textBeforeCaret[afterFirstAt..<firstWordEnd]).lowercased()
        guard let firstSpec = catalogByLowerName[firstAlias] else {
            return nil
        }

        var sepIdx = firstWordEnd
        if sepIdx < textBeforeCaret.endIndex && (textBeforeCaret[sepIdx] == ":" || textBeforeCaret[sepIdx] == ",") {
            sepIdx = textBeforeCaret.index(after: sepIdx)
        }
        guard sepIdx < textBeforeCaret.endIndex, isAnyWhitespace(textBeforeCaret[sepIdx]) else {
            return nil
        }
        while sepIdx < textBeforeCaret.endIndex && isAnyWhitespace(textBeforeCaret[sepIdx]) {
            sepIdx = textBeforeCaret.index(after: sepIdx)
        }

        guard sepIdx < textBeforeCaret.endIndex, textBeforeCaret[sepIdx] == "@" else {
            return nil
        }
        let secondAtIdx = sepIdx
        let afterSecondAt = textBeforeCaret.index(after: secondAtIdx)
        var secondWordEnd = afterSecondAt
        while secondWordEnd < textBeforeCaret.endIndex && isHandleBodyChar(textBeforeCaret[secondWordEnd]) {
            secondWordEnd = textBeforeCaret.index(after: secondWordEnd)
        }
        guard secondWordEnd == textBeforeCaret.endIndex else {
            return nil
        }

        let query = String(textBeforeCaret[afterSecondAt..<secondWordEnd])
        let candidates = filterCandidates(query: query, excludeKey: firstSpec.targetKey)
        guard !candidates.isEmpty else { return nil }
        let loUTF16 = textBeforeCaret.utf16.distance(from: textBeforeCaret.utf16.startIndex, to: secondAtIdx)
        return MentionAutocompleteMatch(
            query: query,
            replaceRangeUTF16: loUTF16..<textBeforeCaret.utf16.count,
            existingTargets: [firstSpec],
            candidates: candidates,
            fullPrefixBeforeCaret: textBeforeCaret
        )
    }

    private static func filterCandidates(query: String, excludeKey: String?) -> [InlineMentionHandleSpec] {
        let pool = excludeKey.map { key in catalog.filter { $0.targetKey != key } } ?? catalog
        let q = query.lowercased()
        if q.isEmpty {
            return pool
        }
        var startsAlias: [InlineMentionHandleSpec] = []
        var startsBackend: [InlineMentionHandleSpec] = []
        var includes: [InlineMentionHandleSpec] = []

        for spec in pool {
            if spec.bareNameLowercased.hasPrefix(q) {
                startsAlias.append(spec)
            } else if spec.backend.lowercased().hasPrefix(q) {
                startsBackend.append(spec)
            } else if spec.bareNameLowercased.contains(q) || spec.subtitle.lowercased().contains(q) {
                includes.append(spec)
            }
        }
        return startsAlias + startsBackend + includes
    }

    public static func backendDisplayName(_ backend: String?) -> String {
        switch (backend ?? "").lowercased() {
        case "codex": return "Codex"
        case "antigravity", "gemini": return "Gemini"
        default: return "Claude"
        }
    }

    /// True when the parent session status represents a non-running / exited runner requiring explicit resume.
    public static func isParentSessionExited(status: String?) -> Bool {
        switch (status ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "not-running", "exited", "ended", "stopped", "dead":
            return true
        default:
            return false
        }
    }

    /// Deterministic stable forwarding `clientId` per mention so retries after dropped HTTP responses
    /// always honor server-side idempotency and never deliver duplicate messages.
    public static func forwardClientId(for mentionId: String) -> String {
        "mention-fwd-\(mentionId)"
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

// MARK: - Pending / Failed Draft Recovery Models

public struct FailedInlineMentionDraft: Equatable, Sendable {
    public let clientId: String
    public let sessionId: String
    public let rawInput: String
    public let errorMessage: String

    public init(clientId: String, sessionId: String, rawInput: String, errorMessage: String) {
        self.clientId = clientId
        self.sessionId = sessionId
        self.rawInput = rawInput
        self.errorMessage = errorMessage
    }
}

/// Preserves the original idempotency `clientId` across auto-restore and explicit Restore actions
/// so resubmitting the exact same draft reuses the same server deduplication key.
public struct RestoredMentionClientId: Equatable, Sendable {
    public let sessionId: String
    public let rawInput: String
    public let clientId: String

    public init(sessionId: String, rawInput: String, clientId: String) {
        self.sessionId = sessionId
        self.rawInput = rawInput
        self.clientId = clientId
    }
}

/// Per-target optimistic dismissal key (`(sessionId, clientId, handleLowercased)`) so dismissing one
/// handle in a dual-target `@Codex @Gemini` prompt cancels ONLY that target and persists across session switches.
public struct PendingDismissMentionTargetKey: Hashable, Sendable {
    public let sessionId: String
    public let clientId: String
    public let handleLowercased: String

    public init(sessionId: String, clientId: String, handle: String) {
        self.sessionId = sessionId
        self.clientId = clientId
        self.handleLowercased = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
    public let code: String?
    public let error: String?

    private enum CodingKeys: String, CodingKey {
        case mention, delivered, needsResume, code, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mention = try c.decodeIfPresent(InlineMentionRecordModel.self, forKey: .mention)
        self.delivered = try c.decodeIfPresent(Bool.self, forKey: .delivered) ?? false
        self.needsResume = try c.decodeIfPresent(Bool.self, forKey: .needsResume)
        self.code = try c.decodeIfPresent(String.self, forKey: .code)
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
    public let linkInk: SIMD4<Float>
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
            linkInk: mixColor(
                SIMD4<Float>(0.62, 0.80, 1.00, 0.98),
                SIMD4<Float>(0.07, 0.30, 0.66, 0.98),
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
    /// Returns true ONLY when an HTTP 404/501 indicates an older host without the `/mentions` route
    /// (never treating a session-specific `"Session not found"` / `"Mention not found"` 404 as host incapability!).
    internal static func isUnsupportedMentionsRoute(statusCode: Int, data: Data) -> Bool {
        if statusCode == 501 { return true }
        guard statusCode == 404 else { return false }
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = (obj["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if err.contains("session") || err.contains("mention") || err.contains("parent") {
                return false
            }
        }
        return true
    }

    /// Fetches non-dismissed inline mentions for `sessionId` via `GET /api/sessions/:id/mentions?includeDismissed=0`.
    /// Guarded by monotonic `mentionsFetchGen`, `hostSwitchGen`, `sessionSelectionGen`, AND per-session `mentionsMutationGen`
    /// so stale responses never clobber newer mutations, never disable mentions globally across session switches,
    /// and never drop newly created cards.
    @discardableResult
    func fetchInlineMentions(sessionId: String, includeDismissed: Bool = false) async -> [InlineMentionRecordModel]? {
        let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSid.isEmpty, !trimmedSid.hasPrefix("offline-") else { return nil }
        let captured = snapshotRequestContextWithHostGen()
        let ctx = captured.context
        let myHostGen = captured.hostGen
        let (myFetchGen, mySelectionGen, startMutationGen): (UInt64, UInt64, UInt64) = stateLock.withLock {
            mentionsFetchGen &+= 1
            let mGen = mentionsMutationGenBySession[trimmedSid] ?? 0
            return (mentionsFetchGen, sessionSelectionGen, mGen)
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
                  self.isCurrentSelection(generation: mySelectionGen),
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
                let unsupportedRoute = Self.isUnsupportedMentionsRoute(statusCode: code, data: data)
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.currentHostSwitchGen == myHostGen,
                          self.isCurrentSelection(generation: mySelectionGen),
                          self.originString == ctx.origin,
                          let s = self.state,
                          s.activeSessionId == trimmedSid else { return }
                    let (allowed, mutationInvalidated) = self.stateLock.withLock { () -> (Bool, Bool) in
                        guard self.hostSwitchGen == myHostGen,
                              self.sessionSelectionGen == mySelectionGen else {
                            return (false, false)
                        }
                        if (self.mentionsMutationGenBySession[trimmedSid] ?? 0) != startMutationGen {
                            return (false, true)
                        }
                        guard myFetchGen >= (self.lastAppliedMentionsFetchGenBySession[trimmedSid] ?? 0) else {
                            return (false, false)
                        }
                        self.lastAppliedMentionsFetchGenBySession[trimmedSid] = myFetchGen
                        return (true, false)
                    }
                    if mutationInvalidated {
                        self.scheduleDebouncedMentionsRefresh(forSessionId: trimmedSid)
                        return
                    }
                    guard allowed else { return }
                    s.inlineMentionsLoading = false
                    if unsupportedRoute {
                        s.inlineMentionsSupported = false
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
                          self.isCurrentSelection(generation: mySelectionGen),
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
                      self.isCurrentSelection(generation: mySelectionGen),
                      self.originString == ctx.origin,
                      let s = self.state,
                      s.activeSessionId == trimmedSid else { return }
                let (allowed, mutationInvalidated) = self.stateLock.withLock { () -> (Bool, Bool) in
                    guard self.hostSwitchGen == myHostGen,
                          self.sessionSelectionGen == mySelectionGen else {
                        return (false, false)
                    }
                    if (self.mentionsMutationGenBySession[trimmedSid] ?? 0) != startMutationGen {
                        return (false, true)
                    }
                    guard myFetchGen > (self.lastAppliedMentionsFetchGenBySession[trimmedSid] ?? 0) else {
                        return (false, false)
                    }
                    self.lastAppliedMentionsFetchGenBySession[trimmedSid] = myFetchGen
                    return (true, false)
                }
                if mutationInvalidated {
                    self.scheduleDebouncedMentionsRefresh(forSessionId: trimmedSid)
                    return
                }
                guard allowed else { return }
                s.inlineMentionsSupported = true
                s.applyFetchedInlineMentions(decoded.mentions, sessionId: trimmedSid, fetchGen: myFetchGen)
            }
            return decoded.mentions
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentHostSwitchGen == myHostGen,
                      self.isCurrentSelection(generation: mySelectionGen),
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
        let mySelectionGen: UInt64 = stateLock.withLock {
            mentionsMutationGenBySession[trimmedSid, default: 0] &+= 1
            return sessionSelectionGen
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
                let unsupportedRoute = Self.isUnsupportedMentionsRoute(statusCode: code, data: data)
                let errMsg = Self.extractMentionError(
                    data: data,
                    decodedError: nil,
                    fallback: unsupportedRoute ? "This host does not support inline @mentions yet." : "Session not found."
                )
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.currentHostSwitchGen == hostGen,
                          self.originString == snap.context.origin,
                          let s = self.state else { return }
                    if unsupportedRoute && self.isCurrentSelection(generation: mySelectionGen) {
                        s.inlineMentionsSupported = false
                    }
                    s.inlineMentionOptimisticByClientId.removeValue(forKey: clientId)
                    s.markDirty()
                }
                return InlineMentionCreateResult(
                    ok: false,
                    unsupported: unsupportedRoute,
                    statusCode: code,
                    message: errMsg
                )
            }
            if (200..<300).contains(code),
               let decoded = try? JSONDecoder().decode(InlineMentionsListResponseModel.self, from: data) {
                stateLock.withLock {
                    if self.hostSwitchGen == hostGen {
                        mentionsMutationGenBySession[trimmedSid, default: 0] &+= 1
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.currentHostSwitchGen == hostGen,
                          self.originString == snap.context.origin,
                          let s = self.state else { return }
                    s.inlineMentionOptimisticByClientId.removeValue(forKey: clientId)
                    for m in decoded.mentions {
                        let targetKey = PendingDismissMentionTargetKey(
                            sessionId: trimmedSid,
                            clientId: clientId,
                            handle: m.handle
                        )
                        if s.pendingDismissMentionTargets.remove(targetKey) != nil {
                            if s.activeSessionId == trimmedSid {
                                // Keep authoritative record intact so failed auto-dismiss rollback can restore it cleanly!
                                s.upsertInlineMentionIfFresh(m)
                                s.inlineMentionDismissedIds.insert(m.id)
                                s.inlineMentionActionInFlightIds.insert(m.id)
                            }
                            Task { [weak self] in
                                guard let self else { return }
                                let dismissRes = await self.dismissInlineMention(
                                    sessionId: trimmedSid,
                                    mentionId: m.id,
                                    expectedHostGen: hostGen
                                )
                                DispatchQueue.main.async { [weak self] in
                                    guard let self,
                                          self.currentHostSwitchGen == hostGen,
                                          self.originString == snap.context.origin,
                                          let state = self.state else { return }
                                    state.inlineMentionActionInFlightIds.remove(m.id)
                                    guard state.activeSessionId == trimmedSid else { return }
                                    if dismissRes.ok {
                                        state.inlineMentions.removeAll { $0.id == m.id }
                                        state.inlineMentionErrorsById.removeValue(forKey: m.id)
                                        state.inlineMentionNeedsResumeIds.remove(m.id)
                                    } else {
                                        // P2 #7: Roll back failed auto-dismiss, surface error, and reconcile with host!
                                        state.inlineMentionDismissedIds.remove(m.id)
                                        state.inlineMentionErrorsById[m.id] = dismissRes.message
                                        Task { _ = await self.fetchInlineMentions(sessionId: trimmedSid) }
                                    }
                                    state.markDirty()
                                }
                            }
                        } else if s.activeSessionId == trimmedSid {
                            s.upsertInlineMentionIfFresh(m)
                        }
                    }
                    // Clean up any leftover pending-dismiss keys for this `(trimmedSid, clientId)` pair
                    s.pendingDismissMentionTargets = s.pendingDismissMentionTargets.filter {
                        !($0.sessionId == trimmedSid && $0.clientId == clientId)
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
                s.pendingDismissMentionTargets = s.pendingDismissMentionTargets.filter {
                    !($0.sessionId == trimmedSid && $0.clientId == clientId)
                }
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
                s.pendingDismissMentionTargets = s.pendingDismissMentionTargets.filter {
                    !($0.sessionId == trimmedSid && $0.clientId == clientId)
                }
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
        clientId: String? = nil,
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
        stateLock.withLock {
            mentionsMutationGenBySession[trimmedSid, default: 0] &+= 1
        }
        guard let encSid = Self.encodePathSegment(trimmedSid),
              let encMid = Self.encodePathSegment(trimmedMid),
              let url = URL(string: "/api/sessions/\(encSid)/mentions/\(encMid)/forward", relativeTo: snap.context.baseURL) else {
            return InlineMentionForwardResult(ok: false, message: "Invalid mention URL.")
        }
        let stableClientId = (clientId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? clientId!
            : InlineMentionHelper.forwardClientId(for: trimmedMid)
        let body: [String: Any] = [
            "allowResume": allowResume,
            "clientId": stableClientId
        ]
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(InlineMentionForwardResponseModel.self, from: data)
            if (200..<300).contains(code) {
                stateLock.withLock {
                    if self.hostSwitchGen == hostGen {
                        mentionsMutationGenBySession[trimmedSid, default: 0] &+= 1
                    }
                }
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
            let decodedCode = (decoded?.code ?? "").lowercased()
            let inferredNeedsResume = (decoded?.needsResume == true)
                || (decodedCode == "parent_exited")
                || (code == 409 && (errMsg.lowercased().contains("resume") || errMsg.lowercased().contains("exited") || errMsg.lowercased().contains("not running")))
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
        stateLock.withLock {
            mentionsMutationGenBySession[trimmedSid, default: 0] &+= 1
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
                stateLock.withLock {
                    if self.hostSwitchGen == hostGen {
                        mentionsMutationGenBySession[trimmedSid, default: 0] &+= 1
                    }
                }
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
    /// Separates the debounce timer from the in-flight GET task so rapid SSE bursts NEVER cancel an
    /// active GET or starve live updates; instead, events arriving mid-fetch coalesce into a single trailing refresh.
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

        let prevTimer: Task<Void, Never>? = stateLock.withLock {
            if mentionsInFlightRefreshBySession[sid] != nil {
                mentionsNeedsTrailingRefreshBySession.insert(sid)
                return nil
            }
            let old = mentionsDebounceTask
            mentionsDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self else { return }
                self.launchCoalescedMentionsRefresh(
                    sessionId: sid,
                    pinnedHostGen: pinnedHostGen,
                    pinnedOrigin: pinnedOrigin,
                    pinnedSelectionGen: pinnedSelectionGen
                )
            }
            return old
        }
        prevTimer?.cancel()
    }

    private func launchCoalescedMentionsRefresh(
        sessionId sid: String,
        pinnedHostGen: UInt64,
        pinnedOrigin: String,
        pinnedSelectionGen: UInt64
    ) {
        let shouldLaunch: Bool = stateLock.withLock {
            guard self.hostSwitchGen == pinnedHostGen,
                  self.sessionSelectionGen == pinnedSelectionGen,
                  self._activeSessionId == sid else {
                return false
            }
            if mentionsInFlightRefreshBySession[sid] != nil {
                mentionsNeedsTrailingRefreshBySession.insert(sid)
                return false
            }
            return true
        }
        guard shouldLaunch, self.originString == pinnedOrigin else { return }

        let fetchTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            defer {
                var needsTrailing = false
                self.stateLock.withLock {
                    self.mentionsInFlightRefreshBySession.removeValue(forKey: sid)
                    if self.mentionsNeedsTrailingRefreshBySession.remove(sid) != nil,
                       self.hostSwitchGen == pinnedHostGen,
                       self.sessionSelectionGen == pinnedSelectionGen,
                       self._activeSessionId == sid {
                        needsTrailing = true
                    }
                }
                if needsTrailing {
                    self.launchCoalescedMentionsRefresh(
                        sessionId: sid,
                        pinnedHostGen: pinnedHostGen,
                        pinnedOrigin: pinnedOrigin,
                        pinnedSelectionGen: pinnedSelectionGen
                    )
                }
            }
            _ = await self.fetchInlineMentions(sessionId: sid)
        }
        stateLock.withLock {
            mentionsInFlightRefreshBySession[sid] = fetchTask
        }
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
