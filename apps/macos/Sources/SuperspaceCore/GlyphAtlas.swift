import Foundation
import CoreText
import CoreGraphics
import Metal
import QuartzCore
import simd

/// Pluggable platform rasterizer for SF Symbols (installed by macOS AppKit or iOS UIKit host
/// so `SuperspaceCore` remains 100% AppKit-free and UIKit-free).
public typealias SymbolRasterizer = (
    _ name: String,
    _ pointSize: CGFloat,
    _ role: FontRole,
    _ scale: CGFloat
) -> CGImage?

/// Hardware Metal blend vibrancy mode for glyph & symbol runs resting over Liquid Glass.
/// - `.plusLighter`: Dark Obsidian Liquid Glass vibrancy (`clamp(dst + rgb * cov, 0, 1)`).
/// - `.plusDarker`: Light Opal Liquid Glass vibrancy (`clamp(dst - rgb * cov, 0, 1)`).
public enum GlyphVibrancy: UInt8, Equatable, Hashable, Sendable {
    case none = 0
    case plusLighter = 1
    case plusDarker = 2

    public static func glassPrimary(isLightMode: Bool) -> (color: SIMD4<Float>, vibrancy: GlyphVibrancy) {
        if isLightMode {
            return (SIMD4<Float>(1.0, 1.0, 1.0, 1.0), .plusDarker)
        } else {
            return (SIMD4<Float>(0.95, 0.95, 0.95, 1.0), .plusLighter)
        }
    }

    public static func glassSecondary(
        isLightMode: Bool,
        contrastFactor: Float = 1.0
    ) -> (color: SIMD4<Float>, vibrancy: GlyphVibrancy) {
        let boost = max(1.0, min(1.45, contrastFactor))
        if isLightMode {
            let v = min(0.82, 0.42 * boost)
            return (SIMD4<Float>(v, v, min(0.84, v + 0.02), 1.0), .plusDarker)
        } else {
            let v = min(0.76, 0.34 * boost)
            return (SIMD4<Float>(v, min(0.78, v + 0.01), min(0.80, v + 0.04), 1.0), .plusLighter)
        }
    }

    /// Resolves vibrant glass-secondary ink cleanly when theme spring is settled in Dark Obsidian or Light Opal,
    /// preserving `PaletteContrast` adjustments (`.standard` / `.crisp` / `.high`) and falling back smoothly
    /// during mid-transition theme morphs or whenever Reduce Transparency replaces glass with an opaque backing.
    public static func resolvedGlassSecondary(
        lightMode: Float,
        contrastFactor: Float = 1.0,
        fallbackColor: SIMD4<Float>,
        reduceTransparency: Bool = false
    ) -> (color: SIMD4<Float>, vibrancy: GlyphVibrancy) {
        guard !reduceTransparency else {
            return (fallbackColor, .none)
        }
        if lightMode <= 0.05 {
            return glassSecondary(isLightMode: false, contrastFactor: contrastFactor)
        } else if lightMode >= 0.95 {
            return glassSecondary(isLightMode: true, contrastFactor: contrastFactor)
        }
        return (fallbackColor, .none)
    }
}

/// Run-length encoded atlas page + vibrancy batch parallel to `layerText` vertices so multi-page
/// `.r8Unorm` + `.rgba8Unorm` text rendering draws each contiguous `(page, vibrancy)` run in one draw call.
public struct TextPageRun: Equatable, Sendable {
    public var pageIndex: Int
    public var vertexCount: Int
    public var vibrancy: GlyphVibrancy

    public init(pageIndex: Int, vertexCount: Int, vibrancy: GlyphVibrancy = .none) {
        self.pageIndex = pageIndex
        self.vertexCount = vertexCount
        self.vibrancy = vibrancy
    }
}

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
    public let pageIndex: Int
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
    public let subpixelPhase: UInt8
}

public struct GlyphEntry {
    public let pageIndex: Int
    public let u0: Float
    public let v0: Float
    public let u1: Float
    public let v1: Float
    public let offsetXPt: Float
    public let offsetYPt: Float
    public let widthPt: Float
    public let heightPt: Float
    public let isColorEmoji: Bool
    public let isR8: Bool
}

public struct SymbolEntry: Sendable {
    public let pageIndex: Int
    public let u0: Float
    public let v0: Float
    public let u1: Float
    public let v1: Float
    public let widthPt: Float
    public let heightPt: Float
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

/// Retina-crisp multi-page CoreText shaped `(CTFont, CGGlyph)` + SF Symbols + Color Emoji GPU texture atlas.
///
/// Highlights:
/// - Separate `.r8Unorm` (1 B/px) monochrome pages (`512x512` Page 0 = 256 KB; `2048x2048` Page 1+ = 4 MiB)
///   and lazy `.rgba8Unorm` color emoji / SF Symbol pages (`512x512` Page 0 = 1 MiB, allocated only when used).
/// - 1-row lazy zero clearing so unused atlas rows never fault into dirty `phys_footprint`.
/// - True Apple CoreGraphics optical stem smoothing (black ink on opaque white RGB with font smoothing +
///   2/4-phase subpixel shift, luminance-inverted to `.r8Unorm`).
/// - Cross-canvas `0.35s` GPU-safe page retirement via `beginFrame()` + `setIdlePurgeable(_:)` volatile reclaim.
/// - Preserves Superspace's SF Mono typography, RTL-safe hit-testing, LRU eviction, and per-line `bakedQuads`.
public final class CoreTextAtlas {
    public let device: MTLDevice
    public let atlasWidth: Int = 2048
    public let atlasHeight: Int = 2048
    public private(set) var pages: [MTLTexture] = []
    /// Primary atlas texture (Page 0 `.r8Unorm` monochrome page), lazily allocated on demand.
    public var texture: MTLTexture {
        if pages.isEmpty {
            appendNewPage(isR8: true)
        }
        return pages[0]
    }
    public var pageCount: Int { pages.count }
    public var symbolRasterizer: SymbolRasterizer? {
        didSet {
            onSymbolRasterizerChanged?(symbolRasterizer)
        }
    }
    /// Internal observer notified whenever the platform installs or replaces `symbolRasterizer`,
    /// allowing `MetalRenderer` to mirror SF Symbol rasterization to `ZeroKitCore.Compositor.atlas`.
    public var onSymbolRasterizerChanged: ((SymbolRasterizer?) -> Void)?

