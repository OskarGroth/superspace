import XCTest
import Metal
import CoreGraphics
import simd
@testable import SuperspaceCore

final class ZeroKitPhase15LiquidGlassTests: XCTestCase {
    private final class DummyWebProvider: WebTextureProvider {
        var latestTexture: MTLTexture? = nil
        var isAvailable: Bool = false
        var isRunning: Bool = false
        var frameCount: UInt64 = 0
        var statusNote: String = ""
    }

    private final class DummyTerminalProvider: TerminalSurfaceProvider {
        let emulator = TerminalEmulator(cols: 80, rows: 24, maxScrollback: 200)
        var isRunning: Bool = false
        var title: String = "Terminal"

        func snapshot() -> TerminalSnapshot { emulator.snapshot() }
        func resize(cols: Int, rows: Int) { emulator.resize(cols: cols, rows: rows) }
        func extractCommandOutput(blockId: UInt64, maxLines: Int) -> String? { nil }
        func formatAskAgentDraft(blockId: UInt64) -> String? { nil }
    }

    private func makeTestRenderer() throws -> MetalRenderer {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        return try MetalRenderer(
            device: device,
            webProvider: DummyWebProvider(),
            terminalProvider: DummyTerminalProvider()
        )
    }

    private func makeTestState() -> WorkspaceState {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4399")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.companionSlots = [.diffs]
        state.snapSpaceSlotTransitions()
        return state
    }

    func testSixMipRGBA16FloatGlassPyramidAllocationOddIntraBucketAndVolatileRecovery() throws {
        let renderer = try makeTestRenderer()
        let state = makeTestState()
        state.themeSpring.snap(to: 0.0)
        renderer.commandPalette.open(state: state)

        let tex = renderer.renderToTexture(state: state, sizePt: CGSize(width: 1200, height: 800), backingScale: 2.0)
        XCTAssertNotNil(tex)
        XCTAssertTrue(renderer.precompiledMetallibLoaded, "Phase 1.5 shaders must load from embedded FNV-1a-verified .metallib")
        XCTAssertTrue(renderer.lastGlassPyramidValid, "6-mip .rgba16Float pyramid should complete cleanly when glass is present")
        XCTAssertFalse(renderer.lastGlassPyramidUsedFallback)

        let mipInfo = try XCTUnwrap(renderer.glassMipTextureInfo)
        XCTAssertEqual(mipInfo.pixelFormat, .rgba16Float)
        XCTAssertEqual(mipInfo.mipCount, 6, "2560x1792 bucket -> 640x448 quarter-res mip0 should allocate full 6-level pyramid")
        let bucket = renderer.currentBucketSizePx
        XCTAssertEqual(mipInfo.width, max(2, bucket.width / 4))
        XCTAssertEqual(mipInfo.height, max(2, bucket.height / 4))

        // Odd-sized intra-bucket live resize must cause zero reallocations and keep valid 6-mip pyramid.
        let allocsBefore = renderer.targetAllocationCount
        for oddSize in [CGSize(width: 1187, height: 793), CGSize(width: 1213, height: 811)] {
            let resized = try XCTUnwrap(renderer.renderToTexture(state: state, sizePt: oddSize, backingScale: 2.0))
            XCTAssertTrue(renderer.lastGlassPyramidValid)
            let img = try XCTUnwrap(renderer.makeDisplayP3CGImage(from: resized))
            XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(img).passed)
        }
        XCTAssertEqual(renderer.targetAllocationCount, allocsBefore, "Odd intra-bucket sizes must reuse 6-mip pyramid without reallocating")

