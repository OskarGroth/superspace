import CoreGraphics
import Foundation
import Metal
import XCTest
@testable import SuperspaceCore

final class ZeroKitPhase14GlyphAtlasTests: XCTestCase {
    func testMultiPageR8MonoAndLazyRGBAEmojiAllocation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)

        // CoreTextAtlas must allocate ZERO GPU pages at init (production routes glyph rasterization strictly to ZeroKit).
        XCTAssertEqual(atlas.pageCount, 0)

        // Pure monochrome text lazily allocates Page 0 as 512x512 .r8Unorm (256 KB vs 16 MiB) — zero .rgba8Unorm allocation!
        var monoVerts: [TextVertexGPU] = []
        var monoRuns: [TextPageRun] = []
        _ = atlas.appendGlyphQuads(
            text: "Superspace Direct-to-Metal Optical Typography",
            xPt: 10, yPt: 10,
            role: .regular, sizePt: 14,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 2.0,
            into: &monoVerts,
            pageRuns: &monoRuns
        )
        XCTAssertEqual(atlas.pageCount, 1, "Monochrome text must lazily allocate exactly one .r8Unorm page")
        XCTAssertEqual(atlas.pages[0].pixelFormat, .r8Unorm)
        XCTAssertEqual(atlas.pages[0].width, 512)
        XCTAssertEqual(atlas.pages[0].height, 512)
        XCTAssertEqual(monoRuns.count, 1)
        XCTAssertEqual(monoRuns[0].pageIndex, 0)
        XCTAssertEqual(monoRuns[0].vertexCount, monoVerts.count)

        // Adding a color emoji lazily allocates Page 1 as 512x512 .rgba8Unorm and emits multi-page runs.
        var mixedVerts: [TextVertexGPU] = []
        var mixedRuns: [TextPageRun] = []
        _ = atlas.appendGlyphQuads(
            text: "Launch 🚀 Ready",
            xPt: 10, yPt: 40,
            role: .regular, sizePt: 14,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 2.0,
            into: &mixedVerts,
            pageRuns: &mixedRuns
        )
        XCTAssertEqual(atlas.pageCount, 2, "Color emoji must lazily allocate a separate .rgba8Unorm page")
        XCTAssertEqual(atlas.pages[1].pixelFormat, .rgba8Unorm)
        XCTAssertEqual(atlas.pages[1].width, 512)
        XCTAssertTrue(mixedRuns.contains(where: { $0.pageIndex == 0 }))
        XCTAssertTrue(mixedRuns.contains(where: { $0.pageIndex == 1 }))
        XCTAssertEqual(mixedRuns.reduce(0) { $0 + $1.vertexCount }, mixedVerts.count)

        // Color-first allocation on a fresh atlas must still keep Page 0 `.r8Unorm` and place color emoji on Page 1.
        let colorFirstAtlas = CoreTextAtlas(device: device)
        var emojiVerts: [TextVertexGPU] = []
        var emojiRuns: [TextPageRun] = []
        _ = colorFirstAtlas.appendGlyphQuads(
            text: "🚀",
            xPt: 10, yPt: 10,
            role: .regular, sizePt: 14,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 2.0,
            into: &emojiVerts,
            pageRuns: &emojiRuns
        )
        XCTAssertEqual(colorFirstAtlas.texture.pixelFormat, .r8Unorm, "Primary atlas texture must stay .r8Unorm even on color-first allocation")
        XCTAssertEqual(colorFirstAtlas.pageCount, 2)
        XCTAssertEqual(colorFirstAtlas.pages[1].pixelFormat, .rgba8Unorm)
    }

    func testRetiredPagesRetentionWindowAndBeginFrameReclaim() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        // Materialize Page 0 so clearAtlas has an active page to retire into the 0.35s safety window.
        _ = atlas.texture
        let t0: CFTimeInterval = 100.0
        atlas.clearAtlas(now: t0)
        XCTAssertEqual(atlas.retiredPageBatchCount, 1, "clearAtlas must retain old pages for 0.35s cross-canvas GPU safety")

        // Before 0.35s, retired pages remain alive
        atlas.beginFrame(now: t0 + 0.20)
        XCTAssertEqual(atlas.retiredPageBatchCount, 1)

        // Past 0.35s, beginFrame releases retired pages
        atlas.beginFrame(now: t0 + 0.40)
        XCTAssertEqual(atlas.retiredPageBatchCount, 0)
    }

    func testFixedPitchMonoFastPathMatchesIndependentCoreTextAndNarrowWidthsFit() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)

        // Compare mono fast path against an independent CoreText CTLine measurement (not against itself).
        let sample = "0123456789abcdef"
        let monoFont = atlas.font(role: .mono, sizePt: 13)
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(
            string: sample,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): monoFont]
        ))
        let independentW = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
        let measuredW = atlas.measureWidth(text: sample, role: .mono, sizePt: 13)
        XCTAssertEqual(measuredW, independentW, accuracy: 0.1, "Mono ASCII fast path must match independent CoreText advance")

        // Narrow truncation widths (e.g. 12pt at 13pt regular) must strictly obey requested width (never overflow to 21.67pt).
        let narrowTrunc = atlas.truncateSingleLine(text: "MMMMMM", role: .regular, sizePt: 13, maxWidthPt: 12.0)
        XCTAssertLessThanOrEqual(
            atlas.measureWidth(text: narrowTrunc, role: .regular, sizePt: 13),
            12.01,
            "Narrow truncateSingleLine must strictly fit within maxWidthPt"
        )
        let impossibleTrunc = atlas.truncateSingleLine(text: "MMMMMM", role: .regular, sizePt: 13, maxWidthPt: 2.0)
        XCTAssertEqual(impossibleTrunc, "", "When even ellipsis cannot fit, truncateSingleLine must return empty")

        // RTL hit-testing invariant must remain intact (x=0 is NOT hardcoded to logical index 0 for Arabic).
        let rtl = "مرحبا"
        let xAtStart = atlas.xOffset(in: rtl, atUTF16Index: 0, role: .regular, sizePt: 14)
        let xAtEnd = atlas.xOffset(in: rtl, atUTF16Index: (rtl as NSString).length, role: .regular, sizePt: 14)
        XCTAssertGreaterThan(xAtStart, xAtEnd, "RTL logical start must sit to the right of logical end")
        let idxAtLeftEdge = atlas.characterIndex(in: rtl, atXPt: 0, role: .regular, sizePt: 14)
        XCTAssertEqual(idxAtLeftEdge, (rtl as NSString).length, "x=0 on RTL line must hit logical end, not 0")
    }

    func testNoMidFrameAtlasResetDuringPageSpillAndBoundedRetiredBatches() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let genBefore = atlas.resetCount

        // Emit large glyphs across multiple fonts/sizes within a single frame -> spills from 512px Page 0 to 2048px Page 1
        // WITHOUT ever resetting `resetCount` mid-frame!
        var verts: [TextVertexGPU] = []
        var runs: [TextPageRun] = []
        for size in stride(from: 24.0, through: 64.0, by: 4.0) {
            _ = atlas.appendGlyphQuads(
                text: "ABCDEFGHIJKLMNO",
                xPt: 0, yPt: Float(size),
                role: .bold, sizePt: CGFloat(size),
                color: SIMD4<Float>(1, 1, 1, 1),
                clipPx: .zero, scale: 2.0,
                into: &verts,
                pageRuns: &runs
            )
        }
        XCTAssertEqual(atlas.resetCount, genBefore, "Multi-page spill inside a frame must NEVER recycle mid-frame")
        XCTAssertGreaterThanOrEqual(atlas.pageCount, 2, "Large glyph burst must spill from 512px Page 0 to 2048px Page 1")
        XCTAssertEqual(runs.reduce(0) { $0 + $1.vertexCount }, verts.count)

        // Rapid repeated clearAtlas calls must cap retiredPageBatchCount at <= 2 (no unbounded accumulation).
        for i in 0..<10 {
            atlas.clearAtlas(now: 100.0 + Double(i) * 0.01)
        }
        XCTAssertLessThanOrEqual(atlas.retiredPageBatchCount, 2, "Retired page batches must remain strictly bounded")
    }

    func testSymbolRasterizerAndGPUDrawScale() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        atlas.symbolRasterizer = { _, pointSize, _, scale in
            let side = max(4, Int((pointSize * scale).rounded()))
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.setFillColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1.0)
            ctx.fillEllipse(in: CGRect(x: 2, y: 2, width: side - 4, height: side - 4))
            return ctx.makeImage()
        }

        let sel = NativeTextSelectionController()
        let renderCtx = RenderContext(atlas: atlas, selection: sel)
        renderCtx.scale = 2.0
        let drew1 = renderCtx.drawSymbol("sparkles", cx: 50, cy: 50, pointSize: 16, color: SIMD4<Float>(1, 1, 1, 1), drawScale: 1.0)
        let drew2 = renderCtx.drawSymbol("sparkles", cx: 90, cy: 50, pointSize: 16, color: SIMD4<Float>(1, 1, 1, 1), drawScale: 1.5)
        XCTAssertTrue(drew1 && drew2)
        XCTAssertEqual(atlas.cachedSymbolCount, 1, "GPU drawScale must reuse single cached symbol entry with zero re-rasterization")
        XCTAssertEqual(renderCtx.layerText[renderCtx.activeLayer.rawValue].count, 12)
        XCTAssertEqual(renderCtx.layerTextPageRuns[renderCtx.activeLayer.rawValue].last?.vertexCount, 12)
    }
}