    private let padding: Int = 2
    private let baseSoftMaxPages: Int = 4
    private var adaptiveSoftMaxPages: Int = 4
    private let hardMaxPages: Int = 12
    private var pendingRecycle: Bool = false
    private var peakPagesInCurrentFrame: Int = 1

    private struct RetiredPageBatch {
        let textures: [MTLTexture]
        let retiredAt: CFTimeInterval
    }
    private var retiredPages: [RetiredPageBatch] = []
    private let retirementRetentionSeconds: CFTimeInterval = 0.35
    private let maxRetiredBatches: Int = 2
    public var retiredPageBatchCount: Int { retiredPages.count }

    private struct ShelfCursor {
        var pageIndex: Int = -1
        var cursorX: Int = 2
        var cursorY: Int = 2
        var rowHeight: Int = 0
        var clearedY: Int = 0
        var pageCount: Int = 0
    }
    private var monoShelf = ShelfCursor()
    private var rgbaShelf = ShelfCursor()
    private var zeroRowScratch: [UInt8] = []
    private var monoUploadScratch: [UInt8] = []
    /// Cached single-glyph advance for genuinely monospaced fonts (`nil` value means non-monospaced fallback).
    private var monoAdvanceCache: [FontCacheKey: CGFloat?] = [:]

    private struct SymbolKey: Hashable {
        let name: String
        let role: FontRole
        let sizeTenths: Int
        let scaleTenths: Int
    }
    private var symbolEntries: [SymbolKey: SymbolEntry] = [:]
    public var cachedSymbolCount: Int { symbolEntries.count }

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

    private let displayP3ColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    private let whiteCGColor: CGColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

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
        let pageIndex: UInt8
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
        let widthBucket: Int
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

    public init(device: MTLDevice, symbolRasterizer: SymbolRasterizer? = nil) {
        self.device = device
        self.symbolRasterizer = symbolRasterizer
    }

    private func appendNewPage(isR8: Bool) {
        // Monochrome glyphs use 1 B/px `.r8Unorm` (Page 0 = 512x512 = 256 KB; Page 1+ = 2048x2048 = 4 MiB vs 16 MiB).
        // Color emoji & SF Symbols lazily allocate `.rgba8Unorm` (Page 0 = 512x512 = 1 MiB) ONLY when used.
        // Rows are zeroed lazily 1-row-at-a-time on demand so untouched atlas rows never fault into dirty phys_footprint.
        let existingCount = isR8 ? monoShelf.pageCount : rgbaShelf.pageCount
        let texSize = existingCount == 0 ? min(512, atlasWidth) : atlasWidth
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: isR8 ? .r8Unorm : .rgba8Unorm,
            width: texSize,
            height: texSize,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            fatalError("Failed to create CoreText glyph atlas page")
        }
        let idx = pages.count
        pages.append(tex)
        if isR8 {
            monoShelf.pageIndex = idx
            monoShelf.cursorX = padding
            monoShelf.cursorY = padding
            monoShelf.rowHeight = 0
            monoShelf.clearedY = 0
            monoShelf.pageCount += 1
        } else {
            rgbaShelf.pageIndex = idx
            rgbaShelf.cursorX = padding
            rgbaShelf.cursorY = padding
            rgbaShelf.rowHeight = 0
            rgbaShelf.clearedY = 0
            rgbaShelf.pageCount += 1
        }
    }