        // Verify 1x and 3x backing scales render cleanly with normalized point frost.
        for scale: CGFloat in [1.0, 3.0] {
            let scaled = try XCTUnwrap(renderer.renderToTexture(state: state, sizePt: CGSize(width: 900, height: 600), backingScale: scale))
            XCTAssertTrue(renderer.lastGlassPyramidValid)
            let img = try XCTUnwrap(renderer.makeDisplayP3CGImage(from: scaled))
            XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(img).passed)
        }

        // Idle volatile reclaim + wake recovery must cleanly cover glassMipTex.
        renderer.enterIdleMemoryReclaim()
        XCTAssertTrue(renderer.areOffscreenTargetsVolatile)
        _ = renderer.wakeFromIdleMemoryReclaim()
        XCTAssertFalse(renderer.areOffscreenTargetsVolatile)

        let texAfterWake = renderer.renderToTexture(state: state, sizePt: CGSize(width: 1200, height: 800), backingScale: 2.0)
        XCTAssertNotNil(texAfterWake)
        XCTAssertTrue(renderer.lastGlassPyramidValid)
    }

    func testCommit417ce8eEncoderAndAllocationFailuresFallBackWithoutDroppingFrames() throws {
        let renderer = try makeTestRenderer()
        let state = makeTestState()
        state.themeSpring.snap(to: 1.0) // Light Opal
        renderer.commandPalette.open(state: state)

        // Verify allocation failure (-2), Pass 1 (-1), mip 0 (0), mip 3 (3), and final mip 5 (5) all fall back safely.
        for failStage in [-2, -1, 0, 3, 5] {
            renderer.debugFailGlassEncoderAtStage = failStage
            let outTex = try XCTUnwrap(renderer.renderToTexture(state: state, sizePt: CGSize(width: 1000, height: 700), backingScale: 2.0))
            XCTAssertFalse(renderer.lastGlassPyramidValid, "Pyramid must be marked invalid when stage \(failStage) fails")
            XCTAssertTrue(renderer.lastGlassPyramidUsedFallback, "Must explicitly fall back to fallbackGlassTex at stage \(failStage)")
            let img = try XCTUnwrap(renderer.makeDisplayP3CGImage(from: outTex))
            XCTAssertEqual(img.width, 2000)
            XCTAssertEqual(img.height, 1400)
            XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(img).passed)
        }

        // Clearing the hook restores normal valid 6-mip pyramid allocation & encoding immediately.
        renderer.debugFailGlassEncoderAtStage = nil
        let recovered = renderer.renderToTexture(state: state, sizePt: CGSize(width: 1000, height: 700), backingScale: 2.0)
        XCTAssertNotNil(recovered)
        XCTAssertTrue(renderer.lastGlassPyramidValid)
        XCTAssertFalse(renderer.lastGlassPyramidUsedFallback)
    }

    func testHardwareGlyphVibrancyBlendOutputsEmojiSafetyFractionalOriginAndContrast() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw XCTSkip("No Metal GPU available")
        }
        let pipelines = try MetalPipelineLibrary.shared(for: device)
        let atlas = CoreTextAtlas(device: device)

        // Contrast propagation: High contrast produces stronger vibrant delta than Standard.
        let stdDark = GlyphVibrancy.resolvedGlassSecondary(lightMode: 0.0, contrastFactor: PaletteContrast.standard.factor, fallbackColor: .zero)
        let highDark = GlyphVibrancy.resolvedGlassSecondary(lightMode: 0.0, contrastFactor: PaletteContrast.high.factor, fallbackColor: .zero)
        XCTAssertEqual(stdDark.vibrancy, GlyphVibrancy.plusLighter)
        XCTAssertEqual(highDark.vibrancy, GlyphVibrancy.plusLighter)
        XCTAssertGreaterThan(highDark.color.x, stdDark.color.x)

        let midTrans = GlyphVibrancy.resolvedGlassSecondary(lightMode: 0.5, contrastFactor: 1.0, fallbackColor: SIMD4<Float>(0.5, 0.5, 0.5, 0.8))
        XCTAssertEqual(midTrans.vibrancy, GlyphVibrancy.none, "Mid-transition theme morph must fall back to standard alpha")

        // Mixed emoji + text run on BOTH integer (baked) AND fractional (direct) xPt must force emoji to .none.
        var bakedVerts: [TextVertexGPU] = []
        var bakedRuns: [TextPageRun] = []
        atlas.appendGlyphQuads(text: "Hi 🚀 ok", xPt: 10.0, yPt: 0, role: .medium, sizePt: 16, color: SIMD4<Float>(0.5, 0.5, 0.5, 1), clipPx: .zero, scale: 2.0, vibrancy: .plusDarker, into: &bakedVerts, pageRuns: &bakedRuns)
        XCTAssertTrue(bakedRuns.contains(where: { $0.vibrancy == GlyphVibrancy.plusDarker }))
        XCTAssertTrue(bakedRuns.contains(where: { $0.vibrancy == GlyphVibrancy.none }), "Baked mixed text+emoji must force emoji quad to vibrancy .none")

        var directVerts: [TextVertexGPU] = []
        var directRuns: [TextPageRun] = []
        atlas.appendGlyphQuads(text: "Hi 🚀 ok", xPt: 10.35, yPt: 0, role: .medium, sizePt: 16, color: SIMD4<Float>(0.5, 0.5, 0.5, 1), clipPx: .zero, scale: 2.0, vibrancy: .plusDarker, into: &directVerts, pageRuns: &directRuns)
        XCTAssertTrue(directRuns.contains(where: { $0.vibrancy == GlyphVibrancy.plusDarker }))
        XCTAssertTrue(directRuns.contains(where: { $0.vibrancy == GlyphVibrancy.none }), "Fractional-origin direct mixed text+emoji must force emoji quad to vibrancy .none")

        // GPU pixel proof: draw glyphs with plusLighter and plusDarker onto a 0.5 mid-gray target.
        func renderVibrantMinMaxR(vibrancy: GlyphVibrancy) throws -> (minR: UInt8, maxR: UInt8) {
            let w = 128, h = 128
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .shared
            let dst = try XCTUnwrap(device.makeTexture(descriptor: desc))

            var verts: [TextVertexGPU] = []
            var runs: [TextPageRun] = []
            atlas.appendGlyphQuads(
                text: "MMM",
                xPt: 8, yPt: 14,
                role: .bold, sizePt: 24,
                color: SIMD4<Float>(0.45, 0.45, 0.45, 1.0),
                clipPx: .zero, scale: 2.0,
                vibrancy: vibrancy,
                into: &verts, pageRuns: &runs
            )
            XCTAssertFalse(verts.isEmpty)
            let vbuf = try XCTUnwrap(device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<TextVertexGPU>.stride, options: .storageModeShared))
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = dst
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
            rp.colorAttachments[0].storeAction = .store
            let enc = try XCTUnwrap(cmd.makeRenderCommandEncoder(descriptor: rp))
            enc.setRenderPipelineState(vibrancy == .plusLighter ? pipelines.textVibrantLighterPipeline : pipelines.textVibrantDarkerPipeline)
            let pageTex = atlas.pages[runs[0].pageIndex]
            var u = TextPassUniformsGPU(
                resolution: SIMD2<Float>(Float(w), Float(h)),
                isR8Page: pageTex.pixelFormat == .r8Unorm ? 1.0 : 0.0,
                vibrancyMode: Float(vibrancy.rawValue)
            )
            enc.setVertexBuffer(vbuf, offset: 0, index: 0)
            enc.setVertexBytes(&u, length: MemoryLayout<TextPassUniformsGPU>.stride, index: 1)
            enc.setFragmentTexture(pageTex, index: 0)
            enc.setFragmentBytes(&u, length: MemoryLayout<TextPassUniformsGPU>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: verts.count)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()

            var pixels = [UInt8](repeating: 0, count: w * h * 4)
            dst.getBytes(&pixels, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            var minR: UInt8 = 255
            var maxR: UInt8 = 0
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let r = pixels[i + 2] // BGRA
                if r < minR { minR = r }
                if r > maxR { maxR = r }
            }
            return (minR, maxR)
        }

        let lighter = try renderVibrantMinMaxR(vibrancy: .plusLighter)
        XCTAssertGreaterThan(lighter.maxR, 180, "plusLighter must additively lift pixels above mid-gray (~128)")
        XCTAssertGreaterThanOrEqual(lighter.minR, 126, "plusLighter must never darken below background mid-gray")

        let darker = try renderVibrantMinMaxR(vibrancy: .plusDarker)
        XCTAssertLessThan(darker.minR, 75, "plusDarker must subtractively darken pixels below mid-gray (~128)")
        XCTAssertLessThanOrEqual(darker.maxR, 130, "plusDarker must never brighten above background mid-gray")
    }

    func testScrollEdgePocketBottomAnchoredOverflowSemanticsAndScissorIsolation() throws {
        let renderer = try makeTestRenderer()
        let state = makeTestState()
        state.themeSpring.snap(to: 1.0) // Light Opal (also exercises ascending smoothstep adaptive boost)
        // Add extra entries so chat definitely overflows vertically beyond the viewport height.
        for i in 0..<24 {
            state.entries.append(ChatEntry(
                id: "p15-msg-\(i)",
                kind: i % 2 == 0 ? "user" : "assistant",
                text: "Transcript message #\(i) verifying top scroll-edge optical blur pocket overflow behavior and strict scissor bounds.",
                toolName: nil,
                isError: false
            ))
        }

        // Prime layout to discover `threadMaxScrollY` (bottom-anchored: 0 = bottom, maxScrollY = very top).
        state.threadScrollY = 0.0
        let sceneAtBottom = renderer.prepareScene(state: state, windowW: 1200, windowH: 760, scale: 2.0)
        let maxScroll = try XCTUnwrap(sceneAtBottom.threadMaxScrollY)
        XCTAssertGreaterThan(maxScroll, 100.0, "Long thread must overflow vertically")

        // At bottom (`threadScrollY == 0`), content overflows above `viewportRectPt.minY` -> pocket MUST be active!
        let pocket = try XCTUnwrap(sceneAtBottom.scrollEdgePocket)
        XCTAssertGreaterThan(pocket.intensity, 0.9)
        XCTAssertGreaterThanOrEqual(pocket.topInsetPt, 48.0, "Pocket must anchor below Chat Header")
        XCTAssertGreaterThan(pocket.leadingInsetPt, 120.0, "Pocket must stay strictly inside chat column, never covering sidebar")

        // Scrolled all the way to the oldest message at the top (`threadScrollY == maxScroll`) -> zero overflow above top -> pocket nil!
        state.threadScrollY = maxScroll
        let sceneAtVeryTop = renderer.prepareScene(state: state, windowW: 1200, windowH: 760, scale: 2.0)
        XCTAssertNil(sceneAtVeryTop.scrollEdgePocket, "Pocket must deactivate when scrolled all the way to the top (zero overflow above)")

        // Pixel isolation check: render the SAME scene with pocket vs without pocket and confirm
        // pixels INSIDE the pocket band change while sidebar & header pixels outside the scissor stay identical!
        state.threadScrollY = 0.0
        let sceneWithPocket = renderer.prepareScene(state: state, windowW: 1200, windowH: 760, scale: 2.0)
        let texWith = try XCTUnwrap(renderer.encodeOffscreen(scene: sceneWithPocket, state: state))
        var pxWith = [UInt8](repeating: 0, count: texWith.width * texWith.height * 4)
        texWith.getBytes(&pxWith, bytesPerRow: texWith.width * 4, from: MTLRegionMake2D(0, 0, texWith.width, texWith.height), mipmapLevel: 0)

        let sceneWithoutPocket = RenderScene(
            hitRegions: sceneWithPocket.hitRegions,
            secondaryTextFields: sceneWithPocket.secondaryTextFields,
            accessibilitySnapshot: sceneWithPocket.accessibilitySnapshot,
            composerRectPt: sceneWithPocket.composerRectPt,
            capsuleRectPt: sceneWithPocket.capsuleRectPt,
            modalPromptRectPt: sceneWithPocket.modalPromptRectPt,
            webSlotRectPt: sceneWithPocket.webSlotRectPt,
            terminalSlotRectPt: sceneWithPocket.terminalSlotRectPt,
            diffsSlotRectPt: sceneWithPocket.diffsSlotRectPt,
            surfaceSlotRectPt: sceneWithPocket.surfaceSlotRectPt,
            slotRectsPt: sceneWithPocket.slotRectsPt,
            activeArtifactRectPt: sceneWithPocket.activeArtifactRectPt,
            chatColumnRectPt: sceneWithPocket.chatColumnRectPt,
            chatThreadViewportRectPt: sceneWithPocket.chatThreadViewportRectPt,
            sidebarWidthPt: sceneWithPocket.sidebarWidthPt,
            webSlotGeo: sceneWithPocket.webSlotGeo,
            shaderSlotGeo: sceneWithPocket.shaderSlotGeo,
            glassBandsPx: sceneWithPocket.glassBandsPx,
            cloudRegions: sceneWithPocket.cloudRegions,
            scrollEdgePocket: nil,
            fullyCoveredByOpaqueSlot: sceneWithPocket.fullyCoveredByOpaqueSlot,
            webSlotSizePt: sceneWithPocket.webSlotSizePt,
            terminalGridSize: sceneWithPocket.terminalGridSize,
            backdropConfig: sceneWithPocket.backdropConfig,
            backdropAlpha: sceneWithPocket.backdropAlpha,
            windowSizePx: sceneWithPocket.windowSizePx,
            scale: sceneWithPocket.scale,
            lightMode: sceneWithPocket.lightMode,
            expansion: sceneWithPocket.expansion,
            elapsedTime: sceneWithPocket.elapsedTime,
            isWorking: sceneWithPocket.isWorking,
            shaderSceneIndex: sceneWithPocket.shaderSceneIndex
        )
        let texWithout = try XCTUnwrap(renderer.encodeOffscreen(scene: sceneWithoutPocket, state: state))
        var pxWithout = [UInt8](repeating: 0, count: texWithout.width * texWithout.height * 4)
        texWithout.getBytes(&pxWithout, bytesPerRow: texWithout.width * 4, from: MTLRegionMake2D(0, 0, texWithout.width, texWithout.height), mipmapLevel: 0)

        let w = texWith.width
        func maxAbsDiff(xRange: Range<Int>, yRange: Range<Int>) -> Int {
            var best = 0
            for y in yRange {
                for x in xRange {
                    let base = (y * w + x) * 4
                    for c in 0..<3 {
                        let d = abs(Int(pxWith[base + c]) - Int(pxWithout[base + c]))
                        if d > best { best = d }
                    }
                }
            }
            return best
        }

        let pocketMinX = Int(floor(pocket.leadingInsetPt * 2.0))
        let pocketMaxX = min(w, Int(ceil((1200.0 - pocket.trailingInsetPt) * 2.0)))
        let pocketMinY = Int(floor(pocket.topInsetPt * 2.0))
        let pocketMaxY = min(texWith.height, Int(ceil((pocket.topInsetPt + pocket.pocketExtentPt) * 2.0)))

        XCTAssertGreaterThan(maxAbsDiff(xRange: pocketMinX..<pocketMaxX, yRange: pocketMinY..<pocketMaxY), 2,
                             "ScrollEdgePocket must visibly modulate pixels inside the scissored top chat band")
        XCTAssertEqual(maxAbsDiff(xRange: 8..<max(16, pocketMinX - 8), yRange: pocketMinY..<pocketMaxY), 0,
                       "ScrollEdgePocket must NOT leak horizontally into Sidebar")
        XCTAssertEqual(maxAbsDiff(xRange: pocketMinX..<pocketMaxX, yRange: 10..<max(16, pocketMinY - 4)), 0,
                       "ScrollEdgePocket must NOT fog Chat Header pixels above topInsetPt")
        XCTAssertEqual(maxAbsDiff(xRange: pocketMinX..<pocketMaxX, yRange: (pocketMaxY + 8)..<min(texWith.height, pocketMaxY + 120)), 0,
                       "ScrollEdgePocket must NOT leak below pocketExtentPt")
    }
}
