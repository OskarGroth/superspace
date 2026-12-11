import Foundation
import CoreGraphics

/// A single pre-measured styled text segment within a wrapped rich Markdown line.
/// For `.code` segments, `widthPt` includes `ChatVirtualizer.inlineCodeHorizontalPadPt`
/// (`+10pt`, i.e. 5pt padding on each side) so translucent code pill badges never collide
/// with adjacent prose.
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

/// Semantic visual representation of a virtualized chat block ready for Metal rendering.
public enum VirtualBlockKind: Equatable, Sendable {
    case user(lines: [String])
    case tool(label: String, toolName: String?, isExpanded: Bool, outputLines: [String])
    case heading(level: Int, lines: [String])
    case paragraph(lines: [WrappedRichLine])
    case bullet(marker: String, lines: [WrappedRichLine])
    case codeBlock(language: String, lines: [String], fullCode: String, highlighted: [[SyntaxSpan]])
    case notice(text: String, isError: Bool)
    case image(sessionId: String, imageKey: String)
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

/// True O(log N) cached prefix-sum chat virtualizer for 120Hz Metal rendering.
public final class ChatVirtualizer {
    // MARK: - Shared Typography & Layout Metrics

    public static let topPaddingPt: Float = 12
    public static let bodyFontSizePt: CGFloat = 13.0
    public static let bodyLineHeightPt: Float = 19.0
    public static let userFontSizePt: CGFloat = 13.5
    public static let toolFontSizePt: CGFloat = 11.0
    public static let noticeFontSizePt: CGFloat = 11.5
    public static let codeFontSizePt: CGFloat = 11.2
    public static let codeLineHeightPt: Float = 16.0
    public static let inlineCodeFontSizePt: CGFloat = 11.8
    public static let inlineCodeHorizontalPadPt: Float = 10.0

    public init() {}

    public static func headingFontSizePt(level: Int) -> CGFloat {
        switch level {
        case 1: return 15.5
        case 2: return 14.5
        default: return 13.5
        }
    }

    public static func fontRole(for kind: InlineRunKind) -> FontRole {
        switch kind {
        case .plain: return .regular
        case .bold: return .bold
        case .italic: return .italic
        case .code: return .mono
        case .link: return .medium
        }
    }

    public static func fontSizePt(for kind: InlineRunKind, baseSizePt: CGFloat = bodyFontSizePt) -> CGFloat {
        switch kind {
        case .code: return inlineCodeFontSizePt
        default: return baseSizePt
        }
    }

    // MARK: - Cached State

    private struct EntryCacheKey: Hashable {
        let sessionId: String
        let entryId: String
        let kind: String
        let entryTextHash: UInt64
        let textLength: Int
        let isError: Bool
        let widthBucketPx: Int
        let isExpanded: Bool
        let outputHash: UInt64
        let imageKeysHash: UInt64
    }

    public private(set) var blocks: [MeasuredBlock] = []
    public private(set) var totalContentHeight: Float = ChatVirtualizer.topPaddingPt

    private var entryCache: [EntryCacheKey: [MeasuredBlock]] = [:]
    private var lastEntries: [ChatEntry] = []
    private var lastSessionId: String = ""
    private var lastWidthBucket: Int = -1
    private var lastLivePartialText: String? = nil
    private var lastExpandedToolIds: Set<String> = []
    private var lastToolOutputsCount: Int = 0
    private var settledBlockCount: Int = 0
    private var settledEndY: Float = ChatVirtualizer.topPaddingPt

    private static let maxCacheEntries = 4096

    // MARK: - Public API

