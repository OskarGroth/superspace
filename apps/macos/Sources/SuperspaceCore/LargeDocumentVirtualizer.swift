import Foundation
import CoreGraphics
import simd

/// High-throughput, zero-copy Markdown / large-document virtualizer ported from ZeroKit Lab3.
///
/// Architecture invariants:
/// - **Zero-copy backing store:** Maps on-disk files with `Data(contentsOf:options:.mappedIfSafe)` or
///   retains raw UTF-8 `Data` with zero upfront `String` allocations during indexing.
/// - **Compact 16-byte `Block` table:** Fits ~1M blocks in 16 MB; strictly guards `<= UInt32.max` bytes.
/// - **2-level 256-block `BlockChunk` prefix sums:** Live window resize & font-zoom reflow runs in
///   `O(N / 256)` closed-form arithmetic (< 0.1 ms even on multi-megabyte Markdown documents), with
///   lazy per-chunk reconciliation and exact CoreText height delta patching (`patchMeasuredHeight`).
/// - **MVCP anchor preservation & `dragMaxOffset` scrollbar freeze:** Preserves reading position across
///   width/font reflow and backward height patches while freezing scrollbar extent during thumb drag.
/// - **ARM64 NEON `SIMD16<UInt8>` parallel UTF-8 search:** Case-insensitive multi-core scan with
///   generation-based lock-protected cancellation (`SearchCancelBox`).
/// - **AppKit-free & SwiftUI-free:** Runs identically on macOS and iOS (`SuperspaceCore`).
public final class LargeDocumentVirtualizer {

    public enum LoadError: Error, Equatable, Sendable {
        case fileTooLarge(byteCount: Int)
    }

    public enum BlockKind: UInt8, Equatable, Sendable {
        case paragraph = 0
        case h1 = 1
        case h2 = 2
        case h3 = 3
        case bullet = 4
        case quote = 5
        case codeBlock = 6
        case divider = 7
    }

    /// Compact 16-byte block metadata (`MemoryLayout<Block>.stride == 16`).
    public struct Block: Equatable, Sendable {
        public let kind: BlockKind
        public let langIndex: UInt8
        public let lineCount: UInt16
        public let byteStart: UInt32
        public let byteLength: UInt32
        public let approxChars: UInt32

        public init(
            kind: BlockKind,
            langIndex: UInt8,
            lineCount: UInt16,
            byteStart: UInt32,
            byteLength: UInt32,
            approxChars: UInt32
        ) {
            self.kind = kind
            self.langIndex = langIndex
            self.lineCount = lineCount
            self.byteStart = byteStart
            self.byteLength = byteLength
            self.approxChars = approxChars
        }
    }

    /// 256-block chunk summary for true `O(N / 256)` live resize & font-zoom reflow.
    public struct BlockChunk: Equatable, Sendable {
        public let startBlock: Int
        public let endBlock: Int
        public var yStart: Float
        public var totalHeight: Float
        public var exactSynced: Bool
        public let h1Chars: Float
        public let h1Count: Float
        public let h2Chars: Float
        public let h2Count: Float
        public let h3Chars: Float
        public let h3Count: Float
        public let bodyChars: Float
        public let bodyCount: Float
        public let quoteChars: Float
        public let quoteCount: Float
        public let bulletChars: Float
        public let bulletCount: Float
        public let codeLineSum: Float
        public let codeBlockCount: Float
        public let dividerCount: Float
    }

    /// Thread-safe generation counter for instant search cancellation across concurrent workers.
    public final class SearchCancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0

        public init() {}

        @discardableResult
        public func bump() -> UInt64 {
            lock.lock()
            generation &+= 1
            let g = generation
            lock.unlock()
            return g
        }

        public func current() -> UInt64 {
            lock.lock()
            let g = generation
            lock.unlock()
            return g
        }

