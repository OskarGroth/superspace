import XCTest
import Metal
import CoreGraphics
import simd
import SuperspaceCore

final class ZeroKitPhase1EngineTests: XCTestCase {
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

    func testCoreTextAtlasIdlePurgeableAndEmptyRecovery() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        var verts: [TextVertexGPU] = []
        _ = atlas.appendGlyphQuads(
            text: "Superspace",
            xPt: 10, yPt: 10,
            role: .regular, sizePt: 14,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 2.0,
            into: &verts
        )
        XCTAssertGreaterThan(verts.count, 0)
        XCTAssertFalse(atlas.isIdlePurgeable)

        // Marking volatile is idempotent and flips state cleanly.
        XCTAssertFalse(atlas.setIdlePurgeable(true))
        XCTAssertTrue(atlas.isIdlePurgeable)
        XCTAssertFalse(atlas.setIdlePurgeable(true))

        // Normal wake without OS eviction keeps cached glyphs intact.
        let resetsBeforeNormalWake = atlas.resetCount
        XCTAssertFalse(atlas.setIdlePurgeable(false))
        XCTAssertFalse(atlas.isIdlePurgeable)
        XCTAssertEqual(atlas.resetCount, resetsBeforeNormalWake)

        // Simulate OS VRAM purge (`.empty`) while idle -> beginFrame() recovers cleanly.
        _ = atlas.setIdlePurgeable(true)
        _ = atlas.texture.setPurgeableState(.empty)
        let resetsBeforePurge = atlas.resetCount
        let recoveriesBefore = atlas.volatilePurgeRecoveries
        atlas.beginFrame()
        XCTAssertFalse(atlas.isIdlePurgeable)
        XCTAssertEqual(atlas.volatilePurgeRecoveries, recoveriesBefore + 1)
        XCTAssertEqual(atlas.resetCount, resetsBeforePurge + 1)