    /// Synchronizes the virtualized layout with the current thread `entries`, optional
    /// `livePartialText`, expandable tool state, and available text column `maxWidthPt`.
    public func update(
        entries: [ChatEntry],
        livePartialText: String?,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        expandedToolIds: Set<String> = [],
        toolOutputsById: [String: String] = [:],
        sessionId: String = ""
    ) {
        let clampedWidth = max(60, maxWidthPt)
        let widthBucket = max(1, Int(clampedWidth / 4))
        let bucketWidthPt = max(60, CGFloat(widthBucket * 4))
        let normalizedPartial: String? = {
            guard let p = livePartialText, !p.isEmpty else { return nil }
            return p
        }()

        let toolsStateUnchanged = (expandedToolIds == lastExpandedToolIds && toolOutputsById.count == lastToolOutputsCount)
        let sessionUnchanged = (sessionId == lastSessionId)

        // 1. O(1) fast path for steady 120Hz frames & streaming-only updates
        let settledUnchanged: Bool
        if widthBucket == lastWidthBucket && toolsStateUnchanged && sessionUnchanged {
            if Self.sameArrayStorage(entries, lastEntries) || entries == lastEntries {
                settledUnchanged = true
            } else {
                settledUnchanged = false
            }
        } else {
            settledUnchanged = false
        }

        if settledUnchanged {
            if normalizedPartial == lastLivePartialText {
                return
            }
            rebuildLiveTail(partial: normalizedPartial, maxWidthPt: bucketWidthPt, atlas: atlas)
            lastLivePartialText = normalizedPartial
            return
        }

        // 2. Append-only fast path (new message appended without mutating prior history)
        if widthBucket == lastWidthBucket &&
            toolsStateUnchanged &&
            sessionUnchanged &&
            entries.count > lastEntries.count &&
            !lastEntries.isEmpty &&
            entries.prefix(lastEntries.count).elementsEqual(lastEntries) {
            if blocks.count > settledBlockCount {
                blocks.removeLast(blocks.count - settledBlockCount)
            }
            var cursorY = settledEndY
            for idx in lastEntries.count..<entries.count {
                let entry = entries[idx]
                let template = cachedOrBuildEntry(
                    entry: entry,
                    sessionId: sessionId,
                    widthBucket: widthBucket,
                    maxWidthPt: bucketWidthPt,
                    atlas: atlas,
                    expandedToolIds: expandedToolIds,
                    toolOutputsById: toolOutputsById
                )
                appendStampedBlocks(template, cursorY: &cursorY)
            }
            settledBlockCount = blocks.count
            settledEndY = cursorY
            lastEntries = entries
            rebuildLiveTail(partial: normalizedPartial, maxWidthPt: bucketWidthPt, atlas: atlas)
            lastLivePartialText = normalizedPartial
            pruneCacheIfNeeded(activeWidthBucket: widthBucket)
            return
        }

        // 3. Full prefix-sum rebuild using per-entry layout cache (prepends, session switch, resize, tool expand)
        blocks.removeAll(keepingCapacity: true)
        var cursorY = Self.topPaddingPt

        for entry in entries {
            let template = cachedOrBuildEntry(
                entry: entry,
                sessionId: sessionId,
                widthBucket: widthBucket,
                maxWidthPt: bucketWidthPt,
                atlas: atlas,
                expandedToolIds: expandedToolIds,
                toolOutputsById: toolOutputsById
            )
            appendStampedBlocks(template, cursorY: &cursorY)
        }

        settledBlockCount = blocks.count
        settledEndY = cursorY
        lastEntries = entries
        lastSessionId = sessionId
        lastWidthBucket = widthBucket
        lastExpandedToolIds = expandedToolIds
        lastToolOutputsCount = toolOutputsById.count

        rebuildLiveTail(partial: normalizedPartial, maxWidthPt: bucketWidthPt, atlas: atlas)
        lastLivePartialText = normalizedPartial
        pruneCacheIfNeeded(activeWidthBucket: widthBucket)
    }