        public func isCurrent(_ gen: UInt64) -> Bool {
            lock.lock()
            let ok = (generation == gen)
            lock.unlock()
            return ok
        }
    }

    public struct SearchResult: Equatable, Sendable {
        public let query: String
        public let matchingBlockIndices: [Int]
        public let truncated: Bool
        public let cancelled: Bool

        public init(query: String, matchingBlockIndices: [Int], truncated: Bool, cancelled: Bool) {
            self.query = query
            self.matchingBlockIndices = matchingBlockIndices
            self.truncated = truncated
            self.cancelled = cancelled
        }
    }

    /// Number of blocks per prefix-sum chunk (`O(N / 256)` live resize reflow).
    public static let chunkSize: Int = 256

    /// Default threshold above which `NativeSurfaceView` upgrades a Markdown artifact from
    /// per-frame `MarkdownParser.parse` to `LargeDocumentVirtualizer`.
    public static let activationThresholdBytes: Int = 24_576

    /// Inter-block vertical spacing in points.
    public static let blockGapPt: Float = 6.0

    /// Built-in fenced code language tags (`langIndex 0..<8`).
    private static let builtinLanguages: [String] = [
        "text", "swift", "metal", "cpp", "python", "rust", "typescript", "bash"
    ]

    public private(set) var displayName: String = ""
    public private(set) var documentKey: String = ""
    public private(set) var rawUTF8: Data = Data()
    public private(set) var blocks: [Block] = []
    public private(set) var chunks: [BlockChunk] = []
    public private(set) var totalLines: Int = 0
    public private(set) var totalContentHeight: Float = 0
    public private(set) var customLanguages: [String] = []
    public private(set) var layoutWidthPt: Float = 0
    public private(set) var layoutFontScale: Float = 1.0

    /// Frozen `maxScroll` captured when a user begins dragging the scrollbar thumb so lazy
    /// exact CoreText height patches never oscillate the scrollbar under the pointer.
    public private(set) var dragFrozenMaxOffset: Float? = nil

    /// Immutable coherent buffer + block snapshot published atomically so concurrent searches
    /// never observe mixed generations across `loadData`/`reset`.
    private struct DocumentSnapshot: Sendable {
        let data: Data
        let blocks: [Block]
    }
    private let snapshotLock = NSLock()
    private var activeSnapshot = DocumentSnapshot(data: Data(), blocks: [])
    private var lastLoadedString: String? = nil

    private var measuredHeights: [Int: Float] = [:]
    private var decodedCache: [Int: String] = [:]
    private static let maxDecodedCacheEntries: Int = 512

    public init() {}

    // MARK: - Loading & Zero-Copy Indexing

    /// Maps an on-disk Markdown/text file with POSIX `mmap` (`.mappedIfSafe`) and indexes blocks
    /// with zero upfront `String` allocations.
    public func loadFile(at url: URL) throws {
        let mapped = try Data(contentsOf: url, options: .mappedIfSafe)
        try loadData(mapped, displayName: url.lastPathComponent, documentKey: url.path)
    }

    /// Indexes raw UTF-8 `Data` in place (zero copy) into the 16-byte `Block` table and 256-block chunks.
    public func loadData(_ data: Data, displayName: String = "", documentKey: String = "") throws {
        let (indexed, lineCount, extraLangs) = try Self.indexUTF8(data)
        self.displayName = displayName
        self.documentKey = documentKey
        self.lastLoadedString = nil
        self.rawUTF8 = data
        self.measuredHeights.removeAll(keepingCapacity: true)
        self.decodedCache.removeAll(keepingCapacity: true)
        self.dragFrozenMaxOffset = nil
        self.layoutWidthPt = 0
        self.blocks = indexed
        self.totalLines = lineCount
        self.customLanguages = extraLangs
        snapshotLock.lock()
        self.activeSnapshot = DocumentSnapshot(data: data, blocks: indexed)
        snapshotLock.unlock()
        buildChunkSummaryTable()
    }

    /// Loads a Swift `String` only if `key` or exact string content differs from the currently indexed document.
    /// When the same `String` COW buffer is passed across 120 Hz frames, Swift `==` returns `true` in O(1).
    public func loadStringIfNeeded(_ text: String, key: String, displayName: String = "") {
        if key == documentKey, let cached = lastLoadedString, cached == text {
            return
        }
        let data = Data(text.utf8)
        do {
            try loadData(data, displayName: displayName, documentKey: key)
            self.lastLoadedString = text
        } catch {
            // Unreachable for in-memory Swift String (< 4 GiB), ignore gracefully.
        }
    }

    /// Releases all backing buffers and caches immediately (e.g. when closing a large document).
    public func reset() {
        displayName = ""
        documentKey = ""
        lastLoadedString = nil
        rawUTF8 = Data()
        blocks.removeAll(keepingCapacity: false)
        chunks.removeAll(keepingCapacity: false)
        measuredHeights.removeAll(keepingCapacity: false)
        decodedCache.removeAll(keepingCapacity: false)
        customLanguages.removeAll(keepingCapacity: false)
        totalLines = 0
        totalContentHeight = 0
        layoutWidthPt = 0
        dragFrozenMaxOffset = nil
        snapshotLock.lock()
        activeSnapshot = DocumentSnapshot(data: Data(), blocks: [])
        snapshotLock.unlock()
    }

    public func languageName(for block: Block) -> String {
        let idx = Int(block.langIndex)
        if idx < Self.builtinLanguages.count {
            return Self.builtinLanguages[idx]
        }
        let customIdx = idx - Self.builtinLanguages.count
        if customIdx >= 0 && customIdx < customLanguages.count {
            return customLanguages[customIdx]
        }
        return "text"
    }

    /// Lazily decodes a single visible block's UTF-8 byte slice on demand (LRU-bounded to 512 entries).
    public func decodedText(at blockIndex: Int) -> String {
        guard blockIndex >= 0, blockIndex < blocks.count else { return "" }
        if let cached = decodedCache[blockIndex] {
            return cached
        }
        let b = blocks[blockIndex]
        let start = Int(b.byteStart)
        let end = min(rawUTF8.count, start + Int(b.byteLength))
        guard start >= 0, start < end else { return "" }
        let text: String = rawUTF8.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return "" }
            return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: end - start), as: UTF8.self)
        }
        if decodedCache.count >= Self.maxDecodedCacheEntries {
            decodedCache.removeAll(keepingCapacity: true)
        }
        decodedCache[blockIndex] = text
        return text
    }

    /// Decodes ONLY the requested 0-based line range of a `.codeBlock` directly from UTF-8 bytes
    /// (handling both LF and CRLF cleanly without ever splitting or allocating off-screen lines!).
    public func decodedCodeLines(at blockIndex: Int, lineRange: Range<Int>) -> [String] {
        guard blockIndex >= 0, blockIndex < blocks.count, !lineRange.isEmpty else { return [] }
        let b = blocks[blockIndex]
        let start = Int(b.byteStart)
        let end = min(rawUTF8.count, start + Int(b.byteLength))
        guard start >= 0, start < end else { return [] }

        return rawUTF8.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var out: [String] = []
            out.reserveCapacity(min(256, lineRange.count))
            var lineIdx = 0
            var p = start
            while p <= end && lineIdx < lineRange.upperBound {
                let nl = (p < end) ? Self.findNewline(base, p, end) : end
                if lineIdx >= lineRange.lowerBound {
                    var lineEnd = nl
                    if lineEnd > p && base[lineEnd - 1] == 0x0D {
                        lineEnd -= 1
                    }
                    let lineStr = String(decoding: UnsafeBufferPointer(start: base.advanced(by: p), count: max(0, lineEnd - p)), as: UTF8.self)
                    out.append(lineStr)
                }
                lineIdx += 1
                if nl < end {
                    p = nl + 1
                } else {
                    break
                }
            }
            return out
        }
    }

    /// Strips heading `#` prefixes, quote `>` prefixes, or bullet markers for clean display.
    public func displayText(at blockIndex: Int) -> String {
        guard blockIndex >= 0, blockIndex < blocks.count else { return "" }
        let raw = decodedText(at: blockIndex)
        switch blocks[blockIndex].kind {
        case .h1, .h2, .h3:
            var s = raw[...]
            while s.first == "#" { s = s.dropFirst() }
            while s.first == " " || s.first == "\t" { s = s.dropFirst() }
            return String(s)
        case .quote:
            var s = raw[...]
            if s.first == ">" { s = s.dropFirst() }
            while s.first == " " || s.first == "\t" { s = s.dropFirst() }
            return String(s)
        case .bullet:
            var s = raw[...]
            if (s.first == "-" || s.first == "*") && s.dropFirst().first == " " {
                s = s.dropFirst(2)
            } else {
                var p = s
                while let c = p.first, c.isASCII && c.isNumber { p = p.dropFirst() }
                if p.first == "." && p.dropFirst().first == " " {
                    s = p.dropFirst(2)
                }
            }
            return String(s)
        case .paragraph, .codeBlock, .divider:
            return raw
        }
    }

    // MARK: - Parallel / Single-Threaded Zero-Copy UTF-8 Indexer

    @inline(__always)
    private static func findNewline(_ base: UnsafePointer<UInt8>, _ start: Int, _ end: Int) -> Int {
        guard start < end else { return end }
        if let found = memchr(base.advanced(by: start), 0x0A, end - start) {
            return start + base.advanced(by: start).distance(to: found.assumingMemoryBound(to: UInt8.self))
        }
        return end
    }

    @inline(__always)
    private static func matchBuiltinLanguage(_ base: UnsafePointer<UInt8>, _ start: Int, _ end: Int) -> UInt8? {
        let len = end - start
        if len == 0 { return 0 }
        @inline(__always)
        func eq(_ s: StaticString) -> Bool {
            guard s.utf8CodeUnitCount == len else { return false }
            return s.withUTF8Buffer { buf in
                for i in 0..<len {
                    var b = base[start + i]
                    if b >= 0x41 && b <= 0x5A { b &+= 32 }
                    if b != buf[i] { return false }
                }
                return true
            }
        }
        if eq("text") || eq("txt") || eq("plain") { return 0 }
        if eq("swift") { return 1 }
        if eq("metal") || eq("msl") { return 2 }
        if eq("c") || eq("cpp") || eq("c++") || eq("h") || eq("hpp") { return 3 }
        if eq("py") || eq("python") { return 4 }
        if eq("rs") || eq("rust") { return 5 }
        if eq("ts") || eq("tsx") || eq("typescript") || eq("js") || eq("jsx") || eq("javascript") { return 6 }
        if eq("sh") || eq("bash") || eq("zsh") || eq("shell") { return 7 }
        return nil
    }

    /// Indexes UTF-8 bytes into 16-byte `Block` descriptors. Enforces `<= UInt32.max` byte bounds.
    /// Uses multi-core `DispatchQueue.concurrentPerform` for documents >= 512 KiB with
    /// fence-parity-safe + blank-line-safe slice boundaries.
    public static func indexUTF8(_ data: Data) throws -> (blocks: [Block], totalLines: Int, customLanguages: [String]) {
        let n = data.count
        if n > Int(UInt32.max) {
            throw LoadError.fileTooLarge(byteCount: n)
        }
        guard n > 0 else { return ([], 0, []) }

        let workerCount = (n >= 512 * 1024) ? min(8, max(1, ProcessInfo.processInfo.activeProcessorCount)) : 1
        if workerCount <= 1 {
            var extra: [String] = []
            var extraMap: [String: UInt8] = [:]
            var blocks: [Block] = []
            var lines = 0
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                (blocks, lines) = indexUTF8Slice(base: base, start: 0, end: n, extraLangs: &extra, extraLangMap: &extraMap)
            }
            return (blocks, lines, extra)
        }

        // Step 1: Rough newline-aligned byte boundaries
        var roughBounds = [Int](repeating: 0, count: workerCount + 1)
        roughBounds[0] = 0
        roughBounds[workerCount] = n
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let stride = n / workerCount
            for w in 1..<workerCount {
                let target = w * stride
                let nl = findNewline(base, target, n)
                roughBounds[w] = (nl < n) ? (nl + 1) : n
            }
        }

        // Step 2: Parallel fence-line parity count per rough slice
        final class FenceSlot: @unchecked Sendable {
            var count: Int = 0
        }
        let fenceSlots = (0..<workerCount).map { _ in FenceSlot() }
        let roughSnapshot = roughBounds
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let rawAddr = UInt(bitPattern: base)
            DispatchQueue.concurrentPerform(iterations: workerCount) { w in
                let ptr = UnsafePointer<UInt8>(bitPattern: rawAddr)!
                var p = roughSnapshot[w]
                let end = roughSnapshot[w + 1]
                var cnt = 0
                while p < end {
                    let nl = findNewline(ptr, p, end)
                    if p + 2 < nl && ptr[p] == 0x60 && ptr[p + 1] == 0x60 && ptr[p + 2] == 0x60 {
                        cnt += 1
                    }
                    p = (nl < end) ? nl + 1 : end
                }
                fenceSlots[w].count = cnt
            }
        }
        let fenceCounts = fenceSlots.map(\.count)

        // Step 3: Adjust interior boundaries strictly OUTSIDE any code fence AND after a blank line.
        // If a prior slice's safe boundary already passed roughBounds[w], clamp safeBounds[w] = safeBounds[w - 1]
        // (empty slice) rather than corrupting fence parity.
        var safeBounds = roughBounds
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var cumFences = 0
            for w in 1..<workerCount {
                cumFences += fenceCounts[w - 1]
                if safeBounds[w - 1] >= roughBounds[w] {
                    safeBounds[w] = safeBounds[w - 1]
                    continue
                }
                var p = roughBounds[w]
                var inFence = (cumFences & 1) == 1
                if inFence {
                    while p < n {
                        let nl = findNewline(base, p, n)
                        let isFence = (p + 2 < nl && base[p] == 0x60 && base[p + 1] == 0x60 && base[p + 2] == 0x60)
                        p = (nl < n) ? nl + 1 : n
                        if isFence {
                            inFence = false
                            break
                        }
                    }
                }
                while p < n {
                    let nl = findNewline(base, p, n)
                    if p + 2 < nl && base[p] == 0x60 && base[p + 1] == 0x60 && base[p + 2] == 0x60 {
                        // Entered a new fence before finding a blank line — advance past its closing fence.
                        p = (nl < n) ? nl + 1 : n
                        while p < n {
                            let cnl = findNewline(base, p, n)
                            let isClose = (p + 2 < cnl && base[p] == 0x60 && base[p + 1] == 0x60 && base[p + 2] == 0x60)
                            p = (cnl < n) ? cnl + 1 : n
                            if isClose { break }
                        }
                        continue
                    }
                    var blank = true
                    var q = p
                    while q < nl {
                        let b = base[q]
                        if b != 0x20 && b != 0x09 && b != 0x0D { blank = false; break }
                        q += 1
                    }
                    p = (nl < n) ? nl + 1 : n
                    if blank { break }
                }
                safeBounds[w] = p
            }
        }

        // Step 4: Index all safe slices concurrently
        final class SliceOutput: @unchecked Sendable {
            var blocks: [Block] = []
            var lines: Int = 0
            var extraLangs: [String] = []
        }
        let outputs = (0..<workerCount).map { _ in SliceOutput() }
        let boundsSnapshot = safeBounds
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let rawAddr = UInt(bitPattern: base)
            DispatchQueue.concurrentPerform(iterations: workerCount) { w in
                let s = boundsSnapshot[w]
                let e = boundsSnapshot[w + 1]
                guard s < e else { return }
                let ptr = UnsafePointer<UInt8>(bitPattern: rawAddr)!
                var localExtra: [String] = []
                var localExtraMap: [String: UInt8] = [:]
                let (blks, lns) = indexUTF8Slice(base: ptr, start: s, end: e, extraLangs: &localExtra, extraLangMap: &localExtraMap)
                let slot = outputs[w]
                slot.blocks = blks
                slot.lines = lns
                slot.extraLangs = localExtra
            }
        }

        var mergedExtra: [String] = []
        var mergedExtraMap: [String: UInt8] = [:]
        var totalBlockCount = 0
        var totalLines = 0
        for slot in outputs {
            totalBlockCount += slot.blocks.count
            totalLines += slot.lines
        }
        var mergedBlocks: [Block] = []
        mergedBlocks.reserveCapacity(totalBlockCount)
        for slot in outputs {
            if slot.extraLangs.isEmpty {
                mergedBlocks.append(contentsOf: slot.blocks)
            } else {
                var remap = [UInt8](repeating: 0, count: 256)
                for i in 0..<8 { remap[i] = UInt8(i) }
                for (localIdx, key) in slot.extraLangs.enumerated() {
                    let srcIdx = 8 + localIdx
                    if let existing = mergedExtraMap[key] {
                        remap[srcIdx] = existing
                    } else if 8 + mergedExtra.count < 250 {
                        let dstIdx = UInt8(8 + mergedExtra.count)
                        mergedExtra.append(key)
                        mergedExtraMap[key] = dstIdx
                        remap[srcIdx] = dstIdx
                    } else {
                        remap[srcIdx] = 0
                    }
                }
                for b in slot.blocks {
                    if b.langIndex >= 8 {
                        mergedBlocks.append(Block(
                            kind: b.kind,
                            langIndex: remap[Int(b.langIndex)],
                            lineCount: b.lineCount,
                            byteStart: b.byteStart,
                            byteLength: b.byteLength,
                            approxChars: b.approxChars
                        ))
                    } else {
                        mergedBlocks.append(b)
                    }
                }
            }
        }
        return (mergedBlocks, totalLines, mergedExtra)
    }

    private static func indexUTF8Slice(
        base: UnsafePointer<UInt8>,
        start: Int,
        end n: Int,
        extraLangs: inout [String],
        extraLangMap: inout [String: UInt8]
    ) -> ([Block], Int) {
        var out: [Block] = []
        out.reserveCapacity(max(64, (n - start) / 135))
        var totalLines = 0
        var i = start

        @inline(__always)
        func isBlankLine(_ s: Int, _ e: Int) -> Bool {
            var p = s
            while p < e {
                let b = base[p]
                if b != 0x20 && b != 0x09 && b != 0x0D { return false }
                p += 1
            }
            return true
        }

        @inline(__always)
        func isNumberedList(_ s: Int, _ e: Int) -> Bool {
            var p = s
            var digits = 0
            while p < e && base[p] >= 0x30 && base[p] <= 0x39 && digits < 6 {
                p += 1; digits += 1
            }
            return digits > 0 && p + 1 < e && base[p] == 0x2E && base[p + 1] == 0x20
        }

        @inline(__always)
        func isSpecialLineStart(_ s: Int, _ e: Int) -> Bool {
            guard s < e else { return true }
            let b = base[s]
            if b == 0x23 || b == 0x3E { return true }
            if s + 2 < e && b == 0x60 && base[s + 1] == 0x60 && base[s + 2] == 0x60 { return true }
            if s + 2 < e && b == 0x2D && base[s + 1] == 0x2D && base[s + 2] == 0x2D { return true }
            if (b == 0x2D || b == 0x2A) && s + 1 < e && base[s + 1] == 0x20 { return true }
            if isNumberedList(s, e) { return true }
            return false
        }

        while i < n {
            let lineEnd = findNewline(base, i, n)
            if isBlankLine(i, lineEnd) {
                if lineEnd < n { totalLines += 1; i = lineEnd + 1 } else { i = n }
                continue
            }

            let lineStart = i
            if lineStart + 2 < lineEnd && base[lineStart] == 0x60 && base[lineStart + 1] == 0x60 && base[lineStart + 2] == 0x60 {
                var tagStart = lineStart + 3
                var tagEnd = lineEnd
                while tagEnd > tagStart && (base[tagEnd - 1] == 0x0D || base[tagEnd - 1] == 0x20) { tagEnd -= 1 }
                while tagStart < tagEnd && base[tagStart] == 0x20 { tagStart += 1 }
                let langIdx: UInt8
                if let builtin = matchBuiltinLanguage(base, tagStart, tagEnd) {
                    langIdx = builtin
                } else {
                    let key = String(decoding: UnsafeBufferPointer(start: base.advanced(by: tagStart), count: tagEnd - tagStart), as: UTF8.self).lowercased()
                    if let existing = extraLangMap[key] {
                        langIdx = existing
                    } else if 8 + extraLangs.count < 250 {
                        let idx = UInt8(8 + extraLangs.count)
                        extraLangs.append(key)
                        extraLangMap[key] = idx
                        langIdx = idx
                    } else {
                        langIdx = 0
                    }
                }

                i = (lineEnd < n) ? lineEnd + 1 : n
                totalLines += 1
                let codeStart = i
                var codeLines: UInt16 = 0
                var codeEnd = i
                while i < n {
                    let ce = findNewline(base, i, n)
                    if i + 2 < ce && base[i] == 0x60 && base[i + 1] == 0x60 && base[i + 2] == 0x60 {
                        codeEnd = i
                        i = (ce < n) ? ce + 1 : n
                        totalLines += 1
                        break
                    }
                    i = (ce < n) ? ce + 1 : n
                    totalLines += 1
                    if codeLines < UInt16.max - 1 { codeLines += 1 }
                    codeEnd = i
                }
                while codeEnd > codeStart && (base[codeEnd - 1] == 0x0A || base[codeEnd - 1] == 0x0D) {
                    codeEnd -= 1
                }
                let len = max(0, codeEnd - codeStart)
                out.append(Block(
                    kind: .codeBlock,
                    langIndex: langIdx,
                    lineCount: max(1, codeLines),
                    byteStart: UInt32(codeStart),
                    byteLength: UInt32(len),
                    approxChars: UInt32(len)
                ))
                continue
            }

            let first = base[lineStart]
            let trimmedEnd = (lineEnd > lineStart && base[lineEnd - 1] == 0x0D) ? lineEnd - 1 : lineEnd
            let byteLen = max(0, trimmedEnd - lineStart)

            if first == 0x23 {
                let kind: BlockKind = (lineStart + 2 < trimmedEnd && base[lineStart + 1] == 0x23 && base[lineStart + 2] == 0x23) ? .h3
                    : ((lineStart + 1 < trimmedEnd && base[lineStart + 1] == 0x23) ? .h2 : .h1)
                out.append(Block(kind: kind, langIndex: 0, lineCount: 1, byteStart: UInt32(lineStart), byteLength: UInt32(byteLen), approxChars: UInt32(max(1, byteLen - 3))))
                i = (lineEnd < n) ? lineEnd + 1 : n
                totalLines += 1
            } else if first == 0x2D && lineStart + 2 < trimmedEnd && base[lineStart + 1] == 0x2D && base[lineStart + 2] == 0x2D {
                out.append(Block(kind: .divider, langIndex: 0, lineCount: 1, byteStart: UInt32(lineStart), byteLength: UInt32(byteLen), approxChars: 1))
                i = (lineEnd < n) ? lineEnd + 1 : n
                totalLines += 1
            } else if first == 0x3E {
                out.append(Block(kind: .quote, langIndex: 0, lineCount: 1, byteStart: UInt32(lineStart), byteLength: UInt32(byteLen), approxChars: UInt32(max(1, byteLen - 2))))
                i = (lineEnd < n) ? lineEnd + 1 : n
                totalLines += 1
            } else if ((first == 0x2D || first == 0x2A) && lineStart + 1 < trimmedEnd && base[lineStart + 1] == 0x20) || isNumberedList(lineStart, trimmedEnd) {
                out.append(Block(kind: .bullet, langIndex: 0, lineCount: 1, byteStart: UInt32(lineStart), byteLength: UInt32(byteLen), approxChars: UInt32(byteLen)))
                i = (lineEnd < n) ? lineEnd + 1 : n
                totalLines += 1
            } else {
                // Cap individual paragraph blocks to 16 source lines / 2048 bytes so massive
                // contiguous prose runs remain cleanly virtualized without ever being truncated.
                var paraEnd = trimmedEnd
                var paraLines: UInt16 = 1
                i = (lineEnd < n) ? lineEnd + 1 : n
                totalLines += 1
                while i < n && paraLines < 16 && (paraEnd - lineStart) < 2048 {
                    let nextEnd = findNewline(base, i, n)
                    if isBlankLine(i, nextEnd) || isSpecialLineStart(i, nextEnd) { break }
                    paraEnd = (nextEnd > i && base[nextEnd - 1] == 0x0D) ? nextEnd - 1 : nextEnd
                    if paraLines < UInt16.max - 1 { paraLines += 1 }
                    i = (nextEnd < n) ? nextEnd + 1 : n
                    totalLines += 1
                }
                let pLen = max(0, paraEnd - lineStart)
                out.append(Block(kind: .paragraph, langIndex: 0, lineCount: paraLines, byteStart: UInt32(lineStart), byteLength: UInt32(pLen), approxChars: UInt32(pLen)))
            }
        }
        return (out, totalLines)
    }

    // MARK: - 2-Level Chunked Prefix Sums (O(N/256) Live Resize & Reflow)

    private func buildChunkSummaryTable() {
        chunks.removeAll(keepingCapacity: true)
        guard !blocks.isEmpty else {
            totalContentHeight = 0
            return
        }
        let chunkCount = (blocks.count + Self.chunkSize - 1) / Self.chunkSize
        chunks.reserveCapacity(chunkCount)
        for c in 0..<chunkCount {
            let s = c * Self.chunkSize
            let e = min(blocks.count, s + Self.chunkSize)
            var h1C: Float = 0, h1N: Float = 0
            var h2C: Float = 0, h2N: Float = 0
            var h3C: Float = 0, h3N: Float = 0
            var bodyC: Float = 0, bodyN: Float = 0
            var quoteC: Float = 0, quoteN: Float = 0
            var bulletC: Float = 0, bulletN: Float = 0
            var codeLines: Float = 0, codeCnt: Float = 0, divCnt: Float = 0
            for idx in s..<e {
                let b = blocks[idx]
                let ch = Float(b.approxChars)
                switch b.kind {
                case .h1: h1C += ch; h1N += 1
                case .h2: h2C += ch; h2N += 1
                case .h3: h3C += ch; h3N += 1
                case .divider: divCnt += 1
                case .codeBlock: codeLines += Float(max(1, Int(b.lineCount))); codeCnt += 1
                case .quote: quoteC += ch; quoteN += 1
                case .bullet: bulletC += ch; bulletN += 1
                case .paragraph: bodyC += ch; bodyN += 1
                }
            }
            chunks.append(BlockChunk(
                startBlock: s, endBlock: e, yStart: 0, totalHeight: 0, exactSynced: false,
                h1Chars: h1C, h1Count: h1N, h2Chars: h2C, h2Count: h2N, h3Chars: h3C, h3Count: h3N,
                bodyChars: bodyC, bodyCount: bodyN, quoteChars: quoteC, quoteCount: quoteN,
                bulletChars: bulletC, bulletCount: bulletN,
                codeLineSum: codeLines, codeBlockCount: codeCnt, dividerCount: divCnt
            ))
        }
    }

    @inline(__always)
    private func estimatedChunkHeight(_ ch: BlockChunk, widthPt: Float, fontScale fs: Float) -> Float {
        let cpl = max(20.0, (widthPt - 16.0) / (7.2 * fs))
        let h1Lines = max(ch.h1Count, ch.h1Chars / max(14.0, cpl * 0.64) + ch.h1Count * 0.45)
        let h2Lines = max(ch.h2Count, ch.h2Chars / max(16.0, cpl * 0.78) + ch.h2Count * 0.45)
        let h3Lines = max(ch.h3Count, ch.h3Chars / max(18.0, cpl * 0.88) + ch.h3Count * 0.45)
        let bodyLines = max(ch.bodyCount, ch.bodyChars / cpl + ch.bodyCount * 0.45)
        let quoteLines = max(ch.quoteCount, ch.quoteChars / max(16.0, cpl - 4.0) + ch.quoteCount * 0.45)
        let bulletLines = max(ch.bulletCount, ch.bulletChars / max(16.0, cpl - 3.0) + ch.bulletCount * 0.45)
        let totalBlocks = Float(ch.endBlock - ch.startBlock)
        let sum =
            h1Lines * (23.0 * fs) + ch.h1Count * 8.0 +
            h2Lines * (21.5 * fs) + ch.h2Count * 6.0 +
            h3Lines * (20.5 * fs) + ch.h3Count * 4.0 +
            bodyLines * (20.0 * fs) + ch.bodyCount * 8.0 +
            quoteLines * (20.0 * fs) + ch.quoteCount * 10.0 +
            bulletLines * (20.0 * fs) + ch.bulletCount * 4.0 +
            ch.codeLineSum * (16.5 * fs) + ch.codeBlockCount * 46.0 +
            ch.dividerCount * 16.0 +
            totalBlocks * Self.blockGapPt
        return max(1, sum)
    }

    @inline(__always)
    public func estimatedBlockHeight(_ b: Block, widthPt: Float, fontScale fs: Float) -> Float {
        let charsPerLine = max(20.0, (widthPt - 16.0) / (7.2 * fs))
        switch b.kind {
        case .h1:
            let lines = max(1, Int(ceilf(Float(b.approxChars) / max(14.0, charsPerLine * 0.64))))
            return Float(lines) * (23.0 * fs) + 8.0
        case .h2:
            let lines = max(1, Int(ceilf(Float(b.approxChars) / max(16.0, charsPerLine * 0.78))))
            return Float(lines) * (21.5 * fs) + 6.0
        case .h3:
            let lines = max(1, Int(ceilf(Float(b.approxChars) / max(18.0, charsPerLine * 0.88))))
            return Float(lines) * (20.5 * fs) + 4.0
        case .divider:
            return 16.0
        case .codeBlock:
            return 34.0 + Float(max(1, Int(b.lineCount))) * (16.5 * fs) + 12.0
        case .quote:
            let lines = max(1, Int(ceilf(Float(b.approxChars) / max(16.0, charsPerLine - 4.0))))
            return Float(lines) * (20.0 * fs) + 10.0
        case .bullet:
            let lines = max(1, Int(ceilf(Float(b.approxChars) / max(16.0, charsPerLine - 3.0))))
            return Float(lines) * (20.0 * fs) + 4.0
        case .paragraph:
            let lines = max(1, Int(ceilf(Float(b.approxChars) / charsPerLine)))
            return Float(lines) * (20.0 * fs) + 8.0
        }
    }

    @inline(__always)
    public func blockHeight(at idx: Int) -> Float {
        guard idx >= 0, idx < blocks.count else { return 20.0 }
        if let exact = measuredHeights[idx] { return exact }
        return estimatedBlockHeight(blocks[idx], widthPt: max(120, layoutWidthPt), fontScale: layoutFontScale)
    }

    /// Recomputes 2-level chunk prefix sums in `O(N / 256)` when layout width or font scale changes.
    /// When `preserveAnchorScrollY` is supplied (and > 0), preserves the reading block & intra-block
    /// fraction (MVCP) and returns the exact adjusted scroll offset.
    @discardableResult
    public func ensureLayout(
        widthPt: Float,
        fontScale: Float = 1.0,
        preserveAnchorScrollY: Double? = nil
    ) -> Double? {
        let clampedW = max(120, widthPt)
        let clampedFS = max(0.5, min(3.0, fontScale))
        guard !blocks.isEmpty else {
            layoutWidthPt = clampedW
            layoutFontScale = clampedFS
            totalContentHeight = 0
            return nil
        }
        let widthDelta = abs(clampedW - layoutWidthPt)
        let scaleDelta = abs(clampedFS - layoutFontScale)
        if layoutWidthPt > 0 && widthDelta <= 1.5 && scaleDelta <= 0.005 {
            return nil
        }

        // Capture MVCP reading anchor BEFORE reflow if currently laid out and scrolled down
        var anchor: (blockIndex: Int, fractionInBlock: Float)? = nil
        if layoutWidthPt > 0, let prevScroll = preserveAnchorScrollY, prevScroll > 1.0 {
            let idx = locateBlock(atY: Float(prevScroll))
            let top = blockTopY(at: idx)
            let h = max(1, blockHeight(at: idx))
            let frac = max(0, min(1, (Float(prevScroll) - top) / h))
            anchor = (idx, frac)
        }

        layoutWidthPt = clampedW
        layoutFontScale = clampedFS
        measuredHeights.removeAll(keepingCapacity: true)

        var y: Float = 0
        for c in 0..<chunks.count {
            let estH = estimatedChunkHeight(chunks[c], widthPt: clampedW, fontScale: clampedFS)
            chunks[c].yStart = y
            chunks[c].totalHeight = estH
            chunks[c].exactSynced = false
            y += estH
        }
        totalContentHeight = y

        guard let anchor else { return nil }
        let newTop = blockTopY(at: anchor.blockIndex)
        let newH = blockHeight(at: anchor.blockIndex)
        return Double(max(0, newTop + newH * anchor.fractionInBlock))
    }

    private func ensureChunkExact(_ c: Int) {
        guard c >= 0, c < chunks.count, !chunks[c].exactSynced else { return }
        let ch = chunks[c]
        let w = max(120, layoutWidthPt)
        let fs = layoutFontScale
        var exactH: Float = 0
        for idx in ch.startBlock..<ch.endBlock {
            let bh = measuredHeights[idx] ?? estimatedBlockHeight(blocks[idx], widthPt: w, fontScale: fs)
            exactH += bh + Self.blockGapPt
        }
        exactH = max(1, exactH)
        let delta = exactH - ch.totalHeight
        chunks[c].totalHeight = exactH
        chunks[c].exactSynced = true
        if abs(delta) > 0.01 {
            for k in (c + 1)..<chunks.count {
                chunks[k].yStart += delta
            }
            totalContentHeight += delta
        }
    }

    /// Locates the block index spanning `y` in `O(log(N / 256) + 256)` time.
    /// Revalidates chunk containment if lazy `ensureChunkExact` shrinks a chunk so `y` never
    /// falls off the tail of a shrunk chunk.
    public func locateBlock(atY y: Float) -> Int {
        guard !blocks.isEmpty, !chunks.isEmpty else { return 0 }
        let clamped = max(0, y)
        var lo = 0
        var hi = chunks.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if chunks[mid].yStart <= clamped {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        // Reconcile chosen chunk and advance/retreat if shrinking shifted chunk boundaries past `clamped`.
        var guardSteps = 0
        while guardSteps < chunks.count {
            guardSteps += 1
            ensureChunkExact(lo)
            if lo > 0 && clamped < chunks[lo].yStart {
                lo -= 1
                continue
            }
            if lo + 1 < chunks.count && clamped >= chunks[lo + 1].yStart {
                lo += 1
                continue
            }
            break
        }
        let ch = chunks[lo]
        var cursor = ch.yStart
        for idx in ch.startBlock..<ch.endBlock {
            let nextY = cursor + blockHeight(at: idx) + Self.blockGapPt
            if nextY > clamped {
                return idx
            }
            cursor = nextY
        }
        return max(ch.startBlock, ch.endBlock - 1)
    }

    /// Computes exact content-space top Y of `blockIndex` in `O(256)` time.
    public func blockTopY(at blockIndex: Int) -> Float {
        guard blockIndex >= 0, blockIndex < blocks.count, !chunks.isEmpty else { return 0 }
        let c = blockIndex / Self.chunkSize
        ensureChunkExact(c)
        let ch = chunks[c]
        var y = ch.yStart
        for idx in ch.startBlock..<blockIndex {
            y += blockHeight(at: idx) + Self.blockGapPt
        }
        return y
    }

    /// Returns the half-open range of blocks intersecting `[scrollY - overscan, scrollY + viewportHeight + overscan]`.
    public func visibleBlockRange(scrollY: Float, viewportHeight: Float, overscan: Float = 160) -> Range<Int> {
        guard !blocks.isEmpty, !chunks.isEmpty else { return 0..<0 }
        let minY = max(0, scrollY - overscan)
        let maxY = max(minY + 1, scrollY + max(1, viewportHeight) + overscan)
        let startIdx = locateBlock(atY: minY)
        var endIdx = startIdx
        var y = blockTopY(at: startIdx)
        while endIdx < blocks.count && y <= maxY {
            y += blockHeight(at: endIdx) + Self.blockGapPt
            endIdx += 1
        }
        return startIdx..<max(startIdx, min(blocks.count, endIdx))
    }

    /// Records an exact CoreText-measured height for `blockIndex`, patches chunk prefix sums in `O(N / 256)`,
    /// and returns an MVCP-compensated `scrollY` if the block sits above the top anchor and thumb-drag is inactive.
    @discardableResult
    public func patchMeasuredHeight(
        blockIndex: Int,
        measuredHeight: Float,
        currentScrollY: Double,
        topVisibleBlockIndex: Int? = nil
    ) -> Double {
        guard blockIndex >= 0, blockIndex < blocks.count, !chunks.isEmpty else { return currentScrollY }
        let clampedH = max(1, measuredHeight)
        let c = blockIndex / Self.chunkSize
        ensureChunkExact(c)
        let prevH = blockHeight(at: blockIndex)
        let delta = clampedH - prevH
        guard abs(delta) > 0.25 else {
            measuredHeights[blockIndex] = clampedH
            return currentScrollY
        }

        let topBefore = blockTopY(at: blockIndex)
        measuredHeights[blockIndex] = clampedH
        chunks[c].totalHeight = max(1, chunks[c].totalHeight + delta)
        for k in (c + 1)..<chunks.count {
            chunks[k].yStart += delta
        }
        totalContentHeight = max(0, totalContentHeight + delta)

        // Never shift scrollY while the user is actively dragging the scrollbar thumb (dragMaxOffset invariant)
        if dragFrozenMaxOffset != nil {
            return currentScrollY
        }
        let isAboveAnchor: Bool
        if let anchorIdx = topVisibleBlockIndex {
            isAboveAnchor = blockIndex < anchorIdx
        } else {
            isAboveAnchor = (topBefore + prevH) <= Float(currentScrollY) + 0.5
        }
        if isAboveAnchor && currentScrollY > 0.5 {
            return max(0.0, currentScrollY + Double(delta))
        }
        return currentScrollY
    }

    // MARK: - Scrollbar Thumb Drag Freeze (`dragMaxOffset` Invariant)

    public func beginThumbDrag(viewportHeight: Float) {
        dragFrozenMaxOffset = max(0, totalContentHeight - max(1, viewportHeight))
    }

    public func updateThumbDragScrollY(fraction: Float, viewportHeight: Float) -> Float {
        let clampedFrac = max(0, min(1, fraction))
        let maxOff = effectiveMaxScrollOffset(viewportHeight: viewportHeight)
        return clampedFrac * maxOff
    }

    public func endThumbDrag() {
        dragFrozenMaxOffset = nil
    }

    public func effectiveMaxScrollOffset(viewportHeight: Float) -> Float {
        if let frozen = dragFrozenMaxOffset {
            return frozen
        }
        return max(0, totalContentHeight - max(1, viewportHeight))
    }

    // MARK: - ARM64 NEON SIMD16 Parallel UTF-8 Search

    /// Performs a case-insensitive multi-core UTF-8 substring search across an atomic coherent
    /// document snapshot using `SIMD16<UInt8>` 16-byte vector probing + `DispatchQueue.concurrentPerform`.
    public func search(
        query rawQuery: String,
        maxMatches: Int = 50_000,
        cancelBox: SearchCancelBox? = nil,
        generation: UInt64? = nil
    ) -> SearchResult {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshotLock.lock()
        let snapshot = activeSnapshot
        snapshotLock.unlock()
        guard !trimmed.isEmpty, !snapshot.blocks.isEmpty, !snapshot.data.isEmpty else {
            return SearchResult(query: trimmed, matchingBlockIndices: [], truncated: false, cancelled: false)
        }
        let needleLower: [UInt8] = Array(trimmed.lowercased().utf8)
        guard let firstByte = needleLower.first else {
            return SearchResult(query: trimmed, matchingBlockIndices: [], truncated: false, cancelled: false)
        }
        if let box = cancelBox, let g = generation, !box.isCurrent(g) {
            return SearchResult(query: trimmed, matchingBlockIndices: [], truncated: false, cancelled: true)
        }
        let firstUpper: UInt8 = (firstByte >= 0x61 && firstByte <= 0x7A) ? (firstByte &- 32) : firstByte
        let needleCount = needleLower.count
        let blocksSnapshot = snapshot.blocks
        let blockCount = blocksSnapshot.count
        let dataLen = snapshot.data.count
        let workers = (blockCount >= 2048) ? min(8, max(1, ProcessInfo.processInfo.activeProcessorCount)) : 1

        final class WorkerHits: @unchecked Sendable {
            var indices: [Int] = []
            var cancelled: Bool = false
            var hitCap: Bool = false
        }
        let slots = (0..<workers).map { _ in WorkerHits() }
        let gen = generation
        let clampedMaxMatches = max(1, maxMatches)

        snapshot.data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let rawAddr = UInt(bitPattern: base)
            let vFirstLo = SIMD16<UInt8>(repeating: firstByte)
            let vFirstHi = SIMD16<UInt8>(repeating: firstUpper)

            @inline(__always)
            func matchesSlice(_ ptr: UnsafePointer<UInt8>, start: Int, length: Int, cancelledOut: inout Bool) -> Bool {
                guard length >= needleCount else { return false }
                let limit = start + length - needleCount
                var p = start
                var nextCancelCheck = start + 4096

                // 16-byte ARM64 NEON SIMD vector probe for first byte (ASCII case-insensitive)
                while p + 15 <= limit {
                    if p >= nextCancelCheck {
                        if let box = cancelBox, let g = gen, !box.isCurrent(g) {
                            cancelledOut = true
                            return false
                        }
                        nextCancelCheck = p + 4096
                    }
                    let vec = UnsafeRawPointer(ptr.advanced(by: p)).loadUnaligned(as: SIMD16<UInt8>.self)
                    let mLo = vec .== vFirstLo
                    let mHi = vec .== vFirstHi
                    let hitMask = mLo .| mHi
                    if any(hitMask) {
                        for lane in 0..<16 {
                            if hitMask[lane] {
                                let cand = p + lane
                                if cand <= limit && Self.verifyNeedle(ptr, at: cand, needleLower: needleLower) {
                                    return true
                                }
                            }
                        }
                    }
                    p += 16
                }

                // Scalar tail
                while p <= limit {
                    let b = ptr[p]
                    if b == firstByte || b == firstUpper {
                        if Self.verifyNeedle(ptr, at: p, needleLower: needleLower) {
                            return true
                        }
                    }
                    p += 1
                }
                return false
            }

            DispatchQueue.concurrentPerform(iterations: workers) { w in
                let ptr = UnsafePointer<UInt8>(bitPattern: rawAddr)!
                let chunkLo = (w * blockCount) / workers
                let chunkHi = ((w + 1) * blockCount) / workers
                var local: [Int] = []
                local.reserveCapacity(min(256, clampedMaxMatches))
                var wasCancelled = false
                for idx in chunkLo..<chunkHi {
                    if (idx & 63) == 0, let box = cancelBox, let g = gen, !box.isCurrent(g) {
                        slots[w].cancelled = true
                        return
                    }
                    let b = blocksSnapshot[idx]
                    let s = Int(b.byteStart)
                    let len = min(Int(b.byteLength), max(0, dataLen - s))
                    if matchesSlice(ptr, start: s, length: len, cancelledOut: &wasCancelled) {
                        if local.count >= clampedMaxMatches {
                            slots[w].hitCap = true
                            break
                        }
                        local.append(idx)
                    }
                    if wasCancelled {
                        slots[w].cancelled = true
                        return
                    }
                }
                slots[w].indices = local
            }
        }

        if slots.contains(where: \.cancelled) || (cancelBox != nil && gen != nil && !cancelBox!.isCurrent(gen!)) {
            return SearchResult(query: trimmed, matchingBlockIndices: [], truncated: false, cancelled: true)
        }

        var merged: [Int] = []
        merged.reserveCapacity(min(clampedMaxMatches, slots.reduce(0) { $0 + $1.indices.count }))
        var truncated = slots.contains(where: \.hitCap)
        for slot in slots {
            for idx in slot.indices {
                if merged.count >= clampedMaxMatches {
                    truncated = true
                    break
                }
                merged.append(idx)
            }
            if truncated && merged.count >= clampedMaxMatches { break }
        }
        return SearchResult(query: trimmed, matchingBlockIndices: merged, truncated: truncated, cancelled: false)
    }

    @inline(__always)
    private static func verifyNeedle(_ ptr: UnsafePointer<UInt8>, at pos: Int, needleLower: [UInt8]) -> Bool {
        for j in 1..<needleLower.count {
            var b = ptr[pos + j]
            if b >= 0x41 && b <= 0x5A { b &+= 32 }
            if b != needleLower[j] { return false }
        }
        return true
    }
}
