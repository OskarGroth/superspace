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
/// (for selection/copy/search) and pre-measured styled segments for GPU drawing.
public struct WrappedRichLine: Equatable, Sendable {
    public let plainText: String
    public let segments: [StyledSegment]

    public init(plainText: String, segments: [StyledSegment]) {
        self.plainText = plainText
        self.segments = segments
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
    public let diffLines: [String]
    public let outputLines: [String]
    public let hasOutput: Bool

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
        diffLines: [String] = [],
        outputLines: [String] = [],
        hasOutput: Bool = false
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
        self.diffLines = diffLines
        self.outputLines = outputLines
        self.hasOutput = hasOutput
    }
}

/// Semantic visual representation of a virtualized chat block ready for Metal rendering.
public enum VirtualBlockKind: Equatable, Sendable {
    case user(
        lines: [String],
        maxLineWidthPt: Float,
        fromAgent: AgentSourceModel?,
        command: String?,
        files: [String],
        isError: Bool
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
    case heading(level: Int, lines: [String])
    case paragraph(lines: [WrappedRichLine])
    case bullet(marker: String, indentLevel: Int, lines: [WrappedRichLine])
    case taskItem(checked: Bool, indentLevel: Int, lines: [WrappedRichLine])
    case blockquote(lines: [WrappedRichLine])
    case horizontalRule
    case table(headers: [String], alignments: [TableColumnAlignment], rows: [[String]], colWidthsPt: [Float])
    case codeBlock(language: String, lines: [String], fullCode: String, highlighted: [[SyntaxSpan]])
    case notice(text: String, isError: Bool)
    case childWorker(sessionId: String, title: String, backendBadge: String, status: String, isReview: Bool)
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
        activeTools: [LiveActiveToolModel]
    )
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
        case .bold: return .bold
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