    /// Returns the slice of `MeasuredBlock` intersecting `[viewportTopContentY - overscan, viewportBottomContentY + overscan]`.
    public func visibleBlocks(
        viewportTopContentY: Float,
        viewportBottomContentY: Float,
        overscan: Float = 60
    ) -> ArraySlice<MeasuredBlock> {
        let count = blocks.count
        guard count > 0 else { return blocks[0..<0] }

        let minBottom = viewportTopContentY - overscan
        let maxTop = viewportBottomContentY + overscan

        // Binary search for the first block with (yOffset + height) >= minBottom
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            let b = blocks[mid]
            if b.yOffset + b.height < minBottom {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        let firstVisible = lo
        if firstVisible >= count {
            return blocks[count..<count]
        }

        var endVisible = firstVisible
        while endVisible < count {
            if blocks[endVisible].yOffset > maxTop {
                break
            }
            endVisible += 1
        }
        return blocks[firstVisible..<endVisible]
    }

    /// Computes the bottom-anchored `scrollSpring` target offset (`>= 0`, where `0` is pinned to the
    /// bottom and positive values scroll upward) that centers/reveals the block (or a specific
    /// vertical `withinBlockFraction` inside a tall block) for `entryId` inside a chat viewport
    /// of `viewportHeight` points.
    public func scrollOffsetToReveal(
        entryId: String,
        viewportHeight: Float,
        blockIndex: Int? = nil,
        withinBlockFraction: Float? = nil
    ) -> Float? {
        let matching = blocks.filter { $0.entryId == entryId }
        guard !matching.isEmpty else { return nil }
        let block: MeasuredBlock
        if let idx = blockIndex, idx >= 0, idx < matching.count {
            block = matching[idx]
        } else {
            block = matching[0]
        }
        guard viewportHeight > 0, totalContentHeight > viewportHeight else {
            return 0
        }
        let maxScroll = max(0, totalContentHeight - viewportHeight + 16)
        let targetContentY: Float
        if let fraction = withinBlockFraction {
            let clampedFraction = max(0, min(1, fraction))
            targetContentY = block.yOffset + block.height * clampedFraction
        } else {
            targetContentY = block.yOffset + min(block.height, viewportHeight * 0.5) * 0.5
        }
        let rawOffset = totalContentHeight - viewportHeight * 0.5 + Self.topPaddingPt - targetContentY
        return max(0, min(maxScroll, rawOffset))
    }

    /// Clears all cached per-entry layouts and flattened blocks.
    public func invalidateAll() {
        entryCache.removeAll(keepingCapacity: true)
        blocks.removeAll(keepingCapacity: true)
        lastEntries.removeAll(keepingCapacity: false)
        lastSessionId = ""
        lastWidthBucket = -1
        lastLivePartialText = nil
        lastExpandedToolIds.removeAll(keepingCapacity: false)
        lastToolOutputsCount = 0
        settledBlockCount = 0
        settledEndY = Self.topPaddingPt
        totalContentHeight = Self.topPaddingPt
    }

    // MARK: - Rich Inline Run Wrapping

    private enum RichPiece {
        case newline
        case space(text: String, kind: InlineRunKind, role: FontRole, sizePt: CGFloat)
        case word(text: String, kind: InlineRunKind, role: FontRole, sizePt: CGFloat, extraPadPt: Float)
    }

    /// Wraps `[InlineRun]` into word-wrapped `[WrappedRichLine]` entries with exact CoreText
    /// `xOffsetPt` and `widthPt` metrics for every `StyledSegment`.
    ///
    /// - Keeps adjacent non-whitespace pieces across runs together (e.g. `link("docs")` + `plain(".")`)
    ///   so punctuation is never orphaned on the next line.
    /// - Coalesces adjacent non-code segments sharing `(kind, role)` on the same line into a single
    ///   `StyledSegment` with re-measured kerning width to minimize CoreText atlas entries.
    /// - Adds `ChatVirtualizer.inlineCodeHorizontalPadPt` (`+10pt`) to `.code` segment widths so
    ///   translucent inline code pill badges never collide with neighboring prose.
    public static func wrapRichRuns(
        _ runs: [InlineRun],
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        baseSizePt: CGFloat = ChatVirtualizer.bodyFontSizePt,
        maxLines: Int = 64
    ) -> [WrappedRichLine] {
        guard !runs.isEmpty, maxLines > 0 else { return [] }
        let maxW = Float(max(32, maxWidthPt))

        // 1. Tokenize runs into atomic pieces (newline / space / word)
        var pieces: [RichPiece] = []
        pieces.reserveCapacity(runs.count * 4)

        for run in runs {
            guard !run.text.isEmpty else { continue }
            let role = fontRole(for: run.kind)
            let sizePt = fontSizePt(for: run.kind, baseSizePt: baseSizePt)

            if run.kind == .code {
                // Keep inline code pills as an indivisible token unless wider than the column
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

        // 2. Flow pieces into wrapped lines while grouping unbroken word clusters across runs
        var lines: [WrappedRichLine] = []
        lines.reserveCapacity(min(8, maxLines))

        var curSegments: [StyledSegment] = []
        var curX: Float = 0

        func flushLine(allowEmpty: Bool = false) {
            if lines.count >= maxLines {
                curSegments.removeAll(keepingCapacity: true)
                curX = 0
                return
            }
            // Trim trailing spaces on the last non-code segment
            while let last = curSegments.last, last.kind != .code, last.text.hasSuffix(" ") {
                var trimmed = last.text
                while trimmed.hasSuffix(" ") { trimmed.removeLast() }
                if trimmed.isEmpty {
                    curSegments.removeLast()
                } else {
                    let sizePt = fontSizePt(for: last.kind, baseSizePt: baseSizePt)
                    let newW = Float(atlas.measureWidth(text: trimmed, role: last.role, sizePt: sizePt))
                    curSegments[curSegments.count - 1] = StyledSegment(
                        text: trimmed,
                        role: last.role,
                        kind: last.kind,
                        xOffsetPt: last.xOffsetPt,
                        widthPt: newW
                    )
                    break
                }
            }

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

        func appendSegment(text: String, kind: InlineRunKind, role: FontRole, sizePt: CGFloat, extraPadPt: Float) {
            guard !text.isEmpty else { return }
            if kind != .code, let last = curSegments.last, last.kind == kind && last.role == role {
                let mergedText = last.text + text
                let mergedW = Float(atlas.measureWidth(text: mergedText, role: role, sizePt: sizePt))
                curSegments[curSegments.count - 1] = StyledSegment(
                    text: mergedText,
                    role: role,
                    kind: kind,
                    xOffsetPt: last.xOffsetPt,
                    widthPt: mergedW
                )
                curX = last.xOffsetPt + mergedW
            } else {
                let rawW = Float(atlas.measureWidth(text: text, role: role, sizePt: sizePt))
                let totalW = rawW + extraPadPt
                curSegments.append(StyledSegment(
                    text: text,
                    role: role,
                    kind: kind,
                    xOffsetPt: curX,
                    widthPt: totalW
                ))
                curX += totalW
            }
        }

        func placeLongWord(text: String, kind: InlineRunKind, role: FontRole, sizePt: CGFloat, extraPadPt: Float) {
            var remaining = text
            let chunkBudget = max(12, CGFloat(maxW - extraPadPt))
            while !remaining.isEmpty && lines.count < maxLines {
                let rawW = Float(atlas.measureWidth(text: remaining, role: role, sizePt: sizePt))
                let neededW = rawW + extraPadPt
                if curX + neededW <= maxW {
                    appendSegment(text: remaining, kind: kind, role: role, sizePt: sizePt, extraPadPt: extraPadPt)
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
                appendSegment(text: prefix, kind: kind, role: role, sizePt: sizePt, extraPadPt: extraPadPt)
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
                        appendSegment(text: text, kind: kind, role: role, sizePt: sizePt, extraPadPt: 0)
                    } else {
                        flushLine()
                    }
                }
                pIdx += 1

            case .word:
                // Gather consecutive .word pieces into a single cluster (e.g. `link("docs")` + `plain(".")`)
                let clusterStart = pIdx
                var clusterEnd = pIdx
                var clusterWidth: Float = 0

                while clusterEnd < pieces.count {
                    guard case .word(let text, _, let role, let sizePt, let extraPadPt) = pieces[clusterEnd] else {
                        break
                    }
                    clusterWidth += Float(atlas.measureWidth(text: text, role: role, sizePt: sizePt)) + extraPadPt
                    clusterEnd += 1
                }

                // Wrap the entire cluster to a fresh line if it overflows the current line
                if curX > 0 && curX + clusterWidth > maxW {
                    flushLine()
                    if lines.count >= maxLines { break }
                }

                for k in clusterStart..<clusterEnd {
                    if lines.count >= maxLines { break }
                    guard case .word(let text, let kind, let role, let sizePt, let extraPadPt) = pieces[k] else {
                        continue
                    }
                    let pieceW = Float(atlas.measureWidth(text: text, role: role, sizePt: sizePt)) + extraPadPt
                    if curX + pieceW <= maxW {
                        appendSegment(text: text, kind: kind, role: role, sizePt: sizePt, extraPadPt: extraPadPt)
                    } else if curX > 0 && pieceW <= maxW {
                        flushLine()
                        if lines.count < maxLines {
                            appendSegment(text: text, kind: kind, role: role, sizePt: sizePt, extraPadPt: extraPadPt)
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

    // MARK: - Internal Layout & Cache Management

    private func rebuildLiveTail(partial: String?, maxWidthPt: CGFloat, atlas: CoreTextAtlas) {
        if blocks.count > settledBlockCount {
            blocks.removeLast(blocks.count - settledBlockCount)
        }
        var cursorY = settledEndY
        if let partial, !partial.isEmpty {
            let liveText = partial + " ▍"
            let tailBlocks = buildAssistantBlocks(
                entryId: "live-partial",
                text: liveText,
                maxWidthPt: maxWidthPt,
                atlas: atlas,
                trailingEntryGap: 6
            )
            if tailBlocks.isEmpty {
                let fallbackLines = Self.wrapRichRuns(
                    [InlineRun(text: liveText, kind: .plain)],
                    maxWidthPt: maxWidthPt,
                    atlas: atlas,
                    maxLines: 16
                )
                let h = Float(max(1, fallbackLines.count)) * Self.bodyLineHeightPt + 8
                blocks.append(MeasuredBlock(
                    id: "live-partial-0",
                    entryId: "live-partial",
                    kind: .paragraph(lines: fallbackLines),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: 12
                ))
                cursorY += h + 12
            } else {
                appendStampedBlocks(tailBlocks, cursorY: &cursorY)
            }
        }
        totalContentHeight = max(Self.topPaddingPt, cursorY)
    }

    private func appendStampedBlocks(_ templates: [MeasuredBlock], cursorY: inout Float) {
        for tmpl in templates {
            blocks.append(MeasuredBlock(
                id: tmpl.id,
                entryId: tmpl.entryId,
                kind: tmpl.kind,
                yOffset: cursorY,
                height: tmpl.height,
                bottomSpacing: tmpl.bottomSpacing
            ))
            cursorY += tmpl.height + tmpl.bottomSpacing
        }
    }

    private func cachedOrBuildEntry(
        entry: ChatEntry,
        sessionId: String,
        widthBucket: Int,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        expandedToolIds: Set<String>,
        toolOutputsById: [String: String]
    ) -> [MeasuredBlock] {
        let isExpanded = (entry.kind == "tool") && expandedToolIds.contains(entry.id)
        let toolOutput: String? = (entry.kind == "tool")
            ? (entry.toolUseId.flatMap { toolOutputsById[$0] } ?? toolOutputsById[entry.id])
            : nil
        let outputHash: UInt64 = (isExpanded && toolOutput != nil) ? Self.fnv1a64(toolOutput!, extra: nil) : 0
        let imageKeysHash: UInt64 = entry.imageKeys.isEmpty
            ? 0
            : Self.fnv1a64(entry.imageKeys.joined(separator: "\u{1f}"), extra: sessionId)
        let key = EntryCacheKey(
            sessionId: sessionId,
            entryId: entry.id,
            kind: entry.kind,
            entryTextHash: Self.fnv1a64(entry.text, extra: entry.toolName),
            textLength: entry.text.utf8.count,
            isError: entry.isError,
            widthBucketPx: widthBucket,
            isExpanded: isExpanded,
            outputHash: outputHash,
            imageKeysHash: imageKeysHash
        )
        if let cached = entryCache[key] {
            return cached
        }
        let built = buildEntryBlocks(
            entry: entry,
            sessionId: sessionId,
            maxWidthPt: maxWidthPt,
            atlas: atlas,
            isExpanded: isExpanded,
            toolOutput: toolOutput
        )
        entryCache[key] = built
        return built
    }

    private func buildEntryBlocks(
        entry: ChatEntry,
        sessionId: String,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        isExpanded: Bool,
        toolOutput: String?
    ) -> [MeasuredBlock] {
        var result: [MeasuredBlock]
        switch entry.kind {
        case "tool":
            let line = atlas.truncateSingleLine(
                text: entry.text,
                role: .mono,
                sizePt: Self.toolFontSizePt,
                maxWidthPt: max(40, maxWidthPt - 34)
            )
            var outputLines: [String] = []
            var totalH: Float = 28
            if isExpanded {
                let rawOut = (toolOutput?.isEmpty == false) ? toolOutput! : "(No tool output captured)"
                let wrapped = atlas.wrapLines(
                    text: rawOut,
                    role: .mono,
                    sizePt: 10.5,
                    maxWidthPt: max(48, maxWidthPt - 32),
                    maxLines: 14
                )
                outputLines = wrapped.isEmpty ? [rawOut] : wrapped
                let drawerH = Float(outputLines.count) * 15.0 + 14.0
                totalH = 28 + 4 + drawerH
            }
            result = [MeasuredBlock(
                id: entry.id,
                entryId: entry.id,
                kind: .tool(label: line, toolName: entry.toolName, isExpanded: isExpanded, outputLines: outputLines),
                yOffset: 0,
                height: totalH,
                bottomSpacing: 6
            )]

        case "user":
            if entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !entry.imageKeys.isEmpty {
                result = []
            } else {
                let wrapped = atlas.wrapLines(
                    text: entry.text,
                    role: .medium,
                    sizePt: Self.userFontSizePt,
                    maxWidthPt: max(40, maxWidthPt - 18),
                    maxLines: 24
                )
                let lines = wrapped.isEmpty ? [entry.text] : wrapped
                let h = Float(max(1, lines.count)) * Self.bodyLineHeightPt + 18
                result = [MeasuredBlock(
                    id: entry.id,
                    entryId: entry.id,
                    kind: .user(lines: lines),
                    yOffset: 0,
                    height: h,
                    bottomSpacing: entry.imageKeys.isEmpty ? 12 : 8
                )]
            }

        case "notice":
            let clean = MarkdownParser.cleanInlineMarkdown(entry.text)
            let wrapped = atlas.wrapLines(
                text: clean,
                role: .medium,
                sizePt: Self.noticeFontSizePt,
                maxWidthPt: max(40, maxWidthPt - 24),
                maxLines: 6
            )
            let h = Float(max(1, wrapped.count)) * 16.0 + 14
            result = [MeasuredBlock(
                id: entry.id,
                entryId: entry.id,
                kind: .notice(text: clean, isError: entry.isError),
                yOffset: 0,
                height: h,
                bottomSpacing: 8
            )]

        case "thinking":
            let firstLine = entry.text
                .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
                .first
                .map(String.init) ?? "Reasoning"
            let clean = "Thinking · " + MarkdownParser.cleanInlineMarkdown(firstLine)
            let truncated = atlas.truncateSingleLine(
                text: clean,
                role: .medium,
                sizePt: Self.noticeFontSizePt,
                maxWidthPt: max(40, maxWidthPt - 24)
            )
            result = [MeasuredBlock(
                id: entry.id,
                entryId: entry.id,
                kind: .notice(text: truncated, isError: false),
                yOffset: 0,
                height: 28,
                bottomSpacing: 6
            )]

        default:
            result = entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? []
                : buildAssistantBlocks(
                    entryId: entry.id,
                    text: entry.text,
                    maxWidthPt: maxWidthPt,
                    atlas: atlas,
                    trailingEntryGap: 6
                )
        }

        if !entry.imageKeys.isEmpty {
            for (imgIdx, imageKey) in entry.imageKeys.enumerated() {
                result.append(MeasuredBlock(
                    id: "\(entry.id)-img-\(imgIdx)",
                    entryId: entry.id,
                    kind: .image(sessionId: sessionId, imageKey: imageKey),
                    yOffset: 0,
                    height: 164,
                    bottomSpacing: 8
                ))
            }
        }
        return result
    }

    private func buildAssistantBlocks(
        entryId: String,
        text: String,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas,
        trailingEntryGap: Float
    ) -> [MeasuredBlock] {
        let mdBlocks = MarkdownParser.parseRich(text)
        var out: [MeasuredBlock] = []
        out.reserveCapacity(mdBlocks.count)

        for (bIdx, mb) in mdBlocks.enumerated() {
            let bid = "\(entryId)-\(bIdx)"
            switch mb {
            case .heading(let lvl, _, let plainText):
                let sz = Self.headingFontSizePt(level: lvl)
                let lines = atlas.wrapLines(
                    text: plainText,
                    role: .semibold,
                    sizePt: sz,
                    maxWidthPt: maxWidthPt,
                    maxLines: 4
                )
                guard !lines.isEmpty else { continue }
                let h = Float(lines.count) * Float(sz + 6) + 6
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .heading(level: lvl, lines: lines),
                    yOffset: 0,
                    height: h,
                    bottomSpacing: 4
                ))

            case .paragraph(let runs, _):
                let lines = Self.wrapRichRuns(
                    runs,
                    maxWidthPt: maxWidthPt,
                    atlas: atlas,
                    baseSizePt: Self.bodyFontSizePt,
                    maxLines: 40
                )
                guard !lines.isEmpty else { continue }
                let h = Float(lines.count) * Self.bodyLineHeightPt + 4
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .paragraph(lines: lines),
                    yOffset: 0,
                    height: h,
                    bottomSpacing: 6
                ))

            case .bullet(let marker, let runs, _):
                let lines = Self.wrapRichRuns(
                    runs,
                    maxWidthPt: max(40, maxWidthPt - 18),
                    atlas: atlas,
                    baseSizePt: Self.bodyFontSizePt,
                    maxLines: 20
                )
                guard !lines.isEmpty else { continue }
                let h = Float(lines.count) * Self.bodyLineHeightPt + 2
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .bullet(marker: marker, lines: lines),
                    yOffset: 0,
                    height: h,
                    bottomSpacing: 4
                ))

            case .codeBlock(let lang, let rawLines):
                let fullCode = rawLines.joined(separator: "\n")
                let codeMaxW = max(40, maxWidthPt - 24)
                // ChatView culls lines outside the visible viewport, so keep up to 2000 lines
                // without truncating tall blocks at 24 lines (ensures line-accurate ⌘F reveal).
                let codeLines: [String] = rawLines.prefix(2000).map {
                    atlas.truncateSingleLine(
                        text: $0,
                        role: .mono,
                        sizePt: Self.codeFontSizePt,
                        maxWidthPt: codeMaxW
                    )
                }
                let highlighted: [[SyntaxSpan]] = codeLines.map {
                    DiffSyntaxHighlighter.tokenize(line: $0, fileExtension: lang)
                }
                let h = 24 + Float(max(1, codeLines.count)) * Self.codeLineHeightPt + 10
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .codeBlock(language: lang, lines: codeLines, fullCode: fullCode, highlighted: highlighted),
                    yOffset: 0,
                    height: h,
                    bottomSpacing: 10
                ))

            case .thinking(let summary, let lines):
                let labelSrc = summary.isEmpty ? (lines.first ?? "Reasoning") : summary
                let clean = "Thinking · " + MarkdownParser.cleanInlineMarkdown(labelSrc)
                let truncated = atlas.truncateSingleLine(
                    text: clean,
                    role: .medium,
                    sizePt: Self.noticeFontSizePt,
                    maxWidthPt: max(40, maxWidthPt - 24)
                )
                out.append(MeasuredBlock(
                    id: bid,
                    entryId: entryId,
                    kind: .notice(text: truncated, isError: false),
                    yOffset: 0,
                    height: 28,
                    bottomSpacing: 6
                ))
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
        }

        return out
    }

    private func pruneCacheIfNeeded(activeWidthBucket: Int) {
        guard entryCache.count > Self.maxCacheEntries else { return }
        // First evict stale width buckets from prior window resize drags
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

    /// Deterministic 64-bit FNV-1a hash over UTF-8 bytes so entry cache keys remain fast and collision-resistant.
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
