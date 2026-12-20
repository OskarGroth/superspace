import Foundation
import CoreText
import CoreGraphics
import Metal
import simd

public enum FontRole: Hashable, Sendable {
    case regular
    case medium
    case semibold
    case bold
    case italic
    case mono
    case monoMedium
}

/// Semantics of the line break at the end of a wrapped visual line, captured at layout time
/// so copying soft-wrapped prose preserves natural flowing text while keeping explicit newlines,
/// code blocks, lists, and unspaced long-token wraps exact.
public enum LineJoinSeparator: Equatable, Sendable {
    case newline
    case empty
    case text(String)

    public static let space: LineJoinSeparator = .text(" ")

    public var separatorString: String {
        switch self {
        case .newline: return "\n"
        case .empty: return ""
        case .text(let s): return s
        }
    }
}

/// One wrapped plain-text line paired with its exact trailing join separator.
public struct WrappedPlainLine: Equatable, Sendable {
    public let text: String
    public let trailingJoin: LineJoinSeparator

    public init(text: String, trailingJoin: LineJoinSeparator = .newline) {
        self.text = text
        self.trailingJoin = trailingJoin
    }
}

public struct TextKey: Hashable {
    public let text: String
    public let role: FontRole
    public let sizeTenths: Int
    public let scaleTenths: Int
}

public struct AtlasEntry {
    public let u0: Float
    public let v0: Float
    public let u1: Float
    public let v1: Float
    public let widthPt: Float
    public let heightPt: Float
    public let baselinePt: Float
}

public struct GlyphKey: Hashable {
    public let fontId: UInt32
    public let sizeTenths: Int
    public let scaleTenths: Int
    public let glyph: CGGlyph
}

public struct GlyphEntry {
    public let u0: Float
    public let v0: Float
    public let u1: Float
    public let v1: Float
    public let offsetXPt: Float
    public let offsetYPt: Float
    public let widthPt: Float
    public let heightPt: Float
    public let isColorEmoji: Bool
}

/// Zero-allocation UTF-16-exact string key: canonically equivalent strings with different
/// UTF-16 code units (e.g. precomposed "éXYZ" vs decomposed "e\u{0301}XYZ") NEVER alias.
internal struct UTF16ExactStringKey: Hashable {
    let text: String
    let utf16Hash: UInt64
    let utf16Count: Int

    init(_ text: String) {
        self.text = text
        let (h, cnt) = Self.hashUTF16(text)
        self.utf16Hash = h
        self.utf16Count = cnt
    }

    @inline(__always)
    static func hashUTF16(_ text: String) -> (hash: UInt64, count: Int) {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        // Contiguous ASCII fast path (every UTF-8 byte < 0x80 is an identical UTF-16 code unit).
        let asciiResult: (UInt64, Int)? = text.utf8.withContiguousStorageIfAvailable { buf in
            var h: UInt64 = 0xcbf29ce484222325
            let n = buf.count
            for i in 0..<n {
                let b = buf[i]
                if b >= 0x80 {
                    return nil
                }
                h ^= UInt64(b)
                h = h &* prime
            }
            return (h, n)
        } ?? nil
        if let fast = asciiResult {
            return fast
        }
        var count = 0
        for unit in text.utf16 {
            hash ^= UInt64(unit)
            hash = hash &* prime
            count += 1
        }
        return (hash, count)
    }

    static func == (lhs: UTF16ExactStringKey, rhs: UTF16ExactStringKey) -> Bool {
        guard lhs.utf16Count == rhs.utf16Count, lhs.utf16Hash == rhs.utf16Hash else {
            return false
        }
        return lhs.text.utf16.elementsEqual(rhs.text.utf16)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(utf16Hash)
        hasher.combine(utf16Count)
    }
}

/// Retina-crisp CoreText shaped `(CTFont, CGGlyph)` glyph-ID atlas backed by a single 2048x2048 RGBA8 Metal texture.
/// Rasterizes each unique `(font, glyph, size, scale)` ONCE (SF Pro, SF Mono, Apple Color Emoji, CJK fallback)
/// so 80 tok/s LLM streaming, 120Hz animations, and fast terminal output reuse glyphs with zero atlas churn.
public final class CoreTextAtlas {
    public let device: MTLDevice
    public private(set) var texture: MTLTexture
    public let atlasWidth: Int = 2048
    public let atlasHeight: Int = 2048

    private struct CachedFontMeta {
        let font: CTFont // retained so pointer key can never be recycled
        let fontId: UInt32
        let sizeTenths: Int
        let isColorEmoji: Bool
    }
    private var fontMetaByPtr: [UInt: CachedFontMeta] = [:]
    private var fontIdByName: [String: UInt32] = [:]
    private var nextFontId: UInt32 = 1

    private var entries: [TextKey: AtlasEntry] = [:]
    private var glyphEntries: [GlyphKey: GlyphEntry] = [:]
    private var fontCache: [FontCacheKey: CTFont] = [:]
    private var wrapCache: [WrapCacheKey: CachedWrap] = [:]
    private var lineCache: [LineCacheKey: CachedLine] = [:]
    private var truncateCache: [TruncateCacheKey: CachedTruncate] = [:]
    private var cacheTick: UInt64 = 0

    public static let maxLineCacheEntries: Int = 2048
    public static let maxWrapCacheEntries: Int = 1024
    public static let maxTruncateCacheEntries: Int = 2048
    public static let maxBakedQuadsPerLine: Int = 256
    public static let maxTotalBakedQuads: Int = 32_768
    private var totalBakedQuadCount: Int = 0

    private let deviceRGBColorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
    private let whiteCGColor: CGColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

    private var cursorX: Int = 2
    private var cursorY: Int = 2
    private var shelfHeight: Int = 0
    private var scratchBytes: [UInt8] = []
    private var glyphScratch: [CGGlyph] = []
    private var posScratch: [CGPoint] = []
    public private(set) var resetCount: UInt64 = 0
    private var isMarkedVolatile: Bool = false
    public private(set) var volatilePurgeRecoveries: Int = 0
    public var isIdlePurgeable: Bool { isMarkedVolatile }

    public var cachedGlyphCount: Int { glyphEntries.count }
    public var cachedLineCount: Int { lineCache.count }
    public var cachedWrapCount: Int { wrapCache.count }
    public var cachedTruncateCount: Int { truncateCache.count }
    public var bakedQuadCount: Int { totalBakedQuadCount }

