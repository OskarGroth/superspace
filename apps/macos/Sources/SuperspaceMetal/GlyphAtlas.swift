import Foundation
import CoreText
import CoreGraphics
import AppKit
import Metal
import simd

enum FontRole: Hashable {
    case regular
    case medium
    case semibold
    case bold
    case italic
    case mono
    case monoMedium
}

struct TextKey: Hashable {
    let text: String
    let role: FontRole
    let sizeTenths: Int
    let scaleTenths: Int
}

struct AtlasEntry {
    let u0: Float
    let v0: Float
    let u1: Float
    let v1: Float
    let widthPt: Float
    let heightPt: Float
    let baselinePt: Float
}

/// Retina-crisp CoreText line/run atlas backed by a single 2048x2048 RGBA8 Metal texture.
/// Caches shaped `CTLine` bitmaps (SF Pro, SF Mono, Apple Color Emoji, CJK fallback)
/// so 120Hz animations and morphs incur zero CoreText rasterization overhead per frame.
final class CoreTextAtlas {
    let device: MTLDevice
    private(set) var texture: MTLTexture
    let atlasWidth: Int = 2048
    let atlasHeight: Int = 2048

    private var entries: [TextKey: AtlasEntry] = [:]
    private var fontCache: [FontCacheKey: CTFont] = [:]
    private var wrapCache: [WrapCacheKey: [String]] = [:]
    private var lineCache: [LineCacheKey: CTLine] = [:]

    private var cursorX: Int = 2
    private var cursorY: Int = 2
    private var shelfHeight: Int = 0
    private var scratchBytes: [UInt8] = []
    private(set) var resetCount: UInt64 = 0

    struct FontCacheKey: Hashable {
        let role: FontRole
        let sizeTenths: Int
    }

    struct LineCacheKey: Hashable {
        let text: String
        let role: FontRole
        let sizeTenths: Int
    }

    struct WrapCacheKey: Hashable {
        let text: String
        let role: FontRole
        let sizeTenths: Int
        let maxWidthInt: Int
        let maxLines: Int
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

    init(device: MTLDevice) {
        self.device = device
        self.texture = Self.makeZeroedTexture(device: device, width: atlasWidth, height: atlasHeight)
    }

    func clearAtlas() {
        entries.removeAll(keepingCapacity: true)
        cursorX = 2
        cursorY = 2
        shelfHeight = 0
        resetCount &+= 1
        // Allocate a fresh MTLTexture so in-flight GPU frames still reading the previous atlas never race
        self.texture = Self.makeZeroedTexture(device: device, width: atlasWidth, height: atlasHeight)
    }

    /// Proactively resets the atlas before frame geometry starts if shelf packing is nearing capacity,
    /// avoiding mid-frame texture swaps and mixed-generation UVs.
    func resetIfNearlyFull(threshold: Double = 0.80) {
        if cursorY > Int(Double(atlasHeight) * threshold) {
            clearAtlas()
        }
    }

    func font(role: FontRole, sizePt: CGFloat) -> CTFont {
        let key = FontCacheKey(role: role, sizeTenths: Int((sizePt * 10).rounded()))
        if let existing = fontCache[key] { return existing }
        let nsFont: NSFont
        switch role {
        case .regular:
            nsFont = NSFont.systemFont(ofSize: sizePt, weight: .regular)
        case .medium:
            nsFont = NSFont.systemFont(ofSize: sizePt, weight: .medium)
        case .semibold:
            nsFont = NSFont.systemFont(ofSize: sizePt, weight: .semibold)
        case .bold:
            nsFont = NSFont.systemFont(ofSize: sizePt, weight: .bold)
        case .italic:
            let base = NSFont.systemFont(ofSize: sizePt, weight: .regular)
            nsFont = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        case .mono:
            nsFont = NSFont.monospacedSystemFont(ofSize: sizePt, weight: .regular)
        case .monoMedium:
            nsFont = NSFont.monospacedSystemFont(ofSize: sizePt, weight: .medium)
        }
        let ct = nsFont as CTFont
        fontCache[key] = ct
        return ct
    }