        // Re-rasterizing after purge recovery succeeds cleanly.
        verts.removeAll(keepingCapacity: true)
        _ = atlas.appendGlyphQuads(
            text: "Recovered",
            xPt: 10, yPt: 10,
            role: .regular, sizePt: 14,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 2.0,
            into: &verts
        )
        XCTAssertGreaterThan(verts.count, 0)
    }

    func testMetalRendererIdleMemoryReclaimAndWake() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: DummyWebProvider(),
            terminalProvider: DummyTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4399")!, demoMode: true)
        state.lightModeTarget = false
        state.backdropConfig = BackdropConfig(style: .void, environment: .obsidian)

        // Render frame 1 to allocate offscreen targets and populate glyph atlas.
        let tex1 = renderer.renderToTexture(
            state: state,
            sizePt: CGSize(width: 960, height: 640),
            backingScale: 2.0
        )
        XCTAssertNotNil(tex1)
        XCTAssertFalse(renderer.areOffscreenTargetsVolatile)
        XCTAssertFalse(renderer.atlas.isIdlePurgeable)

        // Enter idle memory reclaim: targets & atlas become volatile.
        renderer.enterIdleMemoryReclaim()
        XCTAssertTrue(renderer.areOffscreenTargetsVolatile)
        XCTAssertTrue(renderer.atlas.isIdlePurgeable)
        XCTAssertEqual(renderer.idlePurgeCount, 1)

        // Rendering again automatically wakes volatile resources cleanly with zero corruption.
        let tex2 = renderer.renderToTexture(
            state: state,
            sizePt: CGSize(width: 960, height: 640),
            backingScale: 2.0
        )
        XCTAssertNotNil(tex2)
        XCTAssertFalse(renderer.areOffscreenTargetsVolatile)
        XCTAssertFalse(renderer.atlas.isIdlePurgeable)
    }

    func testPorterDuffStraightAlphaBorderShaderDoesNotSquareAlpha() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw XCTSkip("Metal device unavailable")
        }

        let compileOpts = MTLCompileOptions()
        compileOpts.fastMathEnabled = true
        let library = try device.makeLibrary(source: MetalShaderSource.source, options: compileOpts)
        let pipeDesc = MTLRenderPipelineDescriptor()
        pipeDesc.vertexFunction = library.makeFunction(name: "uiSurfaceVertex")
        pipeDesc.fragmentFunction = library.makeFunction(name: "uiSurfaceFragment")
        pipeDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeDesc.colorAttachments[0].isBlendingEnabled = true
        pipeDesc.colorAttachments[0].rgbBlendOperation = .add
        pipeDesc.colorAttachments[0].alphaBlendOperation = .add
        pipeDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        pipeDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        pipeDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        pipeDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let pipeline = try device.makeRenderPipelineState(descriptor: pipeDesc)

        let width = 128
        let height = 128
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        texDesc.usage = [.renderTarget, .shaderRead]
        #if os(macOS)
        texDesc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        texDesc.storageMode = .shared
        #endif
        let dstTex = try XCTUnwrap(device.makeTexture(descriptor: texDesc))

        let dummyDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 2,
            height: 2,
            mipmapped: false
        )
        dummyDesc.usage = [.shaderRead]
        #if os(macOS)
        dummyDesc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        dummyDesc.storageMode = .shared
        #endif
        let dummyTex = try XCTUnwrap(device.makeTexture(descriptor: dummyDesc))

        // Border-only rect: transparent fill (0,0,0,0), white border at 50% alpha (1,1,1,0.5), 6px wide.
        // With the old `mix(rgb, border.rgb, bA)` + `max(alpha, bA)` bug, RGB became 0.5 * 0.5 = 0.25 (~64/255).
        // With exact Porter-Duff straight-alpha compositing, RGB stays 1.0 and alpha = 0.5 -> over black = ~128/255!
        var inst = UIInstanceGPU(
            rect: SIMD4<Float>(20, 20, 88, 88),
            clipRect: .zero,
            fillColor: SIMD4<Float>(0, 0, 0, 0),
            borderColor: SIMD4<Float>(1, 1, 1, 0.5),
            params0: SIMD4<Float>(0, 6.0, 0, 1.0),
            params1: .zero
        )
        var passU = UIPassUniformsGPU(resolution: SIMD2<Float>(Float(width), Float(height)))

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = dstTex
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rpd.colorAttachments[0].storeAction = .store

        let cmdBuf = try XCTUnwrap(queue.makeCommandBuffer())
        let enc = try XCTUnwrap(cmdBuf.makeRenderCommandEncoder(descriptor: rpd))
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBytes(&inst, length: MemoryLayout<UIInstanceGPU>.stride, index: 0)
        enc.setVertexBytes(&passU, length: MemoryLayout<UIPassUniformsGPU>.stride, index: 1)
        enc.setFragmentTexture(dummyTex, index: 0)
        enc.setFragmentTexture(dummyTex, index: 1)
        enc.setFragmentBytes(&passU, length: MemoryLayout<UIPassUniformsGPU>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
        enc.endEncoding()
        #if os(macOS)
        if dstTex.storageMode == .managed {
            let blit = try XCTUnwrap(cmdBuf.makeBlitCommandEncoder(), "Managed texture readback requires blit synchronization")
            blit.synchronize(resource: dstTex)
            blit.endEncoding()
        }
        #endif
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        XCTAssertEqual(cmdBuf.status, .completed)

        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        dstTex.getBytes(&bgra, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)

        // Sample right in the center of the top border strip: x = 64, y = 23 (border spans y in [20, 26]).
        let pxIdx = (23 * width + 64) * 4
        let b = Int(bgra[pxIdx + 0])
        let g = Int(bgra[pxIdx + 1])
        let r = Int(bgra[pxIdx + 2])
        XCTAssertEqual(r, 128, accuracy: 4, "Border-only rect RGB must be ~128/255 (straight alpha 0.5), not ~64/255 (alpha squared)")
        XCTAssertEqual(g, 128, accuracy: 4)
        XCTAssertEqual(b, 128, accuracy: 4)

        // Sample interior of the rect (x = 64, y = 64): must remain pure black (0, 0, 0).
        let centerIdx = (64 * width + 64) * 4
        XCTAssertEqual(bgra[centerIdx + 2], 0)
        XCTAssertEqual(bgra[centerIdx + 1], 0)
        XCTAssertEqual(bgra[centerIdx + 0], 0)
    }
}
