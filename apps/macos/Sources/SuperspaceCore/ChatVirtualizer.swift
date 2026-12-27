import Foundation
import CoreGraphics

/// A single pre-measured styled text segment within a wrapped rich Markdown line.
/// For `.code` and local file-chip `.link` segments, `widthPt` includes horizontal chip padding
/// so translucent badges never collide with adjacent prose.
public struct StyledSegment: Equatable, Sendable {
    public let text: String
    public let role: FontRole
    public let kind: InlineRunKind
    public let xOffsetPt: Float
    public let widthPt: Float

    public init(text: String, role: FontRole, kind: InlineRunKind, xOffsetPt: Float, widthPt: Float) {
        self.text = text
        self.role = role
        self.kind = kind
        self.xOffsetPt = xOffsetPt
        self.widthPt = widthPt
    }
}

/// One wrapped line of rich inline Markdown with both its concatenated plain text
/// (for selection/copy/search), pre-measured styled segments for GPU drawing, and its
/// layout-captured trailing join separator for copy fidelity.
public struct WrappedRichLine: Equatable, Sendable {
    public let plainText: String
    public let segments: [StyledSegment]
    public let trailingJoin: LineJoinSeparator

    public init(
        plainText: String,
        segments: [StyledSegment],
        trailingJoin: LineJoinSeparator = .newline
    ) {
        self.plainText = plainText
        self.segments = segments
        self.trailingJoin = trailingJoin
    }
}

/// Canonical selectable line emitted from a virtualized chat block (shared between on-screen
/// registration and off-screen cross-viewport selection extraction).
public struct VirtualSelectableLine: Equatable, Sendable {
    public let blockId: String
    public let lineOrdinal: Int
    public let text: String
    public let trailingJoin: LineJoinSeparator

    public init(
        blockId: String,
        lineOrdinal: Int,
        text: String,
        trailingJoin: LineJoinSeparator = .newline
    ) {
        self.blockId = blockId
        self.lineOrdinal = lineOrdinal
        self.text = text
        self.trailingJoin = trailingJoin
    }
}

/// One item inside a collapsible semantic `.activityGroup` block (a tool call or thinking step).
public struct ActivityGroupItem: Equatable, Sendable {
    public let id: String
    public let entryKind: String // "tool" | "thinking"
    public let verb: String
    public let target: String
    public let category: ToolCategory
    public let isError: Bool
    public let patchStats: ToolPatchStats?
    public let isExpanded: Bool
    public let inputLines: [String]
    public let inputLineJoins: [LineJoinSeparator]
    public let diffLines: [String]
    public let outputLines: [String]
    public let outputLineJoins: [LineJoinSeparator]
    public let hasOutput: Bool
    public let hiddenLineCount: Int
    public let isOverflowExpanded: Bool

    public init(
        id: String,
        entryKind: String,
        verb: String,
        target: String,
        category: ToolCategory,
        isError: Bool,
        patchStats: ToolPatchStats? = nil,
        isExpanded: Bool = false,
        inputLines: [String] = [],
        inputLineJoins: [LineJoinSeparator] = [],
        diffLines: [String] = [],
        outputLines: [String] = [],
        outputLineJoins: [LineJoinSeparator] = [],
        hasOutput: Bool = false,
        hiddenLineCount: Int = 0,
        isOverflowExpanded: Bool = false
    ) {
        self.id = id
        self.entryKind = entryKind
        self.verb = verb
        self.target = target
        self.category = category
        self.isError = isError
        self.patchStats = patchStats
        self.isExpanded = isExpanded
        self.inputLines = inputLines
        self.inputLineJoins = inputLineJoins
        self.diffLines = diffLines
        self.outputLines = outputLines
        self.outputLineJoins = outputLineJoins
        self.hasOutput = hasOutput
        self.hiddenLineCount = hiddenLineCount
        self.isOverflowExpanded = isOverflowExpanded
    }
}

/// Semantic visual representation of a virtualized chat block ready for Metal rendering.
public enum VirtualBlockKind: Equatable, Sendable {
    case user(
        lines: [String],
        lineJoins: [LineJoinSeparator],
        maxLineWidthPt: Float,
        fromAgent: AgentSourceModel?,
        command: String?,
        files: [String],
        isError: Bool,
        hiddenLineCount: Int,
        isOverflowExpanded: Bool
    )
    case activityGroup(
        groupId: String,
        summaryTitle: String,
        items: [ActivityGroupItem],
        isExpanded: Bool,
        hasError: Bool,
        errorCount: Int
    )
    case tool(label: String, toolName: String?, isExpanded: Bool, outputLines: [String])
    case heading(level: Int, lines: [String], lineJoins: [LineJoinSeparator])
    case paragraph(lines: [WrappedRichLine])
    case bullet(marker: String, indentLevel: Int, lines: [WrappedRichLine])
    case taskItem(checked: Bool, indentLevel: Int, lines: [WrappedRichLine])
    case blockquote(lines: [WrappedRichLine])
    case horizontalRule
    case table(headers: [String], alignments: [TableColumnAlignment], rows: [[String]], colWidthsPt: [Float])
    case codeBlock(language: String, lines: [String], fullCode: String, highlighted: [[SyntaxSpan]])
    case notice(lines: [String], lineJoins: [LineJoinSeparator], isError: Bool)
    case childWorker(sessionId: String, title: String, backendBadge: String, status: String, isReview: Bool)
    case inlineMention(InlineMentionCardData)
    case image(sessionId: String, imageKey: String)
    case turnFooter(
        turnId: String,
        fullMarkdown: String,
        relativeTime: String?,
        checkpoint: TurnCheckpointModel?
    )
    case liveStatus(
        label: String,
        turnStartedAt: Double?,
        thoughtLines: [String],
        isThoughtExpanded: Bool,
        hasThoughtPreview: Bool,
        activeTools: [LiveActiveToolModel],
        toolOutputLines: [String]
    )

    /// Returns true for stable reading content (prose, headings, code, tables, user turns, notices, images)
    /// that should be preferred as a viewport scroll anchor over collapsible/volatile tool and activity cards
    /// (ZeroKit Lab3 streaming-transcript zero-drift invariant).
    public var isPreferredScrollAnchor: Bool {
        switch self {
        case .paragraph, .heading, .bullet, .taskItem, .blockquote, .codeBlock, .table, .user, .notice, .image, .inlineMention:
            return true
        case .activityGroup, .tool, .childWorker, .turnFooter, .horizontalRule, .liveStatus:
            return false
        }
    }
}

/// Pre-measured layout data for a single rendered inline cross-model `@mention` reply card
/// inside the virtualized chat timeline.
public struct InlineMentionFooterButtonLayout: Equatable, Sendable {
    public let label: String
    public let action: InlineMentionHitAction?
    public let isLifted: Bool
    public let isForwardedBadge: Bool
    public let isEnabled: Bool
    public let relX: Float
    public let relY: Float
    public let width: Float
    public let height: Float

    public init(
        label: String,
        action: InlineMentionHitAction?,
        isLifted: Bool,
        isForwardedBadge: Bool,
        isEnabled: Bool,
        relX: Float,
        relY: Float,
        width: Float,
        height: Float
    ) {
        self.label = label
        self.action = action
        self.isLifted = isLifted
        self.isForwardedBadge = isForwardedBadge
        self.isEnabled = isEnabled
        self.relX = relX
        self.relY = relY
        self.width = width
        self.height = height
    }
}

public struct InlineMentionReplyLine: Equatable, Sendable {
    public let richLine: WrappedRichLine
    public let fontSizePt: CGFloat
    public let lineHeightPt: Float

    public init(richLine: WrappedRichLine, fontSizePt: CGFloat, lineHeightPt: Float) {
        self.richLine = richLine
        self.fontSizePt = fontSizePt
        self.lineHeightPt = lineHeightPt
    }
}

public struct InlineMentionCardData: Equatable, Sendable {
    public let mention: InlineMentionRecordModel
    public let promptLines: [String]
    public let excerptLine: String?
    public let replyLines: [InlineMentionReplyLine]
    public let replyWasTruncated: Bool
    public let replyIsError: Bool
    public let actionErrorLines: [String]
    public let footerButtons: [InlineMentionFooterButtonLayout]
    public let footerHeight: Float
    public let isTouchLayout: Bool

    public init(
        mention: InlineMentionRecordModel,
        promptLines: [String],
        excerptLine: String?,
        replyLines: [InlineMentionReplyLine],
        replyWasTruncated: Bool,
        replyIsError: Bool,
        actionErrorLines: [String],
        footerButtons: [InlineMentionFooterButtonLayout],
        footerHeight: Float,
        isTouchLayout: Bool
    ) {
        self.mention = mention
        self.promptLines = promptLines
        self.excerptLine = excerptLine
        self.replyLines = replyLines
        self.replyWasTruncated = replyWasTruncated
        self.replyIsError = replyIsError
        self.actionErrorLines = actionErrorLines
        self.footerButtons = footerButtons
        self.footerHeight = footerHeight
        self.isTouchLayout = isTouchLayout
    }
}

/// A pre-measured, prefix-summed chat block positioned in content-space Y coordinates.
public struct MeasuredBlock: Equatable, Sendable {
    public let id: String
    public let entryId: String
    public let kind: VirtualBlockKind
    public let yOffset: Float
    public let height: Float
    public let bottomSpacing: Float

    public init(id: String, entryId: String, kind: VirtualBlockKind, yOffset: Float, height: Float, bottomSpacing: Float) {
        self.id = id
        self.entryId = entryId
        self.kind = kind
        self.yOffset = yOffset
        self.height = height
        self.bottomSpacing = bottomSpacing
    }
}

/// Clean, human-readable chat receipt for Embodied Desktop tools (`desktop_targets`,
/// `desktop_request_grant`, `desktop_observe`, `desktop_point`, `desktop_act`).
public struct DesktopToolReceipt: Equatable, Sendable {
    public let verb: String
    public let target: String
    public let displayText: String

    public init(verb: String, target: String, displayText: String) {
        self.verb = verb
        self.target = target
        self.displayText = displayText
    }
}

public enum DesktopToolReceiptFormatter {
    public static let maxActionSummaryChars: Int = 120

    /// Returns the canonical Embodied Desktop tool name after stripping an optional
    /// `mcp__superspace__` (or `superspace__`) prefix, or `nil` for non-desktop / external MCP tools.
    /// Zero-allocation fast path rejects non-desktop tool names before any Foundation/String bridging.
    public static func canonicalToolName(_ rawName: String) -> String? {
        // Shortest valid name is "desktop_act" (11 UTF-8 bytes); reject short names ("Read", "Edit", "Bash", …) in O(1).
        let utf8 = rawName.utf8
        guard utf8.count >= 11 else { return nil }

        // Exact zero-allocation fast match for canonical bare names.
        switch rawName {
        case "desktop_targets", "desktop_request_grant", "desktop_observe", "desktop_point", "desktop_act":
            return rawName
        default:
            break
        }

        // Zero-allocation ASCII case-insensitive scan for "desktop_" before touching Foundation/lowercased().
        guard containsDesktopPrefixASCII(utf8) else { return nil }

        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasPrefix("mcp__superspace__") {
            name = String(name.dropFirst("mcp__superspace__".count))
        } else if name.hasPrefix("superspace__") {
            name = String(name.dropFirst("superspace__".count))
        } else if name.hasPrefix("mcp__") {
            // Never strip non-Superspace MCP server prefixes.
            return nil
        }
        switch name {
        case "desktop_targets", "desktop_request_grant", "desktop_observe", "desktop_point", "desktop_act":
            return name
        default:
            return nil
        }
    }

    private static func containsDesktopPrefixASCII(_ utf8: String.UTF8View) -> Bool {
        // ASCII "desktop_" bytes
        var state = 0
        for byte in utf8 {
            let lower = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
            switch state {
            case 0: state = (lower == 0x64) ? 1 : 0 // d
            case 1: state = (lower == 0x65) ? 2 : (lower == 0x64 ? 1 : 0) // e
            case 2: state = (lower == 0x73) ? 3 : (lower == 0x64 ? 1 : 0) // s
            case 3: state = (lower == 0x6B) ? 4 : (lower == 0x64 ? 1 : 0) // k
            case 4: state = (lower == 0x74) ? 5 : (lower == 0x64 ? 1 : 0) // t
            case 5: state = (lower == 0x6F) ? 6 : (lower == 0x64 ? 1 : 0) // o
            case 6: state = (lower == 0x70) ? 7 : (lower == 0x64 ? 1 : 0) // p
            case 7:
                if lower == 0x5F { return true } // _
                state = (lower == 0x64) ? 1 : 0
            default:
                state = 0
            }
        }
        return false
    }