    private struct BakedGlyphQuad {
        let offsetXPt: Float
        let offsetYPt: Float
        let widthPt: Float
        let heightPt: Float
        let u0: Float
        let v0: Float
        let u1: Float
        let v1: Float
        let isColorEmoji: Bool
    }

    private final class CachedLine {
        let line: CTLine
        let ascent: Float
        let width: CGFloat
        var lastUsedTick: UInt64
        var bakedScaleTenths: Int = -1
        var bakedAtlasGeneration: UInt64 = .max
        var bakedQuads: [BakedGlyphQuad] = []
        var bakedRetainedCapacity: Int = 0

        init(line: CTLine, ascent: Float, width: CGFloat, tick: UInt64) {
            self.line = line
            self.ascent = ascent
            self.width = width
            self.lastUsedTick = tick
        }
    }

    private final class CachedWrap {
        let lines: [WrappedPlainLine]
        var lastUsedTick: UInt64

        init(lines: [WrappedPlainLine], tick: UInt64) {
            self.lines = lines
            self.lastUsedTick = tick
        }
    }

    private final class CachedTruncate {
        let result: String
        var lastUsedTick: UInt64

        init(result: String, tick: UInt64) {
            self.result = result
            self.lastUsedTick = tick
        }
    }

    struct FontCacheKey: Hashable {
        let role: FontRole
        let sizeTenths: Int
    }

    /// Zero-allocation UTF-16-exact cache key: canonically equivalent strings with different
    /// UTF-16 code units (e.g. precomposed "éXYZ" vs decomposed "e\u{0301}XYZ") NEVER alias.
    struct LineCacheKey: Hashable {
        let textKey: UTF16ExactStringKey
        let role: FontRole
        let sizeTenths: Int

        init(text: String, role: FontRole, sizeTenths: Int) {
            self.textKey = UTF16ExactStringKey(text)
            self.role = role
            self.sizeTenths = sizeTenths
        }
    }

    struct WrapCacheKey: Hashable {
        let textKey: UTF16ExactStringKey
        let role: FontRole
        let sizeTenths: Int
        let maxWidthInt: Int
        let maxLines: Int
        let ellipsisOnTruncate: Bool
    }

    struct TruncateCacheKey: Hashable {
        let textKey: UTF16ExactStringKey
        let role: FontRole
        let sizeTenths: Int
        let maxWidthBitPattern: UInt64
    }

    private func nextTick() -> UInt64 {
        cacheTick &+= 1
        return cacheTick
    }