    /// Wraps text cleanly into lines fitting `maxWidthPt`, respecting explicit newlines and word boundaries.
    func wrapLines(
        text: String,
        role: FontRole,
        sizePt: CGFloat,
        maxWidthPt: CGFloat,
        maxLines: Int = 64
    ) -> [String] {
        let cleanMaxW = max(24, Int(maxWidthPt.rounded(.down)))
        let key = WrapCacheKey(
            text: text,
            role: role,
            sizeTenths: Int((sizePt * 10).rounded()),
            maxWidthInt: cleanMaxW,
            maxLines: maxLines
        )
        if let cached = wrapCache[key] { return cached }
        if wrapCache.count > 2048 { wrapCache.removeAll(keepingCapacity: true) }

        let ctFont = font(role: role, sizePt: sizePt)
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [String] = []
        result.reserveCapacity(min(paragraphs.count * 2, maxLines))

        for paraSub in paragraphs {
            if result.count >= maxLines { break }
            let para = String(paraSub)
            if para.isEmpty {
                result.append("")
                continue
            }
            let attr = NSAttributedString(
                string: para,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
            )
            let typesetter = CTTypesetterCreateWithAttributedString(attr)
            let utf16Len = (para as NSString).length
            var start = 0
            while start < utf16Len && result.count < maxLines {
                var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(cleanMaxW))
                if count <= 0 {
                    count = max(1, CTTypesetterSuggestClusterBreak(typesetter, start, Double(cleanMaxW)))
                }
                let nsRange = NSRange(location: start, length: min(count, utf16Len - start))
                var lineStr = (para as NSString).substring(with: nsRange)
                // Trim trailing spaces on soft-wrapped lines
                if start + count < utf16Len {
                    while lineStr.hasSuffix(" ") { lineStr.removeLast() }
                }
                result.append(lineStr)
                start += count
            }
        }

        if result.count == maxLines && text.count > 4 {
            // Check if truncated; add ellipsis cleanly on last line if needed
        }
        wrapCache[key] = result
        return result
    }

    /// Truncates a single line with "…" to fit `maxWidthPt`.
    func truncateSingleLine(text: String, role: FontRole, sizePt: CGFloat, maxWidthPt: CGFloat) -> String {
        let trimmed = text.replacingOccurrences(of: "\n", with: " ")
        if measureWidth(text: trimmed, role: role, sizePt: sizePt) <= maxWidthPt {
            return trimmed
        }
        let ctFont = font(role: role, sizePt: sizePt)
        let ellipsisWidth = measureWidth(text: "…", role: role, sizePt: sizePt)
        let avail = max(12, maxWidthPt - ellipsisWidth)
        let attr = NSAttributedString(
            string: trimmed,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
        )
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let count = CTTypesetterSuggestClusterBreak(typesetter, 0, Double(avail))
        if count <= 0 { return "…" }
        let sub = (trimmed as NSString).substring(to: min(count, (trimmed as NSString).length))
        return sub.trimmingCharacters(in: .whitespaces) + "…"
    }

    private func cachedCTLine(for text: String, role: FontRole, sizePt: CGFloat) -> CTLine {
        let key = LineCacheKey(
            text: text,
            role: role,
            sizeTenths: Int((sizePt * 10).rounded())
        )
        if let cached = lineCache[key] { return cached }
        if lineCache.count > 2048 { lineCache.removeAll(keepingCapacity: true) }
        let ctFont = font(role: role, sizePt: sizePt)
        let attr = NSAttributedString(
            string: text,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ctFont]
        )
        let line = CTLineCreateWithAttributedString(attr)
        lineCache[key] = line
        return line
    }

    func measureWidth(text: String, role: FontRole, sizePt: CGFloat) -> CGFloat {
        if text.isEmpty { return 0 }
        let line = cachedCTLine(for: text, role: role, sizePt: sizePt)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    /// Hit-tests a horizontal point offset (relative to the line's origin) and returns the closest UTF-16 code unit index.
    func characterIndex(in text: String, atXPt xPt: CGFloat, role: FontRole, sizePt: CGFloat) -> Int {
        let utf16Len = (text as NSString).length
        if utf16Len == 0 || xPt <= 0 { return 0 }
        let line = cachedCTLine(for: text, role: role, sizePt: sizePt)
        let rawIndex = CTLineGetStringIndexForPosition(line, CGPoint(x: xPt, y: 0))
        if rawIndex == kCFNotFound {
            let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            return xPt >= lineWidth ? utf16Len : 0
        }
        return max(0, min(utf16Len, rawIndex))
    }

    /// Returns the horizontal point offset from the line's origin for a given UTF-16 code unit index.
    func xOffset(in text: String, atUTF16Index index: Int, role: FontRole, sizePt: CGFloat) -> CGFloat {
        let utf16Len = (text as NSString).length
        if utf16Len == 0 || index <= 0 { return 0 }
        let clamped = max(0, min(utf16Len, index))
        let line = cachedCTLine(for: text, role: role, sizePt: sizePt)
        let offset = CTLineGetOffsetForStringIndex(line, clamped, nil)
        return max(0, offset)
    }

    /// Measures the exact cell advance width and line height in points for a monospaced terminal grid.
    func measureMonospaceCell(sizePt: CGFloat) -> (widthPt: CGFloat, heightPt: CGFloat) {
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

    /// Rasterizes (or fetches cached) CoreText line into the Metal RGBA8 atlas.
    func entry(for text: String, role: FontRole, sizePt: CGFloat, backingScale: CGFloat) -> AtlasEntry? {
        if text.isEmpty { return nil }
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
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1)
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

        let colorSpace = CGColorSpaceCreateDeviceRGB()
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