    /// Formats a clean 1-line receipt for an Embodied Desktop tool call, or `nil` if `toolName`
    /// is not a Superspace desktop tool. Never dumps raw JSON arrays.
    public static func format(toolName: String, input: [String: Any]?) -> DesktopToolReceipt? {
        guard let canonical = canonicalToolName(toolName) else { return nil }
        let args: [String: Any]? = (input?["Arguments"] as? [String: Any]) ?? input

        func cleanString(_ value: Any?, maxLen: Int = 80) -> String? {
            guard let raw = value as? String else { return nil }
            let collapsed = raw
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !collapsed.isEmpty else { return nil }
            if collapsed.count > maxLen {
                return String(collapsed.prefix(max(1, maxLen - 1))) + "…"
            }
            return collapsed
        }

        func firstArg(_ keys: [String], maxLen: Int = 80) -> String? {
            guard let args else { return nil }
            for k in keys {
                if let s = cleanString(args[k], maxLen: maxLen) { return s }
            }
            return nil
        }

        switch canonical {
        case "desktop_targets":
            return DesktopToolReceipt(
                verb: "Inspected",
                target: "available apps",
                displayText: "Inspected available apps"
            )

        case "desktop_request_grant":
            let rawPosture = firstArg(["posture"], maxLen: 24)?.lowercased()
            let postureLabel: String? = rawPosture.map { p in
                switch p {
                case "desktop": return "Desktop"
                case "app": return "App"
                case "guide": return "Guide"
                default: return p.prefix(1).uppercased() + p.dropFirst()
                }
            }
            let appName = firstArg(["appName", "app", "targetApp"], maxLen: 48)
            let target: String
            if let postureLabel, let appName {
                target = "\(postureLabel) access for \(appName)"
            } else if let postureLabel {
                target = "\(postureLabel) access"
            } else if let appName {
                target = "access for \(appName)"
            } else {
                target = "Desktop access"
            }
            return DesktopToolReceipt(
                verb: "Requested",
                target: target,
                displayText: "Requested \(target)"
            )

        case "desktop_observe":
            let appName = firstArg(["appName", "app", "targetApp"], maxLen: 48)
            let target = appName ?? "window"
            return DesktopToolReceipt(
                verb: "Observed",
                target: target,
                displayText: "Observed \(target)"
            )

        case "desktop_point":
            if let instruction = firstArg(["instruction", "query", "target"], maxLen: 72) {
                let target = "\"\(instruction)\""
                return DesktopToolReceipt(
                    verb: "Located",
                    target: target,
                    displayText: "Located \(target)"
                )
            }
            return DesktopToolReceipt(
                verb: "Located",
                target: "element",
                displayText: "Located element"
            )

        case "desktop_act":
            let summaries = extractActionSummaries(from: args)
            guard !summaries.isEmpty else {
                return DesktopToolReceipt(
                    verb: "Acted",
                    target: "on desktop",
                    displayText: "Acted on desktop"
                )
            }
            let joinedRaw = summaries.joined(separator: " · ")
            let joined = joinedRaw.count > maxActionSummaryChars
                ? String(joinedRaw.prefix(maxActionSummaryChars - 1)) + "…"
                : joinedRaw
            if let spaceIdx = joined.firstIndex(of: " ") {
                let verb = String(joined[..<spaceIdx])
                let rest = String(joined[joined.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
                return DesktopToolReceipt(verb: verb, target: rest, displayText: joined)
            }
            return DesktopToolReceipt(verb: joined, target: "", displayText: joined)

        default:
            return nil
        }
    }

    /// Extracts concise 1-line action summaries from a `desktop_act` `actions[]` payload.
    public static func extractActionSummaries(from args: [String: Any]?) -> [String] {
        guard let actions = args?["actions"] as? [[String: Any]], !actions.isEmpty else {
            return []
        }
        var out: [String] = []
        out.reserveCapacity(actions.count)
        for action in actions {
            if let raw = action["summary"] as? String {
                let collapsed = raw
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\t", with: " ")
                    .split(whereSeparator: { $0.isWhitespace })
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !collapsed.isEmpty {
                    out.append(collapsed)
                    continue
                }
            }
            if let kind = (action["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !kind.isEmpty {
                out.append(fallbackSummary(forActionKind: kind))
            }
        }
        return out
    }

    private static func fallbackSummary(forActionKind kind: String) -> String {
        switch kind {
        case "click": return "Clicked"
        case "double": return "Double-clicked"
        case "move": return "Moved pointer"
        case "drag": return "Dragged"
        case "type": return "Typed text"
        case "press": return "Pressed key"
        case "hold": return "Held key"
        case "release": return "Released key"
        case "scroll": return "Scrolled"
        case "el_press": return "Activated element"
        case "el_type": return "Typed in element"
        case "el_focus": return "Focused element"
        case "assert_text": return "Checked text"
        case "callout": return "Highlighted region"
        case "wait": return "Waited"
        case "scripting": return "Queried app"
        case "request_focus_escalation": return "Requested focus"
        case "confirm": return "Requested confirmation"
        default: return kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

/// True lazy O(visible + log N) Fenwick-tree chat virtualizer for 120Hz Metal rendering.
///
/// Collapses contiguous tool + thinking entries into semantic `.activityGroup` slots while
/// preserving O(N) pure-arithmetic resize updates (~5 microseconds for 650 entries) and
/// materializing ONLY the ~4–10 slots intersecting the active viewport.
public final class ChatVirtualizer {
    // MARK: - Shared Typography & Layout Metrics

    public static let topPaddingPt: Float = 12
    public static let bodyFontSizePt: CGFloat = 13.0
    public static let bodyLineHeightPt: Float = 19.5
    public static let userFontSizePt: CGFloat = 13.2
    public static let toolFontSizePt: CGFloat = 11.5
    public static let noticeFontSizePt: CGFloat = 11.5
    public static let codeFontSizePt: CGFloat = 11.2
    public static let codeLineHeightPt: Float = 16.0
    public static let inlineCodeFontSizePt: CGFloat = 11.8
    public static let inlineCodeHorizontalPadPt: Float = 10.0
    public static let localLinkChipHorizontalPadPt: Float = 9.0
    public static let activityHeaderHeightPt: Float = 24.0
    public static let activityItemRowHeightPt: Float = 22.0
    public static let activityOutputLineHeightPt: Float = 15.0
    public static let overflowToggleRowHeightPt: Float = 22.0

    /// High safety cap for prose blocks so long replies are never silently clipped while
    /// preventing unbounded memory growth on pathological multi-megabyte pastes.
    public static let maxProseLines: Int = 2000
    /// Default collapsed line ceiling for long user prompts before showing an inline "Show more" toggle.
    public static let collapsedUserMaxLines: Int = 24
    /// Collapsed preview line ceilings for expanded tool drawers before showing an inline "Show more" toggle.
    public static let collapsedToolInputMaxLines: Int = 6
    public static let collapsedToolDiffMaxLines: Int = 16
    public static let collapsedToolOutputMaxLines: Int = 14
    /// Expanded ceilings for tool drawers once the user clicks "Show more".
    public static let expandedToolInputMaxLines: Int = 200
    public static let expandedToolDiffMaxLines: Int = 400
    public static let expandedToolOutputMaxLines: Int = 1000

    public static func toolOverflowKey(for itemId: String) -> String {
        "tool-overflow:\(itemId)"
    }

    public init() {}

    public static func headingFontSizePt(level: Int) -> CGFloat {
        switch level {
        case 1: return 15.5
        case 2: return 14.5
        default: return 13.5
        }
    }

    /// Returns true when a Markdown link target refers to a local workspace file/path
    /// (styled as a quiet borderless file chip rather than an underlined web URL).
    public static func isLocalPathURL(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("file://") { return true }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
            return false
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") || trimmed.hasPrefix("~/") {
            return true
        }
        if !trimmed.contains("://") && (trimmed.contains("/") || trimmed.contains(".")) {
            return true
        }
        return false
    }

    public static func fontRole(for kind: InlineRunKind) -> FontRole {
        switch kind {
        case .plain: return .regular
        case .bold: return .semibold
        case .italic: return .italic
        case .code: return .mono
        case .link(let url):
            return isLocalPathURL(url) ? .mono : .medium
        }
    }

    public static func fontSizePt(for kind: InlineRunKind, baseSizePt: CGFloat = bodyFontSizePt) -> CGFloat {
        switch kind {
        case .code: return inlineCodeFontSizePt
        case .link(let url):
            return isLocalPathURL(url) ? inlineCodeFontSizePt : baseSizePt
        default: return baseSizePt
        }
    }

    /// Generates a crisp plain-English summary header for a contiguous run of tool and thinking entries.
    public static func summarizeActivityGroup(_ entries: [ChatEntry]) -> String {
        guard !entries.isEmpty else { return "Activity" }
        if entries.count == 1 {
            let single = entries[0]
            if single.kind == "thinking" {
                let firstLine = single.text
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map { MarkdownParser.cleanInlineMarkdown(String($0)).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                if firstLine.isEmpty { return "Thought" }
                let clipped = firstLine.count > 56 ? String(firstLine.prefix(55)) + "…" : firstLine
                return "Thought · \(clipped)"
            }
            if let verb = single.toolVerb, let target = single.toolTarget, !target.isEmpty {
                return "\(verb) \(target)"
            }
            if single.toolVerb == nil,
               let toolName = single.toolName,
               let receipt = DesktopToolReceiptFormatter.format(toolName: toolName, input: nil) {
                return receipt.displayText
            }
            return single.text
        }

        var thoughtCount = 0
        var readCount = 0
        var editCount = 0
        var cmdCount = 0
        var searchCount = 0
        var subagentCount = 0
        var mcpCount = 0
        var otherCount = 0

        for e in entries {
            if e.kind == "thinking" {
                thoughtCount += 1
                continue
            }
            switch e.toolCategory {
            case .read: readCount += 1
            case .edit: editCount += 1
            case .command: cmdCount += 1
            case .search: searchCount += 1
            case .subagent: subagentCount += 1
            case .mcp: mcpCount += 1
            case .other:
                // Fallback classification for synthetic/demo entries without explicit toolCategory
                let lower = (e.toolName ?? "").lowercased()
                if ["read", "read_file", "view_file"].contains(lower) {
                    readCount += 1
                } else if ["edit", "write", "edit_file", "write_file", "apply_patch"].contains(lower) {
                    editCount += 1
                } else if ["bash", "run_command", "shell", "exec"].contains(lower) {
                    cmdCount += 1
                } else if ["grep", "glob", "search_web", "grep_search", "find_by_name"].contains(lower) {
                    searchCount += 1
                } else {
                    otherCount += 1
                }
            }
        }

        var parts: [String] = []
        if readCount > 0 { parts.append(readCount == 1 ? "explored 1 file" : "explored \(readCount) files") }
        if searchCount > 0 { parts.append(searchCount == 1 ? "ran 1 search" : "ran \(searchCount) searches") }
        if editCount > 0 { parts.append(editCount == 1 ? "edited 1 file" : "edited \(editCount) files") }
        if cmdCount > 0 { parts.append(cmdCount == 1 ? "ran 1 command" : "ran \(cmdCount) commands") }
        if subagentCount > 0 { parts.append(subagentCount == 1 ? "delegated 1 task" : "delegated \(subagentCount) tasks") }
        if mcpCount > 0 { parts.append(mcpCount == 1 ? "used 1 tool" : "used \(mcpCount) tools") }
        if otherCount > 0 { parts.append(otherCount == 1 ? "ran 1 action" : "ran \(otherCount) actions") }

        if parts.isEmpty {
            return thoughtCount == 1 ? "Thought" : "Thought (\(thoughtCount) steps)"
        }

        var joined = parts.joined(separator: ", ")
        if let first = joined.first {
            joined = first.uppercased() + joined.dropFirst()
        }
        if thoughtCount > 0 {
            return "Thought · \(joined)"
        }
        return joined
    }

    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatterBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d"
        return f
    }()

    private static let isoDateCacheLock = NSLock()
    private static var isoDateCache: [String: Date] = [:]

    /// Formats an ISO-8601 entry timestamp into a quiet compact relative string (`just now`, `4m ago`, `2h ago`, `Mar 12`).
    public static func formatRelativeTimestamp(_ iso: String?, now: Date = Date()) -> String? {
        guard let iso, !iso.isEmpty else { return nil }
        let date: Date
        isoDateCacheLock.lock()
        let cached = isoDateCache[iso]
        isoDateCacheLock.unlock()
        if let hit = cached {
            date = hit
        } else {
            guard let parsed = isoFormatterWithFractional.date(from: iso) ?? isoFormatterBasic.date(from: iso) else {
                return nil
            }
            isoDateCacheLock.lock()
            if isoDateCache.count >= 2048 {
                isoDateCache.removeAll(keepingCapacity: true)
            }
            isoDateCache[iso] = parsed
            isoDateCacheLock.unlock()
            date = parsed
        }
        let delta = max(0, now.timeIntervalSince(date))
        if delta < 45 { return "just now" }
        if delta < 3600 { return "\(Int(delta / 60))m ago" }
        if delta < 86400 { return "\(Int(delta / 3600))h ago" }
        return shortDateFormatter.string(from: date)
    }

    // MARK: - Internal Caches & Lazy Virtualized Slot Table

    private struct TurnFooterMeta: Equatable, Hashable {
        let turnId: String
        let fullMarkdown: String
        let relativeTime: String?
        let checkpoint: TurnCheckpointModel?
    }

    private enum VirtualRow: Equatable {
        case single(
            entry: ChatEntry,
            topGapPt: Float,
            footer: TurnFooterMeta?
        )
        case activityGroup(
            groupId: String,
            entries: [ChatEntry],
            bottomGapPt: Float,
            isLiveTail: Bool
        )
        case childWorker(
            entryId: String,
            sessionId: String,
            title: String,
            backendBadge: String,
            status: String,
            isReview: Bool
        )
        case inlineMention(
            mention: InlineMentionRecordModel,
            actionError: String?,
            isInFlight: Bool,
            needsResume: Bool,
            parentBackendLabel: String,
            isParentExited: Bool,
            isCompactPhone: Bool
        )

        var slotId: String {
            switch self {
            case .single(let entry, _, _): return entry.id
            case .activityGroup(let groupId, _, _, _): return groupId
            case .childWorker(let entryId, _, _, _, _, _): return entryId
            case .inlineMention(let mention, _, _, _, _, _, _): return "inline-mention-\(mention.id)"
            }
        }
    }

    /// Width-independent key identifying a single entry's parsed markdown & syntax tokens.
    private struct ParsedEntryKey: Hashable {
        let sessionId: String
        let entryId: String
        let kind: String
        let entryTextHash: UInt64
        let textLength: Int
        let isError: Bool
        let imageKeysHash: UInt64
        let fromAgentKey: String
    }

    /// Width-specific key identifying a single entry's wrapped blocks at a given `widthBucketPx`.
    private struct EntryCacheKey: Hashable {
        let parsedKey: ParsedEntryKey
        let widthBucketPx: Int
        let topGapBucket: Int
        let footerHash: UInt64
        let overflowExpanded: Bool
    }

    private enum ParsedAssistantItem {
        case heading(level: Int, plainText: String)
        case paragraph(runs: [InlineRun])
        case bullet(marker: String, indentLevel: Int, runs: [InlineRun])
        case taskItem(checked: Bool, indentLevel: Int, runs: [InlineRun])
        case blockquote(runs: [InlineRun])
        case horizontalRule
        case table(headers: [String], alignments: [TableColumnAlignment], rows: [[String]])
        case codeBlock(language: String, lines: [String], fullCode: String, highlighted: [[SyntaxSpan]])
        case thinking(cleanText: String)
    }

    private enum ParsedEntryBody {
        case user(text: String, skipText: Bool, fromAgent: AgentSourceModel?, command: String?, files: [String], isError: Bool)
        case notice(cleanText: String, isError: Bool)
        case assistant(items: [ParsedAssistantItem])
    }

    private struct ParsedEntry {
        let body: ParsedEntryBody
        let imageKeys: [String]
        let sessionId: String
    }

    private struct BlockLineMeta {
        let order: Int
        let lineCount: Int
    }

    private struct CachedEntryLayout {
        let blocks: [MeasuredBlock] // yOffset is 0-based relative to slot start
        let totalHeight: Float
        let fixedHeight: Float
        let wrappingArea: Float
        let blockLineMeta: [String: BlockLineMeta]

        init(blocks: [MeasuredBlock], totalHeight: Float, fixedHeight: Float, wrappingArea: Float) {
            self.blocks = blocks
            self.totalHeight = totalHeight
            self.fixedHeight = fixedHeight
            self.wrappingArea = wrappingArea
            self.blockLineMeta = ChatVirtualizer.buildBlockLineMeta(for: blocks)
        }
    }

    private struct EntrySlot {
        let row: VirtualRow
        var measuredWidthBucket: Int
        var height: Float
        var blocks: [MeasuredBlock] // 0-based relative yOffset; empty until materialized
        var blockLineMeta: [String: BlockLineMeta] = [:]
        var fixedHeightHint: Float
        var wrappingAreaHint: Float
        var isZeroHeight: Bool
    }

    private struct ViewportAnchor {
        let sessionId: String
        let entryId: String
        let blockId: String?
        let fractionInBlock: Float
        let pixelOffsetInBlock: Float
        let offsetFromViewportTop: Float
    }

    /// Result of viewport-driven lazy layout resolution.
    public struct ResolvedVisibleLayout {
        public let blocks: [MeasuredBlock]
        public let totalContentHeight: Float
        /// Non-nil when a width/height resize or lazy below-viewport materialization adjusted
        /// `scrollYFromBottom` so the user's current reading position stays locked on screen.
        public let anchoredScrollY: Float?

        public init(blocks: [MeasuredBlock], totalContentHeight: Float, anchoredScrollY: Float? = nil) {
            self.blocks = blocks
            self.totalContentHeight = totalContentHeight
            self.anchoredScrollY = anchoredScrollY
        }
    }

    // MARK: - State

    private var entrySlots: [EntrySlot] = []
    private var entryIndexById: [String: Int] = [:]
    private var heightBIT: [Float] = [0] // 1-indexed Fenwick Tree of `entrySlots[i].height`
    private var settledTotalHeight: Float = 0

    private var liveTailBlocks: [MeasuredBlock] = [] // 0-based relative to `topPaddingPt + settledTotalHeight`
    private var liveTailBlockLineMeta: [String: BlockLineMeta] = [:]
    private var liveTailHeight: Float = 0

    private final class ParsedEntryBox {
        let entry: ParsedEntry
        var lastUsedTick: UInt64

        init(entry: ParsedEntry, tick: UInt64) {
            self.entry = entry
            self.lastUsedTick = tick
        }
    }

    private final class CachedEntryLayoutBox {
        let layout: CachedEntryLayout
        var lastUsedTick: UInt64

        init(layout: CachedEntryLayout, tick: UInt64) {
            self.layout = layout
            self.lastUsedTick = tick
        }
    }

    private var parsedEntryCache: [ParsedEntryKey: ParsedEntryBox] = [:]
    private var entryCache: [EntryCacheKey: CachedEntryLayoutBox] = [:]
    private var cacheAccessTick: UInt64 = 0

    // Incremental live-streaming prefix cache so settled blocks above the actively growing tail
    // are never re-parsed, re-highlighted, or re-wrapped on every streaming token.
    private var cachedLivePrefixText: String = ""
    private var cachedLivePrefixWidthBucket: Int = -1
    private var cachedLivePrefixBlocks: [MeasuredBlock] = []
    private var cachedLivePrefixHeight: Float = 0
    private var cachedLivePrefixItemCount: Int = 0

    private var lastEntries: [ChatEntry] = []
    private var lastSessionId: String = ""
    private var lastWidthBucket: Int = -1
    private var lastBucketWidthPt: CGFloat = 320
    private var lastLivePartialText: String? = nil
    private var lastExpandedToolIds: Set<String> = []
    private var lastExpandedActivityGroupIds: Set<String> = []
    private var lastInlineMentions: [InlineMentionRecordModel] = []
    private var lastInlineMentionErrorsById: [String: String] = [:]
    private var lastInlineMentionInFlightIds: Set<String> = []
    private var lastInlineMentionNeedsResumeIds: Set<String> = []
    private var lastParentBackendLabel: String = "Claude"
    private var lastIsParentExited: Bool = false
    private var lastIsCompactPhone: Bool = false
    private var lastExpandedOverflowIds: Set<String> = []
    private var lastToolMetadataVersion: UInt64 = 0
    private var lastToolOutputsById: [String: String] = [:]
    private var lastToolOutputsCount: Int = 0
    private var lastToolInputsById: [String: String] = [:]
    private var lastToolInputsCount: Int = 0
    private var lastToolDiffHunksById: [String: [String]] = [:]
    private var lastToolDiffHunksCount: Int = 0
    private var lastToolAgentIdsById: [String: String] = [:]
    private var lastChildWorkerDigest: String = ""
    private var lastToolErrorsById: Set<String> = []
    private var lastToolPatchStatsById: [String: ToolPatchStats] = [:]
    private var lastTurnCheckpoints: [TurnCheckpointModel] = []
    private var lastIsWorking: Bool = false
    private var lastHasPartial: Bool = false
    private var lastLiveStatusLabel: String? = nil
    private var lastLiveTurnStartedAt: Double? = nil
    private var lastLiveThoughtPreview: String? = nil
    private var lastLiveThoughtExpanded: Bool = false
    private var lastLiveActiveTools: [LiveActiveToolModel] = []
    private var activeAtlas: CoreTextAtlas? = nil
    /// Monotonic epoch incremented on session switches, width reflows, overflow toggles, or live-tail removal.
    public private(set) var layoutEpoch: UInt64 = 0
    /// Session ID currently represented by the virtualizer's slot table.
    public var currentSessionId: String { lastSessionId }

    private var savedAnchor: ViewportAnchor? = nil
    private var pendingResizeAnchorRestore: Bool = false
    private var pendingAnchorUsesPixelOffset: Bool = false
    private var lastResolvedViewportHeight: Float = -1
    private var lastResolvedScrollY: Float = -1

    private var flattenedBlocksCache: [MeasuredBlock] = []
    private var flattenedBlocksDirty: Bool = true

    public static let maxCacheEntries = 512
    public static let maxParsedEntries = 512

    public var cachedLayoutCount: Int { entryCache.count }
    public var cachedParsedEntryCount: Int { parsedEntryCache.count }

    private func nextCacheTick() -> UInt64 {
        cacheAccessTick &+= 1
        return cacheAccessTick
    }

    private static func evictOldestQuarter<K: Hashable, V>(_ dict: inout [K: V], maxEntries: Int, tickOf: (V) -> UInt64) {
        guard dict.count >= maxEntries else { return }
        let removeTarget = max(1, dict.count - ((maxEntries * 3) / 4))
        var ticks: [UInt64] = []
        ticks.reserveCapacity(dict.count)
        for v in dict.values {
            ticks.append(tickOf(v))
        }
        ticks.sort()
        let cutoff = ticks[min(removeTarget - 1, ticks.count - 1)]
        var removed = 0
        var keysToRemove: [K] = []
        keysToRemove.reserveCapacity(removeTarget)
        for (k, v) in dict {
            if tickOf(v) <= cutoff {
                keysToRemove.append(k)
                removed += 1
                if removed >= removeTarget { break }
            }
        }
        for k in keysToRemove {
            dict.removeValue(forKey: k)
        }
    }

    private func clearLivePrefixCache() {
        if !cachedLivePrefixText.isEmpty || !cachedLivePrefixBlocks.isEmpty {
            cachedLivePrefixText = ""
            cachedLivePrefixWidthBucket = -1
            cachedLivePrefixBlocks.removeAll(keepingCapacity: false)
            cachedLivePrefixHeight = 0
            cachedLivePrefixItemCount = 0
        }
    }

    // MARK: - Public Metrics & Backwards-Compatible Accessors

    /// Currently locked scroll-viewport anchor entry ID when scrolled up (nil when pinned to bottom).
    public var currentAnchorEntryId: String? { savedAnchor?.entryId }

    /// Currently locked scroll-viewport anchor block ID when scrolled up (nil when pinned to bottom).
    public var currentAnchorBlockId: String? { savedAnchor?.blockId }

    public var totalContentHeight: Float {
        max(Self.topPaddingPt, Self.topPaddingPt + settledTotalHeight + liveTailHeight)
    }

    public var entryCount: Int {
        entrySlots.count
    }

    /// Number of virtualized slots currently materialized at the active width bucket (useful for telemetry & tests).
    public var materializedEntryCount: Int {
        guard lastWidthBucket >= 0 else { return 0 }
        var count = 0
        for slot in entrySlots where slot.measuredWidthBucket == lastWidthBucket {
            count += 1
        }
        return count
    }

    /// Full flattened block list (materializes any remaining unmeasured slots on demand).
    /// `ChatView` uses `resolveVisibleBlocks(...)` instead and never forces full materialization.
    public var blocks: [MeasuredBlock] {
        materializeAllEntries()
        if flattenedBlocksDirty {
            rebuildFlattenedBlocksCache()
        }
        return flattenedBlocksCache
    }

    // MARK: - Cross-Viewport Selection & Turn Markdown Resolution

    /// Clears virtualized slots immediately on session transition so hidden-chat selection queries
    /// can never read a previous session's transcript before the next render pass.
    public func resetForSessionChange(sessionId: String) {
        guard sessionId != lastSessionId else { return }
        lastSessionId = sessionId
        lastEntries = []
        entrySlots.removeAll(keepingCapacity: true)
        entryIndexById.removeAll(keepingCapacity: true)
        heightBIT = [0]
        settledTotalHeight = 0
        liveTailBlocks.removeAll(keepingCapacity: true)
        liveTailBlockLineMeta.removeAll(keepingCapacity: true)
        liveTailHeight = 0
        clearLivePrefixCache()
        lastLivePartialText = nil
        savedAnchor = nil
        pendingResizeAnchorRestore = false
        lastResolvedViewportHeight = -1
        lastResolvedScrollY = -1
        flattenedBlocksCache.removeAll(keepingCapacity: false)
        flattenedBlocksDirty = true
        layoutEpoch &+= 1
    }

    private static func buildBlockLineMeta(for blocks: [MeasuredBlock]) -> [String: BlockLineMeta] {
        var meta: [String: BlockLineMeta] = [:]
        meta.reserveCapacity(blocks.count)
        var order = 0
        for blk in blocks {
            switch blk.kind {
            case .user(let lines, _, _, _, _, _, _, _, _):
                meta[blk.id] = BlockLineMeta(order: order, lineCount: lines.count)
                order += 1
            case .heading(_, let lines, _):
                meta[blk.id] = BlockLineMeta(order: order, lineCount: lines.count)
                order += 1
            case .paragraph(let lines), .bullet(_, _, let lines), .taskItem(_, _, let lines), .blockquote(let lines):
                meta[blk.id] = BlockLineMeta(order: order, lineCount: lines.count)
                order += 1
            case .codeBlock(_, let lines, _, _):
                meta[blk.id] = BlockLineMeta(order: order, lineCount: lines.count)
                order += 1
            case .notice(let lines, _, _):
                meta[blk.id] = BlockLineMeta(order: order, lineCount: lines.count)
                order += 1
            case .table(let headers, _, let rows, let colWidthsPt):
                for cIdx in 0..<colWidthsPt.count where cIdx < headers.count && !headers[cIdx].isEmpty {
                    meta["\(blk.id)-r0-c\(cIdx)"] = BlockLineMeta(order: order, lineCount: 1)
                    order += 1
                }
                for (rIdx, row) in rows.enumerated() {
                    for cIdx in 0..<colWidthsPt.count where cIdx < row.count && !row[cIdx].isEmpty {
                        meta["\(blk.id)-r\(rIdx + 1)-c\(cIdx)"] = BlockLineMeta(order: order, lineCount: 1)
                        order += 1
                    }
                }
            case .activityGroup(_, _, let items, let isExpanded, _, _):
                guard isExpanded else { break }
                for item in items where item.isExpanded {
                    if !item.inputLines.isEmpty {
                        meta["\(item.id)-in"] = BlockLineMeta(order: order, lineCount: item.inputLines.count)
                        order += 1
                    }
                    if !item.diffLines.isEmpty {
                        meta["\(item.id)-diff"] = BlockLineMeta(order: order, lineCount: item.diffLines.count)
                        order += 1
                    }
                    if !item.outputLines.isEmpty {
                        meta["\(item.id)-out"] = BlockLineMeta(order: order, lineCount: item.outputLines.count)
                        order += 1
                    }
                }
            case .inlineMention(let card):
                if !card.replyLines.isEmpty {
                    meta[blk.id] = BlockLineMeta(order: order, lineCount: card.replyLines.count)
                    order += 1
                }
            case .tool, .horizontalRule, .childWorker, .image, .turnFooter, .liveStatus:
                break
            }
        }
        return meta
    }

    /// Extracts canonical selectable lines for a single measured block in document order.
    public func selectableLines(for block: MeasuredBlock) -> [VirtualSelectableLine] {
        switch block.kind {
        case .user(let lines, let joins, _, _, _, _, _, _, _):
            return lines.enumerated().map {
                let join = $0.offset < joins.count ? joins[$0.offset] : .newline
                return VirtualSelectableLine(blockId: block.id, lineOrdinal: $0.offset, text: $0.element, trailingJoin: join)
            }
        case .heading(_, let lines, let joins):
            return lines.enumerated().map {
                let join = $0.offset < joins.count ? joins[$0.offset] : .newline
                return VirtualSelectableLine(blockId: block.id, lineOrdinal: $0.offset, text: $0.element, trailingJoin: join)
            }
        case .paragraph(let lines), .bullet(_, _, let lines), .taskItem(_, _, let lines), .blockquote(let lines):
            return lines.enumerated().map {
                VirtualSelectableLine(blockId: block.id, lineOrdinal: $0.offset, text: $0.element.plainText, trailingJoin: $0.element.trailingJoin)
            }
        case .codeBlock(_, let lines, _, _):
            return lines.enumerated().map {
                VirtualSelectableLine(blockId: block.id, lineOrdinal: $0.offset, text: $0.element, trailingJoin: .newline)
            }
        case .notice(let lines, let joins, _):
            return lines.enumerated().map {
                let join = $0.offset < joins.count ? joins[$0.offset] : .newline
                return VirtualSelectableLine(blockId: block.id, lineOrdinal: $0.offset, text: $0.element, trailingJoin: join)
            }
        case .table(let headers, _, let rows, let colWidthsPt):
            var out: [VirtualSelectableLine] = []
            func appendRow(_ cells: [String], rowOrd: Int, isHeader: Bool) {
                let role: FontRole = isHeader ? .semibold : .regular
                for cIdx in 0..<colWidthsPt.count {
                    let rawCell = cIdx < cells.count ? cells[cIdx] : ""
                    let fitted: String
                    if let atlas = activeAtlas {
                        let maxTextW = max(16, colWidthsPt[cIdx] - 16)
                        fitted = atlas.truncateSingleLine(text: rawCell, role: role, sizePt: 11.5, maxWidthPt: CGFloat(maxTextW))
                    } else {
                        fitted = rawCell
                    }
                    if !fitted.isEmpty {
                        out.append(VirtualSelectableLine(
                            blockId: "\(block.id)-r\(rowOrd)-c\(cIdx)",
                            lineOrdinal: 0,
                            text: fitted
                        ))
                    }
                }
            }
            appendRow(headers, rowOrd: 0, isHeader: true)
            for (rIdx, row) in rows.enumerated() {
                appendRow(row, rowOrd: rIdx + 1, isHeader: false)
            }
            return out
        case .activityGroup(_, _, let items, let isExpanded, _, _):
            guard isExpanded else { return [] }
            var out: [VirtualSelectableLine] = []
            for item in items where item.isExpanded {
                for (idx, line) in item.inputLines.enumerated() {
                    let join = idx < item.inputLineJoins.count ? item.inputLineJoins[idx] : .newline
                    out.append(VirtualSelectableLine(blockId: "\(item.id)-in", lineOrdinal: idx, text: line, trailingJoin: join))
                }
                for (idx, line) in item.diffLines.enumerated() {
                    out.append(VirtualSelectableLine(blockId: "\(item.id)-diff", lineOrdinal: idx, text: line, trailingJoin: .newline))
                }
                for (idx, line) in item.outputLines.enumerated() {
                    let join = idx < item.outputLineJoins.count ? item.outputLineJoins[idx] : .newline
                    out.append(VirtualSelectableLine(blockId: "\(item.id)-out", lineOrdinal: idx, text: line, trailingJoin: join))
                }
            }
            return out
        case .inlineMention(let card):
            return card.replyLines.enumerated().map {
                VirtualSelectableLine(blockId: block.id, lineOrdinal: $0.offset, text: $0.element.richLine.plainText, trailingJoin: $0.element.richLine.trailingJoin)
            }
        case .tool, .horizontalRule, .childWorker, .image, .turnFooter, .liveStatus:
            return []
        }
    }

    /// Resolves any registered chat `blockId` to its owning slot index (`0..<entrySlots.count`,
    /// or `entrySlots.count` for `liveTailBlocks`) in O(1) without materializing unrelated slots.
    private func slotIndex(forBlockId blockId: String) -> Int? {
        if let direct = entryIndexById[blockId] {
            return direct
        }
        if blockId.hasPrefix("live-partial") || blockId.hasPrefix("live-status") {
            return liveTailBlocks.isEmpty ? nil : entrySlots.count
        }
        for suffix in ["-in", "-diff", "-out"] {
            if blockId.hasSuffix(suffix) {
                let base = String(blockId.dropLast(suffix.count))
                if let idx = entryIndexById[base] {
                    return idx
                }
            }
        }
        var candidate = blockId
        for _ in 0..<3 {
            guard let dash = candidate.lastIndex(of: "-") else { break }
            candidate = String(candidate[..<dash])
            if let idx = entryIndexById[candidate] {
                return idx
            }
        }
        return nil
    }

    /// Pure read-only slot layout lookup for selection extraction — NEVER mutates `entrySlots`,
    /// `settledTotalHeight`, or the Fenwick tree (`heightBIT`), so reading off-screen text cannot
    /// disturb lazy height estimates or jump the scroll anchor.
    private func readOnlyLayout(forSlot slotIdx: Int) -> (blocks: [MeasuredBlock], meta: [String: BlockLineMeta]) {
        if slotIdx == entrySlots.count {
            return (liveTailBlocks, liveTailBlockLineMeta)
        }
        guard slotIdx >= 0, slotIdx < entrySlots.count else { return ([], [:]) }
        let slot = entrySlots[slotIdx]
        if slot.measuredWidthBucket == lastWidthBucket {
            return (slot.blocks, slot.blockLineMeta)
        }
        guard let atlas = activeAtlas else { return ([], [:]) }
        let layout = buildLayoutForSlotRow(slot.row, atlas: atlas)
        return (layout.blocks, layout.blockLineMeta)
    }

    private func readOnlySelectableLines(inSlot slotIdx: Int) -> [VirtualSelectableLine] {
        readOnlyLayout(forSlot: slotIdx).blocks.flatMap { selectableLines(for: $0) }
    }

    /// Returns true iff `anchor` still refers to a valid block and line ordinal in the current layout
    /// (distinguishing genuinely off-screen anchors from ones removed by collapse, reflow, or live-tail commit).
    public func anchorExists(_ anchor: SelectionAnchor) -> Bool {
        guard anchor.surface == "chat", let slotIdx = slotIndex(forBlockId: anchor.blockId) else {
            return false
        }
        let metaMap: [String: BlockLineMeta]
        if slotIdx == entrySlots.count {
            metaMap = liveTailBlockLineMeta
        } else if entrySlots[slotIdx].measuredWidthBucket == lastWidthBucket {
            metaMap = entrySlots[slotIdx].blockLineMeta
        } else {
            metaMap = readOnlyLayout(forSlot: slotIdx).meta
        }
        guard let meta = metaMap[anchor.blockId] else { return false }
        return anchor.lineOrdinal >= 0 && anchor.lineOrdinal < meta.lineCount
    }

    /// Compares two `"chat"` selection anchors in O(1) using precomputed block order metadata
    /// (zero flattening, zero CoreText work, zero Fenwick-tree mutations on 120Hz highlight frames).
    public func compareAnchors(_ a: SelectionAnchor, _ b: SelectionAnchor) -> ComparisonResult? {
        guard a.surface == "chat", b.surface == "chat" else { return nil }
        guard let slotA = slotIndex(forBlockId: a.blockId),
              let slotB = slotIndex(forBlockId: b.blockId) else {
            return nil
        }
        if slotA != slotB {
            return slotA < slotB ? .orderedAscending : .orderedDescending
        }
        if a.blockId == b.blockId {
            if a.lineOrdinal != b.lineOrdinal {
                return a.lineOrdinal < b.lineOrdinal ? .orderedAscending : .orderedDescending
            }
            if a.utf16Offset != b.utf16Offset {
                return a.utf16Offset < b.utf16Offset ? .orderedAscending : .orderedDescending
            }
            return .orderedSame
        }
        let metaMap: [String: BlockLineMeta]
        if slotA == entrySlots.count {
            metaMap = liveTailBlockLineMeta
        } else if entrySlots[slotA].measuredWidthBucket == lastWidthBucket {
            metaMap = entrySlots[slotA].blockLineMeta
        } else {
            metaMap = readOnlyLayout(forSlot: slotA).meta
        }
        guard let metaA = metaMap[a.blockId], let metaB = metaMap[b.blockId] else {
            return nil
        }
        if metaA.order != metaB.order {
            return metaA.order < metaB.order ? .orderedAscending : .orderedDescending
        }
        if a.lineOrdinal != b.lineOrdinal {
            return a.lineOrdinal < b.lineOrdinal ? .orderedAscending : .orderedDescending
        }
        if a.utf16Offset != b.utf16Offset {
            return a.utf16Offset < b.utf16Offset ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }

    /// Extracts selected text across any range of `"chat"` anchors — including lines that have
    /// scrolled off-screen — without mutating virtualization heights. Returns `""` if either endpoint
    /// was invalidated by collapse/reflow/live-tail replacement.
    public func extractSelectedText(from a: SelectionAnchor, to b: SelectionAnchor) -> String {
        guard let order = compareAnchors(a, b) else { return "" }
        let lo = (order == .orderedDescending) ? b : a
        let hi = (order == .orderedDescending) ? a : b
        guard let loSlot = slotIndex(forBlockId: lo.blockId),
              let hiSlot = slotIndex(forBlockId: hi.blockId),
              loSlot <= hiSlot else {
            return ""
        }

        var slices: [(text: String, blockId: String, trailingJoin: LineJoinSeparator)] = []
        var started = false
        var foundEnd = false
        for slotIdx in loSlot...hiSlot {
            let slotLines = readOnlySelectableLines(inSlot: slotIdx)
            for line in slotLines {
                let isStart = (line.blockId == lo.blockId && line.lineOrdinal == lo.lineOrdinal)
                let isEnd = (line.blockId == hi.blockId && line.lineOrdinal == hi.lineOrdinal)
                if isStart { started = true }
                guard started else { continue }

                let ns = line.text as NSString
                let len = ns.length
                let startOff = isStart ? max(0, min(len, lo.utf16Offset)) : 0
                let endOff = isEnd ? max(0, min(len, hi.utf16Offset)) : len
                if endOff >= startOff {
                    let slice = ns.substring(with: NSRange(location: startOff, length: endOff - startOff))
                    slices.append((text: slice, blockId: line.blockId, trailingJoin: line.trailingJoin))
                }
                if isEnd {
                    foundEnd = true
                    break
                }
            }
            if foundEnd { break }
        }
        guard started && foundEnd else { return "" }
        return NativeTextSelectionController.joinSelectedSlices(slices)
    }

    /// Returns the first and last selectable anchors across the entire thread (for `⌘A` Select All)
    /// while inspecting only boundary slots and never mutating height estimates.
    public func fullThreadSelectionBounds() -> (start: SelectionAnchor, end: SelectionAnchor)? {
        let totalSlots = entrySlots.count + (liveTailBlocks.isEmpty ? 0 : 1)
        guard totalSlots > 0 else { return nil }

        var firstLine: VirtualSelectableLine?
        for slotIdx in 0..<totalSlots {
            let lines = readOnlySelectableLines(inSlot: slotIdx)
            if let first = lines.first {
                firstLine = first
                break
            }
        }
        guard let startLine = firstLine else { return nil }

        var lastLine: VirtualSelectableLine?
        for slotIdx in stride(from: totalSlots - 1, through: 0, by: -1) {
            let lines = readOnlySelectableLines(inSlot: slotIdx)
            if let last = lines.last {
                lastLine = last
                break
            }
        }
        guard let endLine = lastLine else { return nil }

        let endLen = (endLine.text as NSString).length
        return (
            start: SelectionAnchor(surface: "chat", blockId: startLine.blockId, lineOrdinal: startLine.lineOrdinal, utf16Offset: 0),
            end: SelectionAnchor(surface: "chat", blockId: endLine.blockId, lineOrdinal: endLine.lineOrdinal, utf16Offset: endLen)
        )
    }

    /// Resolves the canonical Markdown text of the turn containing `blockId` (for right-click
    /// "Copy Turn as Markdown"). Works for settled turns, in-flight working turns (including
    /// live partial text), and single user/tool items without pulling in unrelated collapsed tools.
    public func turnMarkdown(forBlockId blockId: String) -> String? {
        guard let sIdx = slotIndex(forBlockId: blockId) else { return nil }

        // Clicking an individual expanded tool input/diff/output returns only that specific tool item's text
        for suffix in ["-in", "-diff", "-out"] where blockId.hasSuffix(suffix) {
            let itemId = String(blockId.dropLast(suffix.count))
            if sIdx < entrySlots.count, case .activityGroup(_, let groupEntries, _, _) = entrySlots[sIdx].row,
               let entry = groupEntries.first(where: { $0.id == itemId }) {
                var sections: [String] = []
                if let inp = (entry.toolUseId.flatMap { lastToolInputsById[$0] } ?? lastToolInputsById[entry.id]), !inp.isEmpty {
                    sections.append(inp)
                }
                if let diff = (entry.toolUseId.flatMap { lastToolDiffHunksById[$0] } ?? lastToolDiffHunksById[entry.id]), !diff.isEmpty {
                    sections.append(diff.joined(separator: "\n"))
                }
                let out = entry.kind == "thinking"
                    ? entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    : (entry.toolUseId.flatMap { lastToolOutputsById[$0] } ?? lastToolOutputsById[entry.id] ?? "")
                if !out.isEmpty { sections.append(out) }
                let combined = sections.joined(separator: "\n\n")
                return combined.isEmpty ? nil : combined
            }
        }

        if sIdx < entrySlots.count {
            switch entrySlots[sIdx].row {
            case .single(let entry, _, let footer):
                if entry.kind == "user" {
                    return entry.text.isEmpty ? nil : entry.text
                }
                if let md = footer?.fullMarkdown, !md.isEmpty {
                    return md
                }
            case .childWorker(_, _, let title, _, _, _):
                return title.isEmpty ? nil : title
            case .inlineMention(let mention, _, _, _, _, _, _):
                let body = mention.replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return body.isEmpty ? mention.rawInput : body
            case .activityGroup:
                break
            }
        }

        // Aggregate canonical assistant turn boundaries: walk backward to previous user message
        // and forward to next user message (including live partial tail if in the trailing turn).
        if sIdx == entrySlots.count {
            // Live streaming tail: if there are no entries or the last settled slot is a user entry,
            // do NOT walk backward into the preceding turn.
            guard !entrySlots.isEmpty else {
                let p = lastLivePartialText?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (p?.isEmpty == false) ? p : nil
            }
            if case .single(let lastEntry, _, _) = entrySlots[entrySlots.count - 1].row, lastEntry.kind == "user" {
                let p = lastLivePartialText?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (p?.isEmpty == false) ? p : nil
            }
        }

        var startIdx = min(sIdx, entrySlots.count - 1)
        while startIdx > 0 {
            if case .single(let prevEntry, _, _) = entrySlots[startIdx - 1].row, prevEntry.kind == "user" {
                break
            }
            startIdx -= 1
        }
        var endIdx = max(0, min(sIdx, entrySlots.count - 1))
        var reachesEnd = (sIdx == entrySlots.count)
        while endIdx + 1 < entrySlots.count {
            if case .single(let nextEntry, _, _) = entrySlots[endIdx + 1].row, nextEntry.kind == "user" {
                break
            }
            endIdx += 1
        }
        if endIdx == entrySlots.count - 1 {
            reachesEnd = true
        }

        var turnParts: [String] = []
        if startIdx >= 0 && startIdx <= endIdx && endIdx < entrySlots.count {
            for idx in startIdx...endIdx {
                if case .single(let entry, _, let footer) = entrySlots[idx].row, entry.kind != "user" {
                    if let md = footer?.fullMarkdown, !md.isEmpty {
                        return md
                    }
                    let t = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { turnParts.append(t) }
                }
            }
        }
        if reachesEnd, let partial = lastLivePartialText?.trimmingCharacters(in: .whitespacesAndNewlines), !partial.isEmpty {
            turnParts.append(partial)
        }
        let joined = turnParts.joined(separator: "\n\n")
        return joined.isEmpty ? nil : joined
    }

    // MARK: - Public API

    /// Synchronizes the virtualized slot table with `entries`, optional `livePartialText`,
    /// activity group expansion state, expandable tool outputs, checkpoints, live mid-turn status,
    /// and available text column `maxWidthPt`.
    ///
    /// Strictly lazy: width changes and session switches run in O(N) pure arithmetic (~0.01–0.05ms
    /// for 650 entries) with ZERO CoreText or Markdown work until `resolveVisibleBlocks(...)`
    /// materializes only the slots intersecting the viewport.
    public func update(
        entries: [ChatEntry],
        livePartialText: String?,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        expandedToolIds: Set<String> = [],
        toolOutputsById: [String: String] = [:],
        sessionId: String = "",
        expandedActivityGroupIds: Set<String> = [],
        toolErrorsById: Set<String> = [],
        toolPatchStatsById: [String: ToolPatchStats] = [:],
        turnCheckpoints: [TurnCheckpointModel] = [],
        isWorking: Bool = false,
        liveStatusLabel: String? = nil,
        liveTurnStartedAt: Double? = nil,
        liveThoughtPreview: String? = nil,
        liveThoughtExpanded: Bool = false,
        toolInputsById: [String: String] = [:],
        toolDiffHunksById: [String: [String]] = [:],
        liveActiveTools: [LiveActiveToolModel] = [],
        toolAgentIdsById: [String: String] = [:],
        toolChildSessionIdsById: [String: String] = [:],
        sessionsById: [String: SessionItem] = [:],
        expandedOverflowIds: Set<String> = [],
        toolMetadataVersion: UInt64 = 0,
        inlineMentions: [InlineMentionRecordModel] = [],
        inlineMentionErrorsById: [String: String] = [:],
        inlineMentionActionInFlightIds: Set<String> = [],
        inlineMentionNeedsResumeIds: Set<String> = [],
        parentBackendLabel: String = "Claude",
        isParentExited: Bool = false,
        isCompactPhone: Bool = false
    ) {
        let clampedWidth = max(60, maxWidthPt)
        let widthBucket = max(1, Int(clampedWidth / 4))
        let bucketWidthPt = max(60, CGFloat(widthBucket * 4))
        let normalizedPartial: String? = {
            guard let p = livePartialText, !p.isEmpty else { return nil }
            return p
        }()
        let effectiveLiveLabel: String? = isWorking
            ? ((liveStatusLabel?.isEmpty == false) ? liveStatusLabel! : "Thinking…")
            : nil
        let effectiveThought: String? = isWorking ? liveThoughtPreview : nil
        let effectiveThoughtExpanded = isWorking && liveThoughtExpanded
        let effectiveActiveTools: [LiveActiveToolModel] = isWorking ? Array(liveActiveTools.prefix(3)) : []
        let effectiveChildIds = toolChildSessionIdsById.isEmpty ? toolAgentIdsById : toolChildSessionIdsById
        let childWorkerDigest: String = {
            guard !effectiveChildIds.isEmpty else { return "" }
            return effectiveChildIds.values.sorted().map { sid in
                if let s = sessionsById[sid] {
                    return "\(sid):\(s.status):\(s.title):\(s.backend):\(s.parent ?? "")"
                }
                return sid
            }.joined(separator: "|")
        }()

        activeAtlas = atlas

        let toolsStateUnchanged = (
            expandedToolIds == lastExpandedToolIds &&
            expandedActivityGroupIds == lastExpandedActivityGroupIds &&
            expandedOverflowIds == lastExpandedOverflowIds &&
            toolMetadataVersion == lastToolMetadataVersion &&
            toolOutputsById.count == lastToolOutputsCount &&
            toolInputsById.count == lastToolInputsCount &&
            toolDiffHunksById.count == lastToolDiffHunksCount &&
            effectiveChildIds == lastToolAgentIdsById &&
            childWorkerDigest == lastChildWorkerDigest &&
            toolErrorsById == lastToolErrorsById &&
            toolPatchStatsById == lastToolPatchStatsById &&
            turnCheckpoints == lastTurnCheckpoints &&
            isWorking == lastIsWorking &&
            (normalizedPartial != nil) == lastHasPartial &&
            inlineMentions == lastInlineMentions &&
            inlineMentionErrorsById == lastInlineMentionErrorsById &&
            inlineMentionActionInFlightIds == lastInlineMentionInFlightIds &&
            inlineMentionNeedsResumeIds == lastInlineMentionNeedsResumeIds &&
            parentBackendLabel == lastParentBackendLabel &&
            isParentExited == lastIsParentExited &&
            isCompactPhone == lastIsCompactPhone
        )
        let sessionUnchanged = (sessionId == lastSessionId)
        let entriesUnchanged: Bool
        if sessionUnchanged && toolsStateUnchanged {
            entriesUnchanged = Self.sameArrayStorage(entries, lastEntries) || entries == lastEntries
        } else {
            entriesUnchanged = false
        }

        let liveTailUnchanged = (
            Self.utf8ExactEqual(normalizedPartial, lastLivePartialText) &&
            effectiveLiveLabel == lastLiveStatusLabel &&
            liveTurnStartedAt == lastLiveTurnStartedAt &&
            effectiveThought == lastLiveThoughtPreview &&
            effectiveThoughtExpanded == lastLiveThoughtExpanded &&
            effectiveActiveTools == lastLiveActiveTools
        )

        // 1. O(1) fast path for steady 120Hz scroll frames & streaming-only updates
        if widthBucket == lastWidthBucket && entriesUnchanged {
            if liveTailUnchanged {
                return
            }
            let prevHadPartial = (lastLivePartialText != nil)
            let prevLiveTailH = liveTailHeight
            rebuildLiveTail(
                partial: normalizedPartial,
                liveStatusLabel: effectiveLiveLabel,
                liveTurnStartedAt: liveTurnStartedAt,
                liveThoughtPreview: effectiveThought,
                liveThoughtExpanded: effectiveThoughtExpanded,
                liveActiveTools: effectiveActiveTools,
                maxWidthPt: bucketWidthPt,
                atlas: atlas
            )
            if abs(liveTailHeight - prevLiveTailH) > 0.5 && lastResolvedScrollY > 2.0 && savedAnchor != nil {
                pendingResizeAnchorRestore = true
                pendingAnchorUsesPixelOffset = true
            }
            if prevHadPartial && normalizedPartial == nil {
                layoutEpoch &+= 1
            }
            lastLivePartialText = normalizedPartial
            lastLiveStatusLabel = effectiveLiveLabel
            lastLiveTurnStartedAt = liveTurnStartedAt
            lastLiveThoughtPreview = effectiveThought
            lastLiveThoughtExpanded = effectiveThoughtExpanded
            lastLiveActiveTools = effectiveActiveTools
            flattenedBlocksDirty = true
            return
        }

        // 2. O(N) pure-arithmetic fast path for live window / splitter resize (ZERO CoreText / Markdown!)
        if widthBucket != lastWidthBucket && entriesUnchanged {
            let hadPreviousWidth = (lastWidthBucket >= 0)
            lastWidthBucket = widthBucket
            lastBucketWidthPt = bucketWidthPt
            layoutEpoch &+= 1
            if hadPreviousWidth && savedAnchor != nil {
                pendingResizeAnchorRestore = true
                pendingAnchorUsesPixelOffset = false
            }
            let invW: Float = 1.0 / Float(bucketWidthPt)
            var sum: Float = 0
            for i in 0..<entrySlots.count {
                let slot = entrySlots[i]
                let estH: Float = slot.isZeroHeight
                    ? 0
                    : max(24.0, slot.fixedHeightHint + slot.wrappingAreaHint * invW)
                entrySlots[i].height = estH
                entrySlots[i].measuredWidthBucket = -1
                if !entrySlots[i].blocks.isEmpty {
                    entrySlots[i].blocks.removeAll(keepingCapacity: false)
                }
                if !entrySlots[i].blockLineMeta.isEmpty {
                    entrySlots[i].blockLineMeta.removeAll(keepingCapacity: false)
                }
                sum += estH
            }
            settledTotalHeight = sum
            bitRebuild()
            let prevHadPartial = (lastLivePartialText != nil)
            let prevLiveTailH = liveTailHeight
            rebuildLiveTail(
                partial: normalizedPartial,
                liveStatusLabel: effectiveLiveLabel,
                liveTurnStartedAt: liveTurnStartedAt,
                liveThoughtPreview: effectiveThought,
                liveThoughtExpanded: effectiveThoughtExpanded,
                liveActiveTools: effectiveActiveTools,
                maxWidthPt: bucketWidthPt,
                atlas: atlas
            )
            if abs(liveTailHeight - prevLiveTailH) > 0.5 && lastResolvedScrollY > 2.0 && savedAnchor != nil {
                pendingResizeAnchorRestore = true
                pendingAnchorUsesPixelOffset = true
            }
            if prevHadPartial && normalizedPartial == nil {
                layoutEpoch &+= 1
            }
            lastLivePartialText = normalizedPartial
            lastLiveStatusLabel = effectiveLiveLabel
            lastLiveTurnStartedAt = liveTurnStartedAt
            lastLiveThoughtPreview = effectiveThought
            lastLiveThoughtExpanded = effectiveThoughtExpanded
            lastLiveActiveTools = effectiveActiveTools
            flattenedBlocksDirty = true
            pruneCacheIfNeeded(activeWidthBucket: widthBucket)
            return
        }

        // 3. General rebuild of lightweight virtualized slots (groups contiguous tool+thinking entries)
        // Still strictly O(N) pure arithmetic — zero eager CoreText/Markdown layout!
        let widthChanged = (lastWidthBucket >= 0 && widthBucket != lastWidthBucket)
        let overflowOrExpandChanged = (
            expandedOverflowIds != lastExpandedOverflowIds ||
            expandedToolIds != lastExpandedToolIds ||
            expandedActivityGroupIds != lastExpandedActivityGroupIds
        )
        if !sessionUnchanged {
            savedAnchor = nil
            pendingResizeAnchorRestore = false
            pendingAnchorUsesPixelOffset = false
            lastResolvedViewportHeight = -1
            lastResolvedScrollY = -1
            layoutEpoch &+= 1
        } else if (widthChanged || ((overflowOrExpandChanged || !entriesUnchanged) && lastResolvedScrollY > 2.0)) && savedAnchor != nil {
            pendingResizeAnchorRestore = true
            // Use exact pixel offset within block for same-width tool/activity toggles, streaming
            // entry appends, tool-output growth, and history pagination so the reader's visible
            // prose stays locked with 0.0 pt drift.
            pendingAnchorUsesPixelOffset = !widthChanged
            if widthChanged || overflowOrExpandChanged {
                layoutEpoch &+= 1
            }
        } else if widthChanged || overflowOrExpandChanged || (lastLivePartialText != nil && normalizedPartial == nil) {
            layoutEpoch &+= 1
        }

        let rows = Self.buildVirtualRows(
            from: entries,
            turnCheckpoints: turnCheckpoints,
            isWorking: isWorking,
            hasPartial: normalizedPartial != nil,
            sessionId: sessionId,
            toolChildSessionIdsById: effectiveChildIds,
            sessionsById: sessionsById,
            inlineMentions: inlineMentions,
            inlineMentionErrorsById: inlineMentionErrorsById,
            inlineMentionActionInFlightIds: inlineMentionActionInFlightIds,
            inlineMentionNeedsResumeIds: inlineMentionNeedsResumeIds,
            parentBackendLabel: parentBackendLabel,
            isParentExited: isParentExited,
            isCompactPhone: isCompactPhone
        )

        let prevSlotsById: [String: EntrySlot] = sessionUnchanged
            ? Dictionary(uniqueKeysWithValues: entrySlots.map { ($0.row.slotId, $0) })
            : [:]

        entrySlots.removeAll(keepingCapacity: true)
        entrySlots.reserveCapacity(rows.count)
        entryIndexById.removeAll(keepingCapacity: true)
        entryIndexById.reserveCapacity(entries.count + rows.count)

        let wF = Float(bucketWidthPt)
        let invW: Float = 1.0 / wF
        var sum: Float = 0

        let toolMetadataUnchanged = (
            toolMetadataVersion == lastToolMetadataVersion &&
            toolOutputsById.count == lastToolOutputsCount &&
            toolInputsById.count == lastToolInputsCount &&
            toolDiffHunksById.count == lastToolDiffHunksCount &&
            toolErrorsById == lastToolErrorsById &&
            toolPatchStatsById == lastToolPatchStatsById
        )

        for (idx, row) in rows.enumerated() {
            let slotId = row.slotId
            let slot: EntrySlot

            let canReusePrev: Bool = {
                guard let prev = prevSlotsById[slotId], prev.row == row else { return false }
                switch row {
                case .single(let entry, _, _):
                    return expandedOverflowIds.contains(entry.id) == lastExpandedOverflowIds.contains(entry.id)
                case .childWorker:
                    return true
                case .inlineMention:
                    return true
                case .activityGroup(let gid, let groupEntries, _, let isLiveTail):
                    guard toolMetadataUnchanged else { return false }
                    if expandedActivityGroupIds.contains(gid) != lastExpandedActivityGroupIds.contains(gid) {
                        return false
                    }
                    if expandedActivityGroupIds.contains(gid) || isLiveTail {
                        for ge in groupEntries {
                            if expandedToolIds.contains(ge.id) != lastExpandedToolIds.contains(ge.id) {
                                return false
                            }
                            let ovKey = Self.toolOverflowKey(for: ge.id)
                            if expandedOverflowIds.contains(ovKey) != lastExpandedOverflowIds.contains(ovKey) {
                                return false
                            }
                        }
                    }
                    return true
                }
            }()

            if canReusePrev, let prev = prevSlotsById[slotId] {
                if prev.measuredWidthBucket == widthBucket {
                    slot = prev
                } else {
                    let estH: Float = prev.isZeroHeight
                        ? 0
                        : max(24.0, prev.fixedHeightHint + prev.wrappingAreaHint * invW)
                    slot = EntrySlot(
                        row: row,
                        measuredWidthBucket: -1,
                        height: estH,
                        blocks: [],
                        fixedHeightHint: prev.fixedHeightHint,
                        wrappingAreaHint: prev.wrappingAreaHint,
                        isZeroHeight: prev.isZeroHeight
                    )
                }
            } else {
                slot = makeInitialSlot(
                    row: row,
                    widthPt: wF,
                    expandedActivityGroupIds: expandedActivityGroupIds,
                    expandedToolIds: expandedToolIds,
                    expandedOverflowIds: expandedOverflowIds,
                    toolOutputsById: toolOutputsById
                )
            }

            entrySlots.append(slot)
            entryIndexById[slotId] = idx
            if case .activityGroup(_, let members, _, _) = row {
                for m in members {
                    entryIndexById[m.id] = idx
                }
            }
            sum += slot.height
        }

        settledTotalHeight = sum
        bitRebuild()

        lastEntries = entries
        lastSessionId = sessionId
        lastWidthBucket = widthBucket
        lastBucketWidthPt = bucketWidthPt
        lastExpandedToolIds = expandedToolIds
        lastExpandedActivityGroupIds = expandedActivityGroupIds
        lastExpandedOverflowIds = expandedOverflowIds
        lastToolMetadataVersion = toolMetadataVersion
        lastToolOutputsById = toolOutputsById
        lastToolOutputsCount = toolOutputsById.count
        lastToolInputsById = toolInputsById
        lastToolInputsCount = toolInputsById.count
        lastToolDiffHunksById = toolDiffHunksById
        lastToolDiffHunksCount = toolDiffHunksById.count
        lastToolAgentIdsById = effectiveChildIds
        lastChildWorkerDigest = childWorkerDigest
        lastToolErrorsById = toolErrorsById
        lastToolPatchStatsById = toolPatchStatsById
        lastTurnCheckpoints = turnCheckpoints
        lastIsWorking = isWorking
        lastHasPartial = (normalizedPartial != nil)
        lastInlineMentions = inlineMentions
        lastInlineMentionErrorsById = inlineMentionErrorsById
        lastInlineMentionInFlightIds = inlineMentionActionInFlightIds
        lastInlineMentionNeedsResumeIds = inlineMentionNeedsResumeIds
        lastParentBackendLabel = parentBackendLabel
        lastIsParentExited = isParentExited
        lastIsCompactPhone = isCompactPhone

        let prevLiveTailH = liveTailHeight
        rebuildLiveTail(
            partial: normalizedPartial,
            liveStatusLabel: effectiveLiveLabel,
            liveTurnStartedAt: liveTurnStartedAt,
            liveThoughtPreview: effectiveThought,
            liveThoughtExpanded: effectiveThoughtExpanded,
            liveActiveTools: effectiveActiveTools,
            maxWidthPt: bucketWidthPt,
            atlas: atlas
        )
        if abs(liveTailHeight - prevLiveTailH) > 0.5 && lastResolvedScrollY > 2.0 && savedAnchor != nil {
            pendingResizeAnchorRestore = true
            pendingAnchorUsesPixelOffset = true
        }
        lastLivePartialText = normalizedPartial
        lastLiveStatusLabel = effectiveLiveLabel
        lastLiveTurnStartedAt = liveTurnStartedAt
        lastLiveThoughtPreview = effectiveThought
        lastLiveThoughtExpanded = effectiveThoughtExpanded
        lastLiveActiveTools = effectiveActiveTools
        flattenedBlocksDirty = true
        pruneCacheIfNeeded(activeWidthBucket: widthBucket)
    }

    /// Groups contiguous `tool` and `thinking` entries into `.activityGroup` rows, computes
    /// generous vertical spacing (`18pt` before user turns, `10pt` between activity group and assistant reply),
    /// and attaches quiet per-turn micro-footers to the final assistant entry of each completed turn.
    private static func parseTimestampMs(_ raw: String?) -> Double? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let num = Double(raw), num > 1_000_000_000 {
            return num > 10_000_000_000 ? num : (num * 1000.0)
        }
        isoDateCacheLock.lock()
        let cached = isoDateCache[raw]
        isoDateCacheLock.unlock()
        if let hit = cached {
            return hit.timeIntervalSince1970 * 1000.0
        }
        guard let parsed = isoFormatterWithFractional.date(from: raw) ?? isoFormatterBasic.date(from: raw) else {
            return nil
        }
        isoDateCacheLock.lock()
        if isoDateCache.count >= 2048 {
            isoDateCache.removeAll(keepingCapacity: true)
        }
        isoDateCache[raw] = parsed
        isoDateCacheLock.unlock()
        return parsed.timeIntervalSince1970 * 1000.0
    }

    private static func buildVirtualRows(
        from entries: [ChatEntry],
        turnCheckpoints: [TurnCheckpointModel],
        isWorking: Bool,
        hasPartial: Bool = false,
        sessionId: String = "",
        toolChildSessionIdsById: [String: String] = [:],
        sessionsById: [String: SessionItem] = [:],
        inlineMentions: [InlineMentionRecordModel] = [],
        inlineMentionErrorsById: [String: String] = [:],
        inlineMentionActionInFlightIds: Set<String> = [],
        inlineMentionNeedsResumeIds: Set<String> = [],
        parentBackendLabel: String = "Claude",
        isParentExited: Bool = false,
        isCompactPhone: Bool = false
    ) -> [VirtualRow] {
        guard !entries.isEmpty || !inlineMentions.isEmpty else { return [] }

        // Index turn checkpoints by turn number for O(1) lookup
        var checkpointsByTurn: [Int: TurnCheckpointModel] = [:]
        for cp in turnCheckpoints where cp.reason == "turn" {
            checkpointsByTurn[cp.turn] = cp
        }

        // First pass: find the final assistant entry index for each user turn and aggregate turn markdown
        var footerByEntryIndex: [Int: TurnFooterMeta] = [:]
        var userTurnNumber = 0
        var turnAssistantIndices: [Int] = []
        var turnMarkdownParts: [String] = []
        var turnAnchorId: String = "turn-0"

        func flushTurnFooter(isFinalTurn: Bool) {
            guard !turnAssistantIndices.isEmpty else { return }
            if isFinalTurn && isWorking {
                turnAssistantIndices.removeAll(keepingCapacity: true)
                turnMarkdownParts.removeAll(keepingCapacity: true)
                return
            }
            if let lastAsstIdx = turnAssistantIndices.last {
                let lastEntry = entries[lastAsstIdx]
                let fullMd = (turnMarkdownParts.count == 1)
                    ? turnMarkdownParts[0]
                    : turnMarkdownParts.joined(separator: "\n\n")
                if !fullMd.isEmpty {
                    let cp = userTurnNumber > 0 ? checkpointsByTurn[userTurnNumber] : nil
                    let validCp = (cp != nil && cp!.filesChanged > 0) ? cp : nil
                    footerByEntryIndex[lastAsstIdx] = TurnFooterMeta(
                        turnId: turnAnchorId,
                        fullMarkdown: fullMd,
                        relativeTime: formatRelativeTimestamp(lastEntry.ts),
                        checkpoint: validCp
                    )
                }
            }
            turnAssistantIndices.removeAll(keepingCapacity: true)
            turnMarkdownParts.removeAll(keepingCapacity: true)
        }

        for (idx, e) in entries.enumerated() {
            if e.kind == "user" {
                flushTurnFooter(isFinalTurn: false)
                userTurnNumber += 1
                turnAnchorId = e.id
            } else if e.kind == "assistant" {
                if Self.hasNonASCIIWhitespace(e.text) {
                    let trimmed = Self.fastTrimWhitespace(e.text)
                    if !trimmed.isEmpty {
                        turnAssistantIndices.append(idx)
                        turnMarkdownParts.append(trimmed)
                    }
                }
            }
        }
        flushTurnFooter(isFinalTurn: true)

        // Second pass: promote `start_session` tool entries with resolved child session IDs into
        // clickable `.childWorker` rows, and collapse contiguous remaining tool + thinking runs into `.activityGroup`.
        func resolvedChildWorker(for entry: ChatEntry) -> VirtualRow? {
            guard entry.kind == "tool" else { return nil }
            let rawName = (entry.toolName ?? "").lowercased()
            let isSpawn = (entry.hostTool == "start_session")
                || rawName == "start_session"
                || rawName == "mcp__superspace__start_session"
                || (rawName == "call_mcp_tool" && entry.toolVerb == "Started" && entry.toolCategory == .subagent)
            guard isSpawn else { return nil }
            let tid = entry.toolUseId ?? entry.id
            guard let childId = toolChildSessionIdsById[tid] ?? toolChildSessionIdsById[entry.id], !childId.isEmpty else {
                return nil
            }
            let childSession = sessionsById[childId]
            // Verify parent-child ownership when session metadata is loaded so unrelated IDs are never linked.
            if let childSession, !sessionId.isEmpty, let parent = childSession.parent, parent != sessionId {
                return nil
            }
            let title = childSession?.title ?? (entry.toolTarget?.isEmpty == false ? entry.toolTarget! : "Child session")
            let badge = childSession?.backendBadge ?? "Agent"
            let status = childSession?.status ?? "idle"
            let isReview = (childSession?.reviewOf != nil)
            return .childWorker(
                entryId: entry.id,
                sessionId: childId,
                title: title,
                backendBadge: badge,
                status: status,
                isReview: isReview
            )
        }

        var rows: [VirtualRow] = []
        rows.reserveCapacity(entries.count)
        var i = 0
        while i < entries.count {
            let e = entries[i]
            if let childRow = resolvedChildWorker(for: e) {
                rows.append(childRow)
                i += 1
                continue
            }
            if e.kind == "tool" || e.kind == "thinking" {
                let start = i
                var grouped: [ChatEntry] = []
                while i < entries.count && (entries[i].kind == "tool" || entries[i].kind == "thinking") && resolvedChildWorker(for: entries[i]) == nil {
                    grouped.append(entries[i])
                    i += 1
                }
                let nextIsAssistant = (i < entries.count && entries[i].kind == "assistant")
                let bottomGap: Float = nextIsAssistant ? 10.0 : 8.0
                let groupId = "group-\(entries[start].id)"
                let isLiveTail = isWorking && !hasPartial && i >= entries.count
                rows.append(.activityGroup(groupId: groupId, entries: grouped, bottomGapPt: bottomGap, isLiveTail: isLiveTail))
                continue
            }

            let topGap: Float = (e.kind == "user" && !rows.isEmpty) ? 18.0 : 0.0
            rows.append(.single(entry: e, topGapPt: topGap, footer: footerByEntryIndex[i]))
            i += 1
        }

        // Chronologically interleave inline cross-model `@mention` cards by `createdAt`
        // (or append neatly at the live thread tail when newer than all entries or timestamps are absent).
        if !inlineMentions.isEmpty {
            let sortedMentions = inlineMentions.sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
            func makeMentionRow(_ m: InlineMentionRecordModel) -> VirtualRow {
                .inlineMention(
                    mention: m,
                    actionError: inlineMentionErrorsById[m.id],
                    isInFlight: inlineMentionActionInFlightIds.contains(m.id),
                    needsResume: inlineMentionNeedsResumeIds.contains(m.id),
                    parentBackendLabel: parentBackendLabel,
                    isParentExited: isParentExited,
                    isCompactPhone: isCompactPhone
                )
            }
            func rowTimestampMs(_ row: VirtualRow) -> Double? {
                switch row {
                case .single(let entry, _, _):
                    return parseTimestampMs(entry.ts)
                case .activityGroup(_, let groupEntries, _, _):
                    return groupEntries.last.flatMap { parseTimestampMs($0.ts) }
                case .childWorker:
                    return nil
                case .inlineMention(let m, _, _, _, _, _, _):
                    return m.createdAt > 0 ? m.createdAt : nil
                }
            }

            var merged: [VirtualRow] = []
            merged.reserveCapacity(rows.count + sortedMentions.count)
            var mIdx = 0
            for row in rows {
                if let rowTs = rowTimestampMs(row) {
                    while mIdx < sortedMentions.count && sortedMentions[mIdx].createdAt > 0 && sortedMentions[mIdx].createdAt < rowTs {
                        merged.append(makeMentionRow(sortedMentions[mIdx]))
                        mIdx += 1
                    }
                }
                merged.append(row)
            }
            while mIdx < sortedMentions.count {
                merged.append(makeMentionRow(sortedMentions[mIdx]))
                mIdx += 1
            }
            return merged
        }

        return rows
    }

    /// Viewport-driven lazy resolution for bottom-anchored chat threads with exact scroll-anchor preservation.
    public func resolveVisibleBlocks(
        viewportHeight: Float,
        scrollYFromBottom: Float,
        driftY: Float = 0,
        overscan: Float = 80
    ) -> ResolvedVisibleLayout {
        guard !entrySlots.isEmpty || !liveTailBlocks.isEmpty else {
            savedAnchor = nil
            pendingResizeAnchorRestore = false
            lastResolvedViewportHeight = viewportHeight
            lastResolvedScrollY = scrollYFromBottom
            return ResolvedVisibleLayout(blocks: [], totalContentHeight: Self.topPaddingPt, anchoredScrollY: nil)
        }

        let heightChanged = (lastResolvedViewportHeight > 0 && abs(viewportHeight - lastResolvedViewportHeight) > 0.5)
        lastResolvedViewportHeight = viewportHeight

        let isPinnedToBottom = (scrollYFromBottom <= 2.0)
        if isPinnedToBottom {
            savedAnchor = nil
            pendingResizeAnchorRestore = false
        }

        func computeScrollY(for anchor: ViewportAnchor, entryIdx: Int, usePixelOffset: Bool) -> Float? {
            guard entryIdx >= 0, entryIdx < entrySlots.count else { return nil }
            materializeEntry(at: entryIdx)
            let slotBlocks = entrySlots[entryIdx].blocks
            let localBlock: MeasuredBlock?
            if let bid = anchor.blockId {
                localBlock = slotBlocks.first(where: { $0.id == bid }) ?? slotBlocks.first
            } else {
                localBlock = slotBlocks.first
            }
            let entryBaseY = Self.topPaddingPt + bitPrefixSum(count: entryIdx)
            let anchorContentY: Float
            if let blk = localBlock {
                let withinBlock = usePixelOffset
                    ? max(0, min(blk.height, anchor.pixelOffsetInBlock))
                    : (blk.height * anchor.fractionInBlock)
                anchorContentY = entryBaseY + blk.yOffset + withinBlock
            } else {
                let slotH = entrySlots[entryIdx].height
                let withinSlot = usePixelOffset
                    ? max(0, min(slotH, anchor.pixelOffsetInBlock))
                    : (slotH * anchor.fractionInBlock)
                anchorContentY = entryBaseY + withinSlot
            }
            let curTotalH = totalContentHeight
            let maxScroll = max(0, curTotalH - viewportHeight + 16)
            let desired = curTotalH - driftY + Self.topPaddingPt - viewportHeight + anchor.offsetFromViewportTop - anchorContentY
            return max(0, min(maxScroll, desired))
        }

        // Path A: Width, viewport height, or overflow/entries changed while scrolled up -> restore locked reading anchor,
        // preserving any concurrent user scroll displacement that arrived on the same frame!
        if (pendingResizeAnchorRestore || heightChanged),
           !isPinnedToBottom,
           let anchor = savedAnchor,
           anchor.sessionId == lastSessionId,
           let anchorEntryIdx = entryIndexById[anchor.entryId] {
            let usePixelOffset = pendingAnchorUsesPixelOffset && !heightChanged
            let userScrollDelta: Float = (lastResolvedScrollY >= 0 && !heightChanged)
                ? (scrollYFromBottom - lastResolvedScrollY)
                : 0
            pendingResizeAnchorRestore = false
            pendingAnchorUsesPixelOffset = false

            func applyUserDelta(_ baseScroll: Float) -> Float {
                let maxScroll = max(0, totalContentHeight - viewportHeight + 16)
                return max(0, min(maxScroll, baseScroll + userScrollDelta))
            }

            var effectiveScrollY = applyUserDelta(
                computeScrollY(for: anchor, entryIdx: anchorEntryIdx, usePixelOffset: usePixelOffset) ?? scrollYFromBottom
            )

            for _ in 0..<6 {
                let curTotalH = totalContentHeight
                let viewportBottomContentY = curTotalH - effectiveScrollY - driftY + Self.topPaddingPt
                let viewportTopContentY = viewportBottomContentY - viewportHeight
                let minBottom = viewportTopContentY - overscan
                let maxTop = viewportBottomContentY + overscan

                let didMaterialize = materializeEntriesInRange(minBottom: minBottom, maxTop: maxTop)
                if let updatedScroll = computeScrollY(for: anchor, entryIdx: anchorEntryIdx, usePixelOffset: usePixelOffset) {
                    effectiveScrollY = applyUserDelta(updatedScroll)
                }
                if !didMaterialize {
                    break
                }
            }

            let finalTotalH = totalContentHeight
            let viewportBottomContentY = finalTotalH - effectiveScrollY - driftY + Self.topPaddingPt
            let viewportTopContentY = viewportBottomContentY - viewportHeight
            let minBottom = viewportTopContentY - overscan
            let maxTop = viewportBottomContentY + overscan
            let visible = collectStampedBlocksInRange(minBottom: minBottom, maxTop: maxTop)

            // If the user scrolled concurrently with a streaming/tool update, immediately recapture
            // the reading anchor at their new scroll position so subsequent updates lock onto it!
            if effectiveScrollY <= 2.0 {
                savedAnchor = nil
            } else if abs(userScrollDelta) > 0.25 {
                let probeOffset: Float = 12.0
                let probeY = viewportTopContentY + probeOffset
                let isNonLive: (MeasuredBlock) -> Bool = { blk in
                    blk.entryId != "live-partial" && blk.entryId != "live-status"
                }
                let targetBlock = visible.first(where: {
                    isNonLive($0)
                        && $0.kind.isPreferredScrollAnchor
                        && ($0.yOffset + $0.height) >= probeY
                        && $0.yOffset <= viewportBottomContentY
                })
                    ?? visible.first(where: { isNonLive($0) && ($0.yOffset + $0.height) >= probeY })
                    ?? visible.first(where: isNonLive)
                if let blk = targetBlock {
                    let frac: Float
                    let pixelOffset: Float
                    let offsetFromTop: Float
                    if blk.yOffset > probeY {
                        frac = 0
                        pixelOffset = 0
                        offsetFromTop = blk.yOffset - viewportTopContentY
                    } else {
                        pixelOffset = max(0, min(blk.height, probeY - blk.yOffset))
                        frac = max(0, min(1, pixelOffset / max(1, blk.height)))
                        offsetFromTop = probeOffset
                    }
                    savedAnchor = ViewportAnchor(
                        sessionId: lastSessionId,
                        entryId: blk.entryId,
                        blockId: blk.id,
                        fractionInBlock: frac,
                        pixelOffsetInBlock: pixelOffset,
                        offsetFromViewportTop: offsetFromTop
                    )
                }
            }

            lastResolvedScrollY = effectiveScrollY
            return ResolvedVisibleLayout(
                blocks: visible,
                totalContentHeight: finalTotalH,
                anchoredScrollY: effectiveScrollY
            )
        }

        pendingResizeAnchorRestore = false

        // Path B: Steady geometry (scrolling or idle)
        var effectiveScrollY = scrollYFromBottom
        var didAdjustBelowDelta = false

        var preTotalH = totalContentHeight
        var preProbeIdx: Int? = nil
        var preProbeEntryTopY: Float = 0
        if !isPinnedToBottom && !entrySlots.isEmpty {
            let initBottomY = preTotalH - effectiveScrollY - driftY + Self.topPaddingPt
            let initProbeY = (initBottomY - viewportHeight) + 12.0
            let idx = bitFindEntryIndex(atY: max(0, initProbeY - Self.topPaddingPt))
            preProbeIdx = idx
            preProbeEntryTopY = Self.topPaddingPt + bitPrefixSum(count: idx)
        }

        for _ in 0..<6 {
            let curTotalH = totalContentHeight
            let viewportBottomContentY = curTotalH - effectiveScrollY - driftY + Self.topPaddingPt
            let viewportTopContentY = viewportBottomContentY - viewportHeight
            let minBottom = viewportTopContentY - overscan
            let maxTop = viewportBottomContentY + overscan

            let didMaterialize = materializeEntriesInRange(minBottom: minBottom, maxTop: maxTop)
            if didMaterialize, let probeIdx = preProbeIdx {
                let afterTotalH = totalContentHeight
                let afterProbeTopY = Self.topPaddingPt + bitPrefixSum(count: probeIdx)
                let belowDelta = (afterTotalH - preTotalH) - (afterProbeTopY - preProbeEntryTopY)
                if abs(belowDelta) > 0.25 {
                    let maxScroll = max(0, afterTotalH - viewportHeight + 16)
                    effectiveScrollY = max(0, min(maxScroll, effectiveScrollY + belowDelta))
                    didAdjustBelowDelta = true
                }
                preTotalH = afterTotalH
                preProbeEntryTopY = afterProbeTopY
            }
            if !didMaterialize {
                break
            }
        }

        let finalTotalH = totalContentHeight
        let viewportBottomContentY = finalTotalH - effectiveScrollY - driftY + Self.topPaddingPt
        let viewportTopContentY = viewportBottomContentY - viewportHeight
        let minBottom = viewportTopContentY - overscan
        let maxTop = viewportBottomContentY + overscan

        let visible = collectStampedBlocksInRange(minBottom: minBottom, maxTop: maxTop)

        let userScrolled = (lastResolvedScrollY < 0 || abs(scrollYFromBottom - lastResolvedScrollY) > 0.25)
        if effectiveScrollY <= 2.0 {
            savedAnchor = nil
        } else if savedAnchor == nil || savedAnchor?.sessionId != lastSessionId || userScrolled {
            let probeOffset: Float = 12.0
            let probeY = viewportTopContentY + probeOffset
            let isNonLive: (MeasuredBlock) -> Bool = { blk in
                blk.entryId != "live-partial" && blk.entryId != "live-status"
            }
            // ZeroKit Lab3 zero-drift anchor priority: prefer a visible stable content block
            // (prose, heading, code, table, user turn) over collapsible `.activityGroup`/`.tool`
            // cards at the fold so expanding/collapsing tools above or at the fold causes 0.0 pt drift.
            let targetBlock = visible.first(where: {
                isNonLive($0)
                    && $0.kind.isPreferredScrollAnchor
                    && ($0.yOffset + $0.height) >= probeY
                    && $0.yOffset <= viewportBottomContentY
            })
                ?? visible.first(where: { isNonLive($0) && ($0.yOffset + $0.height) >= probeY })
                ?? visible.first(where: isNonLive)
            if let blk = targetBlock {
                let frac: Float
                let pixelOffset: Float
                let offsetFromTop: Float
                if blk.yOffset > probeY {
                    frac = 0
                    pixelOffset = 0
                    offsetFromTop = blk.yOffset - viewportTopContentY
                } else {
                    pixelOffset = max(0, min(blk.height, probeY - blk.yOffset))
                    frac = max(0, min(1, pixelOffset / max(1, blk.height)))
                    offsetFromTop = probeOffset
                }
                savedAnchor = ViewportAnchor(
                    sessionId: lastSessionId,
                    entryId: blk.entryId,
                    blockId: blk.id,
                    fractionInBlock: frac,
                    pixelOffsetInBlock: pixelOffset,
                    offsetFromViewportTop: offsetFromTop
                )
            }
        }
        lastResolvedScrollY = effectiveScrollY

        return ResolvedVisibleLayout(
            blocks: visible,
            totalContentHeight: finalTotalH,
            anchoredScrollY: didAdjustBelowDelta ? effectiveScrollY : nil
        )
    }

    /// Pre-materializes entry blocks within `overscan` points above and below the current viewport
    /// once live window resize settles so initial scrolling starts smoothly without late height shifts.
    @discardableResult
    public func prewarmAroundViewport(
        viewportHeight: Float,
        scrollYFromBottom: Float,
        overscan: Float = 640
    ) -> ResolvedVisibleLayout {
        resolveVisibleBlocks(
            viewportHeight: viewportHeight,
            scrollYFromBottom: scrollYFromBottom,
            driftY: 0,
            overscan: overscan
        )
    }

    /// Returns the slice of `MeasuredBlock` intersecting `[viewportTopContentY - overscan, viewportBottomContentY + overscan]`,
    /// lazily materializing only slots overlapping that range.
    public func visibleBlocks(
        viewportTopContentY: Float,
        viewportBottomContentY: Float,
        overscan: Float = 60
    ) -> ArraySlice<MeasuredBlock> {
        guard !entrySlots.isEmpty || !liveTailBlocks.isEmpty else {
            return ArraySlice<MeasuredBlock>()
        }
        let minBottom = viewportTopContentY - overscan
        let maxTop = viewportBottomContentY + overscan
        _ = materializeEntriesInRange(minBottom: minBottom, maxTop: maxTop)
        let result = collectStampedBlocksInRange(minBottom: minBottom, maxTop: maxTop)
        return ArraySlice(result)
    }

    /// Computes the bottom-anchored `scrollSpring` target offset (`>= 0`, where `0` is pinned to the
    /// bottom and positive values scroll upward) that centers/reveals the block for `entryId`.
    public func scrollOffsetToReveal(
        entryId: String,
        viewportHeight: Float,
        blockIndex: Int? = nil,
        withinBlockFraction: Float? = nil
    ) -> Float? {
        guard let entryIdx = entryIndexById[entryId], entryIdx >= 0, entryIdx < entrySlots.count else {
            return nil
        }

        savedAnchor = nil
        pendingResizeAnchorRestore = false

        materializeEntry(at: entryIdx)

        if entrySlots.count - entryIdx <= 64 {
            for idx in (entryIdx + 1)..<entrySlots.count {
                materializeEntry(at: idx)
            }
        }

        let entryBlocks = entrySlots[entryIdx].blocks
        guard !entryBlocks.isEmpty else { return nil }
        let localBlock: MeasuredBlock
        if let idx = blockIndex, idx >= 0, idx < entryBlocks.count {
            localBlock = entryBlocks[idx]
        } else {
            localBlock = entryBlocks[0]
        }

        let totalH = totalContentHeight
        guard viewportHeight > 0, totalH > viewportHeight else {
            return 0
        }

        let entryBaseY = Self.topPaddingPt + bitPrefixSum(count: entryIdx)
        let blockGlobalY = entryBaseY + localBlock.yOffset
        let maxScroll = max(0, totalH - viewportHeight + 16)
        let targetContentY: Float
        if let fraction = withinBlockFraction {
            let clampedFraction = max(0, min(1, fraction))
            targetContentY = blockGlobalY + localBlock.height * clampedFraction
        } else {
            targetContentY = blockGlobalY + min(localBlock.height, viewportHeight * 0.5) * 0.5
        }
        let rawOffset = totalH - viewportHeight * 0.5 + Self.topPaddingPt - targetContentY
        return max(0, min(maxScroll, rawOffset))
    }

    /// Clears all cached per-entry layouts and flattened blocks.
    public func invalidateAll() {
        entryCache.removeAll(keepingCapacity: true)
        parsedEntryCache.removeAll(keepingCapacity: true)
        entrySlots.removeAll(keepingCapacity: true)
        entryIndexById.removeAll(keepingCapacity: true)
        heightBIT = [0]
        settledTotalHeight = 0
        liveTailBlocks.removeAll(keepingCapacity: true)
        liveTailHeight = 0
        clearLivePrefixCache()
        flattenedBlocksCache.removeAll(keepingCapacity: false)
        flattenedBlocksDirty = true
        lastEntries.removeAll(keepingCapacity: false)
        lastSessionId = ""
        lastWidthBucket = -1
        lastLivePartialText = nil
        lastExpandedToolIds.removeAll(keepingCapacity: false)
        lastExpandedActivityGroupIds.removeAll(keepingCapacity: false)
        lastToolOutputsById.removeAll(keepingCapacity: false)
        lastToolOutputsCount = 0
        lastToolErrorsById.removeAll(keepingCapacity: false)
        lastToolPatchStatsById.removeAll(keepingCapacity: false)
        lastTurnCheckpoints.removeAll(keepingCapacity: false)
        lastIsWorking = false
        lastLiveStatusLabel = nil
        lastLiveTurnStartedAt = nil
        lastLiveThoughtPreview = nil
        lastLiveThoughtExpanded = false
        savedAnchor = nil
        pendingResizeAnchorRestore = false
        lastResolvedViewportHeight = -1
        lastResolvedScrollY = -1
    }

    // MARK: - Rich Inline Run Wrapping (Optimized — Zero O(W²) CTLine Thrashing)

    private enum RichPiece {
        case newline
        case space(text: String, kind: InlineRunKind, role: FontRole, sizePt: CGFloat)
        case word(text: String, kind: InlineRunKind, role: FontRole, sizePt: CGFloat, extraPadPt: Float)
    }

    private static func isChipSegment(_ kind: InlineRunKind) -> Bool {
        switch kind {
        case .code: return true
        case .link(let url): return isLocalPathURL(url)
        default: return false
        }
    }

    /// Wraps `[InlineRun]` into word-wrapped `[WrappedRichLine]` entries with exact CoreText
    /// `xOffsetPt` and `widthPt` metrics for every `StyledSegment`.
    public static func wrapRichRuns(
        _ runs: [InlineRun],
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        baseSizePt: CGFloat = ChatVirtualizer.bodyFontSizePt,
        maxLines: Int = 64
    ) -> [WrappedRichLine] {
        guard !runs.isEmpty, maxLines > 0 else { return [] }
        let maxW = Float(max(32, maxWidthPt))

        if runs.count == 1, runs[0].kind == .plain {
            let text = runs[0].text
            guard !text.isEmpty else { return [] }
            let wrapped = atlas.wrapLinesDetailed(
                text: text,
                role: .regular,
                sizePt: baseSizePt,
                maxWidthPt: CGFloat(maxW),
                maxLines: maxLines,
                ellipsisOnTruncate: true
            )
            var out: [WrappedRichLine] = []
            out.reserveCapacity(wrapped.count)
            for item in wrapped {
                if item.text.isEmpty {
                    out.append(WrappedRichLine(plainText: "", segments: [], trailingJoin: item.trailingJoin))
                } else {
                    let w = Float(atlas.measureWidth(text: item.text, role: .regular, sizePt: baseSizePt))
                    out.append(WrappedRichLine(
                        plainText: item.text,
                        segments: [StyledSegment(text: item.text, role: .regular, kind: .plain, xOffsetPt: 0, widthPt: w)],
                        trailingJoin: item.trailingJoin
                    ))
                }
            }
            return out
        }

        var pieces: [RichPiece] = []
        pieces.reserveCapacity(runs.count * 4)

        for run in runs {
            guard !run.text.isEmpty else { continue }
            let role = fontRole(for: run.kind)
            let sizePt = fontSizePt(for: run.kind, baseSizePt: baseSizePt)

            if run.kind == .code {
                let sanitized = run.text.replacingOccurrences(of: "\n", with: " ")
                if !sanitized.isEmpty {
                    pieces.append(.word(
                        text: sanitized,
                        kind: .code,
                        role: role,
                        sizePt: sizePt,
                        extraPadPt: inlineCodeHorizontalPadPt
                    ))
                }
                continue
            }

            if case .link(let url) = run.kind, isLocalPathURL(url) {
                let sanitized = run.text.replacingOccurrences(of: "\n", with: " ")
                if !sanitized.isEmpty {
                    pieces.append(.word(
                        text: sanitized,
                        kind: run.kind,
                        role: role,
                        sizePt: sizePt,
                        extraPadPt: localLinkChipHorizontalPadPt
                    ))
                }
                continue
            }

            let text = run.text
            var idx = text.startIndex
            let end = text.endIndex
            while idx < end {
                let ch = text[idx]
                if ch == "\n" {
                    pieces.append(.newline)
                    idx = text.index(after: idx)
                    continue
                }
                if ch.isWhitespace {
                    var wsEnd = text.index(after: idx)
                    while wsEnd < end && text[wsEnd].isWhitespace && text[wsEnd] != "\n" {
                        wsEnd = text.index(after: wsEnd)
                    }
                    pieces.append(.space(
                        text: " ",
                        kind: run.kind,
                        role: role,
                        sizePt: sizePt
                    ))
                    idx = wsEnd
                    continue
                }
                var wordEnd = text.index(after: idx)
                while wordEnd < end && !text[wordEnd].isWhitespace {
                    wordEnd = text.index(after: wordEnd)
                }
                pieces.append(.word(
                    text: String(text[idx..<wordEnd]),
                    kind: run.kind,
                    role: role,
                    sizePt: sizePt,
                    extraPadPt: 0
                ))
                idx = wordEnd
            }
        }

        guard !pieces.isEmpty else { return [] }

        var lines: [WrappedRichLine] = []
        lines.reserveCapacity(min(8, maxLines))

        var curSegments: [StyledSegment] = []
        var curX: Float = 0
        var lastSegmentNeedsExactWidth = false

        func finalizeLastSegmentWidthIfNeeded() {
            guard lastSegmentNeedsExactWidth, let last = curSegments.last else { return }
            lastSegmentNeedsExactWidth = false
            let sizePt = fontSizePt(for: last.kind, baseSizePt: baseSizePt)
            let exactW = Float(atlas.measureWidth(text: last.text, role: last.role, sizePt: sizePt))
            curSegments[curSegments.count - 1] = StyledSegment(
                text: last.text,
                role: last.role,
                kind: last.kind,
                xOffsetPt: last.xOffsetPt,
                widthPt: exactW
            )
            curX = last.xOffsetPt + exactW
        }

        func flushLine(allowEmpty: Bool = false, explicitJoin: LineJoinSeparator? = nil) {
            if lines.count >= maxLines {
                curSegments.removeAll(keepingCapacity: true)
                curX = 0
                lastSegmentNeedsExactWidth = false
                return
            }

            var didTrim = false
            var trimmedAnyTrailingSpace = false
            while let last = curSegments.last, !isChipSegment(last.kind), last.text.hasSuffix(" ") {
                var trimmed = last.text
                while trimmed.hasSuffix(" ") {
                    trimmed.removeLast()
                    trimmedAnyTrailingSpace = true
                }
                if trimmed.isEmpty {
                    curSegments.removeLast()
                    lastSegmentNeedsExactWidth = false
                } else {
                    curSegments[curSegments.count - 1] = StyledSegment(
                        text: trimmed,
                        role: last.role,
                        kind: last.kind,
                        xOffsetPt: last.xOffsetPt,
                        widthPt: last.widthPt
                    )
                    didTrim = true
                    break
                }
            }

            if (didTrim || lastSegmentNeedsExactWidth), let last = curSegments.last, !isChipSegment(last.kind) {
                let sizePt = fontSizePt(for: last.kind, baseSizePt: baseSizePt)
                let exactW = Float(atlas.measureWidth(text: last.text, role: last.role, sizePt: sizePt))
                curSegments[curSegments.count - 1] = StyledSegment(
                    text: last.text,
                    role: last.role,
                    kind: last.kind,
                    xOffsetPt: last.xOffsetPt,
                    widthPt: exactW
                )
            }
            lastSegmentNeedsExactWidth = false

            if curSegments.isEmpty && !allowEmpty {
                curX = 0
                return
            }

            let plain: String
            if curSegments.count == 1 {
                plain = curSegments[0].text
            } else {
                var s = ""
                for seg in curSegments { s.append(seg.text) }
                plain = s
            }
            let resolvedJoin: LineJoinSeparator = explicitJoin ?? (trimmedAnyTrailingSpace ? .space : .empty)
            lines.append(WrappedRichLine(plainText: plain, segments: curSegments, trailingJoin: resolvedJoin))
            curSegments.removeAll(keepingCapacity: true)
            curX = 0
        }

        func appendSegment(text: String, kind: InlineRunKind, role: FontRole, knownPieceW: Float) {
            guard !text.isEmpty else { return }
            if !isChipSegment(kind), let last = curSegments.last, last.kind == kind && last.role == role {
                let mergedText = last.text + text
                let approxW = last.widthPt + knownPieceW
                curSegments[curSegments.count - 1] = StyledSegment(
                    text: mergedText,
                    role: role,
                    kind: kind,
                    xOffsetPt: last.xOffsetPt,
                    widthPt: approxW
                )
                curX = last.xOffsetPt + approxW
                lastSegmentNeedsExactWidth = true
            } else {
                finalizeLastSegmentWidthIfNeeded()
                curSegments.append(StyledSegment(
                    text: text,
                    role: role,
                    kind: kind,
                    xOffsetPt: curX,
                    widthPt: knownPieceW
                ))
                curX += knownPieceW
                lastSegmentNeedsExactWidth = false
            }
        }

        var didTruncate = false

        func placeLongWord(text: String, kind: InlineRunKind, role: FontRole, sizePt: CGFloat, extraPadPt: Float) {
            guard !text.isEmpty else { return }
            if lines.count >= maxLines {
                didTruncate = true
                return
            }
            let chunkBudget = max(12, CGFloat(maxW - extraPadPt))
            if curX > 0 {
                flushLine()
                if lines.count >= maxLines {
                    didTruncate = true
                    return
                }
            }
            let remainingSlots = max(1, maxLines - lines.count)
            let (chunks, chunkTruncated) = atlas.splitLongTokenIntoChunks(
                text: text,
                role: role,
                sizePt: sizePt,
                maxWidthPt: chunkBudget,
                maxChunks: remainingSlots
            )
            if chunkTruncated { didTruncate = true }
            for (idx, chunk) in chunks.enumerated() {
                if lines.count >= maxLines {
                    didTruncate = true
                    break
                }
                appendSegment(text: chunk.text, kind: kind, role: role, knownPieceW: chunk.widthPt + extraPadPt)
                if idx + 1 < chunks.count {
                    flushLine(explicitJoin: .empty)
                }
            }
        }

        var pIdx = 0
        while pIdx < pieces.count && lines.count < maxLines {
            switch pieces[pIdx] {
            case .newline:
                flushLine(allowEmpty: true, explicitJoin: .newline)
                pIdx += 1

            case .space(let text, let kind, let role, let sizePt):
                if curX > 0 {
                    let spaceW = Float(atlas.measureWidth(text: text, role: role, sizePt: sizePt))
                    if curX + spaceW <= maxW {
                        appendSegment(text: text, kind: kind, role: role, knownPieceW: spaceW)
                    } else {
                        flushLine(explicitJoin: .space)
                    }
                }
                pIdx += 1

            case .word:
                let clusterStart = pIdx
                var clusterEnd = pIdx
                var clusterWidth: Float = 0

                var clusterWidths: [Float] = []
                while clusterEnd < pieces.count {
                    guard case .word(let text, _, let role, let sizePt, let extraPadPt) = pieces[clusterEnd] else {
                        break
                    }
                    let pw = Float(atlas.measureWidth(text: text, role: role, sizePt: sizePt)) + extraPadPt
                    clusterWidths.append(pw)
                    clusterWidth += pw
                    clusterEnd += 1
                }

                if curX > 0 && curX + clusterWidth > maxW {
                    flushLine()
                    if lines.count >= maxLines {
                        didTruncate = true
                        break
                    }
                }

                for k in clusterStart..<clusterEnd {
                    if lines.count >= maxLines {
                        didTruncate = true
                        break
                    }
                    guard case .word(let text, let kind, let role, let sizePt, let extraPadPt) = pieces[k] else {
                        continue
                    }
                    let pieceW = clusterWidths[k - clusterStart]
                    if curX + pieceW <= maxW {
                        appendSegment(text: text, kind: kind, role: role, knownPieceW: pieceW)
                    } else if curX > 0 && pieceW <= maxW {
                        flushLine()
                        if lines.count < maxLines {
                            appendSegment(text: text, kind: kind, role: role, knownPieceW: pieceW)
                        } else {
                            didTruncate = true
                        }
                    } else {
                        placeLongWord(text: text, kind: kind, role: role, sizePt: sizePt, extraPadPt: extraPadPt)
                    }
                }
                pIdx = clusterEnd
            }
        }

        if pIdx < pieces.count {
            didTruncate = true
        }
        if !curSegments.isEmpty {
            if lines.count < maxLines {
                flushLine(explicitJoin: .newline)
            } else {
                didTruncate = true
            }
        }

        if didTruncate && !lines.isEmpty {
            let lastIdx = lines.count - 1
            let last = lines[lastIdx]
            let ellipsisW = Float(atlas.measureWidth(text: "…", role: .regular, sizePt: baseSizePt))
            var segs = last.segments
            let endX = segs.last.map { $0.xOffsetPt + $0.widthPt } ?? 0
            if endX + ellipsisW <= maxW {
                segs.append(StyledSegment(text: "…", role: .regular, kind: .plain, xOffsetPt: endX, widthPt: ellipsisW))
                lines[lastIdx] = WrappedRichLine(plainText: last.plainText + "…", segments: segs, trailingJoin: .newline)
            } else if var tail = segs.popLast() {
                let extraPad: Float
                switch tail.kind {
                case .code:
                    extraPad = inlineCodeHorizontalPadPt
                case .link(let url) where isLocalPathURL(url):
                    extraPad = localLinkChipHorizontalPadPt
                default:
                    extraPad = 0
                }
                let availForTail = max(8, CGFloat(maxW - tail.xOffsetPt - extraPad))
                let tailSizePt = fontSizePt(for: tail.kind, baseSizePt: baseSizePt)
                let fittedTail = atlas.truncateSingleLine(text: tail.text + " …", role: tail.role, sizePt: tailSizePt, maxWidthPt: availForTail)
                let fittedW = Float(atlas.measureWidth(text: fittedTail, role: tail.role, sizePt: tailSizePt)) + extraPad
                tail = StyledSegment(text: fittedTail, role: tail.role, kind: tail.kind, xOffsetPt: tail.xOffsetPt, widthPt: fittedW)
                segs.append(tail)
                let newPlain = segs.map(\.text).joined()
                lines[lastIdx] = WrappedRichLine(plainText: newPlain, segments: segs, trailingJoin: .newline)
            }
        }

        return lines
    }

    // MARK: - Fenwick Tree (Binary Indexed Tree) Operations

    private func bitRebuild() {
        let n = entrySlots.count
        if heightBIT.count != n + 1 {
            heightBIT = [Float](repeating: 0, count: n + 1)
        } else {
            for i in 0...n { heightBIT[i] = 0 }
        }
        guard n > 0 else { return }
        for i in 1...n {
            heightBIT[i] += entrySlots[i - 1].height
            let parent = i + (i & -i)
            if parent <= n {
                heightBIT[parent] += heightBIT[i]
            }
        }
    }

    private func bitAdd(index0: Int, delta: Float) {
        let n = entrySlots.count
        var i = index0 + 1
        while i <= n {
            heightBIT[i] += delta
            i += i & -i
        }
    }

    private func bitPrefixSum(count: Int) -> Float {
        var i = min(max(0, count), entrySlots.count)
        var sum: Float = 0
        while i > 0 {
            sum += heightBIT[i]
            i -= i & -i
        }
        return sum
    }

    private func bitFindEntryIndex(atY targetY: Float) -> Int {
        let n = entrySlots.count
        guard n > 0 else { return 0 }
        if targetY <= 0 { return 0 }

        var idx = 0
        var acc: Float = 0
        var step = 1
        while (step << 1) <= n {
            step <<= 1
        }
        while step > 0 {
            let next = idx + step
            if next <= n && acc + heightBIT[next] < targetY {
                acc += heightBIT[next]
                idx = next
            }
            step >>= 1
        }
        return min(idx, n - 1)
    }

    // MARK: - Lazy Viewport Materialization

    @discardableResult
    private func materializeEntriesInRange(minBottom: Float, maxTop: Float) -> Bool {
        let n = entrySlots.count
        guard n > 0 else { return false }

        let searchY = max(0, minBottom - Self.topPaddingPt)
        var i = bitFindEntryIndex(atY: searchY)
        var curY = Self.topPaddingPt + bitPrefixSum(count: i)
        var didMaterialize = false

        while i < n {
            if curY > maxTop {
                break
            }
            if curY + entrySlots[i].height >= minBottom || entrySlots[i].measuredWidthBucket != lastWidthBucket {
                if entrySlots[i].measuredWidthBucket != lastWidthBucket {
                    materializeEntry(at: i)
                    didMaterialize = true
                }
            }
            curY += entrySlots[i].height
            i += 1
        }
        return didMaterialize
    }

    private func collectStampedBlocksInRange(minBottom: Float, maxTop: Float) -> [MeasuredBlock] {
        var out: [MeasuredBlock] = []
        out.reserveCapacity(32)

        let n = entrySlots.count
        if n > 0 {
            let searchY = max(0, minBottom - Self.topPaddingPt)
            var i = bitFindEntryIndex(atY: searchY)
            var curY = Self.topPaddingPt + bitPrefixSum(count: i)

            while i < n {
                if curY > maxTop {
                    break
                }
                let entryH = entrySlots[i].height
                if curY + entryH >= minBottom {
                    if entrySlots[i].measuredWidthBucket != lastWidthBucket {
                        materializeEntry(at: i)
                    }
                    let slotBlocks = entrySlots[i].blocks
                    for tmpl in slotBlocks {
                        let globalY = curY + tmpl.yOffset
                        if globalY > maxTop {
                            break
                        }
                        if globalY + tmpl.height >= minBottom {
                            out.append(MeasuredBlock(
                                id: tmpl.id,
                                entryId: tmpl.entryId,
                                kind: tmpl.kind,
                                yOffset: globalY,
                                height: tmpl.height,
                                bottomSpacing: tmpl.bottomSpacing
                            ))
                        }
                    }
                }
                curY += entrySlots[i].height
                i += 1
            }
        }

        if !liveTailBlocks.isEmpty {
            let tailBaseY = Self.topPaddingPt + settledTotalHeight
            for tmpl in liveTailBlocks {
                let globalY = tailBaseY + tmpl.yOffset
                if globalY > maxTop {
                    break
                }
                if globalY + tmpl.height >= minBottom {
                    out.append(MeasuredBlock(
                        id: tmpl.id,
                        entryId: tmpl.entryId,
                        kind: tmpl.kind,
                        yOffset: globalY,
                        height: tmpl.height,
                        bottomSpacing: tmpl.bottomSpacing
                    ))
                }
            }
        }

        return out
    }

    private func buildLayoutForSlotRow(_ row: VirtualRow, atlas: CoreTextAtlas) -> CachedEntryLayout {
        switch row {
        case .single(let entry, let topGapPt, let footer):
            return cachedOrBuildSingleEntry(
                entry: entry,
                topGapPt: topGapPt,
                footer: footer,
                sessionId: lastSessionId,
                widthBucket: lastWidthBucket,
                maxWidthPt: lastBucketWidthPt,
                overflowExpanded: lastExpandedOverflowIds.contains(entry.id),
                atlas: atlas
            )
        case .activityGroup(let groupId, let groupEntries, let bottomGapPt, let isLiveTail):
            return buildActivityGroupLayout(
                groupId: groupId,
                entries: groupEntries,
                bottomGapPt: bottomGapPt,
                maxWidthPt: lastBucketWidthPt,
                atlas: atlas,
                isExpanded: lastExpandedActivityGroupIds.contains(groupId),
                isLiveTail: isLiveTail,
                expandedToolIds: lastExpandedToolIds,
                expandedOverflowIds: lastExpandedOverflowIds,
                toolOutputsById: lastToolOutputsById,
                toolInputsById: lastToolInputsById,
                toolDiffHunksById: lastToolDiffHunksById,
                toolErrorsById: lastToolErrorsById,
                toolPatchStatsById: lastToolPatchStatsById
            )
        case .childWorker(let entryId, let sessionId, let title, let backendBadge, let status, let isReview):
            let h: Float = 32
            let gap: Float = 8
            let blk = MeasuredBlock(
                id: "child-\(entryId)",
                entryId: entryId,
                kind: .childWorker(sessionId: sessionId, title: title, backendBadge: backendBadge, status: status, isReview: isReview),
                yOffset: 0,
                height: h,
                bottomSpacing: gap
            )
            return CachedEntryLayout(blocks: [blk], totalHeight: h + gap, fixedHeight: h + gap, wrappingArea: 0)
        case .inlineMention(let mention, let actionError, let isInFlight, let needsResume, let parentBackendLabel, let isParentExited, let isCompactPhone):
            return buildInlineMentionLayout(
                mention: mention,
                actionError: actionError,
                isInFlight: isInFlight,
                needsResume: needsResume,
                parentBackendLabel: parentBackendLabel,
                isParentExited: isParentExited,
                isCompactPhone: isCompactPhone,
                maxWidthPt: lastBucketWidthPt,
                atlas: atlas
            )
        }
    }

    private func buildInlineMentionLayout(
        mention: InlineMentionRecordModel,
        actionError: String?,
        isInFlight: Bool,
        needsResume: Bool,
        parentBackendLabel: String,
        isParentExited: Bool,
        isCompactPhone: Bool,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas
    ) -> CachedEntryLayout {
        // Card spans `cx + 20 ... cx + cw - 20`; `maxWidthPt = cw - 46`, so `cardW = maxWidthPt + 6`.
        let cardW = Float(max(120, maxWidthPt + 6))
        let innerW = max(80.0, cardW - 30.0) // 16pt left inset past 2pt accent hairline + 14pt right padding

        let promptLines: [String] = {
            let src = mention.rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !src.isEmpty else { return [] }
            return atlas.wrapLines(
                text: src,
                role: .regular,
                sizePt: 11.2,
                maxWidthPt: CGFloat(innerW),
                maxLines: 2,
                ellipsisOnTruncate: true
            )
        }()

        let excerptLine: String? = {
            guard let ex = mention.replyToExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines), !ex.isEmpty else {
                return nil
            }
            let cleaned = ex.replacingOccurrences(of: "\n", with: " ")
            return atlas.truncateSingleLine(
                text: "Replying to: \(cleaned)",
                role: .regular,
                sizePt: 10.6,
                maxWidthPt: CGFloat(max(40, innerW - 10))
            )
        }()

        var replyLines: [InlineMentionReplyLine] = []
        var replyWasTruncated = false
        var replyIsError = false
        let maxInlineReplyLines = 40
        if let rawReply = mention.replyText?.trimmingCharacters(in: .whitespacesAndNewlines), !rawReply.isEmpty {
            let parsedBlocks = MarkdownParser.parseRich(rawReply)
            for mdBlk in parsedBlocks {
                if replyLines.count >= maxInlineReplyLines {
                    replyWasTruncated = true
                    break
                }
                switch mdBlk {
                case .heading(_, _, let plainText):
                    let wrapped = Self.wrapRichRuns([InlineRun(text: plainText, kind: .bold)], maxWidthPt: CGFloat(innerW), atlas: atlas, baseSizePt: 13.0, maxLines: 4)
                    for w in wrapped { replyLines.append(InlineMentionReplyLine(richLine: w, fontSizePt: 13.0, lineHeightPt: 18.5)) }
                case .paragraph(let runs, _):
                    let wrapped = Self.wrapRichRuns(runs, maxWidthPt: CGFloat(innerW), atlas: atlas, baseSizePt: 12.8, maxLines: 44)
                    for w in wrapped { replyLines.append(InlineMentionReplyLine(richLine: w, fontSizePt: 12.8, lineHeightPt: 18.0)) }
                case .bullet(let rawMarker, let runs, _):
                    let (_, glyph) = MarkdownParser.bulletIndentAndGlyph(from: rawMarker)
                    var prefixed = [InlineRun(text: "\(glyph) ", kind: .plain)]
                    prefixed.append(contentsOf: runs)
                    let wrapped = Self.wrapRichRuns(prefixed, maxWidthPt: CGFloat(innerW), atlas: atlas, baseSizePt: 12.8, maxLines: 20)
                    for w in wrapped { replyLines.append(InlineMentionReplyLine(richLine: w, fontSizePt: 12.8, lineHeightPt: 18.0)) }
                case .taskItem(let checked, _, let runs, _):
                    var prefixed = [InlineRun(text: checked ? "✓ " : "○ ", kind: .plain)]
                    prefixed.append(contentsOf: runs)
                    let wrapped = Self.wrapRichRuns(prefixed, maxWidthPt: CGFloat(innerW), atlas: atlas, baseSizePt: 12.8, maxLines: 20)
                    for w in wrapped { replyLines.append(InlineMentionReplyLine(richLine: w, fontSizePt: 12.8, lineHeightPt: 18.0)) }
                case .blockquote(let runs, _):
                    let wrapped = Self.wrapRichRuns(runs, maxWidthPt: CGFloat(innerW), atlas: atlas, baseSizePt: 12.5, maxLines: 16)
                    for w in wrapped { replyLines.append(InlineMentionReplyLine(richLine: w, fontSizePt: 12.5, lineHeightPt: 17.5)) }
                case .codeBlock(_, let codeLines):
                    if codeLines.count > 12 { replyWasTruncated = true }
                    for cl in codeLines.prefix(12) {
                        let wrapped = atlas.wrapLines(text: cl, role: .mono, sizePt: 11.4, maxWidthPt: CGFloat(innerW), maxLines: 2, ellipsisOnTruncate: true)
                        for wl in wrapped {
                            let w = Float(atlas.measureWidth(text: wl, role: .mono, sizePt: 11.4))
                            let rl = WrappedRichLine(
                                plainText: wl,
                                segments: [StyledSegment(text: wl, role: .mono, kind: .code, xOffsetPt: 0, widthPt: w)]
                            )
                            replyLines.append(InlineMentionReplyLine(richLine: rl, fontSizePt: 11.4, lineHeightPt: 16.5))
                        }
                    }
                case .table(let headers, _, let rows):
                    if rows.count > 6 { replyWasTruncated = true }
                    let hdr = headers.map { MarkdownParser.plainText(from: $0) }.joined(separator: " · ")
                    if !hdr.isEmpty {
                        let wrapped = Self.wrapRichRuns([InlineRun(text: hdr, kind: .bold)], maxWidthPt: CGFloat(innerW), atlas: atlas, baseSizePt: 12.0, maxLines: 2)
                        for w in wrapped { replyLines.append(InlineMentionReplyLine(richLine: w, fontSizePt: 12.0, lineHeightPt: 17.0)) }
                    }
                    for r in rows.prefix(6) {
                        let line = r.map { MarkdownParser.plainText(from: $0) }.joined(separator: " · ")
                        let wrapped = Self.wrapRichRuns([InlineRun(text: line, kind: .plain)], maxWidthPt: CGFloat(innerW), atlas: atlas, baseSizePt: 12.0, maxLines: 2)
                        for w in wrapped { replyLines.append(InlineMentionReplyLine(richLine: w, fontSizePt: 12.0, lineHeightPt: 17.0)) }
                    }
                case .thinking, .horizontalRule:
                    break
                }
            }
            if replyLines.count > maxInlineReplyLines {
                replyLines = Array(replyLines.prefix(maxInlineReplyLines))
                replyWasTruncated = true
            }
        } else if mention.isFailed {
            replyIsError = true
            let errText = mention.error ?? "Inline mention failed."
            let wrapped = atlas.wrapLines(text: errText, role: .regular, sizePt: 12.2, maxWidthPt: CGFloat(innerW), maxLines: 4, ellipsisOnTruncate: true)
            for wl in wrapped {
                let w = Float(atlas.measureWidth(text: wl, role: .regular, sizePt: 12.2))
                let rl = WrappedRichLine(
                    plainText: wl,
                    segments: [StyledSegment(text: wl, role: .regular, kind: .plain, xOffsetPt: 0, widthPt: w)]
                )
                replyLines.append(InlineMentionReplyLine(richLine: rl, fontSizePt: 12.2, lineHeightPt: 17.0))
            }
        }

        let actionErrorLines: [String] = {
            guard let err = actionError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty else {
                return []
            }
            return atlas.wrapLines(text: err, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(innerW), maxLines: 2, ellipsisOnTruncate: true)
        }()

        // Layout quiet footer buttons with automatic multi-row wrapping (`>= 44pt` tall & wide on iPhone!).
        struct FooterSpec {
            let label: String
            let action: InlineMentionHitAction?
            let isLifted: Bool
            let isForwardedBadge: Bool
            let isEnabled: Bool
        }
        var specs: [FooterSpec] = []
        if mention.isCompleted && (mention.replyText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) {
            if mention.isForwarded {
                specs.append(FooterSpec(
                    label: "Sent to \(parentBackendLabel)",
                    action: nil,
                    isLifted: false,
                    isForwardedBadge: true,
                    isEnabled: false
                ))
            } else {
                let useResume = isParentExited || needsResume
                let lbl = useResume ? "Resume & send to \(parentBackendLabel)" : "Send to \(parentBackendLabel)"
                specs.append(FooterSpec(
                    label: isInFlight ? "Sending…" : lbl,
                    action: .forward(mentionId: mention.id, allowResume: useResume),
                    isLifted: true,
                    isForwardedBadge: false,
                    isEnabled: !isInFlight
                ))
            }
        }
        if !mention.childSessionId.isEmpty {
            specs.append(FooterSpec(
                label: "Open thread",
                action: .openThread(childSessionId: mention.childSessionId),
                isLifted: false,
                isForwardedBadge: false,
                isEnabled: true
            ))
        }
        specs.append(FooterSpec(
            label: "Dismiss",
            action: .dismiss(mentionId: mention.id),
            isLifted: false,
            isForwardedBadge: false,
            isEnabled: !isInFlight
        ))

        let btnH: Float = isCompactPhone ? 44.0 : 26.0
        let btnMinW: Float = isCompactPhone ? 44.0 : 48.0
        let hGap: Float = 8.0
        let rowGap: Float = 6.0
        let fontSize: CGFloat = isCompactPhone ? 12.0 : 11.2
        var curX: Float = 0
        var curY: Float = 0
        var footerButtons: [InlineMentionFooterButtonLayout] = []
        footerButtons.reserveCapacity(specs.count)

        for spec in specs {
            let tw = Float(atlas.measureWidth(text: spec.label, role: .medium, sizePt: fontSize))
            let padX: Float = spec.isForwardedBadge ? 4.0 : (isCompactPhone ? 24.0 : 18.0)
            let w = min(innerW, max(spec.isForwardedBadge ? tw + padX : btnMinW, tw + padX))
            if curX > 0 && curX + w > innerW {
                curX = 0
                curY += btnH + rowGap
            }
            footerButtons.append(InlineMentionFooterButtonLayout(
                label: spec.label,
                action: spec.action,
                isLifted: spec.isLifted,
                isForwardedBadge: spec.isForwardedBadge,
                isEnabled: spec.isEnabled,
                relX: curX,
                relY: curY,
                width: w,
                height: btnH
            ))
            curX += w + hGap
        }
        let footerH: Float = footerButtons.isEmpty ? 0 : (curY + btnH)

        // Exact vertical sum matching ChatView rendering 1:1
        var cardH: Float = 12.0 // topPad
        cardH += 18.0 // header row
        if !promptLines.isEmpty {
            cardH += 5.0 + Float(promptLines.count) * 15.0
        }
        if excerptLine != nil {
            cardH += 4.0 + 15.0
        }
        if !replyLines.isEmpty {
            cardH += 8.0 + replyLines.reduce(Float(0)) { $0 + $1.lineHeightPt }
            if replyWasTruncated {
                cardH += 4.0 + 15.0
            }
        }
        if !actionErrorLines.isEmpty {
            cardH += 6.0 + Float(actionErrorLines.count) * 15.0
        }
        if footerH > 0 {
            cardH += 10.0 + footerH
        }
        cardH += 12.0 // bottomPad

        let cardData = InlineMentionCardData(
            mention: mention,
            promptLines: promptLines,
            excerptLine: excerptLine,
            replyLines: replyLines,
            replyWasTruncated: replyWasTruncated,
            replyIsError: replyIsError,
            actionErrorLines: actionErrorLines,
            footerButtons: footerButtons,
            footerHeight: footerH,
            isTouchLayout: isCompactPhone
        )
        let gap: Float = 10.0
        let blk = MeasuredBlock(
            id: "inline-mention-\(mention.id)",
            entryId: "inline-mention-\(mention.id)",
            kind: .inlineMention(cardData),
            yOffset: 0,
            height: cardH,
            bottomSpacing: gap
        )
        return CachedEntryLayout(blocks: [blk], totalHeight: cardH + gap, fixedHeight: cardH + gap, wrappingArea: 0)
    }

    private func materializeEntry(at index: Int) {
        guard index >= 0, index < entrySlots.count else { return }
        guard entrySlots[index].measuredWidthBucket != lastWidthBucket else { return }
        guard let atlas = activeAtlas else { return }

        let layout = buildLayoutForSlotRow(entrySlots[index].row, atlas: atlas)

        let oldH = entrySlots[index].height
        let newH = layout.totalHeight
        entrySlots[index].measuredWidthBucket = lastWidthBucket
        entrySlots[index].height = newH
        entrySlots[index].blocks = layout.blocks
        entrySlots[index].blockLineMeta = layout.blockLineMeta
        entrySlots[index].fixedHeightHint = layout.fixedHeight
        entrySlots[index].wrappingAreaHint = layout.wrappingArea
        entrySlots[index].isZeroHeight = layout.blocks.isEmpty

        let delta = newH - oldH
        if delta != 0 {
            settledTotalHeight += delta
            bitAdd(index0: index, delta: delta)
        }
        flattenedBlocksDirty = true
    }

    private func materializeAllEntries() {
        for i in 0..<entrySlots.count {
            if entrySlots[i].measuredWidthBucket != lastWidthBucket {
                materializeEntry(at: i)
            }
        }
    }

    private func rebuildFlattenedBlocksCache() {
        flattenedBlocksCache.removeAll(keepingCapacity: true)
        var cursorY = Self.topPaddingPt
        for slot in entrySlots {
            for tmpl in slot.blocks {
                flattenedBlocksCache.append(MeasuredBlock(
                    id: tmpl.id,
                    entryId: tmpl.entryId,
                    kind: tmpl.kind,
                    yOffset: cursorY + tmpl.yOffset,
                    height: tmpl.height,
                    bottomSpacing: tmpl.bottomSpacing
                ))
            }
            cursorY += slot.height
        }
        for tmpl in liveTailBlocks {
            flattenedBlocksCache.append(MeasuredBlock(
                id: tmpl.id,
                entryId: tmpl.entryId,
                kind: tmpl.kind,
                yOffset: cursorY + tmpl.yOffset,
                height: tmpl.height,
                bottomSpacing: tmpl.bottomSpacing
            ))
        }
        flattenedBlocksDirty = false
    }

    // MARK: - Fast O(1) Arithmetic Height Estimation

    private func makeInitialSlot(
        row: VirtualRow,
        widthPt: Float,
        expandedActivityGroupIds: Set<String>,
        expandedToolIds: Set<String>,
        expandedOverflowIds: Set<String>,
        toolOutputsById: [String: String]
    ) -> EntrySlot {
        switch row {
        case .activityGroup(let groupId, let groupEntries, let bottomGapPt, let isLiveTail):
            let manuallyExpanded = expandedActivityGroupIds.contains(groupId)
            let showItems = manuallyExpanded || isLiveTail
            let visibleCount = manuallyExpanded ? groupEntries.count : min(3, groupEntries.count)
            var fixedH: Float = Self.activityHeaderHeightPt + bottomGapPt
            var wrapArea: Float = 0
            if showItems && visibleCount > 0 {
                let shownItems = manuallyExpanded ? groupEntries : Array(groupEntries.suffix(3))
                fixedH += 4.0 + Float(visibleCount) * Self.activityItemRowHeightPt
                for item in shownItems where expandedToolIds.contains(item.id) {
                    let rawOut: String = {
                        if item.kind == "thinking" { return item.text }
                        return (item.toolUseId.flatMap { toolOutputsById[$0] } ?? toolOutputsById[item.id]) ?? ""
                    }()
                    let isFull = expandedOverflowIds.contains(Self.toolOverflowKey(for: item.id))
                    let cap = isFull ? Self.expandedToolOutputMaxLines : Self.collapsedToolOutputMaxLines
                    let estLines = min(cap, max(1, Self.estimateWrappedLineCount(utf8: rawOut.utf8, charsPerLine: max(14, Int((widthPt - 44) / 6.3)))))
                    fixedH += 16.0
                    wrapArea += Float(estLines) * Self.activityOutputLineHeightPt * widthPt
                }
            }
            let h = fixedH + wrapArea / max(60, widthPt)
            return EntrySlot(
                row: row,
                measuredWidthBucket: -1,
                height: h,
                blocks: [],
                fixedHeightHint: fixedH,
                wrappingAreaHint: wrapArea,
                isZeroHeight: false
            )

        case .childWorker:
            return EntrySlot(
                row: row,
                measuredWidthBucket: -1,
                height: 40,
                blocks: [],
                fixedHeightHint: 40,
                wrappingAreaHint: 0,
                isZeroHeight: false
            )

        case .inlineMention(let mention, _, _, _, _, _, let isCompactPhone):
            let estReplyChars = mention.replyText?.utf8.count ?? 0
            let estLines = estReplyChars > 0 ? min(40, max(1, estReplyChars / max(24, Int(widthPt / 7.2)))) : 0
            let fixedH: Float = 66.0 + (isCompactPhone ? 44.0 : 26.0)
            let wrapH: Float = Float(estLines) * 18.0
            return EntrySlot(
                row: row,
                measuredWidthBucket: -1,
                height: fixedH + wrapH,
                blocks: [],
                fixedHeightHint: fixedH,
                wrappingAreaHint: wrapH * widthPt,
                isZeroHeight: false
            )

        case .single(let entry, let topGapPt, let footer):
            let imgHeight = Float(entry.imageKeys.count) * (164.0 + 8.0)
            let footerH: Float = (footer != nil) ? 28.0 : 0.0

            switch entry.kind {
            case "user":
                let isEmptyText = entry.text.utf8.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
                if isEmptyText && !entry.imageKeys.isEmpty {
                    return EntrySlot(
                        row: row,
                        measuredWidthBucket: -1,
                        height: topGapPt + imgHeight,
                        blocks: [],
                        fixedHeightHint: topGapPt + imgHeight,
                        wrappingAreaHint: 0,
                        isZeroHeight: (topGapPt + imgHeight) <= 0
                    )
                }
                let bubbleMaxW = entry.fromAgent == nil ? max(80, widthPt * 0.74 - 24) : max(60, widthPt - 20)
                let cpl = max(12, Int(bubbleMaxW / 7.2))
                let rawEst = max(1, Self.estimateWrappedLineCount(utf8: entry.text.utf8, charsPerLine: cpl))
                let isFull = expandedOverflowIds.contains(entry.id)
                let estLines = min(isFull ? Self.maxProseLines : Self.collapsedUserMaxLines, rawEst)
                let toggleH: Float = rawEst > Self.collapsedUserMaxLines ? Self.overflowToggleRowHeightPt : 0.0
                let agentHeaderH: Float = (entry.fromAgent != nil) ? 18.0 : 0.0
                let fixedH: Float = topGapPt + agentHeaderH + 18.0 + toggleH + (entry.imageKeys.isEmpty ? 12.0 : 8.0) + imgHeight
                let wrapH = Float(estLines) * Self.bodyLineHeightPt
                return EntrySlot(
                    row: row,
                    measuredWidthBucket: -1,
                    height: fixedH + wrapH,
                    blocks: [],
                    fixedHeightHint: fixedH,
                    wrappingAreaHint: wrapH * widthPt,
                    isZeroHeight: false
                )

            case "notice":
                let cpl = max(12, Int((widthPt - 24) / 6.6))
                let estLines = min(Self.maxProseLines, max(1, Self.estimateWrappedLineCount(utf8: entry.text.utf8, charsPerLine: cpl)))
                let fixedH: Float = topGapPt + 14.0 + 8.0 + imgHeight
                let wrapH = Float(estLines) * 16.0
                return EntrySlot(
                    row: row,
                    measuredWidthBucket: -1,
                    height: fixedH + wrapH,
                    blocks: [],
                    fixedHeightHint: fixedH,
                    wrappingAreaHint: wrapH * widthPt,
                    isZeroHeight: false
                )

            default:
                let isEmptyText = entry.text.utf8.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
                if isEmptyText {
                    return EntrySlot(
                        row: row,
                        measuredWidthBucket: -1,
                        height: imgHeight + footerH,
                        blocks: [],
                        fixedHeightHint: imgHeight + footerH,
                        wrappingAreaHint: 0,
                        isZeroHeight: (imgHeight + footerH) <= 0
                    )
                }
                let (fixedH, wrapH) = Self.estimateAssistantHeight(text: entry.text, widthPt: widthPt)
                let totalFixed = topGapPt + fixedH + imgHeight + footerH
                return EntrySlot(
                    row: row,
                    measuredWidthBucket: -1,
                    height: max(24.0, totalFixed + wrapH),
                    blocks: [],
                    fixedHeightHint: totalFixed,
                    wrappingAreaHint: wrapH * widthPt,
                    isZeroHeight: false
                )
            }
        }
    }

    /// Controls whether streaming `livePartialText` incrementally reuses settled prefix blocks.
    /// Defaults to `true`; tests can disable it on a reference instance to verify byte-exact parity
    /// against an unsplit `MarkdownParser.parseRich` pass.
    public var incrementalStreamingSplitEnabled: Bool = true

    @inline(__always)
    private static func utf8ExactEqual(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return x.utf8.count == y.utf8.count && x.utf8.elementsEqual(y.utf8)
        default: return false
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    private static func hasNonASCIIWhitespace(_ text: String) -> Bool {
        if let fast: Bool = text.utf8.withContiguousStorageIfAvailable({ buf in
            for i in 0..<buf.count {
                if !isASCIIWhitespace(buf[i]) {
                    return true
                }
            }
            return false
        }) {
            return fast
        }
        return text.utf8.contains { !isASCIIWhitespace($0) }
    }

    @inline(__always)
    private static func fastTrimWhitespace(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let needsTrim: Bool = text.utf8.withContiguousStorageIfAvailable { buf in
            guard let first = buf.first, let last = buf.last else { return false }
            let isFirstWS = (isASCIIWhitespace(first) || first >= 0x80)
            let isLastWS = (isASCIIWhitespace(last) || last >= 0x80)
            return isFirstWS || isLastWS
        } ?? true
        return needsTrim ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }

    private static func estimateWrappedLineCount(utf8: String.UTF8View, charsPerLine: Int) -> Int {
        let cpl = max(8, charsPerLine)
        if let fast: Int = utf8.withContiguousStorageIfAvailable({ buf in
            var lines = 0
            var lineLen = 0
            let n = buf.count
            for i in 0..<n {
                if buf[i] == 0x0A {
                    lines += max(1, (lineLen + cpl - 1) / cpl)
                    lineLen = 0
                } else {
                    lineLen += 1
                }
            }
            if lineLen > 0 || lines == 0 {
                lines += max(1, (lineLen + cpl - 1) / cpl)
            }
            return lines
        }) {
            return fast
        }
        var lines = 0
        var lineLen = 0
        for b in utf8 {
            if b == 0x0A {
                lines += max(1, (lineLen + cpl - 1) / cpl)
                lineLen = 0
            } else {
                lineLen += 1
            }
        }
        if lineLen > 0 || lines == 0 {
            lines += max(1, (lineLen + cpl - 1) / cpl)
        }
        return lines
    }

    private static func estimateAssistantHeight(text: String, widthPt: Float) -> (fixed: Float, wrapping: Float) {
        let cpl = max(14, Int(widthPt / 6.9))
        var fixedH: Float = 6.0
        var wrapH: Float = 0

        var inCodeFence = false
        var codeLineCount = 0
        var lineLen = 0
        var tickRun = 0
        var atLineStart = true
        var sawNonSpace = false

        @inline(__always)
        func finishLine() {
            if tickRun >= 3 && !sawNonSpace {
                if inCodeFence {
                    fixedH += 24.0 + Float(max(1, codeLineCount)) * Self.codeLineHeightPt + 20.0
                    codeLineCount = 0
                    inCodeFence = false
                } else {
                    inCodeFence = true
                    codeLineCount = 0
                }
            } else if inCodeFence {
                codeLineCount += 1
            } else if lineLen > 0 {
                let wrapped = max(1, (lineLen + cpl - 1) / cpl)
                wrapH += Float(wrapped) * Self.bodyLineHeightPt
                fixedH += 6.0
            }
            lineLen = 0
            tickRun = 0
            atLineStart = true
            sawNonSpace = false
        }

        let usedFastPath: Bool = text.utf8.withContiguousStorageIfAvailable { buf in
            let n = buf.count
            for i in 0..<n {
                let b = buf[i]
                if b == 0x0A {
                    finishLine()
                    continue
                }
                if atLineStart {
                    if b == 0x60 {
                        tickRun += 1
                    } else if b == 0x20 || b == 0x09 {
                        if tickRun > 0 { atLineStart = false }
                    } else {
                        atLineStart = false
                        if tickRun < 3 { sawNonSpace = true }
                    }
                } else if tickRun >= 3 {
                } else if b != 0x20 && b != 0x09 && b != 0x0D {
                    sawNonSpace = true
                }
                lineLen += 1
            }
            return true
        } ?? false

        if !usedFastPath {
            for b in text.utf8 {
                if b == 0x0A {
                    finishLine()
                    continue
                }
                if atLineStart {
                    if b == 0x60 {
                        tickRun += 1
                    } else if b == 0x20 || b == 0x09 {
                        if tickRun > 0 { atLineStart = false }
                    } else {
                        atLineStart = false
                        if tickRun < 3 { sawNonSpace = true }
                    }
                } else if tickRun >= 3 {
                } else if b != 0x20 && b != 0x09 && b != 0x0D {
                    sawNonSpace = true
                }
                lineLen += 1
            }
        }
        if lineLen > 0 {
            finishLine()
        }
        if inCodeFence {
            fixedH += 24.0 + Float(max(1, codeLineCount)) * Self.codeLineHeightPt + 20.0
        }
        return (fixedH, wrapH)
    }

    // MARK: - Internal Layout & Cache Management

    private func rebuildLiveTail(
        partial: String?,
        liveStatusLabel: String?,
        liveTurnStartedAt: Double?,
        liveThoughtPreview: String?,
        liveThoughtExpanded: Bool,
        liveActiveTools: [LiveActiveToolModel],
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas
    ) {
        liveTailBlocks.removeAll(keepingCapacity: true)
        liveTailHeight = 0

        var cursorY: Float = 0

        if let partial, !partial.isEmpty {
            // Parse live streaming text cleanly WITHOUT appending synthetic `" ▍"` so copy, selection,
            // VoiceOver, and open Markdown constructs stay 100% pure (ChatView renders the cursor visually).
            // Incrementally scan only the newly appended suffix past the verified UTF-8 prefix boundary,
            // reusing all settled prefix blocks and reparsing only the mutable tail.
            let widthBucket = max(1, Int(maxWidthPt / 4))
            var assembledBlocks: [MeasuredBlock] = []
            var assembledHeight: Float = 0

            let canReusePrefix = incrementalStreamingSplitEnabled
                && cachedLivePrefixWidthBucket == widthBucket
                && !cachedLivePrefixText.isEmpty
                && partial.utf8.starts(with: cachedLivePrefixText.utf8)

            if !canReusePrefix {
                cachedLivePrefixText = ""
                cachedLivePrefixWidthBucket = widthBucket
                cachedLivePrefixBlocks.removeAll(keepingCapacity: true)
                cachedLivePrefixHeight = 0
                cachedLivePrefixItemCount = 0
            }

            let scanStartOffset = canReusePrefix ? cachedLivePrefixText.utf8.count : 0
            let splitResult: MarkdownParser.StableStreamingSplitResult = incrementalStreamingSplitEnabled
                ? MarkdownParser.findStableStreamingSplitUTF8Offset(partial, fromUTF8Offset: scanStartOffset)
                : .fallbackFullParse

            if case let .split(splitUTF8Offset) = splitResult, splitUTF8Offset > 0 {
                let splitIdx = partial.utf8.index(partial.startIndex, offsetBy: splitUTF8Offset)
                let stablePrefixSub = partial[..<splitIdx]
                let activeTailSub = partial[splitIdx...]

                if splitUTF8Offset > cachedLivePrefixText.utf8.count {
                    let deltaStart = partial.utf8.index(
                        partial.startIndex,
                        offsetBy: cachedLivePrefixText.utf8.count
                    )
                    let deltaStr = String(partial[deltaStart..<splitIdx])
                    let deltaMd = MarkdownParser.parseRich(deltaStr)
                    let deltaItems = Self.buildParsedAssistantItems(from: deltaMd)
                    if !deltaItems.isEmpty {
                        let deltaBuilt = buildAssistantLayout(
                            entryId: "live-partial",
                            items: deltaItems,
                            maxWidthPt: maxWidthPt,
                            atlas: atlas,
                            trailingEntryGap: 0,
                            blockIndexOffset: cachedLivePrefixItemCount,
                            hasPrecedingBlocks: !cachedLivePrefixBlocks.isEmpty
                        )
                        for b in deltaBuilt.blocks {
                            cachedLivePrefixBlocks.append(MeasuredBlock(
                                id: b.id,
                                entryId: b.entryId,
                                kind: b.kind,
                                yOffset: cachedLivePrefixHeight + b.yOffset,
                                height: b.height,
                                bottomSpacing: b.bottomSpacing
                            ))
                        }
                        cachedLivePrefixHeight += deltaBuilt.totalHeight
                        cachedLivePrefixItemCount += deltaItems.count
                    }
                    cachedLivePrefixText = String(stablePrefixSub)
                }

                assembledBlocks = cachedLivePrefixBlocks
                assembledHeight = cachedLivePrefixHeight

                if !activeTailSub.isEmpty {
                    let tailMd = MarkdownParser.parseRich(String(activeTailSub))
                    let tailItems = Self.buildParsedAssistantItems(from: tailMd)
                    if !tailItems.isEmpty {
                        let tailBuilt = buildAssistantLayout(
                            entryId: "live-partial",
                            items: tailItems,
                            maxWidthPt: maxWidthPt,
                            atlas: atlas,
                            trailingEntryGap: 0,
                            blockIndexOffset: cachedLivePrefixItemCount,
                            hasPrecedingBlocks: !assembledBlocks.isEmpty
                        )
                        for b in tailBuilt.blocks {
                            assembledBlocks.append(MeasuredBlock(
                                id: b.id,
                                entryId: b.entryId,
                                kind: b.kind,
                                yOffset: assembledHeight + b.yOffset,
                                height: b.height,
                                bottomSpacing: b.bottomSpacing
                            ))
                        }
                        assembledHeight += tailBuilt.totalHeight
                    }
                }

                if let lastIdx = assembledBlocks.indices.last {
                    let last = assembledBlocks[lastIdx]
                    assembledBlocks[lastIdx] = MeasuredBlock(
                        id: last.id,
                        entryId: last.entryId,
                        kind: last.kind,
                        yOffset: last.yOffset,
                        height: last.height,
                        bottomSpacing: last.bottomSpacing + 6
                    )
                    assembledHeight += 6
                }
            } else {
                clearLivePrefixCache()
                let mdBlocks = MarkdownParser.parseRich(partial)
                let parsedItems = Self.buildParsedAssistantItems(from: mdBlocks)
                let built = buildAssistantLayout(
                    entryId: "live-partial",
                    items: parsedItems,
                    maxWidthPt: maxWidthPt,
                    atlas: atlas,
                    trailingEntryGap: 6
                )
                assembledBlocks = built.blocks
                assembledHeight = built.totalHeight
            }

            if assembledBlocks.isEmpty {
                let fallbackLines = Self.wrapRichRuns(
                    [InlineRun(text: partial, kind: .plain)],
                    maxWidthPt: maxWidthPt,
                    atlas: atlas,
                    maxLines: Self.maxProseLines
                )
                let h = Float(max(1, fallbackLines.count)) * Self.bodyLineHeightPt + 8
                liveTailBlocks.append(MeasuredBlock(
                    id: "live-partial-0",
                    entryId: "live-partial",
                    kind: .paragraph(lines: fallbackLines),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: 8
                ))
                cursorY += h + 8
            } else {
                for b in assembledBlocks {
                    liveTailBlocks.append(MeasuredBlock(
                        id: b.id,
                        entryId: b.entryId,
                        kind: b.kind,
                        yOffset: cursorY + b.yOffset,
                        height: b.height,
                        bottomSpacing: b.bottomSpacing
                    ))
                }
                cursorY += assembledHeight
            }
        } else {
            clearLivePrefixCache()
        }

        if let label = liveStatusLabel, !label.isEmpty {
            let trimmedPreview = liveThoughtPreview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasPreview = !trimmedPreview.isEmpty
            var thoughtLines: [String] = []
            var h: Float = 26.0
            let concurrentTools = liveActiveTools.count > 1 ? Array(liveActiveTools.prefix(3)) : []
            if !concurrentTools.isEmpty {
                h += 2.0 + Float(concurrentTools.count) * 19.0
            }

            // Bounded live stdout/stderr or subagent progress tail for the active tool(s)
            var toolOutputLines: [String] = []
            if let tailTool = liveActiveTools.last(where: { ($0.outputTail?.isEmpty == false) }),
               let rawTail = tailTool.outputTail, !rawTail.isEmpty {
                let rawLines = rawTail.split(separator: "\n", omittingEmptySubsequences: true).suffix(4)
                let tailMaxW = max(60, maxWidthPt - 46)
                for line in rawLines {
                    let fitted = atlas.truncateSingleLine(
                        text: String(line),
                        role: .mono,
                        sizePt: 10.2,
                        maxWidthPt: tailMaxW
                    )
                    if !fitted.isEmpty {
                        toolOutputLines.append(fitted)
                    }
                }
                if !toolOutputLines.isEmpty {
                    h += 4.0 + Float(toolOutputLines.count) * 14.5 + 10.0
                }
            }

            // Collapsed thinking stays a crisp single line (`• Thinking…  5s ›`) with zero dangling preview;
            // clicking the disclosure chevron expands up to 10 lines of full reasoning cleanly.
            let showExpandedThought = liveThoughtExpanded && hasPreview
            if showExpandedThought {
                let wrapped = atlas.wrapLines(
                    text: trimmedPreview,
                    role: .regular,
                    sizePt: 11.0,
                    maxWidthPt: max(60, maxWidthPt - 30),
                    maxLines: 32,
                    ellipsisOnTruncate: false
                )
                let visibleLines = wrapped.count > 10 ? Array(wrapped.suffix(10)) : wrapped
                thoughtLines = visibleLines.isEmpty ? [trimmedPreview] : visibleLines
                h += 6.0 + Float(thoughtLines.count) * 15.5 + 10.0
            }

            liveTailBlocks.append(MeasuredBlock(
                id: "live-status-0",
                entryId: "live-status",
                kind: .liveStatus(
                    label: label,
                    turnStartedAt: liveTurnStartedAt,
                    thoughtLines: thoughtLines,
                    isThoughtExpanded: showExpandedThought && !thoughtLines.isEmpty,
                    hasThoughtPreview: hasPreview,
                    activeTools: concurrentTools,
                    toolOutputLines: toolOutputLines
                ),
                yOffset: cursorY,
                height: h,
                bottomSpacing: 8
            ))
            cursorY += h + 8
        }

        liveTailHeight = cursorY
        liveTailBlockLineMeta = Self.buildBlockLineMeta(for: liveTailBlocks)
    }

    private func buildActivityGroupLayout(
        groupId: String,
        entries: [ChatEntry],
        bottomGapPt: Float,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        isExpanded: Bool,
        isLiveTail: Bool = false,
        expandedToolIds: Set<String>,
        expandedOverflowIds: Set<String>,
        toolOutputsById: [String: String],
        toolInputsById: [String: String],
        toolDiffHunksById: [String: [String]],
        toolErrorsById: Set<String>,
        toolPatchStatsById: [String: ToolPatchStats]
    ) -> CachedEntryLayout {
        let rawSummary = Self.summarizeActivityGroup(entries)
        let summaryTitle = atlas.truncateSingleLine(
            text: rawSummary,
            role: .medium,
            sizePt: Self.toolFontSizePt,
            maxWidthPt: max(60, maxWidthPt - 78)
        )

        let showBody = isExpanded || (isLiveTail && !entries.isEmpty)
        let displayedEntries: [ChatEntry] = isExpanded
            ? entries
            : (isLiveTail ? Array(entries.suffix(3)) : entries)

        var errorCount = 0
        for entry in entries {
            let tid = entry.toolUseId ?? entry.id
            if entry.isError || toolErrorsById.contains(tid) || toolErrorsById.contains(entry.id) {
                errorCount += 1
            }
        }

        var items: [ActivityGroupItem] = []
        items.reserveCapacity(displayedEntries.count)

        var totalH: Float = Self.activityHeaderHeightPt
        var fixedH: Float = Self.activityHeaderHeightPt + bottomGapPt
        var wrappingH: Float = 0

        if showBody {
            totalH += 4.0
            fixedH += 4.0
        }

        for entry in displayedEntries {
            let tid = entry.toolUseId ?? entry.id
            let itemErr = entry.isError || toolErrorsById.contains(tid) || toolErrorsById.contains(entry.id)

            let patchStats = toolPatchStatsById[tid] ?? toolPatchStatsById[entry.id]
            let rawInput: String? = (entry.kind == "thinking")
                ? nil
                : (entry.toolUseId.flatMap { toolInputsById[$0] } ?? toolInputsById[entry.id])
            let rawDiff: [String] = (entry.kind == "thinking")
                ? []
                : ((entry.toolUseId.flatMap { toolDiffHunksById[$0] } ?? toolDiffHunksById[entry.id]) ?? [])
            let rawOutput: String? = {
                if entry.kind == "thinking" {
                    let t = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return t.isEmpty ? nil : t
                }
                return entry.toolUseId.flatMap { toolOutputsById[$0] } ?? toolOutputsById[entry.id]
            }()
            let hasDetails = (rawOutput?.isEmpty == false) || (rawInput?.isEmpty == false) || !rawDiff.isEmpty
            let itemExpanded = showBody && expandedToolIds.contains(entry.id)

            let verb: String
            let target: String
            if entry.kind == "thinking" {
                verb = "Thought"
                let firstLine = entry.text
                    .split(whereSeparator: \.isNewline)
                    .first
                    .map { MarkdownParser.cleanInlineMarkdown(String($0)).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "Reasoning"
                target = firstLine
            } else if let v = entry.toolVerb, !v.isEmpty {
                verb = v
                target = entry.toolTarget ?? ""
            } else if let tName = entry.toolName,
                      let receipt = DesktopToolReceiptFormatter.format(toolName: tName, input: nil) {
                verb = receipt.verb
                target = receipt.target
            } else {
                // Fallback for synthetic/demo entries constructed directly without toolVerb
                let parts = entry.text.components(separatedBy: " · ")
                if parts.count >= 2 {
                    verb = parts[0]
                    target = parts.dropFirst().joined(separator: " · ")
                } else {
                    verb = entry.toolName ?? "Ran"
                    target = entry.text
                }
            }

            var inputLines: [String] = []
            var inputLineJoins: [LineJoinSeparator] = []
            var diffLines: [String] = []
            var outputLines: [String] = []
            var outputLineJoins: [LineJoinSeparator] = []
            var hiddenLineCount = 0
            let isOverflowExpanded = expandedOverflowIds.contains(Self.toolOverflowKey(for: entry.id))
            if showBody {
                totalH += Self.activityItemRowHeightPt
                fixedH += Self.activityItemRowHeightPt
                if itemExpanded {
                    let innerW = max(48, maxWidthPt - 44)
                    var fullInputDetailed: [WrappedPlainLine] = []
                    if let inp = rawInput, !inp.isEmpty {
                        fullInputDetailed = atlas.wrapLinesDetailed(
                            text: inp,
                            role: .mono,
                            sizePt: 10.2,
                            maxWidthPt: innerW,
                            maxLines: Self.expandedToolInputMaxLines,
                            ellipsisOnTruncate: true
                        )
                    }
                    var fullDiffLines: [String] = []
                    if !rawDiff.isEmpty {
                        fullDiffLines = Array(rawDiff.prefix(Self.expandedToolDiffMaxLines)).map {
                            atlas.truncateSingleLine(text: $0, role: .mono, sizePt: 10.2, maxWidthPt: innerW)
                        }
                        if rawDiff.count > Self.expandedToolDiffMaxLines {
                            let omitted = rawDiff.count - Self.expandedToolDiffMaxLines
                            fullDiffLines.append("… (\(omitted) more diff \(omitted == 1 ? "line" : "lines"))")
                        }
                    }
                    var fullOutputDetailed: [WrappedPlainLine] = []
                    if let out = rawOutput, !out.isEmpty {
                        let wrapped = atlas.wrapLinesDetailed(
                            text: out,
                            role: entry.kind == "thinking" ? .regular : .mono,
                            sizePt: 10.5,
                            maxWidthPt: innerW,
                            maxLines: Self.expandedToolOutputMaxLines,
                            ellipsisOnTruncate: true
                        )
                        fullOutputDetailed = wrapped.isEmpty ? [WrappedPlainLine(text: out, trailingJoin: .newline)] : wrapped
                    } else if fullInputDetailed.isEmpty && fullDiffLines.isEmpty {
                        fullOutputDetailed = [WrappedPlainLine(text: "(No output captured)", trailingJoin: .newline)]
                    }

                    let overflowInput = max(0, fullInputDetailed.count - Self.collapsedToolInputMaxLines)
                    let overflowDiff = max(0, fullDiffLines.count - Self.collapsedToolDiffMaxLines)
                    let overflowOutput = max(0, fullOutputDetailed.count - Self.collapsedToolOutputMaxLines)
                    let totalOverflow = overflowInput + overflowDiff + overflowOutput

                    let chosenInput: [WrappedPlainLine]
                    let chosenOutput: [WrappedPlainLine]
                    if totalOverflow > 0 && !isOverflowExpanded {
                        chosenInput = Array(fullInputDetailed.prefix(Self.collapsedToolInputMaxLines))
                        diffLines = Array(fullDiffLines.prefix(Self.collapsedToolDiffMaxLines))
                        chosenOutput = Array(fullOutputDetailed.prefix(Self.collapsedToolOutputMaxLines))
                        hiddenLineCount = totalOverflow
                    } else {
                        chosenInput = fullInputDetailed
                        diffLines = fullDiffLines
                        chosenOutput = fullOutputDetailed
                        hiddenLineCount = 0
                    }
                    inputLines = chosenInput.map(\.text)
                    inputLineJoins = chosenInput.map(\.trailingJoin)
                    outputLines = chosenOutput.map(\.text)
                    outputLineJoins = chosenOutput.map(\.trailingJoin)

                    let showToggle = (totalOverflow > 0)
                    let toggleH: Float = showToggle ? Self.overflowToggleRowHeightPt : 0.0
                    let totalLines = inputLines.count + diffLines.count + outputLines.count
                    let sectionCount = (inputLines.isEmpty ? 0 : 1) + (diffLines.isEmpty ? 0 : 1) + (outputLines.isEmpty ? 0 : 1)
                    let sectionGaps = Float(max(0, sectionCount - 1)) * 7.0
                    let linesH = Float(totalLines) * Self.activityOutputLineHeightPt + sectionGaps
                    let drawerH = linesH + 14.0 + toggleH
                    totalH += drawerH + 4.0
                    fixedH += 18.0 + sectionGaps + toggleH
                    wrappingH += linesH
                }
            }

            items.append(ActivityGroupItem(
                id: entry.id,
                entryKind: entry.kind,
                verb: verb,
                target: target,
                category: entry.toolCategory,
                isError: itemErr,
                patchStats: patchStats,
                isExpanded: itemExpanded,
                inputLines: inputLines,
                inputLineJoins: inputLineJoins,
                diffLines: diffLines,
                outputLines: outputLines,
                outputLineJoins: outputLineJoins,
                hasOutput: hasDetails,
                hiddenLineCount: hiddenLineCount,
                isOverflowExpanded: isOverflowExpanded && (hiddenLineCount == 0 && (inputLines.count > Self.collapsedToolInputMaxLines || diffLines.count > Self.collapsedToolDiffMaxLines || outputLines.count > Self.collapsedToolOutputMaxLines))
            ))
        }

        let block = MeasuredBlock(
            id: groupId,
            entryId: groupId,
            kind: .activityGroup(
                groupId: groupId,
                summaryTitle: summaryTitle,
                items: items,
                isExpanded: showBody,
                hasError: errorCount > 0,
                errorCount: errorCount
            ),
            yOffset: 0,
            height: totalH,
            bottomSpacing: bottomGapPt
        )

        return CachedEntryLayout(
            blocks: [block],
            totalHeight: totalH + bottomGapPt,
            fixedHeight: fixedH,
            wrappingArea: wrappingH * Float(max(60, maxWidthPt))
        )
    }

    private func cachedOrBuildSingleEntry(
        entry: ChatEntry,
        topGapPt: Float,
        footer: TurnFooterMeta?,
        sessionId: String,
        widthBucket: Int,
        maxWidthPt: CGFloat,
        overflowExpanded: Bool,
        atlas: CoreTextAtlas
    ) -> CachedEntryLayout {
        let imageKeysHash: UInt64 = entry.imageKeys.isEmpty
            ? 0
            : Self.fnv1a64(entry.imageKeys.joined(separator: "\u{1f}"), extra: sessionId)
        let fromKey = entry.fromAgent.map { "\($0.session)|\($0.title ?? "")|\($0.notice ?? "")" } ?? ""

        let parsedKey = ParsedEntryKey(
            sessionId: sessionId,
            entryId: entry.id,
            kind: entry.kind,
            entryTextHash: Self.fnv1a64(entry.text, extra: entry.toolName),
            textLength: entry.text.utf8.count,
            isError: entry.isError,
            imageKeysHash: imageKeysHash,
            fromAgentKey: fromKey
        )
        let footerHash: UInt64 = {
            guard let f = footer else { return 0 }
            let cpPart = f.checkpoint.map { "\($0.turn):\($0.added):\($0.removed)" } ?? ""
            return Self.fnv1a64("\(f.turnId)|\(f.relativeTime ?? "")|\(cpPart)", extra: "\(f.fullMarkdown.utf8.count)")
        }()
        let cacheKey = EntryCacheKey(
            parsedKey: parsedKey,
            widthBucketPx: widthBucket,
            topGapBucket: Int(topGapPt),
            footerHash: footerHash,
            overflowExpanded: overflowExpanded
        )
        if let cached = entryCache[cacheKey] {
            cached.lastUsedTick = nextCacheTick()
            return cached.layout
        }

        let parsed: ParsedEntry
        if let cachedParsed = parsedEntryCache[parsedKey] {
            cachedParsed.lastUsedTick = nextCacheTick()
            parsed = cachedParsed.entry
        } else {
            parsed = Self.parseSingleEntry(entry: entry, sessionId: sessionId)
            if parsedEntryCache.count >= Self.maxParsedEntries {
                Self.evictOldestQuarter(&parsedEntryCache, maxEntries: Self.maxParsedEntries) { $0.lastUsedTick }
            }
            parsedEntryCache[parsedKey] = ParsedEntryBox(entry: parsed, tick: nextCacheTick())
        }

        let built = buildSingleEntryLayout(
            entryId: entry.id,
            parsed: parsed,
            topGapPt: topGapPt,
            footer: footer,
            maxWidthPt: maxWidthPt,
            overflowExpanded: overflowExpanded,
            atlas: atlas
        )
        if entryCache.count >= Self.maxCacheEntries {
            Self.evictOldestQuarter(&entryCache, maxEntries: Self.maxCacheEntries) { $0.lastUsedTick }
        }
        entryCache[cacheKey] = CachedEntryLayoutBox(layout: built, tick: nextCacheTick())
        return built
    }

    private static func parseSingleEntry(
        entry: ChatEntry,
        sessionId: String
    ) -> ParsedEntry {
        let body: ParsedEntryBody
        switch entry.kind {
        case "user":
            let skip = entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !entry.imageKeys.isEmpty
            body = .user(
                text: entry.text,
                skipText: skip,
                fromAgent: entry.fromAgent,
                command: entry.command,
                files: entry.files,
                isError: entry.isError
            )
        case "notice":
            body = .notice(cleanText: MarkdownParser.cleanInlineMarkdown(entry.text), isError: entry.isError)
        default:
            if entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                body = .assistant(items: [])
            } else {
                let mdBlocks = MarkdownParser.parseRich(entry.text)
                body = .assistant(items: buildParsedAssistantItems(from: mdBlocks))
            }
        }
        return ParsedEntry(body: body, imageKeys: entry.imageKeys, sessionId: sessionId)
    }

    private static func buildParsedAssistantItems(from mdBlocks: [RichMarkdownBlock]) -> [ParsedAssistantItem] {
        var items: [ParsedAssistantItem] = []
        items.reserveCapacity(mdBlocks.count)
        for mb in mdBlocks {
            switch mb {
            case .heading(let lvl, _, let plainText):
                items.append(.heading(level: lvl, plainText: plainText))
            case .paragraph(let runs, _):
                items.append(.paragraph(runs: runs))
            case .bullet(let rawMarker, let runs, _):
                let (depth, glyph) = MarkdownParser.bulletIndentAndGlyph(from: rawMarker)
                items.append(.bullet(marker: glyph, indentLevel: depth, runs: runs))
            case .taskItem(let checked, let indentLevel, let runs, _):
                items.append(.taskItem(checked: checked, indentLevel: indentLevel, runs: runs))
            case .blockquote(let runs, _):
                items.append(.blockquote(runs: runs))
            case .horizontalRule:
                items.append(.horizontalRule)
            case .table(let headers, let alignments, let rows):
                let plainHeaders = headers.map { MarkdownParser.plainText(from: $0) }
                let plainRows = rows.map { row in row.map { MarkdownParser.plainText(from: $0) } }
                items.append(.table(headers: plainHeaders, alignments: alignments, rows: plainRows))
            case .codeBlock(let lang, let rawLines):
                let cappedLines = Array(rawLines.prefix(2000))
                let fullCode = rawLines.joined(separator: "\n")
                let highlighted: [[SyntaxSpan]] = cappedLines.map {
                    DiffSyntaxHighlighter.tokenize(line: $0, fileExtension: lang)
                }
                items.append(.codeBlock(language: lang, lines: cappedLines, fullCode: fullCode, highlighted: highlighted))
            case .thinking(let summary, let lines):
                let labelSrc = summary.isEmpty ? (lines.first ?? "Reasoning") : summary
                items.append(.thinking(cleanText: "Thought · " + MarkdownParser.cleanInlineMarkdown(labelSrc)))
            }
        }
        return items
    }

    private func buildSingleEntryLayout(
        entryId: String,
        parsed: ParsedEntry,
        topGapPt: Float,
        footer: TurnFooterMeta?,
        maxWidthPt: CGFloat,
        overflowExpanded: Bool,
        atlas: CoreTextAtlas
    ) -> CachedEntryLayout {
        var blocks: [MeasuredBlock] = []
        var cursorY: Float = topGapPt
        var fixedH: Float = topGapPt
        var wrappingH: Float = 0

        func appendRelative(id: String, kind: VirtualBlockKind, height: Float, bottomSpacing: Float) {
            blocks.append(MeasuredBlock(
                id: id,
                entryId: entryId,
                kind: kind,
                yOffset: cursorY,
                height: height,
                bottomSpacing: bottomSpacing
            ))
            cursorY += height + bottomSpacing
        }

        switch parsed.body {
        case .user(let text, let skipText, let fromAgent, let command, let files, let isError):
            if !skipText {
                let wrapBudget: CGFloat = fromAgent == nil
                    ? max(64, maxWidthPt * 0.74 - 24)
                    : max(40, maxWidthPt - 20)
                let displaySource: String = {
                    if !text.isEmpty { return text }
                    if let cmd = command, !cmd.isEmpty { return "/\(cmd)" }
                    return files.joined(separator: " ")
                }()
                // While collapsed, cap CoreText wrapping at `collapsedUserMaxLines + 1` (25 lines)
                // instead of wrapping up to 2,000 lines on every width resize, using the fast line
                // estimator for `hiddenLineCount` whenever the cap trips.
                let wrapLimit = overflowExpanded ? Self.maxProseLines : (Self.collapsedUserMaxLines + 1)
                let fullWrapped = atlas.wrapLinesDetailed(
                    text: displaySource,
                    role: .medium,
                    sizePt: Self.userFontSizePt,
                    maxWidthPt: wrapBudget,
                    maxLines: wrapLimit,
                    ellipsisOnTruncate: overflowExpanded
                )
                let allDetailed = fullWrapped.isEmpty ? [WrappedPlainLine(text: displaySource, trailingJoin: .newline)] : fullWrapped
                let canCollapse = allDetailed.count > Self.collapsedUserMaxLines
                let isExpanded = canCollapse && overflowExpanded
                let visibleDetailed: [WrappedPlainLine]
                let hiddenLineCount: Int
                if canCollapse && !isExpanded {
                    visibleDetailed = Array(allDetailed.prefix(Self.collapsedUserMaxLines))
                    let cpl = max(12, Int(wrapBudget / 7.2))
                    let estTotal = Self.estimateWrappedLineCount(utf8: displaySource.utf8, charsPerLine: cpl)
                    hiddenLineCount = max(1, estTotal - visibleDetailed.count)
                } else {
                    visibleDetailed = allDetailed
                    hiddenLineCount = 0
                }
                let lines = visibleDetailed.map(\.text)
                let lineJoins = visibleDetailed.map(\.trailingJoin)
                var maxLineW: Float = canCollapse ? 148 : 24
                for l in lines {
                    let lw = Float(atlas.measureWidth(text: l, role: .medium, sizePt: Self.userFontSizePt))
                    if lw > maxLineW { maxLineW = lw }
                }
                let linesH = Float(max(1, lines.count)) * Self.bodyLineHeightPt
                let agentHeaderH: Float = (fromAgent != nil) ? 18.0 : 0.0
                let toggleH: Float = canCollapse ? Self.overflowToggleRowHeightPt : 0.0
                let h = agentHeaderH + linesH + 18 + toggleH
                let spacing: Float = parsed.imageKeys.isEmpty ? 12 : 8
                fixedH += agentHeaderH + 18 + toggleH + spacing
                wrappingH += linesH
                appendRelative(
                    id: entryId,
                    kind: .user(
                        lines: lines,
                        lineJoins: lineJoins,
                        maxLineWidthPt: maxLineW,
                        fromAgent: fromAgent,
                        command: command,
                        files: files,
                        isError: isError,
                        hiddenLineCount: hiddenLineCount,
                        isOverflowExpanded: isExpanded
                    ),
                    height: h,
                    bottomSpacing: spacing
                )
            }

        case .notice(let clean, let isError):
            let wrapped = atlas.wrapLinesDetailed(
                text: clean,
                role: .medium,
                sizePt: Self.noticeFontSizePt,
                maxWidthPt: max(40, maxWidthPt - 24),
                maxLines: Self.maxProseLines,
                ellipsisOnTruncate: true
            )
            let detailed = wrapped.isEmpty ? [WrappedPlainLine(text: clean, trailingJoin: .newline)] : wrapped
            let noticeLines = detailed.map(\.text)
            let noticeJoins = detailed.map(\.trailingJoin)
            let linesH = Float(max(1, noticeLines.count)) * 16.0
            let h = linesH + 14
            fixedH += 14 + 8
            wrappingH += linesH
            appendRelative(
                id: entryId,
                kind: .notice(lines: noticeLines, lineJoins: noticeJoins, isError: isError),
                height: h,
                bottomSpacing: 8
            )

        case .assistant(let items):
            let trailingGap: Float = (footer != nil) ? 2.0 : 6.0
            let asst = buildAssistantLayout(
                entryId: entryId,
                items: items,
                maxWidthPt: maxWidthPt,
                atlas: atlas,
                trailingEntryGap: trailingGap
            )
            for b in asst.blocks {
                blocks.append(MeasuredBlock(
                    id: b.id,
                    entryId: b.entryId,
                    kind: b.kind,
                    yOffset: cursorY + b.yOffset,
                    height: b.height,
                    bottomSpacing: b.bottomSpacing
                ))
            }
            cursorY += asst.totalHeight
            fixedH += asst.fixedHeight
            wrappingH += asst.wrappingArea / Float(max(60, maxWidthPt))
        }

        if !parsed.imageKeys.isEmpty {
            for (imgIdx, imageKey) in parsed.imageKeys.enumerated() {
                fixedH += 164 + 8
                appendRelative(
                    id: "\(entryId)-img-\(imgIdx)",
                    kind: .image(sessionId: parsed.sessionId, imageKey: imageKey),
                    height: 164,
                    bottomSpacing: 8
                )
            }
        }

        if let f = footer {
            let footerH: Float = 20
            let footerGap: Float = 8
            fixedH += footerH + footerGap
            appendRelative(
                id: "\(entryId)-footer",
                kind: .turnFooter(
                    turnId: f.turnId,
                    fullMarkdown: f.fullMarkdown,
                    relativeTime: f.relativeTime,
                    checkpoint: f.checkpoint
                ),
                height: footerH,
                bottomSpacing: footerGap
            )
        }

        return CachedEntryLayout(
            blocks: blocks,
            totalHeight: cursorY,
            fixedHeight: fixedH,
            wrappingArea: wrappingH * Float(max(60, maxWidthPt))
        )
    }

    private func buildAssistantLayout(
        entryId: String,
        items: [ParsedAssistantItem],
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        trailingEntryGap: Float,
        blockIndexOffset: Int = 0,
        hasPrecedingBlocks: Bool = false
    ) -> CachedEntryLayout {
        var out: [MeasuredBlock] = []
        out.reserveCapacity(items.count)
        var cursorY: Float = 0
        var fixedH: Float = 0
        var wrappingH: Float = 0

        for (bIdx, item) in items.enumerated() {
            let bid = "\(entryId)-\(blockIndexOffset + bIdx)"
            switch item {
            case .heading(let lvl, let plainText):
                let sz = Self.headingFontSizePt(level: lvl)
                let detailed = atlas.wrapLinesDetailed(
                    text: plainText,
                    role: .semibold,
                    sizePt: sz,
                    maxWidthPt: maxWidthPt,
                    maxLines: Self.maxProseLines,
                    ellipsisOnTruncate: true
                )
                guard !detailed.isEmpty else { continue }
                let lines = detailed.map(\.text)
                let joins = detailed.map(\.trailingJoin)
                if !out.isEmpty || hasPrecedingBlocks {
                    cursorY += 12.0
                    fixedH += 12.0
                }
                let linesH = Float(lines.count) * Float(sz + 6)
                let h = linesH + 6
                let spacing: Float = 5
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .heading(level: lvl, lines: lines, lineJoins: joins),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += 6 + spacing
                wrappingH += linesH

            case .paragraph(let runs):
                let lines = Self.wrapRichRuns(
                    runs,
                    maxWidthPt: maxWidthPt,
                    atlas: atlas,
                    baseSizePt: Self.bodyFontSizePt,
                    maxLines: Self.maxProseLines
                )
                guard !lines.isEmpty else { continue }
                let linesH = Float(lines.count) * Self.bodyLineHeightPt
                let h = linesH + 4
                let spacing: Float = 7
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .paragraph(lines: lines),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += 4 + spacing
                wrappingH += linesH

            case .bullet(let marker, let indentLevel, let runs):
                let indentPx = CGFloat(indentLevel) * 16.0
                let lines = Self.wrapRichRuns(
                    runs,
                    maxWidthPt: max(40, maxWidthPt - 18 - indentPx),
                    atlas: atlas,
                    baseSizePt: Self.bodyFontSizePt,
                    maxLines: Self.maxProseLines
                )
                guard !lines.isEmpty else { continue }
                let linesH = Float(lines.count) * Self.bodyLineHeightPt
                let h = linesH + 2
                let spacing: Float = 4
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .bullet(marker: marker, indentLevel: indentLevel, lines: lines),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += 2 + spacing
                wrappingH += linesH

            case .taskItem(let checked, let indentLevel, let runs):
                let indentPx = CGFloat(indentLevel) * 16.0
                let lines = Self.wrapRichRuns(
                    runs,
                    maxWidthPt: max(40, maxWidthPt - 22 - indentPx),
                    atlas: atlas,
                    baseSizePt: Self.bodyFontSizePt,
                    maxLines: Self.maxProseLines
                )
                guard !lines.isEmpty else { continue }
                let linesH = Float(lines.count) * Self.bodyLineHeightPt
                let h = linesH + 2
                let spacing: Float = 4
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .taskItem(checked: checked, indentLevel: indentLevel, lines: lines),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += 2 + spacing
                wrappingH += linesH

            case .blockquote(let runs):
                let lines = Self.wrapRichRuns(
                    runs,
                    maxWidthPt: max(48, maxWidthPt - 20),
                    atlas: atlas,
                    baseSizePt: Self.bodyFontSizePt,
                    maxLines: Self.maxProseLines
                )
                guard !lines.isEmpty else { continue }
                let linesH = Float(lines.count) * Self.bodyLineHeightPt
                let h = linesH + 6
                let spacing: Float = 8
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .blockquote(lines: lines),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += 6 + spacing
                wrappingH += linesH

            case .horizontalRule:
                let h: Float = 14
                let spacing: Float = 6
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .horizontalRule,
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += h + spacing

            case .table(let headers, let alignments, let rows):
                let colCount = max(1, headers.count)
                let availW = Float(max(80, maxWidthPt - 8))
                // Reserve equal minimum floor per column FIRST, then distribute remaining space proportionally
                // to excess natural widths so `sum(colWidths)` NEVER overflows `availW` and clips columns!
                let minColW = min(40.0, availW / Float(colCount))
                var naturalWidths = [Float](repeating: minColW, count: colCount)
                for c in 0..<colCount {
                    let hw = Float(atlas.measureWidth(text: headers[c], role: .semibold, sizePt: 11.5)) + 16
                    if hw > naturalWidths[c] { naturalWidths[c] = hw }
                }
                for row in rows {
                    for c in 0..<min(colCount, row.count) {
                        let cw = Float(atlas.measureWidth(text: row[c], role: .regular, sizePt: 11.5)) + 16
                        if cw > naturalWidths[c] { naturalWidths[c] = cw }
                    }
                }
                let reservedBase = minColW * Float(colCount)
                let remaining = max(0, availW - reservedBase)
                let excesses = naturalWidths.map { max(0, $0 - minColW) }
                let excessSum = excesses.reduce(0, +)
                let colWidths: [Float]
                if excessSum > 0.01 {
                    colWidths = excesses.map { minColW + remaining * ($0 / excessSum) }
                } else {
                    colWidths = [Float](repeating: availW / Float(colCount), count: colCount)
                }
                let headerH: Float = 26
                let rowH: Float = 24
                let h = headerH + Float(rows.count) * rowH + 4
                let spacing: Float = 10
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .table(headers: headers, alignments: alignments, rows: rows, colWidthsPt: colWidths),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += h + spacing

            case .codeBlock(let lang, let lines, let fullCode, let highlighted):
                let h = 24 + Float(max(1, lines.count)) * Self.codeLineHeightPt + 10
                let spacing: Float = 10
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .codeBlock(language: lang, lines: lines, fullCode: fullCode, highlighted: highlighted),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += h + spacing

            case .thinking(let clean):
                let truncated = atlas.truncateSingleLine(
                    text: clean,
                    role: .medium,
                    sizePt: Self.noticeFontSizePt,
                    maxWidthPt: max(40, maxWidthPt - 24)
                )
                let h: Float = 24
                let spacing: Float = 6
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .notice(lines: [truncated], lineJoins: [.newline], isError: false),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += h + spacing
            }
        }

        if let lastIdx = out.indices.last, trailingEntryGap > 0 {
            let last = out[lastIdx]
            out[lastIdx] = MeasuredBlock(
                id: last.id,
                entryId: last.entryId,
                kind: last.kind,
                yOffset: last.yOffset,
                height: last.height,
                bottomSpacing: last.bottomSpacing + trailingEntryGap
            )
            cursorY += trailingEntryGap
            fixedH += trailingEntryGap
        }

        return CachedEntryLayout(
            blocks: out,
            totalHeight: cursorY,
            fixedHeight: fixedH,
            wrappingArea: wrappingH * Float(max(60, maxWidthPt))
        )
    }

    private func pruneCacheIfNeeded(activeWidthBucket: Int) {
        guard entryCache.count > Self.maxCacheEntries else { return }
        let kept = entryCache.filter { $0.key.widthBucketPx == activeWidthBucket }
        if kept.count <= Self.maxCacheEntries {
            entryCache = kept
        } else {
            Self.evictOldestQuarter(&entryCache, maxEntries: Self.maxCacheEntries) { $0.lastUsedTick }
        }
    }

    private static func sameArrayStorage(_ a: [ChatEntry], _ b: [ChatEntry]) -> Bool {
        guard a.count == b.count else { return false }
        if a.isEmpty { return true }
        return a.withUnsafeBufferPointer { bufA in
            b.withUnsafeBufferPointer { bufB in
                bufA.baseAddress == bufB.baseAddress
            }
        }
    }

    private static func fnv1a64(_ text: String, extra: String?) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        let hashedText: Bool = text.utf8.withContiguousStorageIfAvailable { buf in
            for i in 0..<buf.count {
                hash ^= UInt64(buf[i])
                hash = hash &* prime
            }
            return true
        } ?? false
        if !hashedText {
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* prime
            }
        }
        if let extra {
            hash ^= 0xff
            hash = hash &* prime
            let hashedExtra: Bool = extra.utf8.withContiguousStorageIfAvailable { buf in
                for i in 0..<buf.count {
                    hash ^= UInt64(buf[i])
                    hash = hash &* prime
                }
                return true
            } ?? false
            if !hashedExtra {
                for byte in extra.utf8 {
                    hash ^= UInt64(byte)
                    hash = hash &* prime
                }
            }
        }
        return hash
    }
}