    /// Formats an ISO-8601 entry timestamp into a quiet compact relative string (`just now`, `4m ago`, `2h ago`, `Mar 12`).
    public static func formatRelativeTimestamp(_ iso: String?, now: Date = Date()) -> String? {
        guard let iso, !iso.isEmpty else { return nil }
        guard let date = isoFormatterWithFractional.date(from: iso) ?? isoFormatterBasic.date(from: iso) else {
            return nil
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
            bottomGapPt: Float
        )
        case childWorker(
            entryId: String,
            sessionId: String,
            title: String,
            backendBadge: String,
            status: String,
            isReview: Bool
        )

        var slotId: String {
            switch self {
            case .single(let entry, _, _): return entry.id
            case .activityGroup(let groupId, _, _): return groupId
            case .childWorker(let entryId, _, _, _, _, _): return entryId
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

    private struct CachedEntryLayout {
        let blocks: [MeasuredBlock] // yOffset is 0-based relative to slot start
        let totalHeight: Float
        let fixedHeight: Float
        let wrappingArea: Float
    }

    private struct EntrySlot {
        let row: VirtualRow
        var measuredWidthBucket: Int
        var height: Float
        var blocks: [MeasuredBlock] // 0-based relative yOffset; empty until materialized
        var fixedHeightHint: Float
        var wrappingAreaHint: Float
        var isZeroHeight: Bool
    }

    private struct ViewportAnchor {
        let sessionId: String
        let entryId: String
        let blockId: String?
        let fractionInBlock: Float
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
    private var liveTailHeight: Float = 0

    private var parsedEntryCache: [ParsedEntryKey: ParsedEntry] = [:]
    private var entryCache: [EntryCacheKey: CachedEntryLayout] = [:]

    private var lastEntries: [ChatEntry] = []
    private var lastSessionId: String = ""
    private var lastWidthBucket: Int = -1
    private var lastBucketWidthPt: CGFloat = 320
    private var lastLivePartialText: String? = nil
    private var lastExpandedToolIds: Set<String> = []
    private var lastExpandedActivityGroupIds: Set<String> = []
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
    private var lastLiveStatusLabel: String? = nil
    private var lastLiveTurnStartedAt: Double? = nil
    private var lastLiveThoughtPreview: String? = nil
    private var lastLiveThoughtExpanded: Bool = false
    private var lastLiveActiveTools: [LiveActiveToolModel] = []
    private var activeAtlas: CoreTextAtlas? = nil

    private var savedAnchor: ViewportAnchor? = nil
    private var pendingResizeAnchorRestore: Bool = false
    private var lastResolvedViewportHeight: Float = -1
    private var lastResolvedScrollY: Float = -1

    private var flattenedBlocksCache: [MeasuredBlock] = []
    private var flattenedBlocksDirty: Bool = true

    private static let maxCacheEntries = 4096
    private static let maxParsedEntries = 4096

    // MARK: - Public Metrics & Backwards-Compatible Accessors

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
        sessionsById: [String: SessionItem] = [:]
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
            toolOutputsById.count == lastToolOutputsCount &&
            toolInputsById.count == lastToolInputsCount &&
            toolDiffHunksById.count == lastToolDiffHunksCount &&
            effectiveChildIds == lastToolAgentIdsById &&
            childWorkerDigest == lastChildWorkerDigest &&
            toolErrorsById == lastToolErrorsById &&
            toolPatchStatsById == lastToolPatchStatsById &&
            turnCheckpoints == lastTurnCheckpoints &&
            isWorking == lastIsWorking
        )
        let sessionUnchanged = (sessionId == lastSessionId)
        let entriesUnchanged: Bool
        if sessionUnchanged && toolsStateUnchanged {
            entriesUnchanged = Self.sameArrayStorage(entries, lastEntries) || entries == lastEntries
        } else {
            entriesUnchanged = false
        }

        let liveTailUnchanged = (
            normalizedPartial == lastLivePartialText &&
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
            if hadPreviousWidth && savedAnchor != nil {
                pendingResizeAnchorRestore = true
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
                sum += estH
            }
            settledTotalHeight = sum
            bitRebuild()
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
        if !sessionUnchanged {
            savedAnchor = nil
            pendingResizeAnchorRestore = false
            lastResolvedViewportHeight = -1
            lastResolvedScrollY = -1
        } else if widthChanged && savedAnchor != nil {
            pendingResizeAnchorRestore = true
        }

        let rows = Self.buildVirtualRows(
            from: entries,
            turnCheckpoints: turnCheckpoints,
            isWorking: isWorking,
            sessionId: sessionId,
            toolChildSessionIdsById: effectiveChildIds,
            sessionsById: sessionsById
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
                case .single, .childWorker:
                    return true
                case .activityGroup(let gid, let groupEntries, _):
                    guard toolMetadataUnchanged else { return false }
                    if expandedActivityGroupIds.contains(gid) != lastExpandedActivityGroupIds.contains(gid) {
                        return false
                    }
                    if expandedActivityGroupIds.contains(gid) {
                        for ge in groupEntries {
                            if expandedToolIds.contains(ge.id) != lastExpandedToolIds.contains(ge.id) {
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
                    toolOutputsById: toolOutputsById
                )
            }

            entrySlots.append(slot)
            entryIndexById[slotId] = idx
            if case .activityGroup(_, let members, _) = row {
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
    private static func buildVirtualRows(
        from entries: [ChatEntry],
        turnCheckpoints: [TurnCheckpointModel],
        isWorking: Bool,
        sessionId: String = "",
        toolChildSessionIdsById: [String: String] = [:],
        sessionsById: [String: SessionItem] = [:]
    ) -> [VirtualRow] {
        guard !entries.isEmpty else { return [] }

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
                let fullMd = turnMarkdownParts.joined(separator: "\n\n")
                if !fullMd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
                let trimmed = e.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    turnAssistantIndices.append(idx)
                    turnMarkdownParts.append(trimmed)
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
                rows.append(.activityGroup(groupId: groupId, entries: grouped, bottomGapPt: bottomGap))
                continue
            }

            let topGap: Float = (e.kind == "user" && !rows.isEmpty) ? 18.0 : 0.0
            rows.append(.single(entry: e, topGapPt: topGap, footer: footerByEntryIndex[i]))
            i += 1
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

        func computeScrollY(for anchor: ViewportAnchor, entryIdx: Int) -> Float? {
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
                anchorContentY = entryBaseY + blk.yOffset + blk.height * anchor.fractionInBlock
            } else {
                anchorContentY = entryBaseY + entrySlots[entryIdx].height * anchor.fractionInBlock
            }
            let curTotalH = totalContentHeight
            let maxScroll = max(0, curTotalH - viewportHeight + 16)
            let desired = curTotalH - driftY + Self.topPaddingPt - viewportHeight + anchor.offsetFromViewportTop - anchorContentY
            return max(0, min(maxScroll, desired))
        }

        // Path A: Width or viewport height changed while scrolled up -> restore exact locked reading anchor
        if (pendingResizeAnchorRestore || heightChanged),
           !isPinnedToBottom,
           let anchor = savedAnchor,
           anchor.sessionId == lastSessionId,
           let anchorEntryIdx = entryIndexById[anchor.entryId] {
            pendingResizeAnchorRestore = false
            var effectiveScrollY = computeScrollY(for: anchor, entryIdx: anchorEntryIdx) ?? scrollYFromBottom

            for _ in 0..<6 {
                let curTotalH = totalContentHeight
                let viewportBottomContentY = curTotalH - effectiveScrollY - driftY + Self.topPaddingPt
                let viewportTopContentY = viewportBottomContentY - viewportHeight
                let minBottom = viewportTopContentY - overscan
                let maxTop = viewportBottomContentY + overscan

                let didMaterialize = materializeEntriesInRange(minBottom: minBottom, maxTop: maxTop)
                if let updatedScroll = computeScrollY(for: anchor, entryIdx: anchorEntryIdx) {
                    effectiveScrollY = updatedScroll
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
            let targetBlock = visible.first(where: { $0.entryId != "live-partial" && $0.entryId != "live-status" && ($0.yOffset + $0.height) >= probeY })
                ?? visible.first(where: { $0.entryId != "live-partial" && $0.entryId != "live-status" })
            if let blk = targetBlock {
                let frac: Float
                let offsetFromTop: Float
                if blk.yOffset > probeY {
                    frac = 0
                    offsetFromTop = blk.yOffset - viewportTopContentY
                } else {
                    frac = max(0, min(1, (probeY - blk.yOffset) / max(1, blk.height)))
                    offsetFromTop = probeOffset
                }
                savedAnchor = ViewportAnchor(
                    sessionId: lastSessionId,
                    entryId: blk.entryId,
                    blockId: blk.id,
                    fractionInBlock: frac,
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
        flattenedBlocksCache.removeAll(keepingCapacity: true)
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
            let wrapped = atlas.wrapLines(
                text: text,
                role: .regular,
                sizePt: baseSizePt,
                maxWidthPt: CGFloat(maxW),
                maxLines: maxLines
            )
            var out: [WrappedRichLine] = []
            out.reserveCapacity(wrapped.count)
            for line in wrapped {
                if line.isEmpty {
                    out.append(WrappedRichLine(plainText: "", segments: []))
                } else {
                    let w = Float(atlas.measureWidth(text: line, role: .regular, sizePt: baseSizePt))
                    out.append(WrappedRichLine(
                        plainText: line,
                        segments: [StyledSegment(text: line, role: .regular, kind: .plain, xOffsetPt: 0, widthPt: w)]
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

        func flushLine(allowEmpty: Bool = false) {
            if lines.count >= maxLines {
                curSegments.removeAll(keepingCapacity: true)
                curX = 0
                lastSegmentNeedsExactWidth = false
                return
            }

            var didTrim = false
            while let last = curSegments.last, !isChipSegment(last.kind), last.text.hasSuffix(" ") {
                var trimmed = last.text
                while trimmed.hasSuffix(" ") { trimmed.removeLast() }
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
            lines.append(WrappedRichLine(plainText: plain, segments: curSegments))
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

        func placeLongWord(text: String, kind: InlineRunKind, role: FontRole, sizePt: CGFloat, extraPadPt: Float) {
            var remaining = text
            let chunkBudget = max(12, CGFloat(maxW - extraPadPt))
            while !remaining.isEmpty && lines.count < maxLines {
                let rawW = Float(atlas.measureWidth(text: remaining, role: role, sizePt: sizePt))
                let neededW = rawW + extraPadPt
                if curX + neededW <= maxW {
                    appendSegment(text: remaining, kind: kind, role: role, knownPieceW: neededW)
                    break
                }
                if curX > 0 {
                    flushLine()
                    if lines.count >= maxLines { break }
                    continue
                }
                let (prefix, rest) = atlas.splitPrefixToFit(
                    text: remaining,
                    role: role,
                    sizePt: sizePt,
                    maxWidthPt: chunkBudget
                )
                let prefW = Float(atlas.measureWidth(text: prefix, role: role, sizePt: sizePt)) + extraPadPt
                appendSegment(text: prefix, kind: kind, role: role, knownPieceW: prefW)
                remaining = rest
                if !remaining.isEmpty {
                    flushLine()
                }
            }
        }

        var pIdx = 0
        while pIdx < pieces.count && lines.count < maxLines {
            switch pieces[pIdx] {
            case .newline:
                flushLine(allowEmpty: true)
                pIdx += 1

            case .space(let text, let kind, let role, let sizePt):
                if curX > 0 {
                    let spaceW = Float(atlas.measureWidth(text: text, role: role, sizePt: sizePt))
                    if curX + spaceW <= maxW {
                        appendSegment(text: text, kind: kind, role: role, knownPieceW: spaceW)
                    } else {
                        flushLine()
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
                    if lines.count >= maxLines { break }
                }

                for k in clusterStart..<clusterEnd {
                    if lines.count >= maxLines { break }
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
                        }
                    } else {
                        placeLongWord(text: text, kind: kind, role: role, sizePt: sizePt, extraPadPt: extraPadPt)
                    }
                }
                pIdx = clusterEnd
            }
        }

        if !curSegments.isEmpty && lines.count < maxLines {
            flushLine()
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

    private func materializeEntry(at index: Int) {
        guard index >= 0, index < entrySlots.count else { return }
        guard entrySlots[index].measuredWidthBucket != lastWidthBucket else { return }
        guard let atlas = activeAtlas else { return }

        let row = entrySlots[index].row
        let layout: CachedEntryLayout
        switch row {
        case .single(let entry, let topGapPt, let footer):
            layout = cachedOrBuildSingleEntry(
                entry: entry,
                topGapPt: topGapPt,
                footer: footer,
                sessionId: lastSessionId,
                widthBucket: lastWidthBucket,
                maxWidthPt: lastBucketWidthPt,
                atlas: atlas
            )
        case .activityGroup(let groupId, let groupEntries, let bottomGapPt):
            layout = buildActivityGroupLayout(
                groupId: groupId,
                entries: groupEntries,
                bottomGapPt: bottomGapPt,
                maxWidthPt: lastBucketWidthPt,
                atlas: atlas,
                isExpanded: lastExpandedActivityGroupIds.contains(groupId),
                expandedToolIds: lastExpandedToolIds,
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
            layout = CachedEntryLayout(blocks: [blk], totalHeight: h + gap, fixedHeight: h + gap, wrappingArea: 0)
        }

        let oldH = entrySlots[index].height
        let newH = layout.totalHeight
        entrySlots[index].measuredWidthBucket = lastWidthBucket
        entrySlots[index].height = newH
        entrySlots[index].blocks = layout.blocks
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
        toolOutputsById: [String: String]
    ) -> EntrySlot {
        switch row {
        case .activityGroup(let groupId, let groupEntries, let bottomGapPt):
            let isExpanded = expandedActivityGroupIds.contains(groupId)
            var fixedH: Float = Self.activityHeaderHeightPt + bottomGapPt
            var wrapArea: Float = 0
            if isExpanded {
                fixedH += 4.0 + Float(groupEntries.count) * Self.activityItemRowHeightPt
                for item in groupEntries where expandedToolIds.contains(item.id) {
                    let rawOut: String = {
                        if item.kind == "thinking" { return item.text }
                        return (item.toolUseId.flatMap { toolOutputsById[$0] } ?? toolOutputsById[item.id]) ?? ""
                    }()
                    let estLines = min(14, max(1, Self.estimateWrappedLineCount(utf8: rawOut.utf8, charsPerLine: max(14, Int((widthPt - 44) / 6.3)))))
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
                let estLines = min(24, max(1, Self.estimateWrappedLineCount(utf8: entry.text.utf8, charsPerLine: cpl)))
                let agentHeaderH: Float = (entry.fromAgent != nil) ? 18.0 : 0.0
                let fixedH: Float = topGapPt + agentHeaderH + 18.0 + (entry.imageKeys.isEmpty ? 12.0 : 8.0) + imgHeight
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
                let estLines = min(6, max(1, Self.estimateWrappedLineCount(utf8: entry.text.utf8, charsPerLine: cpl)))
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

    private static func estimateWrappedLineCount(utf8: String.UTF8View, charsPerLine: Int) -> Int {
        let cpl = max(8, charsPerLine)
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
            let liveText = partial + " ▍"
            let mdBlocks = MarkdownParser.parseRich(liveText)
            let parsedItems = Self.buildParsedAssistantItems(from: mdBlocks)
            let built = buildAssistantLayout(
                entryId: "live-partial",
                items: parsedItems,
                maxWidthPt: maxWidthPt,
                atlas: atlas,
                trailingEntryGap: 6
            )
            if built.blocks.isEmpty {
                let fallbackLines = Self.wrapRichRuns(
                    [InlineRun(text: liveText, kind: .plain)],
                    maxWidthPt: maxWidthPt,
                    atlas: atlas,
                    maxLines: 16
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
                for b in built.blocks {
                    liveTailBlocks.append(MeasuredBlock(
                        id: b.id,
                        entryId: b.entryId,
                        kind: b.kind,
                        yOffset: cursorY + b.yOffset,
                        height: b.height,
                        bottomSpacing: b.bottomSpacing
                    ))
                }
                cursorY += built.totalHeight
            }
        }

        if let label = liveStatusLabel, !label.isEmpty {
            let hasPreview = (liveThoughtPreview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            var thoughtLines: [String] = []
            var h: Float = 26.0
            let concurrentTools = liveActiveTools.count > 1 ? Array(liveActiveTools.prefix(3)) : []
            if !concurrentTools.isEmpty {
                h += 2.0 + Float(concurrentTools.count) * 19.0
            }
            if liveThoughtExpanded, let preview = liveThoughtPreview, !preview.isEmpty {
                let wrapped = atlas.wrapLines(
                    text: preview,
                    role: .regular,
                    sizePt: 11.0,
                    maxWidthPt: max(60, maxWidthPt - 30),
                    maxLines: 10
                )
                thoughtLines = wrapped.isEmpty ? [preview] : wrapped
                h += 6.0 + Float(thoughtLines.count) * 15.5 + 10.0
            }
            liveTailBlocks.append(MeasuredBlock(
                id: "live-status-0",
                entryId: "live-status",
                kind: .liveStatus(
                    label: label,
                    turnStartedAt: liveTurnStartedAt,
                    thoughtLines: thoughtLines,
                    isThoughtExpanded: liveThoughtExpanded && !thoughtLines.isEmpty,
                    hasThoughtPreview: hasPreview,
                    activeTools: concurrentTools
                ),
                yOffset: cursorY,
                height: h,
                bottomSpacing: 8
            ))
            cursorY += h + 8
        }

        liveTailHeight = cursorY
    }

    private func buildActivityGroupLayout(
        groupId: String,
        entries: [ChatEntry],
        bottomGapPt: Float,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        isExpanded: Bool,
        expandedToolIds: Set<String>,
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

        var errorCount = 0
        var items: [ActivityGroupItem] = []
        items.reserveCapacity(entries.count)

        var totalH: Float = Self.activityHeaderHeightPt
        var fixedH: Float = Self.activityHeaderHeightPt + bottomGapPt
        var wrappingH: Float = 0

        if isExpanded {
            totalH += 4.0
            fixedH += 4.0
        }

        for entry in entries {
            let tid = entry.toolUseId ?? entry.id
            let itemErr = entry.isError || toolErrorsById.contains(tid) || toolErrorsById.contains(entry.id)
            if itemErr { errorCount += 1 }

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
            let itemExpanded = isExpanded && expandedToolIds.contains(entry.id)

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
            var diffLines: [String] = []
            var outputLines: [String] = []
            if isExpanded {
                totalH += Self.activityItemRowHeightPt
                fixedH += Self.activityItemRowHeightPt
                if itemExpanded {
                    let innerW = max(48, maxWidthPt - 44)
                    if let inp = rawInput, !inp.isEmpty {
                        inputLines = atlas.wrapLines(text: inp, role: .mono, sizePt: 10.2, maxWidthPt: innerW, maxLines: 6)
                    }
                    if !rawDiff.isEmpty {
                        diffLines = Array(rawDiff.prefix(16)).map {
                            atlas.truncateSingleLine(text: $0, role: .mono, sizePt: 10.2, maxWidthPt: innerW)
                        }
                    }
                    if let out = rawOutput, !out.isEmpty {
                        let wrapped = atlas.wrapLines(
                            text: out,
                            role: entry.kind == "thinking" ? .regular : .mono,
                            sizePt: 10.5,
                            maxWidthPt: innerW,
                            maxLines: 14
                        )
                        outputLines = wrapped.isEmpty ? [out] : wrapped
                    } else if inputLines.isEmpty && diffLines.isEmpty {
                        outputLines = ["(No output captured)"]
                    }

                    let totalLines = inputLines.count + diffLines.count + outputLines.count
                    let sectionCount = (inputLines.isEmpty ? 0 : 1) + (diffLines.isEmpty ? 0 : 1) + (outputLines.isEmpty ? 0 : 1)
                    let sectionGaps = Float(max(0, sectionCount - 1)) * 7.0
                    let linesH = Float(totalLines) * Self.activityOutputLineHeightPt + sectionGaps
                    let drawerH = linesH + 14.0
                    totalH += drawerH + 4.0
                    fixedH += 18.0 + sectionGaps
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
                diffLines: diffLines,
                outputLines: outputLines,
                hasOutput: hasDetails
            ))
        }

        let block = MeasuredBlock(
            id: groupId,
            entryId: groupId,
            kind: .activityGroup(
                groupId: groupId,
                summaryTitle: summaryTitle,
                items: items,
                isExpanded: isExpanded,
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
            footerHash: footerHash
        )
        if let cached = entryCache[cacheKey] {
            return cached
        }

        let parsed: ParsedEntry
        if let cachedParsed = parsedEntryCache[parsedKey] {
            parsed = cachedParsed
        } else {
            parsed = Self.parseSingleEntry(entry: entry, sessionId: sessionId)
            if parsedEntryCache.count >= Self.maxParsedEntries {
                parsedEntryCache.removeAll(keepingCapacity: true)
            }
            parsedEntryCache[parsedKey] = parsed
        }

        let built = buildSingleEntryLayout(
            entryId: entry.id,
            parsed: parsed,
            topGapPt: topGapPt,
            footer: footer,
            maxWidthPt: maxWidthPt,
            atlas: atlas
        )
        entryCache[cacheKey] = built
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
                let wrapped = atlas.wrapLines(
                    text: displaySource,
                    role: .medium,
                    sizePt: Self.userFontSizePt,
                    maxWidthPt: wrapBudget,
                    maxLines: 24
                )
                let lines = wrapped.isEmpty ? [displaySource] : wrapped
                var maxLineW: Float = 24
                for l in lines {
                    let lw = Float(atlas.measureWidth(text: l, role: .medium, sizePt: Self.userFontSizePt))
                    if lw > maxLineW { maxLineW = lw }
                }
                let linesH = Float(max(1, lines.count)) * Self.bodyLineHeightPt
                let agentHeaderH: Float = (fromAgent != nil) ? 18.0 : 0.0
                let h = agentHeaderH + linesH + 18
                let spacing: Float = parsed.imageKeys.isEmpty ? 12 : 8
                fixedH += agentHeaderH + 18 + spacing
                wrappingH += linesH
                appendRelative(
                    id: entryId,
                    kind: .user(
                        lines: lines,
                        maxLineWidthPt: maxLineW,
                        fromAgent: fromAgent,
                        command: command,
                        files: files,
                        isError: isError
                    ),
                    height: h,
                    bottomSpacing: spacing
                )
            }

        case .notice(let clean, let isError):
            let wrapped = atlas.wrapLines(
                text: clean,
                role: .medium,
                sizePt: Self.noticeFontSizePt,
                maxWidthPt: max(40, maxWidthPt - 24),
                maxLines: 6
            )
            let linesH = Float(max(1, wrapped.count)) * 16.0
            let h = linesH + 14
            fixedH += 14 + 8
            wrappingH += linesH
            appendRelative(
                id: entryId,
                kind: .notice(text: clean, isError: isError),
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
        trailingEntryGap: Float
    ) -> CachedEntryLayout {
        var out: [MeasuredBlock] = []
        out.reserveCapacity(items.count)
        var cursorY: Float = 0
        var fixedH: Float = 0
        var wrappingH: Float = 0

        for (bIdx, item) in items.enumerated() {
            let bid = "\(entryId)-\(bIdx)"
            switch item {
            case .heading(let lvl, let plainText):
                let sz = Self.headingFontSizePt(level: lvl)
                let lines = atlas.wrapLines(
                    text: plainText,
                    role: .semibold,
                    sizePt: sz,
                    maxWidthPt: maxWidthPt,
                    maxLines: 4
                )
                guard !lines.isEmpty else { continue }
                if !out.isEmpty {
                    cursorY += 12.0
                    fixedH += 12.0
                }
                let linesH = Float(lines.count) * Float(sz + 6)
                let h = linesH + 6
                let spacing: Float = 5
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .heading(level: lvl, lines: lines),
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
                    maxLines: 40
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
                    maxLines: 20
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
                    maxLines: 16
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
                    maxLines: 24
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
                    kind: .notice(text: truncated, isError: false),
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
            entryCache.removeAll(keepingCapacity: true)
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
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        if let extra {
            hash ^= 0xff
            hash = hash &* prime
            for byte in extra.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* prime
            }
        }
        return hash
    }
}