    private func ensureRowsCleared(page: MTLTexture, isR8: Bool, upToY targetY: Int) {
        let curCleared = isR8 ? monoShelf.clearedY : rgbaShelf.clearedY
        let limitY = min(page.height, targetY)
        guard limitY > curCleared else { return }
        let bpp = isR8 ? 1 : 4
        let rowBytes = page.width * bpp
        if zeroRowScratch.count < rowBytes {
            zeroRowScratch = [UInt8](repeating: 0, count: rowBytes)
        }
        zeroRowScratch.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in curCleared..<limitY {
                page.replace(
                    region: MTLRegionMake2D(0, y, page.width, 1),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: rowBytes
                )
            }
        }
        if isR8 {
            monoShelf.clearedY = limitY
        } else {
            rgbaShelf.clearedY = limitY
        }
    }

    /// Marks all active atlas pages `.volatile` during extended idle (allowing macOS/iOS to reclaim VRAM
    /// under pressure) and restores `.nonVolatile` on wake. Returns `true` if the OS actually purged
    /// any page and the atlas was cleanly reset for on-demand re-rasterization.
    @discardableResult
    public func setIdlePurgeable(_ volatile: Bool) -> Bool {
        if volatile {
            guard !isMarkedVolatile else { return false }
            for tex in pages {
                _ = tex.setPurgeableState(.volatile)
            }
            isMarkedVolatile = true
            return false
        } else {
            guard isMarkedVolatile else { return false }
            isMarkedVolatile = false
            var anyPurged = false
            for tex in pages {
                if tex.setPurgeableState(.nonVolatile) == .empty {
                    anyPurged = true
                }
            }
            if anyPurged {
                volatilePurgeRecoveries += 1
                clearAtlas()
                return true
            }
            return false
        }
    }

    /// Call once per frame before scene encoding on both macOS and iOS hosts so volatile atlas pages
    /// are restored, deferred soft-cap recycles run cleanly before geometry emission (without thrashing
    /// a stable heavy working set), and retired pages are bounded and freed after GPU completion.
    public func beginFrame(now: CFTimeInterval = CACurrentMediaTime()) {
        if isMarkedVolatile {
            _ = setIdlePurgeable(false)
        }
        if !retiredPages.isEmpty {
            retiredPages.removeAll { (now - $0.retiredAt) >= retirementRetentionSeconds }
        }
        if pendingRecycle {
            // If the previous frame legitimately required more than `adaptiveSoftMaxPages` pages in one frame,
            // raise the soft ceiling (up to hardMaxPages - 2) so a stable heavy scene doesn't recycle every frame at 120Hz!
            if peakPagesInCurrentFrame >= adaptiveSoftMaxPages && adaptiveSoftMaxPages < hardMaxPages - 2 {
                adaptiveSoftMaxPages = min(hardMaxPages - 2, peakPagesInCurrentFrame + 1)
                pendingRecycle = false
            } else {
                clearAtlas(now: now)
            }
        }
        peakPagesInCurrentFrame = pages.count
    }

    public func clearAtlas(now: CFTimeInterval = CACurrentMediaTime()) {
        if !pages.isEmpty {
            retiredPages.append(RetiredPageBatch(textures: pages, retiredAt: now))
            if retiredPages.count > maxRetiredBatches {
                retiredPages.removeFirst(retiredPages.count - maxRetiredBatches)
            }
        }
        pages.removeAll(keepingCapacity: true)
        monoShelf = ShelfCursor()
        rgbaShelf = ShelfCursor()
        entries.removeAll(keepingCapacity: true)
        glyphEntries.removeAll(keepingCapacity: true)
        symbolEntries.removeAll(keepingCapacity: true)
        for cached in lineCache.values where !cached.bakedQuads.isEmpty || cached.bakedRetainedCapacity > 0 || cached.bakedScaleTenths != -1 {
            cached.bakedQuads.removeAll(keepingCapacity: false)
            cached.bakedRetainedCapacity = 0
            cached.bakedScaleTenths = -1
            cached.bakedAtlasGeneration = .max
        }
        totalBakedQuadCount = 0
        resetCount &+= 1
        pendingRecycle = false
        isMarkedVolatile = false
        peakPagesInCurrentFrame = pages.count
    }

    /// Proactively recycles atlas pages before frame geometry starts if a soft-cap recycle was scheduled.
    public func resetIfNearlyFull(threshold: Double = 0.80) {
        if pendingRecycle {
            clearAtlas()
        } else if pages.count >= adaptiveSoftMaxPages, monoShelf.pageIndex >= 0, monoShelf.pageIndex < pages.count {
            let h = pages[monoShelf.pageIndex].height
            if monoShelf.cursorY > Int(Double(h) * threshold) {
                clearAtlas()
            }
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
        guard maxLines > 0, maxWidthPt > 0 else { return [] }
        let safeMaxW = max(1.0, maxWidthPt)
        if !text.contains("\n"), measureWidth(text: text, role: role, sizePt: sizePt) <= safeMaxW {
            return [WrappedPlainLine(text: text, trailingJoin: .newline)]
        }
        // 4pt width bucketing prevents cache thrash across live-resize pixels while honoring narrow widths (< 24pt) accurately.
        let cleanMaxW: Int = safeMaxW < 24.0
            ? max(1, Int(safeMaxW.rounded(.down)))
            : max(4, (Int(safeMaxW.rounded(.down)) / 4) * 4)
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

    /// Truncates a single line with "…" to fit strictly within `maxWidthPt`.
    public func truncateSingleLine(text: String, role: FontRole, sizePt: CGFloat, maxWidthPt: CGFloat) -> String {
        guard !text.isEmpty, maxWidthPt > 0 else { return "" }
        let trimmed: String = text.utf8.contains(0x0A)
            ? text.replacingOccurrences(of: "\n", with: " ")
            : text
        // Exact-fit fast path preserves sub-0.1pt boundary precision before 4pt width bucketing.
        if measureWidth(text: trimmed, role: role, sizePt: sizePt) <= maxWidthPt {
            return trimmed
        }
        let ellipsisWidth = measureWidth(text: "…", role: role, sizePt: sizePt)
        guard ellipsisWidth <= maxWidthPt else { return "" }

        let widthBucket: Int = maxWidthPt < 24.0
            ? -max(1, Int((maxWidthPt * 4.0).rounded(.down)))
            : max(1, Int((maxWidthPt / 4.0).rounded(.down)))
        let key = TruncateCacheKey(
            textKey: UTF16ExactStringKey(trimmed),
            role: role,
            sizeTenths: Int((sizePt * 10).rounded()),
            widthBucket: widthBucket
        )
        if let cached = truncateCache[key] {
            cached.lastUsedTick = nextTick()
            return cached.result
        }
        let ctFont = font(role: role, sizePt: sizePt)
        let bucketFloorW: CGFloat = widthBucket < 0 ? CGFloat(-widthBucket) / 4.0 : CGFloat(widthBucket) * 4.0
        let effectiveMaxW = min(maxWidthPt, bucketFloorW)
        let avail = max(0, effectiveMaxW - ellipsisWidth)
        let attr = NSAttributedString(
            string: trimmed,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
        )
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let count = avail > 0 ? CTTypesetterSuggestClusterBreak(typesetter, 0, Double(avail)) : 0
        var result: String
        if count <= 0 {
            result = "…"
        } else {
            let ns = trimmed as NSString
            var len = min(count, ns.length)
            result = ns.substring(to: len).trimmingCharacters(in: .whitespaces) + "…"
            while len > 0 && measureWidth(text: result, role: role, sizePt: sizePt) > maxWidthPt {
                let prevRange = ns.rangeOfComposedCharacterSequence(at: max(0, len - 1))
                len = prevRange.location
                result = (len > 0 ? ns.substring(to: len).trimmingCharacters(in: .whitespaces) : "") + "…"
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
        // Fast fixed-pitch printable ASCII path for genuinely monospaced `.mono`/`.monoMedium` fonts.
        if role == .mono || role == .monoMedium {
            let fKey = FontCacheKey(role: role, sizeTenths: Int((sizePt * 10).rounded()))
            let monoAdv: CGFloat?
            if let cached = monoAdvanceCache[fKey] {
                monoAdv = cached
            } else {
                let ctFont = font(role: role, sizePt: sizePt)
                if CTFontGetSymbolicTraits(ctFont).contains(.traitMonoSpace) {
                    let adv = cachedLine(text: "M", role: role, sizePt: sizePt).width
                    monoAdvanceCache[fKey] = adv
                    monoAdv = adv
                } else {
                    monoAdvanceCache[fKey] = nil
                    monoAdv = nil
                }
            }
            if let adv = monoAdv {
                let asciiCount: Int? = text.utf8.withContiguousStorageIfAvailable { buf in
                    for i in 0..<buf.count {
                        let b = buf[i]
                        if b < 0x20 || b > 0x7E { return nil }
                    }
                    return buf.count
                } ?? {
                    var cnt = 0
                    for b in text.utf8 {
                        if b < 0x20 || b > 0x7E { return nil }
                        cnt &+= 1
                    }
                    return cnt
                }()
                if let asciiCount {
                    return CGFloat(asciiCount) * adv
                }
            }
        }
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

    // MARK: - Shaped `(CTFont, CGGlyph)` Multi-Page Glyph-ID Atlas

    @inline(__always)
    private static func recordPageQuad(
        _ pageIndex: Int,
        vibrancy: GlyphVibrancy,
        into pageRuns: inout [TextPageRun]
    ) {
        if let lastIdx = pageRuns.indices.last,
           pageRuns[lastIdx].pageIndex == pageIndex,
           pageRuns[lastIdx].vibrancy == vibrancy {
            pageRuns[lastIdx].vertexCount &+= 6
        } else {
            pageRuns.append(TextPageRun(pageIndex: pageIndex, vertexCount: 6, vibrancy: vibrancy))
        }
    }

    /// Legacy overload preserving signature compatibility for tests/callers without multi-page run tracking.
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
        var ignoredRuns: [TextPageRun] = []
        return appendGlyphQuads(
            text: text,
            xPt: xPt,
            yPt: yPt,
            role: role,
            sizePt: sizePt,
            color: color,
            clipPx: clipPx,
            scale: scale,
            into: &verts,
            pageRuns: &ignoredRuns
        )
    }

    /// Emits shaped per-glyph textured quads for `text` directly into `verts` and records
    /// coalesced multi-page runs into `pageRuns` (`.r8Unorm` monochrome + lazy `.rgba8Unorm` emoji).
    /// Matches exact baseline alignment (`baselineY = yPt + ascent`) with 2/4-phase subpixel shifts.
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
        vibrancy: GlyphVibrancy = .none,
        into verts: inout [TextVertexGPU],
        pageRuns: inout [TextPageRun]
    ) -> Float {
        guard !text.isEmpty else { return 0 }
        let cached = cachedLine(text: text, role: role, sizePt: sizePt)
        let advanceW = Float(cached.width)
        guard color.w > 0.004 else { return advanceW }
        let backingScale = CGFloat(max(1.0, scale))
        let scaleF = Float(backingScale)
        let scaleTenths = Int((backingScale * 10).rounded())
        let phaseSteps: Float = scaleF >= 2.0 ? 2.0 : 4.0
        let phaseStepScale: UInt8 = scaleF >= 2.0 ? 2 : 1
        let originQuant = Self.quantizeSubpixelNearest(px: xPt * scaleF, phaseSteps: phaseSteps, phaseStepScale: phaseStepScale)

        // Baked quads are keyed for integer-pixel line origins (`originQuant.phase == 0`);
        // fractional-origin spans (e.g. inline syntax-highlighted tokens) route through `emitGlyphQuadsDirect`
        // so absolute `(xPt + pos.x) * scale` nearest-phase quantization preserves exact inter-span spacing.
        if originQuant.phase == 0 && cached.bakedScaleTenths == scaleTenths && cached.bakedAtlasGeneration == resetCount {
            emitBakedQuads(
                cached.bakedQuads,
                snappedOriginXPx: originQuant.basePx,
                yPt: yPt,
                color: color,
                clipPx: clipPx,
                scale: scaleF,
                vibrancy: vibrancy,
                into: &verts,
                pageRuns: &pageRuns
            )
            return advanceW
        }

        let lineGlyphCount = Int(CTLineGetGlyphCount(cached.line))
        let existingBakedCap = cached.bakedRetainedCapacity
        let canBake = originQuant.phase == 0
            && lineGlyphCount <= Self.maxBakedQuadsPerLine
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
                snappedOriginXPx: originQuant.basePx,
                yPt: yPt,
                color: color,
                clipPx: clipPx,
                scale: scaleF,
                vibrancy: vibrancy,
                into: &verts,
                pageRuns: &pageRuns
            )
        } else {
            if originQuant.phase == 0 {
                if existingBakedCap > 0 || !cached.bakedQuads.isEmpty {
                    totalBakedQuadCount = max(0, totalBakedQuadCount - existingBakedCap)
                    cached.bakedQuads.removeAll(keepingCapacity: false)
                    cached.bakedRetainedCapacity = 0
                }
                cached.bakedScaleTenths = -1
                cached.bakedAtlasGeneration = .max
            }
            emitGlyphQuadsDirect(
                for: cached,
                xPt: xPt,
                yPt: yPt,
                role: role,
                sizePt: sizePt,
                color: color,
                clipPx: clipPx,
                scale: scaleF,
                backingScale: backingScale,
                scaleTenths: scaleTenths,
                vibrancy: vibrancy,
                into: &verts,
                pageRuns: &pageRuns
            )
        }
        return advanceW
    }

    @inline(__always)
    private static func quantizeSubpixelNearest(
        px: Float,
        phaseSteps: Float,
        phaseStepScale: UInt8
    ) -> (basePx: Float, phase: UInt8) {
        let stepsInt = Int(phaseSteps)
        let quantizedStep = Int((px * phaseSteps).rounded())
        var baseInt = quantizedStep / stepsInt
        var rem = quantizedStep % stepsInt
        if rem < 0 {
            rem += stepsInt
            baseInt -= 1
        }
        return (Float(baseInt), UInt8(rem) &* phaseStepScale)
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
        snappedOriginXPx: Float,
        yPt: Float,
        color: SIMD4<Float>,
        clipPx: SIMD4<Float>,
        scale: Float,
        vibrancy: GlyphVibrancy,
        into verts: inout [TextVertexGPU],
        pageRuns: inout [TextPageRun]
    ) {
        guard !quads.isEmpty else { return }
        growVertsGeometrically(&verts, adding: quads.count * 6)
        let emojiColor = SIMD4<Float>(-1.0, -1.0, -1.0, color.w)
        let originYPx = yPt * scale

        for q in quads {
            let x0 = snappedOriginXPx + q.offsetXPt * scale
            let y0 = originYPx + q.offsetYPt * scale
            let x1 = x0 + q.widthPt * scale
            let y1 = y0 + q.heightPt * scale
            let vertColor = q.isColorEmoji ? emojiColor : color
            let quadVibrancy: GlyphVibrancy = q.isColorEmoji ? .none : vibrancy

            verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(q.u0, q.v0), color: vertColor, clipRect: clipPx))
            verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(q.u1, q.v0), color: vertColor, clipRect: clipPx))
            verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(q.u0, q.v1), color: vertColor, clipRect: clipPx))

            verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(q.u1, q.v0), color: vertColor, clipRect: clipPx))
            verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(q.u1, q.v1), color: vertColor, clipRect: clipPx))
            verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(q.u0, q.v1), color: vertColor, clipRect: clipPx))
            Self.recordPageQuad(Int(q.pageIndex), vibrancy: quadVibrancy, into: &pageRuns)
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
        let scaleF = Float(backingScale)
        let phaseSteps: Float = scaleF >= 2.0 ? 2.0 : 4.0
        let phaseStepScale: UInt8 = scaleF >= 2.0 ? 2 : 1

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

                let (basePx, phase): (Float, UInt8) = isColorEmoji
                    ? (Float(pos.x) * scaleF, 0)
                    : Self.quantizeSubpixelNearest(px: Float(pos.x) * scaleF, phaseSteps: phaseSteps, phaseStepScale: phaseStepScale)

                let key = GlyphKey(
                    fontId: fontId,
                    sizeTenths: runSizeTenths,
                    scaleTenths: scaleTenths,
                    glyph: glyph,
                    subpixelPhase: phase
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
                        backingScale: backingScale,
                        subpixelPhase: phase
                    )
                }

                guard entry.widthPt > 0 && entry.heightPt > 0 else { continue }

                baked.append(BakedGlyphQuad(
                    pageIndex: UInt8(clamping: entry.pageIndex),
                    offsetXPt: (isColorEmoji ? Float(pos.x) : (basePx / scaleF)) + entry.offsetXPt,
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
        vibrancy: GlyphVibrancy,
        into verts: inout [TextVertexGPU],
        pageRuns: inout [TextPageRun]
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
        let phaseSteps: Float = scale >= 2.0 ? 2.0 : 4.0
        let phaseStepScale: UInt8 = scale >= 2.0 ? 2 : 1
        let originYPx = yPt * scale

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

                let absPx = (xPt + Float(pos.x)) * scale
                let (baseAbsPx, phase): (Float, UInt8) = isColorEmoji
                    ? (absPx, 0)
                    : Self.quantizeSubpixelNearest(px: absPx, phaseSteps: phaseSteps, phaseStepScale: phaseStepScale)

                let key = GlyphKey(
                    fontId: fontId,
                    sizeTenths: runSizeTenths,
                    scaleTenths: scaleTenths,
                    glyph: glyph,
                    subpixelPhase: phase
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
                        backingScale: backingScale,
                        subpixelPhase: phase
                    )
                }

                guard entry.widthPt > 0 && entry.heightPt > 0 else { continue }

                let x0 = baseAbsPx + entry.offsetXPt * scale
                let y0 = originYPx + ((ascent - Float(pos.y)) + entry.offsetYPt) * scale
                let x1 = x0 + entry.widthPt * scale
                let y1 = y0 + entry.heightPt * scale
                let vertColor = entry.isColorEmoji ? emojiColor : color

                verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(entry.u0, entry.v0), color: vertColor, clipRect: clipPx))
                verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(entry.u1, entry.v0), color: vertColor, clipRect: clipPx))
                verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(entry.u0, entry.v1), color: vertColor, clipRect: clipPx))

                verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(entry.u1, entry.v0), color: vertColor, clipRect: clipPx))
                verts.append(TextVertexGPU(pos: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(entry.u1, entry.v1), color: vertColor, clipRect: clipPx))
                verts.append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(entry.u0, entry.v1), color: vertColor, clipRect: clipPx))
                Self.recordPageQuad(entry.pageIndex, vibrancy: entry.isColorEmoji ? .none : vibrancy, into: &pageRuns)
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
        let traits = CTFontGetSymbolicTraits(runFont)
        let isColor = traits.contains(.traitColorGlyphs) || psName.localizedCaseInsensitiveContains("Emoji")
        let created = CachedFontMeta(
            font: runFont,
            fontId: fid,
            sizeTenths: Int((CTFontGetSize(runFont) * 10).rounded()),
            isColorEmoji: isColor
        )
        if fontMetaByPtr.count >= 512 {
            // Safe bulk eviction drops both pointer keys and retained CTFonts together so pointers can never alias.
            fontMetaByPtr.removeAll(keepingCapacity: true)
        }
        fontMetaByPtr[fontPtr] = created
        return created
    }

    private struct AtlasSlot {
        let pageIndex: Int
        let u0: Float
        let v0: Float
        let u1: Float
        let v1: Float
    }

    /// Allocates a packed atlas slot without EVER recycling existing pages mid-frame (preventing
    /// mixed-generation corruption of already-emitted quads). When soft/hard caps are approached,
    /// `pendingRecycle` is flagged so `beginFrame()` cleanly recycles before the next frame starts.
    private func allocateSlot(widthPx: Int, heightPx: Int, pixels: [UInt8], isR8: Bool) -> AtlasSlot? {
        // Preserve Page 0 `.r8Unorm` contract even when a color emoji or SF Symbol is rasterized first.
        if !isR8 && pages.isEmpty {
            appendNewPage(isR8: true)
        }
        let activeIdx = isR8 ? monoShelf.pageIndex : rgbaShelf.pageIndex
        if activeIdx < 0 || activeIdx >= pages.count {
            if pages.count >= adaptiveSoftMaxPages { pendingRecycle = true }
            guard pages.count < hardMaxPages else {
                pendingRecycle = true
                return nil
            }
            appendNewPage(isR8: isR8)
            peakPagesInCurrentFrame = max(peakPagesInCurrentFrame, pages.count)
        }
        var shelf = isR8 ? monoShelf : rgbaShelf
        guard shelf.pageIndex >= 0 && shelf.pageIndex < pages.count else { return nil }
        var curSize = pages[shelf.pageIndex].width
        if shelf.cursorX + widthPx + padding > curSize {
            shelf.cursorX = padding
            shelf.cursorY += shelf.rowHeight + padding
            shelf.rowHeight = 0
        }
        if shelf.cursorY + heightPx + padding > curSize || (widthPx + padding * 2 > curSize) {
            if pages.count >= adaptiveSoftMaxPages {
                pendingRecycle = true
            }
            guard pages.count < hardMaxPages else {
                pendingRecycle = true
                return nil
            }
            appendNewPage(isR8: isR8)
            peakPagesInCurrentFrame = max(peakPagesInCurrentFrame, pages.count)
            shelf = isR8 ? monoShelf : rgbaShelf
            guard shelf.pageIndex >= 0 && shelf.pageIndex < pages.count else { return nil }
            curSize = pages[shelf.pageIndex].width
            if widthPx + padding * 2 > curSize || heightPx + padding * 2 > curSize {
                if curSize < atlasWidth && pages.count < hardMaxPages {
                    appendNewPage(isR8: isR8)
                    peakPagesInCurrentFrame = max(peakPagesInCurrentFrame, pages.count)
                    shelf = isR8 ? monoShelf : rgbaShelf
                    guard shelf.pageIndex >= 0 && shelf.pageIndex < pages.count else { return nil }
                    curSize = pages[shelf.pageIndex].width
                }
            }
            guard widthPx + padding * 2 <= curSize && heightPx + padding * 2 <= curSize else { return nil }
        }
        let page = pages[shelf.pageIndex]
        if isR8 { monoShelf = shelf } else { rgbaShelf = shelf }
        ensureRowsCleared(page: page, isR8: isR8, upToY: shelf.cursorY + heightPx + padding)
        let bpp = isR8 ? 1 : 4
        pixels.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            page.replace(
                region: MTLRegionMake2D(shelf.cursorX, shelf.cursorY, widthPx, heightPx),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: widthPx * bpp
            )
        }
        let inv = 1.0 / Float(page.width)
        let slot = AtlasSlot(
            pageIndex: shelf.pageIndex,
            u0: Float(shelf.cursorX) * inv,
            v0: Float(shelf.cursorY) * inv,
            u1: Float(shelf.cursorX + widthPx) * inv,
            v1: Float(shelf.cursorY + heightPx) * inv
        )
        shelf.cursorX += widthPx + padding
        shelf.rowHeight = max(shelf.rowHeight, heightPx)
        if isR8 {
            monoShelf.cursorX = shelf.cursorX
            monoShelf.cursorY = shelf.cursorY
            monoShelf.rowHeight = shelf.rowHeight
        } else {
            rgbaShelf.cursorX = shelf.cursorX
            rgbaShelf.cursorY = shelf.cursorY
            rgbaShelf.rowHeight = shelf.rowHeight
        }
        return slot
    }

    private func rasterizeGlyph(
        key: GlyphKey,
        font runFont: CTFont,
        glyph: CGGlyph,
        isColorEmoji: Bool,
        backingScale: CGFloat,
        subpixelPhase: UInt8
    ) -> GlyphEntry {
        if isMarkedVolatile {
            _ = setIdlePurgeable(false)
        }
        var g = glyph
        var bbox = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(runFont, .horizontal, &g, &bbox, 1)

        // Whitespace / zero-ink glyphs (spaces, control chars) cache an empty entry with zero atlas cost.
        if bbox.isEmpty || bbox.width <= 0.001 || bbox.height <= 0.001 {
            let empty = GlyphEntry(
                pageIndex: 0,
                u0: 0, v0: 0, u1: 0, v1: 0,
                offsetXPt: 0, offsetYPt: 0,
                widthPt: 0, heightPt: 0,
                isColorEmoji: isColorEmoji,
                isR8: !isColorEmoji
            )
            glyphEntries[key] = empty
            return empty
        }

        let padPx = 2
        let minXPx = Int(floor(bbox.minX * backingScale)) - padPx
        let maxXPx = Int(ceil(bbox.maxX * backingScale)) + padPx + (isColorEmoji ? 0 : 1)
        let minYPx = Int(floor(bbox.minY * backingScale)) - padPx
        let maxYPx = Int(ceil(bbox.maxY * backingScale)) + padPx

        let pxW = min(atlasWidth - 8, max(2, maxXPx - minXPx))
        let pxH = min(atlasHeight - 8, max(2, maxYPx - minYPx))

        let bytesPerRow = pxW * 4
        let byteCount = bytesPerRow * pxH
        if scratchBytes.count < byteCount {
            scratchBytes = [UInt8](repeating: 0, count: byteCount)
        }

        let colorSpace = displayP3ColorSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        if isColorEmoji {
            scratchBytes.withUnsafeMutableBytes { rawBuf in
                if let ptr = rawBuf.baseAddress { memset(ptr, 0, byteCount) }
            }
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
                ctx.interpolationQuality = .high
                ctx.scaleBy(x: backingScale, y: backingScale)
                ctx.textMatrix = .identity
                var drawGlyph = glyph
                var drawPos = CGPoint(
                    x: -CGFloat(minXPx) / backingScale,
                    y: -CGFloat(minYPx) / backingScale
                )
                CTFontDrawGlyphs(runFont, &drawGlyph, &drawPos, 1, ctx)
            }
        } else {
            // True Apple macOS CoreGraphics optical stem smoothing:
            // Draw black ink onto an opaque white RGB surface with Font Smoothing + Subpixel Positioning enabled
            // (CoreGraphics only engages macOS stem smoothing on opaque RGB contexts), then invert luminance to R8 alpha.
            scratchBytes.withUnsafeMutableBytes { rawBuf in
                if let ptr = rawBuf.baseAddress { memset(ptr, 0xFF, byteCount) }
            }
            let subpxShiftPt = (CGFloat(subpixelPhase & 3) * 0.25) / backingScale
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
                ctx.setShouldSmoothFonts(true)
                ctx.setAllowsFontSubpixelPositioning(true)
                ctx.setShouldSubpixelPositionFonts(true)
                ctx.setAllowsFontSubpixelQuantization(false)
                ctx.setShouldSubpixelQuantizeFonts(false)
                ctx.scaleBy(x: backingScale, y: backingScale)
                ctx.textMatrix = .identity
                ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
                var drawGlyph = glyph
                var drawPos = CGPoint(
                    x: -CGFloat(minXPx) / backingScale + subpxShiftPt,
                    y: -CGFloat(minYPx) / backingScale
                )
                CTFontDrawGlyphs(runFont, &drawGlyph, &drawPos, 1, ctx)
            }

            let countPx = pxW * pxH
            if monoUploadScratch.count < countPx {
                monoUploadScratch = [UInt8](repeating: 0, count: countPx)
            }
            scratchBytes.withUnsafeBufferPointer { srcBuf in
                monoUploadScratch.withUnsafeMutableBufferPointer { dstBuf in
                    guard let pBase = srcBuf.baseAddress, let dBase = dstBuf.baseAddress else { return }
                    for p in 0..<countPx {
                        let off = p &* 4
                        let r = UInt32(pBase[off])
                        let gr = UInt32(pBase[off &+ 1])
                        let b = UInt32(pBase[off &+ 2])
                        if r == 255 && gr == 255 && b == 255 {
                            dBase[p] = 0
                        } else {
                            let lum = (77 &* r &+ 150 &* gr &+ 29 &* b) >> 8
                            dBase[p] = UInt8(255 &- lum)
                        }
                    }
                }
            }
        }

        let useR8 = !isColorEmoji
        let slot: AtlasSlot? = useR8
            ? allocateSlot(widthPx: pxW, heightPx: pxH, pixels: monoUploadScratch, isR8: true)
            : allocateSlot(widthPx: pxW, heightPx: pxH, pixels: scratchBytes, isR8: false)

        guard let slot else {
            return GlyphEntry(
                pageIndex: 0,
                u0: 0, v0: 0, u1: 0, v1: 0,
                offsetXPt: 0, offsetYPt: 0,
                widthPt: 0, heightPt: 0,
                isColorEmoji: isColorEmoji,
                isR8: useR8
            )
        }

        let invScale = 1.0 / Float(backingScale)
        let entry = GlyphEntry(
            pageIndex: slot.pageIndex,
            u0: slot.u0,
            v0: slot.v0,
            u1: slot.u1,
            v1: slot.v1,
            offsetXPt: Float(minXPx) * invScale,
            offsetYPt: -Float(maxYPx) * invScale,
            widthPt: Float(pxW) * invScale,
            heightPt: Float(pxH) * invScale,
            isColorEmoji: isColorEmoji,
            isR8: useR8
        )
        glyphEntries[key] = entry
        return entry
    }

    /// Rasterizes an SF Symbol via the platform-installed `symbolRasterizer` into a lazy `.rgba8Unorm` page.
    /// Converts the symbol to a pure-white `.sourceIn` alpha mask so tinting is 100% immune to OS appearance shifts.
    public func symbolEntry(name: String, pointSize: CGFloat, role: FontRole = .medium, scale: Float) -> SymbolEntry? {
        guard let rasterizer = symbolRasterizer else { return nil }
        if isMarkedVolatile {
            _ = setIdlePurgeable(false)
        }
        let safeScale = max(1.0, scale)
        let key = SymbolKey(
            name: name,
            role: role,
            sizeTenths: Int((max(6.0, pointSize) * 10).rounded()),
            scaleTenths: Int((safeScale * 10).rounded())
        )
        if let cached = symbolEntries[key] { return cached }

        guard let cgImage = rasterizer(name, max(6.0, pointSize), role, CGFloat(safeScale)) else { return nil }
        let pixW = cgImage.width
        let pixH = cgImage.height
        guard pixW > 0, pixH > 0, pixW < atlasWidth - 8, pixH < atlasHeight - 8 else { return nil }

        let bytesPerRow = pixW * 4
        var pixels = [UInt8](repeating: 0, count: pixH * bytesPerRow)
        let drew = pixels.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let cgCtx = CGContext(
                      data: base,
                      width: pixW,
                      height: pixH,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: displayP3ColorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else { return false }
            let rect = CGRect(x: 0, y: 0, width: pixW, height: pixH)
            cgCtx.draw(cgImage, in: rect)
            cgCtx.setBlendMode(.sourceIn)
            cgCtx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            cgCtx.fill(rect)
            return true
        }
        guard drew, let slot = allocateSlot(widthPx: pixW, heightPx: pixH, pixels: pixels, isR8: false) else {
            return nil
        }
        let entry = SymbolEntry(
            pageIndex: slot.pageIndex,
            u0: slot.u0,
            v0: slot.v0,
            u1: slot.u1,
            v1: slot.v1,
            widthPt: Float(CGFloat(pixW) / CGFloat(safeScale)),
            heightPt: Float(CGFloat(pixH) / CGFloat(safeScale))
        )
        symbolEntries[key] = entry
        return entry
    }

    /// Rasterizes (or fetches cached) CoreText line into a lazy `.rgba8Unorm` atlas page.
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

        let pxW = min(atlasWidth - 8, max(2, Int(ceil(totalWidthPt * backingScale))))
        let pxH = min(atlasHeight - 8, max(2, Int(ceil(totalHeightPt * backingScale))))

        let bytesPerRow = pxW * 4
        let byteCount = bytesPerRow * pxH
        if scratchBytes.count < byteCount {
            scratchBytes = [UInt8](repeating: 0, count: byteCount)
        } else {
            scratchBytes.withUnsafeMutableBytes { rawBuf in
                if let ptr = rawBuf.baseAddress { memset(ptr, 0, byteCount) }
            }
        }

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        scratchBytes.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: pxW,
                    height: pxH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: displayP3ColorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(true)
            ctx.setShouldSmoothFonts(false)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.scaleBy(x: backingScale, y: backingScale)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: padPt, y: descent + padPt)
            CTLineDraw(line, ctx)
        }

        guard let slot = allocateSlot(widthPx: pxW, heightPx: pxH, pixels: scratchBytes, isR8: false) else {
            return nil
        }
        if scratchBytes.count > 262_144 {
            scratchBytes.removeAll(keepingCapacity: false)
        }

        let entry = AtlasEntry(
            pageIndex: slot.pageIndex,
            u0: slot.u0,
            v0: slot.v0,
            u1: slot.u1,
            v1: slot.v1,
            widthPt: min(Float(totalWidthPt), Float(pxW) / Float(backingScale)),
            heightPt: min(Float(totalHeightPt), Float(pxH) / Float(backingScale)),
            baselinePt: Float(ascent + padPt)
        )
        entries[key] = entry
        return entry
    }
}