    private static func evictOldestQuarter<K: Hashable, V>(
        _ dict: inout [K: V],
        maxEntries: Int,
        tickOf: (V) -> UInt64,
        onEvict: ((V) -> Void)? = nil
    ) {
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
            if let removedVal = dict.removeValue(forKey: k) {
                onEvict?(removedVal)
            }
        }
    }

    private static func makeZeroedTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            fatalError("Failed to create CoreText glyph atlas texture")
        }
        let chunkRows = 128
        let zeros = [UInt8](repeating: 0, count: width * chunkRows * 4)
        var y = 0
        while y < height {
            let h = min(chunkRows, height - y)
            tex.replace(
                region: MTLRegionMake2D(0, y, width, h),
                mipmapLevel: 0,
                withBytes: zeros,
                bytesPerRow: width * 4
            )
            y += h
        }
        return tex
    }

    public init(device: MTLDevice) {
        self.device = device
        self.texture = Self.makeZeroedTexture(device: device, width: atlasWidth, height: atlasHeight)
    }

    /// Marks the atlas texture `.volatile` during extended idle (allowing macOS/iOS to reclaim VRAM
    /// under pressure) and restores `.nonVolatile` on wake. Returns `true` if the OS actually purged
    /// the texture and the atlas was cleanly reset for on-demand re-rasterization.
    @discardableResult
    public func setIdlePurgeable(_ volatile: Bool) -> Bool {
        if volatile {
            guard !isMarkedVolatile else { return false }
            _ = texture.setPurgeableState(.volatile)
            isMarkedVolatile = true
            return false
        } else {
            guard isMarkedVolatile else { return false }
            isMarkedVolatile = false
            let prev = texture.setPurgeableState(.nonVolatile)
            if prev == .empty {
                volatilePurgeRecoveries += 1
                clearAtlas()
                return true
            }
            return false
        }
    }

    /// Call once per frame before scene encoding on both macOS and iOS hosts so volatile atlas pages
    /// are restored to `.nonVolatile` (and cleanly recovered if purged) before any glyph UVs are emitted.
    public func beginFrame() {
        if isMarkedVolatile {
            _ = setIdlePurgeable(false)
        }
    }

    public func clearAtlas() {
        entries.removeAll(keepingCapacity: true)
        glyphEntries.removeAll(keepingCapacity: true)
        for cached in lineCache.values where !cached.bakedQuads.isEmpty || cached.bakedRetainedCapacity > 0 || cached.bakedScaleTenths != -1 {
            cached.bakedQuads.removeAll(keepingCapacity: false)
            cached.bakedRetainedCapacity = 0
            cached.bakedScaleTenths = -1
            cached.bakedAtlasGeneration = .max
        }
        totalBakedQuadCount = 0
        cursorX = 2
        cursorY = 2
        shelfHeight = 0
        resetCount &+= 1
        isMarkedVolatile = false
        // Allocate a fresh MTLTexture so in-flight GPU frames still reading the previous atlas never race
        self.texture = Self.makeZeroedTexture(device: device, width: atlasWidth, height: atlasHeight)
    }

    /// Proactively resets the atlas before frame geometry starts if shelf packing is nearing capacity,
    /// avoiding mid-frame texture swaps and mixed-generation UVs.
    public func resetIfNearlyFull(threshold: Double = 0.80) {
        if cursorY > Int(Double(atlasHeight) * threshold) {
            clearAtlas()
        }
    }

    public func font(role: FontRole, sizePt: CGFloat) -> CTFont {
        let key = FontCacheKey(role: role, sizeTenths: Int((sizePt * 10).rounded()))
        if let existing = fontCache[key] { return existing }

        let baseSystem = CTFontCreateUIFontForLanguage(.system, sizePt, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, sizePt, nil)

        func withWeight(_ base: CTFont, weight: CGFloat) -> CTFont {
            let traits: [CFString: Any] = [kCTFontWeightTrait: weight]
            let attrs: [CFString: Any] = [kCTFontTraitsAttribute: traits]
            let desc = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
            return CTFontCreateCopyWithAttributes(base, sizePt, nil, desc)
        }

        let ct: CTFont
        switch role {
        case .regular:
            ct = withWeight(baseSystem, weight: 0.0)
        case .medium:
            ct = withWeight(baseSystem, weight: 0.23)
        case .semibold:
            ct = withWeight(baseSystem, weight: 0.30)
        case .bold:
            ct = withWeight(baseSystem, weight: 0.40)
        case .italic:
            ct = CTFontCreateCopyWithSymbolicTraits(baseSystem, sizePt, nil, .traitItalic, .traitItalic)
                ?? baseSystem
        case .mono:
            let sfMono = CTFontCreateWithName("SFMono-Regular" as CFString, sizePt, nil)
            let psName = CTFontCopyPostScriptName(sfMono) as String
            if psName.localizedCaseInsensitiveContains("SFMono") {
                ct = sfMono
            } else {
                let fixed = CTFontCreateUIFontForLanguage(.userFixedPitch, sizePt, nil) ?? sfMono
                ct = withWeight(fixed, weight: 0.0)
            }
        case .monoMedium:
            let sfMonoMed = CTFontCreateWithName("SFMono-Medium" as CFString, sizePt, nil)
            let psName = CTFontCopyPostScriptName(sfMonoMed) as String
            if psName.localizedCaseInsensitiveContains("SFMono") {
                ct = sfMonoMed
            } else {
                let fixed = CTFontCreateUIFontForLanguage(.userFixedPitch, sizePt, nil) ?? sfMonoMed
                ct = withWeight(fixed, weight: 0.23)
            }
        }
        fontCache[key] = ct
        return ct
    }

    /// Wraps text cleanly into lines fitting `maxWidthPt`, respecting explicit newlines and word boundaries.
    /// When `ellipsisOnTruncate` is true and content exceeds `maxLines`, the final line is cleanly ellipsized.
    public func wrapLines(
        text: String,
        role: FontRole,
        sizePt: CGFloat,
        maxWidthPt: CGFloat,
        maxLines: Int = 64,
        ellipsisOnTruncate: Bool = false
    ) -> [String] {
        wrapLinesDetailed(
            text: text,
            role: role,
            sizePt: sizePt,
            maxWidthPt: maxWidthPt,
            maxLines: maxLines,
            ellipsisOnTruncate: ellipsisOnTruncate
        ).map(\.text)
    }

    /// Wraps text cleanly into `WrappedPlainLine` values preserving exact soft-wrap vs. hard-newline
    /// join semantics captured at CoreText break time.
    public func wrapLinesDetailed(
        text: String,
        role: FontRole,
        sizePt: CGFloat,
        maxWidthPt: CGFloat,
        maxLines: Int = 64,
        ellipsisOnTruncate: Bool = false
    ) -> [WrappedPlainLine] {
        guard maxLines > 0 else { return [] }
        let cleanMaxW = max(24, Int(maxWidthPt.rounded(.down)))
        let key = WrapCacheKey(
            textKey: UTF16ExactStringKey(text),
            role: role,
            sizeTenths: Int((sizePt * 10).rounded()),
            maxWidthInt: cleanMaxW,
            maxLines: maxLines,
            ellipsisOnTruncate: ellipsisOnTruncate
        )
        if let cached = wrapCache[key] {
            cached.lastUsedTick = nextTick()
            return cached.lines
        }
        if wrapCache.count >= Self.maxWrapCacheEntries {
            Self.evictOldestQuarter(&wrapCache, maxEntries: Self.maxWrapCacheEntries) { $0.lastUsedTick }
        }

        let ctFont = font(role: role, sizePt: sizePt)
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [WrappedPlainLine] = []
        result.reserveCapacity(min(paragraphs.count * 2, maxLines))
        var truncated = false

        for (pIdx, paraSub) in paragraphs.enumerated() {
            if result.count >= maxLines {
                truncated = true
                break
            }
            let para = String(paraSub)
            if para.isEmpty {
                result.append(WrappedPlainLine(text: "", trailingJoin: .newline))
                if result.count >= maxLines && pIdx + 1 < paragraphs.count {
                    truncated = true
                    break
                }
                continue
            }
            let attr = NSAttributedString(
                string: para,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
            )
            let typesetter = CTTypesetterCreateWithAttributedString(attr)
            let nsPara = para as NSString
            let utf16Len = nsPara.length
            var start = 0
            while start < utf16Len && result.count < maxLines {
                var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(cleanMaxW))
                if count <= 0 {
                    count = max(1, CTTypesetterSuggestClusterBreak(typesetter, start, Double(cleanMaxW)))
                }
                let nextStart = min(utf16Len, start + count)
                let nsRange = NSRange(location: start, length: nextStart - start)
                var lineStr = nsPara.substring(with: nsRange)
                let isSoftBreak = nextStart < utf16Len
                let trailingJoin: LineJoinSeparator
                if isSoftBreak {
                    var trailingSpaces = 0
                    while lineStr.hasSuffix(" ") {
                        lineStr.removeLast()
                        trailingSpaces += 1
                    }
                    // Preserve the exact count of trimmed trailing spaces so copying plain text
                    // is invariant to viewport width; unspaced breaks (URL/identifier/CJK) join with "".
                    if trailingSpaces > 0 {
                        trailingJoin = (trailingSpaces == 1) ? .space : .text(String(repeating: " ", count: trailingSpaces))
                    } else {
                        trailingJoin = .empty
                    }
                } else {
                    trailingJoin = .newline
                }
                result.append(WrappedPlainLine(text: lineStr, trailingJoin: trailingJoin))
                start = nextStart
            }
            if start < utf16Len {
                truncated = true
                break
            }
            if result.count >= maxLines && pIdx + 1 < paragraphs.count {
                truncated = true
                break
            }
        }

        if truncated && ellipsisOnTruncate && !result.isEmpty {
            let lastIdx = result.count - 1
            let lastLine = result[lastIdx].text.trimmingCharacters(in: .whitespaces)
            let ellipsisW = measureWidth(text: "…", role: role, sizePt: sizePt)
            let updatedText: String
            if lastLine.isEmpty {
                updatedText = "…"
            } else if measureWidth(text: lastLine, role: role, sizePt: sizePt) + ellipsisW <= CGFloat(cleanMaxW) {
                updatedText = lastLine + "…"
            } else {
                updatedText = truncateSingleLine(text: lastLine + " …", role: role, sizePt: sizePt, maxWidthPt: CGFloat(cleanMaxW))
            }
            result[lastIdx] = WrappedPlainLine(text: updatedText, trailingJoin: .newline)
        }
        wrapCache[key] = CachedWrap(lines: result, tick: nextTick())
        return result
    }

    /// Truncates a single line with "…" to fit `maxWidthPt`.
    public func truncateSingleLine(text: String, role: FontRole, sizePt: CGFloat, maxWidthPt: CGFloat) -> String {
        if text.isEmpty { return "" }
        let key = TruncateCacheKey(
            textKey: UTF16ExactStringKey(text),
            role: role,
            sizeTenths: Int((sizePt * 10).rounded()),
            maxWidthBitPattern: Double(maxWidthPt).bitPattern
        )
        if let cached = truncateCache[key] {
            cached.lastUsedTick = nextTick()
            return cached.result
        }
        let trimmed: String = text.utf8.contains(0x0A)
            ? text.replacingOccurrences(of: "\n", with: " ")
            : text
        let result: String
        if measureWidth(text: trimmed, role: role, sizePt: sizePt) <= maxWidthPt {
            result = trimmed
        } else {
            let ctFont = font(role: role, sizePt: sizePt)
            let ellipsisWidth = measureWidth(text: "…", role: role, sizePt: sizePt)
            let avail = max(12, maxWidthPt - ellipsisWidth)
            let attr = NSAttributedString(
                string: trimmed,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
            )
            let typesetter = CTTypesetterCreateWithAttributedString(attr)
            let count = CTTypesetterSuggestClusterBreak(typesetter, 0, Double(avail))
            if count <= 0 {
                result = "…"
            } else {
                let ns = trimmed as NSString
                let sub = ns.substring(to: min(count, ns.length))
                result = sub.trimmingCharacters(in: .whitespaces) + "…"
            }
        }
        if truncateCache.count >= Self.maxTruncateCacheEntries {
            Self.evictOldestQuarter(&truncateCache, maxEntries: Self.maxTruncateCacheEntries) { $0.lastUsedTick }
        }
        truncateCache[key] = CachedTruncate(result: result, tick: nextTick())
        return result
    }

    /// Splits `text` at the longest cluster boundary fitting within `maxWidthPt`.
    /// Always consumes at least one composed character sequence when `text` is non-empty.
    public func splitPrefixToFit(
        text: String,
        role: FontRole,
        sizePt: CGFloat,
        maxWidthPt: CGFloat
    ) -> (prefix: String, remainder: String) {
        if text.isEmpty { return ("", "") }
        let avail = max(8, maxWidthPt)
        if measureWidth(text: text, role: role, sizePt: sizePt) <= avail {
            return (text, "")
        }
        let ns = text as NSString
        let utf16Len = ns.length
        let ctFont = font(role: role, sizePt: sizePt)
        let attr = NSAttributedString(
            string: text,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
        )
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        var count = CTTypesetterSuggestClusterBreak(typesetter, 0, Double(avail))
        if count <= 0 {
            let firstRange = ns.rangeOfComposedCharacterSequence(at: 0)
            count = max(1, firstRange.length)
        }
        count = min(count, utf16Len)
        let prefix = ns.substring(to: count)
        let remainder = count < utf16Len ? ns.substring(from: count) : ""
        return (prefix, remainder)
    }

    /// Linearly splits a long uninterrupted token into chunks fitting `maxWidthPt` using a single
    /// `CTTypesetter` and UTF-16 cursor (O(L) instead of quadratic suffix slicing/caching).
    public func splitLongTokenIntoChunks(
        text: String,
        role: FontRole,
        sizePt: CGFloat,
        maxWidthPt: CGFloat,
        maxChunks: Int
    ) -> (chunks: [(text: String, widthPt: Float)], truncated: Bool) {
        guard !text.isEmpty, maxChunks > 0 else { return ([], !text.isEmpty) }
        let avail = max(8, maxWidthPt)
        let ns = text as NSString
        let utf16Len = ns.length
        let ctFont = font(role: role, sizePt: sizePt)
        let attr = NSAttributedString(
            string: text,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
        )
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        var chunks: [(text: String, widthPt: Float)] = []
        chunks.reserveCapacity(min(16, maxChunks))

        var start = 0
        while start < utf16Len && chunks.count < maxChunks {
            var count = CTTypesetterSuggestClusterBreak(typesetter, start, Double(avail))
            if count <= 0 {
                let firstRange = ns.rangeOfComposedCharacterSequence(at: start)
                count = max(1, firstRange.length)
            }
            count = min(count, utf16Len - start)
            let range = CFRange(location: start, length: count)
            let ctLine = CTTypesetterCreateLine(typesetter, range)
            let width = Float(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            let chunkStr = ns.substring(with: NSRange(location: start, length: count))
            chunks.append((chunkStr, width))
            start += count
        }
        return (chunks, start < utf16Len)
    }

    /// Linearly wraps a single hard paragraph (containing no `\n`) for an editable `TextEditorLayout`
    /// using a single `CTTypesetter` pass — O(N) with zero prefix `lineCache` pollution, preserving
    /// exact UTF-16 code-unit spans (including trailing whitespace so caret positions never disappear).
    public func wrapEditorParagraph(
        _ paragraph: String,
        role: FontRole,
        sizePt: CGFloat,
        maxWidthPt: CGFloat
    ) -> [(text: String, utf16Length: Int, widthPt: Float)] {
        guard !paragraph.isEmpty else { return [] }
        let avail = max(32.0, Double(maxWidthPt))
        let ctFont = font(role: role, sizePt: sizePt)
        let attr = NSAttributedString(
            string: paragraph,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
        )
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let nsPara = paragraph as NSString
        let utf16Len = nsPara.length
        var result: [(text: String, utf16Length: Int, widthPt: Float)] = []
        var start = 0
        while start < utf16Len {
            var count = CTTypesetterSuggestLineBreak(typesetter, start, avail)
            var reusableLine: CTLine? = nil
            var reusableWidth: Float? = nil
            if count <= 0 {
                count = CTTypesetterSuggestClusterBreak(typesetter, start, avail)
            } else if start + count <= utf16Len {
                let probeLine = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
                let probeW = CTLineGetTypographicBounds(probeLine, nil, nil, nil)
                let nonWsW = probeW - CTLineGetTrailingWhitespaceWidth(probeLine)
                if nonWsW > avail + 0.5 {
                    let clusterCount = CTTypesetterSuggestClusterBreak(typesetter, start, avail)
                    if clusterCount > 0 && clusterCount < count {
                        count = clusterCount
                    } else {
                        reusableLine = probeLine
                        reusableWidth = Float(probeW)
                    }
                } else {
                    reusableLine = probeLine
                    reusableWidth = Float(probeW)
                }
            }
            if count <= 0 {
                let firstRange = nsPara.rangeOfComposedCharacterSequence(at: start)
                count = max(1, firstRange.length)
                reusableLine = nil
                reusableWidth = nil
            }
            let clampedCount = min(count, utf16Len - start)
            if clampedCount != count {
                count = clampedCount
                reusableLine = nil
                reusableWidth = nil
            }
            let width: Float
            if let cachedW = reusableWidth, reusableLine != nil {
                width = cachedW
            } else {
                let ctLine = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
                width = Float(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            }
            let slice = nsPara.substring(with: NSRange(location: start, length: count))
            result.append((text: slice, utf16Length: count, widthPt: width))
            start += count
        }
        return result
    }

    private func cachedLine(text: String, role: FontRole, sizePt: CGFloat) -> CachedLine {
        let key = LineCacheKey(
            text: text,
            role: role,
            sizeTenths: Int((sizePt * 10).rounded())
        )
        if let cached = lineCache[key] {
            cached.lastUsedTick = nextTick()
            return cached
        }
        if lineCache.count >= Self.maxLineCacheEntries {
            Self.evictOldestQuarter(
                &lineCache,
                maxEntries: Self.maxLineCacheEntries,
                tickOf: { $0.lastUsedTick },
                onEvict: { evicted in
                    self.totalBakedQuadCount = max(0, self.totalBakedQuadCount - evicted.bakedRetainedCapacity)
                }
            )
        }
        let ctFont = font(role: role, sizePt: sizePt)
        let attr = NSAttributedString(
            string: text,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
        )
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let built = CachedLine(line: line, ascent: Float(ascent), width: width, tick: nextTick())
        lineCache[key] = built
        return built
    }

    private func cachedCTLine(for text: String, role: FontRole, sizePt: CGFloat) -> CTLine {
        cachedLine(text: text, role: role, sizePt: sizePt).line
    }

    public func measureWidth(text: String, role: FontRole, sizePt: CGFloat) -> CGFloat {
        if text.isEmpty { return 0 }
        return cachedLine(text: text, role: role, sizePt: sizePt).width
    }

    /// Hit-tests a horizontal point offset (relative to the line's origin) and returns the closest UTF-16 code unit index.
    /// Does NOT short-circuit `xPt <= 0 -> 0` so RTL runs (where x=0 is logical end) hit-test accurately.
    public func characterIndex(in text: String, atXPt xPt: CGFloat, role: FontRole, sizePt: CGFloat) -> Int {
        let utf16Len = (text as NSString).length
        guard utf16Len > 0, xPt.isFinite else { return 0 }
        let line = cachedCTLine(for: text, role: role, sizePt: sizePt)
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let clampedX = max(-0.01, min(lineWidth + 0.01, xPt))
        let rawIndex = CTLineGetStringIndexForPosition(line, CGPoint(x: clampedX, y: 0))
        if rawIndex == kCFNotFound {
            return clampedX >= lineWidth ? utf16Len : 0
        }
        return max(0, min(utf16Len, rawIndex))
    }

    /// Returns the horizontal point offset from the line's origin for a given UTF-16 code unit index.
    /// Does NOT short-circuit `index == 0 -> 0` because in RTL runs index 0 sits at the right edge (`lineWidth`).
    public func xOffset(in text: String, atUTF16Index index: Int, role: FontRole, sizePt: CGFloat) -> CGFloat {
        let utf16Len = (text as NSString).length
        guard utf16Len > 0 else { return 0 }
        let clamped = max(0, min(utf16Len, index))
        let line = cachedCTLine(for: text, role: role, sizePt: sizePt)
        let offset = CTLineGetOffsetForStringIndex(line, clamped, nil)
        return max(0, offset)
    }

    /// Measures the exact cell advance width and line height in points for a monospaced terminal grid.
    public func measureMonospaceCell(sizePt: CGFloat) -> (widthPt: CGFloat, heightPt: CGFloat) {
        let ctFont = font(role: .mono, sizePt: sizePt)
        let line = cachedCTLine(for: "M", role: .mono, sizePt: sizePt)
        var lineAscent: CGFloat = 0
        var lineDescent: CGFloat = 0
        var lineLeading: CGFloat = 0
        let advanceWidth = CGFloat(CTLineGetTypographicBounds(line, &lineAscent, &lineDescent, &lineLeading))
        let fontHeight = CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont)
        let lineHeight = lineAscent + lineDescent + lineLeading
        let widthPt = max(1, advanceWidth)
        let heightPt = max(sizePt, ceil(max(fontHeight, lineHeight)))
        return (widthPt: widthPt, heightPt: heightPt)
    }

    // MARK: - Shaped `(CTFont, CGGlyph)` Glyph-ID Atlas

    /// Emits shaped per-glyph textured quads for `text` directly into `verts`.
    /// Each unique `(CTFont, CGGlyph, size, scale)` is rasterized ONCE into the 2048x2048 RGBA8 atlas
    /// (white foreground for monochrome outlines so the shader tints cleanly; full native RGB for Apple Color Emoji).
    /// Matches exact baseline alignment (`baselineY = yPt + ascent`) of the legacy line renderer.
    @discardableResult
    public func appendGlyphQuads(
        text: String,
        xPt: Float,
        yPt: Float,
        role: FontRole,
        sizePt: CGFloat,
        color: SIMD4<Float>,
        clipPx: SIMD4<Float>,
        scale: Float,
        into verts: inout [TextVertexGPU]
    ) -> Float {
        guard !text.isEmpty else { return 0 }
        let cached = cachedLine(text: text, role: role, sizePt: sizePt)
        let advanceW = Float(cached.width)
        guard color.w > 0.004 else { return advanceW }
        let backingScale = CGFloat(scale)
        let scaleTenths = Int((backingScale * 10).rounded())

        if cached.bakedScaleTenths == scaleTenths && cached.bakedAtlasGeneration == resetCount {
            emitBakedQuads(
                cached.bakedQuads,
                xPt: xPt,
                yPt: yPt,
                color: color,
                clipPx: clipPx,
                scale: scale,
                into: &verts
            )
            return advanceW
        }

        let lineGlyphCount = Int(CTLineGetGlyphCount(cached.line))
        let existingBakedCap = cached.bakedRetainedCapacity
        let canBake = lineGlyphCount <= Self.maxBakedQuadsPerLine
            && (totalBakedQuadCount - existingBakedCap + lineGlyphCount) <= Self.maxTotalBakedQuads

        if canBake {
            let quads = bakeGlyphQuads(
                for: cached,
                role: role,
                sizePt: sizePt,
                backingScale: backingScale,
                scaleTenths: scaleTenths
            )
            emitBakedQuads(
                quads,
                xPt: xPt,
                yPt: yPt,
                color: color,
                clipPx: clipPx,
                scale: scale,
                into: &verts
            )
        } else {
            if existingBakedCap > 0 || !cached.bakedQuads.isEmpty {
                totalBakedQuadCount = max(0, totalBakedQuadCount - existingBakedCap)
                cached.bakedQuads.removeAll(keepingCapacity: false)
                cached.bakedRetainedCapacity = 0
            }
            cached.bakedScaleTenths = -1
            cached.bakedAtlasGeneration = .max
            emitGlyphQuadsDirect(
                for: cached,
                xPt: xPt,
                yPt: yPt,
                role: role,
                sizePt: sizePt,
                color: color,
                clipPx: clipPx,
                scale: scale,
                backingScale: backingScale,
                scaleTenths: scaleTenths,
                into: &verts
            )
        }
        return advanceW
    }

    @inline(__always)
    private func growVertsGeometrically(_ verts: inout [TextVertexGPU], adding additionalCount: Int) {
        let needed = verts.count + additionalCount
        if verts.capacity < needed {
            verts.reserveCapacity(max(needed, max(256, verts.capacity * 2)))
        }
    }

    private func emitBakedQuads(
        _ quads: [BakedGlyphQuad],
        xPt: Float,
        yPt: Float,
        color: SIMD4<Float>,
        clipPx: SIMD4<Float>,
        scale: Float,
        into verts: inout [TextVertexGPU]
    ) {
        guard !quads.isEmpty else { return }
        growVertsGeometrically(&verts, adding: quads.count * 6)
        let emojiColor = SIMD4<Float>(-1.0, -1.0, -1.0, color.w)

        for q in quads {
            let x0 = (xPt + q.offsetXPt) * scale
            let y0 = (yPt + q.offsetYPt) * scale
            let x1 = x0 + q.widthPt * scale
            let y1 = y0 + q.heightPt * scale
            let vertColor = q.isColorEmoji ? emojiColor : color

            verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(q.u0, q.v0), color: vertColor, clipRect: clipPx))
            verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(q.u1, q.v0), color: vertColor, clipRect: clipPx))
            verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(q.u0, q.v1), color: vertColor, clipRect: clipPx))

            verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(q.u1, q.v0), color: vertColor, clipRect: clipPx))
            verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(q.u1, q.v1), color: vertColor, clipRect: clipPx))
            verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(q.u0, q.v1), color: vertColor, clipRect: clipPx))
        }
    }

    private func bakeGlyphQuads(
        for cached: CachedLine,
        role: FontRole,
        sizePt: CGFloat,
        backingScale: CGFloat,
        scaleTenths: Int
    ) -> [BakedGlyphQuad] {
        let genBefore = resetCount
        let primaryFont = font(role: role, sizePt: sizePt)
        let ascent = cached.ascent
        let runsArray = CTLineGetGlyphRuns(cached.line)
        let runCount = CFArrayGetCount(runsArray)

        var baked: [BakedGlyphQuad] = []
        if runCount > 0 {
            baked.reserveCapacity(Int(CTLineGetGlyphCount(cached.line)))
        }

        let fontKeyPtr = Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()

        for rIdx in 0..<runCount {
            let run = unsafeBitCast(CFArrayGetValueAtIndex(runsArray, rIdx), to: CTRun.self)
            let glyphCount = CTRunGetGlyphCount(run)
            guard glyphCount > 0 else { continue }

            let runAttrs = CTRunGetAttributes(run)
            let runFont: CTFont
            if let rawVal = CFDictionaryGetValue(runAttrs, fontKeyPtr) {
                runFont = Unmanaged<CTFont>.fromOpaque(rawVal).takeUnretainedValue()
            } else {
                runFont = primaryFont
            }

            let meta = fontMeta(for: runFont)
            let fontId = meta.fontId
            let runSizeTenths = meta.sizeTenths
            let isColorEmoji = meta.isColorEmoji

            let glyphsPtr = CTRunGetGlyphsPtr(run)
            let positionsPtr = CTRunGetPositionsPtr(run)

            if glyphsPtr == nil {
                if glyphScratch.count < glyphCount {
                    glyphScratch = [CGGlyph](repeating: 0, count: max(glyphCount, 128))
                }
                CTRunGetGlyphs(run, CFRangeMake(0, glyphCount), &glyphScratch)
            }
            if positionsPtr == nil {
                if posScratch.count < glyphCount {
                    posScratch = [CGPoint](repeating: .zero, count: max(glyphCount, 128))
                }
                CTRunGetPositions(run, CFRangeMake(0, glyphCount), &posScratch)
            }

            for i in 0..<glyphCount {
                let glyph = glyphsPtr != nil ? glyphsPtr![i] : glyphScratch[i]
                let pos = positionsPtr != nil ? positionsPtr![i] : posScratch[i]

                let key = GlyphKey(
                    fontId: fontId,
                    sizeTenths: runSizeTenths,
                    scaleTenths: scaleTenths,
                    glyph: glyph
                )
                let entry: GlyphEntry
                if let existing = glyphEntries[key] {
                    entry = existing
                } else {
                    entry = rasterizeGlyph(
                        key: key,
                        font: runFont,
                        glyph: glyph,
                        isColorEmoji: isColorEmoji,
                        backingScale: backingScale
                    )
                }

                guard entry.widthPt > 0 && entry.heightPt > 0 else { continue }

                baked.append(BakedGlyphQuad(
                    offsetXPt: Float(pos.x) + entry.offsetXPt,
                    offsetYPt: (ascent - Float(pos.y)) + entry.offsetYPt,
                    widthPt: entry.widthPt,
                    heightPt: entry.heightPt,
                    u0: entry.u0,
                    v0: entry.v0,
                    u1: entry.u1,
                    v1: entry.v1,
                    isColorEmoji: entry.isColorEmoji
                ))
            }
        }

        let oldCap = cached.bakedRetainedCapacity
        if resetCount == genBefore {
            // Compact sparse buffers (e.g. lines heavy with whitespace glyphs) with a fresh tight allocation
            // (`Array(baked)` shares CoW storage and retains the large capacity!).
            let compactBaked: [BakedGlyphQuad]
            if baked.capacity > baked.count + 8 {
                var tight: [BakedGlyphQuad] = []
                tight.reserveCapacity(baked.count)
                tight.append(contentsOf: baked)
                compactBaked = tight
            } else {
                compactBaked = baked
            }
            let retainedCap = max(compactBaked.count, compactBaked.capacity)
            cached.bakedQuads = compactBaked
            cached.bakedRetainedCapacity = retainedCap
            cached.bakedScaleTenths = scaleTenths
            cached.bakedAtlasGeneration = resetCount
            totalBakedQuadCount = max(0, totalBakedQuadCount - oldCap) + retainedCap
            return compactBaked
        } else {
            // An emergency mid-line atlas reset occurred; drop stale quads and force re-bake on the fresh rebuild pass.
            totalBakedQuadCount = max(0, totalBakedQuadCount - oldCap)
            cached.bakedQuads.removeAll(keepingCapacity: false)
            cached.bakedRetainedCapacity = 0
            cached.bakedScaleTenths = -1
            cached.bakedAtlasGeneration = .max
            return baked
        }
    }

    private func emitGlyphQuadsDirect(
        for cached: CachedLine,
        xPt: Float,
        yPt: Float,
        role: FontRole,
        sizePt: CGFloat,
        color: SIMD4<Float>,
        clipPx: SIMD4<Float>,
        scale: Float,
        backingScale: CGFloat,
        scaleTenths: Int,
        into verts: inout [TextVertexGPU]
    ) {
        let primaryFont = font(role: role, sizePt: sizePt)
        let ascent = cached.ascent
        let runsArray = CTLineGetGlyphRuns(cached.line)
        let runCount = CFArrayGetCount(runsArray)
        guard runCount > 0 else { return }

        let totalGlyphs = Int(CTLineGetGlyphCount(cached.line))
        growVertsGeometrically(&verts, adding: totalGlyphs * 6)
        let emojiColor = SIMD4<Float>(-1.0, -1.0, -1.0, color.w)
        let fontKeyPtr = Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()

        for rIdx in 0..<runCount {
            let run = unsafeBitCast(CFArrayGetValueAtIndex(runsArray, rIdx), to: CTRun.self)
            let glyphCount = CTRunGetGlyphCount(run)
            guard glyphCount > 0 else { continue }

            let runAttrs = CTRunGetAttributes(run)
            let runFont: CTFont
            if let rawVal = CFDictionaryGetValue(runAttrs, fontKeyPtr) {
                runFont = Unmanaged<CTFont>.fromOpaque(rawVal).takeUnretainedValue()
            } else {
                runFont = primaryFont
            }

            let meta = fontMeta(for: runFont)
            let fontId = meta.fontId
            let runSizeTenths = meta.sizeTenths
            let isColorEmoji = meta.isColorEmoji

            let glyphsPtr = CTRunGetGlyphsPtr(run)
            let positionsPtr = CTRunGetPositionsPtr(run)

            if glyphsPtr == nil {
                if glyphScratch.count < glyphCount {
                    glyphScratch = [CGGlyph](repeating: 0, count: max(glyphCount, 128))
                }
                CTRunGetGlyphs(run, CFRangeMake(0, glyphCount), &glyphScratch)
            }
            if positionsPtr == nil {
                if posScratch.count < glyphCount {
                    posScratch = [CGPoint](repeating: .zero, count: max(glyphCount, 128))
                }
                CTRunGetPositions(run, CFRangeMake(0, glyphCount), &posScratch)
            }

            for i in 0..<glyphCount {
                let glyph = glyphsPtr != nil ? glyphsPtr![i] : glyphScratch[i]
                let pos = positionsPtr != nil ? positionsPtr![i] : posScratch[i]

                let key = GlyphKey(
                    fontId: fontId,
                    sizeTenths: runSizeTenths,
                    scaleTenths: scaleTenths,
                    glyph: glyph
                )
                let entry: GlyphEntry
                if let existing = glyphEntries[key] {
                    entry = existing
                } else {
                    entry = rasterizeGlyph(
                        key: key,
                        font: runFont,
                        glyph: glyph,
                        isColorEmoji: isColorEmoji,
                        backingScale: backingScale
                    )
                }

                guard entry.widthPt > 0 && entry.heightPt > 0 else { continue }

                let x0 = (xPt + Float(pos.x) + entry.offsetXPt) * scale
                let y0 = (yPt + (ascent - Float(pos.y)) + entry.offsetYPt) * scale
                let x1 = x0 + entry.widthPt * scale
                let y1 = y0 + entry.heightPt * scale
                let vertColor = entry.isColorEmoji ? emojiColor : color

                verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(entry.u0, entry.v0), color: vertColor, clipRect: clipPx))
                verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(entry.u1, entry.v0), color: vertColor, clipRect: clipPx))
                verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(entry.u0, entry.v1), color: vertColor, clipRect: clipPx))

                verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(entry.u1, entry.v0), color: vertColor, clipRect: clipPx))
                verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(entry.u1, entry.v1), color: vertColor, clipRect: clipPx))
                verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(entry.u0, entry.v1), color: vertColor, clipRect: clipPx))
            }
        }
    }

    private func fontMeta(for runFont: CTFont) -> CachedFontMeta {
        let fontPtr = UInt(bitPattern: Unmanaged.passUnretained(runFont).toOpaque())
        if let existing = fontMetaByPtr[fontPtr] {
            return existing
        }
        let psName = CTFontCopyPostScriptName(runFont) as String
        let fid: UInt32
        if let existingId = fontIdByName[psName] {
            fid = existingId
        } else {
            fid = nextFontId
            nextFontId &+= 1
            fontIdByName[psName] = fid
        }
        let created = CachedFontMeta(
            font: runFont,
            fontId: fid,
            sizeTenths: Int((CTFontGetSize(runFont) * 10).rounded()),
            isColorEmoji: CTFontGetSymbolicTraits(runFont).contains(.traitColorGlyphs)
        )
        if fontMetaByPtr.count < 256 {
            fontMetaByPtr[fontPtr] = created
        }
        return created
    }

    private func rasterizeGlyph(
        key: GlyphKey,
        font runFont: CTFont,
        glyph: CGGlyph,
        isColorEmoji: Bool,
        backingScale: CGFloat
    ) -> GlyphEntry {
        if isMarkedVolatile {
            _ = setIdlePurgeable(false)
        }
        var g = glyph
        var bbox = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(runFont, .horizontal, &g, &bbox, 1)

        // Whitespace / zero-ink glyphs (spaces, control chars) cache an empty entry with zero atlas cost
        if bbox.isEmpty || bbox.width <= 0.001 || bbox.height <= 0.001 {
            let empty = GlyphEntry(
                u0: 0, v0: 0, u1: 0, v1: 0,
                offsetXPt: 0, offsetYPt: 0,
                widthPt: 0, heightPt: 0,
                isColorEmoji: isColorEmoji
            )
            glyphEntries[key] = empty
            return empty
        }

        let padPx = 2
        let minXPx = Int(floor(bbox.minX * backingScale)) - padPx
        let maxXPx = Int(ceil(bbox.maxX * backingScale)) + padPx
        let minYPx = Int(floor(bbox.minY * backingScale)) - padPx
        let maxYPx = Int(ceil(bbox.maxY * backingScale)) + padPx

        let pxW = min(atlasWidth - 4, max(2, maxXPx - minXPx))
        let pxH = min(atlasHeight - 4, max(2, maxYPx - minYPx))

        // Shelf packing
        if cursorX + pxW + 2 > atlasWidth {
            cursorX = 2
            cursorY += shelfHeight + 2
            shelfHeight = 0
        }
        if cursorY + pxH + 2 > atlasHeight {
            clearAtlas()
        }

        let slotX = cursorX
        let slotY = cursorY
        cursorX += pxW + 2
        shelfHeight = max(shelfHeight, pxH)

        let bytesPerRow = pxW * 4
        let byteCount = bytesPerRow * pxH
        if scratchBytes.count < byteCount {
            scratchBytes = [UInt8](repeating: 0, count: byteCount)
        } else {
            scratchBytes.withUnsafeMutableBytes { rawBuf in
                if let ptr = rawBuf.baseAddress {
                    memset(ptr, 0, byteCount)
                }
            }
        }

        let colorSpace = deviceRGBColorSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        scratchBytes.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: pxW,
                    height: pxH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(true)
            ctx.setShouldSmoothFonts(false) // Clean grayscale alpha antialiasing for arbitrary glass tinting
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.scaleBy(x: backingScale, y: backingScale)
            ctx.textMatrix = .identity
            ctx.setFillColor(whiteCGColor)

            var drawGlyph = glyph
            var drawPos = CGPoint(
                x: -CGFloat(minXPx) / backingScale,
                y: -CGFloat(minYPx) / backingScale
            )
            CTFontDrawGlyphs(runFont, &drawGlyph, &drawPos, 1, ctx)
        }

        scratchBytes.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(slotX, slotY, pxW, pxH),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: bytesPerRow
            )
        }

        let invScale = 1.0 / Float(backingScale)
        let entry = GlyphEntry(
            u0: Float(slotX) / Float(atlasWidth),
            v0: Float(slotY) / Float(atlasHeight),
            u1: Float(slotX + pxW) / Float(atlasWidth),
            v1: Float(slotY + pxH) / Float(atlasHeight),
            offsetXPt: Float(minXPx) * invScale,
            offsetYPt: -Float(maxYPx) * invScale,
            widthPt: Float(pxW) * invScale,
            heightPt: Float(pxH) * invScale,
            isColorEmoji: isColorEmoji
        )
        glyphEntries[key] = entry
        return entry
    }

    /// Rasterizes (or fetches cached) CoreText line into the Metal RGBA8 atlas.
    public func entry(for text: String, role: FontRole, sizePt: CGFloat, backingScale: CGFloat) -> AtlasEntry? {
        if text.isEmpty { return nil }
        if isMarkedVolatile {
            _ = setIdlePurgeable(false)
        }
        let key = TextKey(
            text: text,
            role: role,
            sizeTenths: Int((sizePt * 10).rounded()),
            scaleTenths: Int((backingScale * 10).rounded())
        )
        if let existing = entries[key] {
            return existing
        }

        let ctFont = font(role: role, sizePt: sizePt)
        // Render monochrome text in pure white so the fragment shader tints cleanly by vertex color,
        // while Apple Color Emoji retains its native full RGB color!
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): whiteCGColor
        ]
        let attr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attr)

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let widthPt = max(1, ceil(CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))))
        let padPt: CGFloat = 2
        let totalWidthPt = widthPt + padPt * 2
        let totalHeightPt = max(1, ceil(ascent + descent + padPt * 2))

        let pxW = min(atlasWidth - 4, max(2, Int(ceil(totalWidthPt * backingScale))))
        let pxH = min(atlasHeight - 4, max(2, Int(ceil(totalHeightPt * backingScale))))

        // Shelf packing
        if cursorX + pxW + 2 > atlasWidth {
            cursorX = 2
            cursorY += shelfHeight + 2
            shelfHeight = 0
        }
        if cursorY + pxH + 2 > atlasHeight {
            clearAtlas()
        }

        let slotX = cursorX
        let slotY = cursorY
        cursorX += pxW + 2
        shelfHeight = max(shelfHeight, pxH)

        let bytesPerRow = pxW * 4
        let byteCount = bytesPerRow * pxH
        if scratchBytes.count < byteCount {
            scratchBytes = [UInt8](repeating: 0, count: byteCount)
        } else {
            for i in 0..<byteCount { scratchBytes[i] = 0 }
        }

        let colorSpace = deviceRGBColorSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        scratchBytes.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: pxW,
                    height: pxH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(true)
            ctx.setShouldSmoothFonts(false) // Clean grayscale alpha antialiasing for arbitrary glass tinting
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.scaleBy(x: backingScale, y: backingScale)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: padPt, y: descent + padPt)
            CTLineDraw(line, ctx)
        }

        scratchBytes.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(slotX, slotY, pxW, pxH),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: bytesPerRow
            )
        }
        if scratchBytes.count > 262_144 {
            scratchBytes.removeAll(keepingCapacity: false)
        }

        let entry = AtlasEntry(
            u0: Float(slotX) / Float(atlasWidth),
            v0: Float(slotY) / Float(atlasHeight),
            u1: Float(slotX + pxW) / Float(atlasWidth),
            v1: Float(slotY + pxH) / Float(atlasHeight),
            widthPt: min(Float(totalWidthPt), Float(pxW) / Float(backingScale)),
            heightPt: min(Float(totalHeightPt), Float(pxH) / Float(backingScale)),
            baselinePt: Float(ascent + padPt)
        )
        entries[key] = entry
        return entry
    }
}
