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

/// True lazy O(visible + log N) Fenwick-tree chat virtualizer for 120Hz Metal rendering.
///
/// Resizing a 200-turn / 650-entry thread updates off-screen heights in O(N) arithmetic
/// (~5 microseconds) with zero CoreText/Markdown work and materializes ONLY the ~4–10
/// entries intersecting the active viewport.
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

    // MARK: - Internal Caches & Lazy Entry Table

    /// Width-independent key identifying an entry's parsed markdown & syntax tokens.
    private struct ParsedEntryKey: Hashable {
        let sessionId: String
        let entryId: String
        let kind: String
        let entryTextHash: UInt64
        let textLength: Int
        let isError: Bool
        let isExpanded: Bool
        let outputHash: UInt64
        let imageKeysHash: UInt64
    }

    /// Width-specific key identifying an entry's wrapped blocks at a given `widthBucketPx`.
    private struct EntryCacheKey: Hashable {
        let parsedKey: ParsedEntryKey
        let widthBucketPx: Int
    }

    private enum ParsedAssistantItem {
        case heading(level: Int, plainText: String)
        case paragraph(runs: [InlineRun])
        case bullet(marker: String, runs: [InlineRun])
        case codeBlock(language: String, lines: [String], fullCode: String, highlighted: [[SyntaxSpan]])
        case thinking(cleanText: String)
    }

    private enum ParsedEntryBody {
        case tool(rawText: String, toolName: String?, isExpanded: Bool, rawOutput: String?)
        case user(text: String, skipText: Bool)
        case notice(cleanText: String, isError: Bool)
        case thinking(cleanText: String)
        case assistant(items: [ParsedAssistantItem])
    }

    private struct ParsedEntry {
        let body: ParsedEntryBody
        let imageKeys: [String]
        let sessionId: String
    }

    private struct CachedEntryLayout {
        let blocks: [MeasuredBlock] // yOffset is 0-based relative to entry start
        let totalHeight: Float
        let fixedHeight: Float
        let wrappingArea: Float
    }

    private struct EntrySlot {
        let entry: ChatEntry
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
    private var lastToolOutputsById: [String: String] = [:]
    private var lastToolOutputsCount: Int = 0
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

    /// Number of entries currently materialized at the active width bucket (useful for telemetry & tests).
    public var materializedEntryCount: Int {
        guard lastWidthBucket >= 0 else { return 0 }
        var count = 0
        for slot in entrySlots where slot.measuredWidthBucket == lastWidthBucket {
            count += 1
        }
        return count
    }

    /// Full flattened block list (materializes any remaining unmeasured entries on demand).
    /// `ChatView` uses `resolveVisibleBlocks(...)` instead and never forces full materialization.
    public var blocks: [MeasuredBlock] {
        materializeAllEntries()
        if flattenedBlocksDirty {
            rebuildFlattenedBlocksCache()
        }
        return flattenedBlocksCache
    }

    // MARK: - Public API

    /// Synchronizes the virtualized entry table with `entries`, optional `livePartialText`,
    /// expandable tool state, and available text column `maxWidthPt`.
    ///
    /// Strictly lazy: width changes and session switches run in O(N) pure arithmetic (~0.01–0.05ms
    /// for 650 entries) with ZERO CoreText or Markdown work until `resolveVisibleBlocks(...)`
    /// materializes only the entries intersecting the viewport.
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

        activeAtlas = atlas

        let toolsStateUnchanged = (expandedToolIds == lastExpandedToolIds && toolOutputsById.count == lastToolOutputsCount)
        let sessionUnchanged = (sessionId == lastSessionId)
        let entriesUnchanged: Bool
        if sessionUnchanged && toolsStateUnchanged {
            entriesUnchanged = Self.sameArrayStorage(entries, lastEntries) || entries == lastEntries
        } else {
            entriesUnchanged = false
        }

        // 1. O(1) fast path for steady 120Hz scroll frames & streaming-only updates
        if widthBucket == lastWidthBucket && entriesUnchanged {
            if normalizedPartial == lastLivePartialText {
                return
            }
            rebuildLiveTail(partial: normalizedPartial, maxWidthPt: bucketWidthPt, atlas: atlas)
            lastLivePartialText = normalizedPartial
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
            rebuildLiveTail(partial: normalizedPartial, maxWidthPt: bucketWidthPt, atlas: atlas)
            lastLivePartialText = normalizedPartial
            flattenedBlocksDirty = true
            pruneCacheIfNeeded(activeWidthBucket: widthBucket)
            return
        }

        // 3. Append-only fast path (new message appended without mutating prior history)
        if widthBucket == lastWidthBucket &&
            toolsStateUnchanged &&
            sessionUnchanged &&
            entries.count > lastEntries.count &&
            !lastEntries.isEmpty &&
            entries.prefix(lastEntries.count).elementsEqual(lastEntries) {
            let oldCount = entrySlots.count
            entrySlots.reserveCapacity(entries.count)
            let wF = Float(bucketWidthPt)
            for idx in oldCount..<entries.count {
                let entry = entries[idx]
                let slot = makeInitialSlot(
                    entry: entry,
                    widthPt: wF,
                    expandedToolIds: expandedToolIds,
                    toolOutputsById: toolOutputsById
                )
                entrySlots.append(slot)
                entryIndexById[entry.id] = idx
                settledTotalHeight += slot.height
            }
            bitRebuild()
            lastEntries = entries
            lastToolOutputsById = toolOutputsById
            rebuildLiveTail(partial: normalizedPartial, maxWidthPt: bucketWidthPt, atlas: atlas)
            lastLivePartialText = normalizedPartial
            flattenedBlocksDirty = true
            pruneCacheIfNeeded(activeWidthBucket: widthBucket)
            return
        }

        // 4. General rebuild of lightweight entry slots (session switch, prepend, tool expand toggle)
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
        let prevSlotsById: [String: EntrySlot] = sessionUnchanged
            ? Dictionary(uniqueKeysWithValues: entrySlots.map { ($0.entry.id, $0) })
            : [:]

        entrySlots.removeAll(keepingCapacity: true)
        entrySlots.reserveCapacity(entries.count)
        entryIndexById.removeAll(keepingCapacity: true)
        entryIndexById.reserveCapacity(entries.count)

        let wF = Float(bucketWidthPt)
        let invW: Float = 1.0 / wF
        var sum: Float = 0

        for (idx, entry) in entries.enumerated() {
            let slot: EntrySlot
            if let prev = prevSlotsById[entry.id],
               prev.entry == entry,
               expandedToolIds.contains(entry.id) == lastExpandedToolIds.contains(entry.id),
               (entry.kind != "tool" || toolOutputsById.count == lastToolOutputsCount) {
                if prev.measuredWidthBucket == widthBucket {
                    slot = prev
                } else {
                    let estH: Float = prev.isZeroHeight
                        ? 0
                        : max(24.0, prev.fixedHeightHint + prev.wrappingAreaHint * invW)
                    slot = EntrySlot(
                        entry: entry,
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
                    entry: entry,
                    widthPt: wF,
                    expandedToolIds: expandedToolIds,
                    toolOutputsById: toolOutputsById
                )
            }
            entrySlots.append(slot)
            entryIndexById[entry.id] = idx
            sum += slot.height
        }

        settledTotalHeight = sum
        bitRebuild()

        lastEntries = entries
        lastSessionId = sessionId
        lastWidthBucket = widthBucket
        lastBucketWidthPt = bucketWidthPt
        lastExpandedToolIds = expandedToolIds
        lastToolOutputsById = toolOutputsById
        lastToolOutputsCount = toolOutputsById.count

        rebuildLiveTail(partial: normalizedPartial, maxWidthPt: bucketWidthPt, atlas: atlas)
        lastLivePartialText = normalizedPartial
        flattenedBlocksDirty = true
        pruneCacheIfNeeded(activeWidthBucket: widthBucket)
    }

    /// Viewport-driven lazy resolution for bottom-anchored chat threads with exact scroll-anchor preservation.
    ///
    /// Materializes ONLY the entries intersecting the visible viewport (+ `overscan`), converges
    /// `totalContentHeight`, and — whenever width or viewport height changes while scrolled up —
    /// locks the exact anchored block & line fraction to the same screen Y so reading position
    /// never jumps during window or splitter resizes.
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

        // Helper: compute exact `scrollYFromBottom` that locks `anchor` at `anchor.offsetFromViewportTop`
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
            // Keep `savedAnchor` locked across continuous resize drags (zero cumulative rounding drift)
            return ResolvedVisibleLayout(
                blocks: visible,
                totalContentHeight: finalTotalH,
                anchoredScrollY: effectiveScrollY
            )
        }

        pendingResizeAnchorRestore = false

        // Path B: Steady geometry (scrolling or idle) — materialize viewport and absorb any
        // below-viewport lazy estimate delta so downward scrolling after jumps stays rock-solid.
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

        // Refresh saved anchor when first established or whenever the user actively scrolled
        let userScrolled = (lastResolvedScrollY < 0 || abs(scrollYFromBottom - lastResolvedScrollY) > 0.25)
        if effectiveScrollY <= 2.0 {
            savedAnchor = nil
        } else if savedAnchor == nil || savedAnchor?.sessionId != lastSessionId || userScrolled {
            let probeOffset: Float = 12.0
            let probeY = viewportTopContentY + probeOffset
            let targetBlock = visible.first(where: { $0.entryId != "live-partial" && ($0.yOffset + $0.height) >= probeY })
                ?? visible.first(where: { $0.entryId != "live-partial" })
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
    /// lazily materializing only entries overlapping that range.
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
    /// bottom and positive values scroll upward) that centers/reveals the block (or a specific
    /// vertical `withinBlockFraction` inside a tall block) for `entryId` inside a chat viewport
    /// of `viewportHeight` points.
    public func scrollOffsetToReveal(
        entryId: String,
        viewportHeight: Float,
        blockIndex: Int? = nil,
        withinBlockFraction: Float? = nil
    ) -> Float? {
        guard let entryIdx = entryIndexById[entryId], entryIdx >= 0, entryIdx < entrySlots.count else {
            return nil
        }

        // Programmatic jump replaces any prior resize anchor
        savedAnchor = nil
        pendingResizeAnchorRestore = false

        // Always materialize the target entry itself for exact within-block height
        materializeEntry(at: entryIdx)

        // When close enough to the bottom (<= 64 entries), materialize the suffix so bottom-anchored
        // distance is 100% exact even before scrolling down through it.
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
        lastToolOutputsById.removeAll(keepingCapacity: false)
        lastToolOutputsCount = 0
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

        // Fast path: single plain-text run uses CoreText's native C CTTypesetter directly (~15x faster)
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

        // 1. Tokenize runs into atomic pieces (newline / space / word)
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

        // 2. Flow pieces into wrapped lines, coalescing adjacent same-style runs WITHOUT per-word re-measurement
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

            // Trim trailing spaces on the last non-code segment
            var didTrim = false
            while let last = curSegments.last, last.kind != .code, last.text.hasSuffix(" ") {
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

            if (didTrim || lastSegmentNeedsExactWidth), let last = curSegments.last, last.kind != .code {
                // Re-measure the final merged segment once per line for exact selection & link underline width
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
            if kind != .code, let last = curSegments.last, last.kind == kind && last.role == role {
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
                // Lock exact kerned width of the previous segment before starting a new style span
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

                // Cache measured widths for the cluster so we don't measure each piece twice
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

    /// Returns the sum of `entrySlots[0..<count].height` in O(log N).
    private func bitPrefixSum(count: Int) -> Float {
        var i = min(max(0, count), entrySlots.count)
        var sum: Float = 0
        while i > 0 {
            sum += heightBIT[i]
            i -= i & -i
        }
        return sum
    }

    /// Binary lifting on the Fenwick tree: returns the smallest index `i` in `0..<n`
    /// such that `prefixSum(i + 1) >= targetY` (or `n - 1` if `targetY` exceeds total height).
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

        let entry = entrySlots[index].entry
        let layout = cachedOrBuildEntry(
            entry: entry,
            sessionId: lastSessionId,
            widthBucket: lastWidthBucket,
            maxWidthPt: lastBucketWidthPt,
            atlas: atlas,
            expandedToolIds: lastExpandedToolIds,
            toolOutputsById: lastToolOutputsById
        )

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
        entry: ChatEntry,
        widthPt: Float,
        expandedToolIds: Set<String>,
        toolOutputsById: [String: String]
    ) -> EntrySlot {
        let imgHeight = Float(entry.imageKeys.count) * (164.0 + 8.0)

        switch entry.kind {
        case "tool":
            let isExpanded = expandedToolIds.contains(entry.id)
            var fixedH: Float = 28.0 + 6.0 + imgHeight
            var wrapArea: Float = 0
            if isExpanded {
                let rawOut = (entry.toolUseId.flatMap { toolOutputsById[$0] } ?? toolOutputsById[entry.id]) ?? ""
                let estLines = min(14, max(1, Self.estimateWrappedLineCount(utf8: rawOut.utf8, charsPerLine: max(14, Int((widthPt - 32) / 6.3)))))
                fixedH += 4.0 + 14.0
                wrapArea = Float(estLines) * 15.0 * widthPt
            }
            let h = fixedH + wrapArea / max(60, widthPt)
            return EntrySlot(
                entry: entry,
                measuredWidthBucket: -1,
                height: h,
                blocks: [],
                fixedHeightHint: fixedH,
                wrappingAreaHint: wrapArea,
                isZeroHeight: false
            )

        case "thinking":
            let fixedH: Float = 28.0 + 6.0 + imgHeight
            return EntrySlot(
                entry: entry,
                measuredWidthBucket: -1,
                height: fixedH,
                blocks: [],
                fixedHeightHint: fixedH,
                wrappingAreaHint: 0,
                isZeroHeight: false
            )

        case "user":
            let isEmptyText = entry.text.utf8.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
            if isEmptyText && !entry.imageKeys.isEmpty {
                return EntrySlot(
                    entry: entry,
                    measuredWidthBucket: -1,
                    height: imgHeight,
                    blocks: [],
                    fixedHeightHint: imgHeight,
                    wrappingAreaHint: 0,
                    isZeroHeight: imgHeight <= 0
                )
            }
            let cpl = max(12, Int((widthPt - 18) / 7.3))
            let estLines = min(24, max(1, Self.estimateWrappedLineCount(utf8: entry.text.utf8, charsPerLine: cpl)))
            let fixedH: Float = 18.0 + (entry.imageKeys.isEmpty ? 12.0 : 8.0) + imgHeight
            let wrapH = Float(estLines) * Self.bodyLineHeightPt
            return EntrySlot(
                entry: entry,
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
            let fixedH: Float = 14.0 + 8.0 + imgHeight
            let wrapH = Float(estLines) * 16.0
            return EntrySlot(
                entry: entry,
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
                    entry: entry,
                    measuredWidthBucket: -1,
                    height: imgHeight,
                    blocks: [],
                    fixedHeightHint: imgHeight,
                    wrappingAreaHint: 0,
                    isZeroHeight: imgHeight <= 0
                )
            }
            let (fixedH, wrapH) = Self.estimateAssistantHeight(text: entry.text, widthPt: widthPt)
            let totalFixed = fixedH + imgHeight
            return EntrySlot(
                entry: entry,
                measuredWidthBucket: -1,
                height: max(24.0, totalFixed + wrapH),
                blocks: [],
                fixedHeightHint: totalFixed,
                wrappingAreaHint: wrapH * widthPt,
                isZeroHeight: false
            )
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

    /// Single-pass allocation-free UTF-8 height heuristic separating width-invariant code blocks
    /// from wrapping prose/lists so resize scaling stays within ~5–10% even before materialization.
    private static func estimateAssistantHeight(text: String, widthPt: Float) -> (fixed: Float, wrapping: Float) {
        let cpl = max(14, Int(widthPt / 6.9))
        var fixedH: Float = 6.0 // trailing entry gap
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
                if b == 0x60 { // '`'
                    tickRun += 1
                } else if b == 0x20 || b == 0x09 {
                    if tickRun > 0 { atLineStart = false }
                } else {
                    atLineStart = false
                    if tickRun < 3 { sawNonSpace = true }
                }
            } else if tickRun >= 3 {
                // Fence info string like ```swift does not invalidate the fence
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

    private func rebuildLiveTail(partial: String?, maxWidthPt: CGFloat, atlas: CoreTextAtlas) {
        liveTailBlocks.removeAll(keepingCapacity: true)
        liveTailHeight = 0
        guard let partial, !partial.isEmpty else { return }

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
            liveTailBlocks = [MeasuredBlock(
                id: "live-partial-0",
                entryId: "live-partial",
                kind: .paragraph(lines: fallbackLines),
                yOffset: 0,
                height: h,
                bottomSpacing: 12
            )]
            liveTailHeight = h + 12
        } else {
            liveTailBlocks = built.blocks
            liveTailHeight = built.totalHeight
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
    ) -> CachedEntryLayout {
        let isExpanded = (entry.kind == "tool") && expandedToolIds.contains(entry.id)
        let toolOutput: String? = (entry.kind == "tool")
            ? (entry.toolUseId.flatMap { toolOutputsById[$0] } ?? toolOutputsById[entry.id])
            : nil
        let outputHash: UInt64 = (isExpanded && toolOutput != nil) ? Self.fnv1a64(toolOutput!, extra: nil) : 0
        let imageKeysHash: UInt64 = entry.imageKeys.isEmpty
            ? 0
            : Self.fnv1a64(entry.imageKeys.joined(separator: "\u{1f}"), extra: sessionId)

        let parsedKey = ParsedEntryKey(
            sessionId: sessionId,
            entryId: entry.id,
            kind: entry.kind,
            entryTextHash: Self.fnv1a64(entry.text, extra: entry.toolName),
            textLength: entry.text.utf8.count,
            isError: entry.isError,
            isExpanded: isExpanded,
            outputHash: outputHash,
            imageKeysHash: imageKeysHash
        )
        let cacheKey = EntryCacheKey(parsedKey: parsedKey, widthBucketPx: widthBucket)
        if let cached = entryCache[cacheKey] {
            return cached
        }

        // Width-independent parse + syntax tokenization runs ONCE per entry lifetime
        let parsed: ParsedEntry
        if let cachedParsed = parsedEntryCache[parsedKey] {
            parsed = cachedParsed
        } else {
            parsed = Self.parseEntry(
                entry: entry,
                sessionId: sessionId,
                isExpanded: isExpanded,
                toolOutput: toolOutput
            )
            if parsedEntryCache.count >= Self.maxParsedEntries {
                parsedEntryCache.removeAll(keepingCapacity: true)
            }
            parsedEntryCache[parsedKey] = parsed
        }

        let built = buildEntryLayout(
            entryId: entry.id,
            parsed: parsed,
            maxWidthPt: maxWidthPt,
            atlas: atlas
        )
        entryCache[cacheKey] = built
        return built
    }

    private static func parseEntry(
        entry: ChatEntry,
        sessionId: String,
        isExpanded: Bool,
        toolOutput: String?
    ) -> ParsedEntry {
        let body: ParsedEntryBody
        switch entry.kind {
        case "tool":
            body = .tool(rawText: entry.text, toolName: entry.toolName, isExpanded: isExpanded, rawOutput: toolOutput)
        case "user":
            let skip = entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !entry.imageKeys.isEmpty
            body = .user(text: entry.text, skipText: skip)
        case "notice":
            body = .notice(cleanText: MarkdownParser.cleanInlineMarkdown(entry.text), isError: entry.isError)
        case "thinking":
            let firstLine = entry.text
                .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
                .first
                .map(String.init) ?? "Reasoning"
            body = .thinking(cleanText: "Thinking · " + MarkdownParser.cleanInlineMarkdown(firstLine))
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
            case .bullet(let marker, let runs, _):
                items.append(.bullet(marker: marker, runs: runs))
            case .codeBlock(let lang, let rawLines):
                let cappedLines = Array(rawLines.prefix(2000))
                let fullCode = rawLines.joined(separator: "\n")
                let highlighted: [[SyntaxSpan]] = cappedLines.map {
                    DiffSyntaxHighlighter.tokenize(line: $0, fileExtension: lang)
                }
                items.append(.codeBlock(language: lang, lines: cappedLines, fullCode: fullCode, highlighted: highlighted))
            case .thinking(let summary, let lines):
                let labelSrc = summary.isEmpty ? (lines.first ?? "Reasoning") : summary
                items.append(.thinking(cleanText: "Thinking · " + MarkdownParser.cleanInlineMarkdown(labelSrc)))
            }
        }
        return items
    }

    private func buildEntryLayout(
        entryId: String,
        parsed: ParsedEntry,
        maxWidthPt: CGFloat,
        atlas: CoreTextAtlas
    ) -> CachedEntryLayout {
        var blocks: [MeasuredBlock] = []
        var cursorY: Float = 0
        var fixedH: Float = 0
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
        case .tool(let rawText, let toolName, let isExpanded, let rawOutput):
            let line = atlas.truncateSingleLine(
                text: rawText,
                role: .mono,
                sizePt: Self.toolFontSizePt,
                maxWidthPt: max(40, maxWidthPt - 34)
            )
            var outputLines: [String] = []
            var totalH: Float = 28
            fixedH += 28 + 6
            if isExpanded {
                let rawOut = (rawOutput?.isEmpty == false) ? rawOutput! : "(No tool output captured)"
                let wrapped = atlas.wrapLines(
                    text: rawOut,
                    role: .mono,
                    sizePt: 10.5,
                    maxWidthPt: max(48, maxWidthPt - 32),
                    maxLines: 14
                )
                outputLines = wrapped.isEmpty ? [rawOut] : wrapped
                let linesH = Float(outputLines.count) * 15.0
                let drawerH = linesH + 14.0
                totalH = 28 + 4 + drawerH
                fixedH += 4 + 14
                wrappingH += linesH
            }
            appendRelative(
                id: entryId,
                kind: .tool(label: line, toolName: toolName, isExpanded: isExpanded, outputLines: outputLines),
                height: totalH,
                bottomSpacing: 6
            )

        case .user(let text, let skipText):
            if !skipText {
                let wrapped = atlas.wrapLines(
                    text: text,
                    role: .medium,
                    sizePt: Self.userFontSizePt,
                    maxWidthPt: max(40, maxWidthPt - 18),
                    maxLines: 24
                )
                let lines = wrapped.isEmpty ? [text] : wrapped
                let linesH = Float(max(1, lines.count)) * Self.bodyLineHeightPt
                let h = linesH + 18
                let spacing: Float = parsed.imageKeys.isEmpty ? 12 : 8
                fixedH += 18 + spacing
                wrappingH += linesH
                appendRelative(
                    id: entryId,
                    kind: .user(lines: lines),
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

        case .thinking(let clean):
            let truncated = atlas.truncateSingleLine(
                text: clean,
                role: .medium,
                sizePt: Self.noticeFontSizePt,
                maxWidthPt: max(40, maxWidthPt - 24)
            )
            fixedH += 28 + 6
            appendRelative(
                id: entryId,
                kind: .notice(text: truncated, isError: false),
                height: 28,
                bottomSpacing: 6
            )

        case .assistant(let items):
            let asst = buildAssistantLayout(
                entryId: entryId,
                items: items,
                maxWidthPt: maxWidthPt,
                atlas: atlas,
                trailingEntryGap: 6
            )
            blocks = asst.blocks
            cursorY = asst.totalHeight
            fixedH = asst.fixedHeight
            wrappingH = asst.wrappingArea / Float(max(60, maxWidthPt))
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
                let linesH = Float(lines.count) * Float(sz + 6)
                let h = linesH + 6
                let spacing: Float = 4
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
                let spacing: Float = 6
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

            case .bullet(let marker, let runs):
                let lines = Self.wrapRichRuns(
                    runs,
                    maxWidthPt: max(40, maxWidthPt - 18),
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
                    kind: .bullet(marker: marker, lines: lines),
                    yOffset: cursorY,
                    height: h,
                    bottomSpacing: spacing
                ))
                cursorY += h + spacing
                fixedH += 2 + spacing
                wrappingH += linesH

            case .codeBlock(let lang, let lines, let fullCode, let highlighted):
                // Code block height and syntax spans are 100% width-independent; ChatView clips
                // visible code lines cleanly inside the card bounds via GPU scissor.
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
                let h: Float = 28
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
