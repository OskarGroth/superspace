import CoreGraphics
import Foundation
import Metal
import XCTest
import ZeroKitCore
import ZeroKitTestKit
import ZeroKitUI
import simd
@testable import SuperspaceCore

final class ZeroKitPhase2EngineCutoverTests: XCTestCase {

    private final class StubWebProvider: WebTextureProvider {
        var latestTexture: MTLTexture? = nil
        var isAvailable: Bool = false
        var isRunning: Bool = false
        var frameCount: UInt64 = 0
        var statusNote: String = ""
    }

    private final class StubTerminalProvider: TerminalSurfaceProvider {
        let emulator = TerminalEmulator(cols: 80, rows: 24, maxScrollback: 200)
        var isRunning: Bool = false
        var title: String = "Terminal"
        func snapshot() -> TerminalSnapshot { emulator.snapshot() }
        func resize(cols: Int, rows: Int) { emulator.resize(cols: cols, rows: rows) }
        func extractCommandOutput(blockId: UInt64, maxLines: Int) -> String? { nil }
        func formatAskAgentDraft(blockId: UInt64) -> String? { nil }
    }

    private func makeSolidTexture(
        device: MTLDevice,
        width: Int,
        height: Int,
        bgra: (UInt8, UInt8, UInt8, UInt8)
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = device.zkCPUAccessibleTextureStorageMode
        let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            let o = i * 4
            pixels[o + 0] = bgra.0
            pixels[o + 1] = bgra.1
            pixels[o + 2] = bgra.2
            pixels[o + 3] = bgra.3
        }
        pixels.withUnsafeBytes { raw in
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: width * 4
            )
        }
        return tex
    }

    // MARK: - 1. Multi-Scene Live ZeroKitCore.Compositor Engine Parity (Dark Obsidian & Light Opal)

    @MainActor
    func testMetalRendererZeroKitCompositorRendersAllKeyScenesInDarkAndLight() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let web = StubWebProvider()
        let term = StubTerminalProvider()
        let renderer = try MetalRenderer(device: device, webProvider: web, terminalProvider: term)
        XCTAssertTrue(renderer.isZeroKitCompositorActive, "ZeroKitCore.Compositor must be the sole active engine")

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.sessionChanges = WorkspaceState.offlineSyntheticChanges
        state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.elapsedTime = 4.2

        let scenes: [(name: String, configure: () -> Void)] = [
            ("split", {
                state.companionSlots = [.diffs, .terminal]
                state.snapSpaceSlotTransitions()
                state.pendingRequests = []
                renderer.commandPalette.close()
            }),
            ("settings", {
                state.companionSlots = [.settings]
                state.snapSpaceSlotTransitions()
                state.settingsScrollSpring.snap(to: 0)
                renderer.commandPalette.close()
            }),
            ("palette", {
                state.companionSlots = [.diffs]
                state.snapSpaceSlotTransitions()
                renderer.commandPalette.open(state: state)
            }),
            ("ambient", {
                renderer.commandPalette.close()
                state.ambientAutoTuck = false
                state.setPresentationMode(.osPlane, summoned: false, immediate: true)
            })
        ]

        var expectedFrames = 0
        var atlasResetsBefore: Int? = nil
        for (name, configure) in scenes {
            for isLight in [false, true] {
                state.setPresentationMode(.window, summoned: true, immediate: true)
                state.setLightMode(isLight, immediate: true)
                configure()

                let scene = renderer.prepareScene(
                    state: state,
                    windowW: 960,
                    windowH: 640,
                    scale: 2.0,
                    useNativeOverlayComposer: false,
                    publishScene: false
                )
                if atlasResetsBefore == nil {
                    atlasResetsBefore = renderer.zeroKitCompositor.atlas.resetCount
                }
                let out = try XCTUnwrap(
                    renderer.encodeOffscreenDisplayP3(scene: scene, state: state),
                    "ZeroKitCompositor offscreen encode failed for scene=\(name) light=\(isLight)"
                )
                expectedFrames += 1
                XCTAssertEqual(out.image.width, 1920)
                XCTAssertEqual(out.image.height, 1280)
                XCTAssertEqual(out.image.colorSpace?.name as String?, CGColorSpace.displayP3 as String)
                let fb = MetalRenderer.verifyNonBlankFramebuffer(out.image)
                XCTAssertTrue(fb.passed, "ZeroKitCompositor produced blank framebuffer for scene=\(name) light=\(isLight)")
                // ZeroKit runs 1 pyramid pass normally, or 2 when Pass 1.5 refreshes the blur pyramid after
                // compositing NSScrollPocket beneath overlapping top floating glass pills.
                XCTAssertLessThanOrEqual(renderer.lastBlurPyramidPassCount, 2)
                XCTAssertEqual(renderer.atlas.pageCount, 0, "Scene=\(name) light=\(isLight) must allocate ZERO legacy CoreTextAtlas pages")
                XCTAssertTrue(renderer.ctx.layerUI.allSatisfy(\.isEmpty), "Scene=\(name) light=\(isLight) must not populate legacy layerUI")
                XCTAssertTrue(renderer.ctx.layerText.allSatisfy(\.isEmpty), "Scene=\(name) light=\(isLight) must not populate legacy layerText")
                XCTAssertTrue(renderer.ctx.imageQuads.allSatisfy(\.isEmpty), "Scene=\(name) light=\(isLight) must not populate legacy imageQuads")
            }
        }

        XCTAssertTrue(renderer.isZeroKitCompositorActive)
        XCTAssertEqual(renderer.activeAtlasResetCount, atlasResetsBefore ?? 0, "8-scene Dark/Light sweep must trigger 0 atlas resets")
        XCTAssertGreaterThan(renderer.activeCachedGlyphCount, 0)
        XCTAssertEqual(renderer.atlas.pageCount, 0, "Production ZeroKit rendering must allocate ZERO legacy CoreTextAtlas GPU pages")
        XCTAssertEqual(renderer.atlas.cachedGlyphCount, 0, "Production ZeroKit rendering must perform ZERO duplicate CoreTextAtlas glyph rasterizations")
        XCTAssertEqual(renderer.atlas.cachedSymbolCount, 0, "Production ZeroKit rendering must perform ZERO duplicate CoreTextAtlas SF Symbol rasterizations")
        XCTAssertTrue(renderer.ctx.layerUI.allSatisfy(\.isEmpty), "Production ZeroKit rendering must not churn legacy layerUI arrays")
        XCTAssertTrue(renderer.ctx.layerText.allSatisfy(\.isEmpty), "Production ZeroKit rendering must not churn legacy layerText arrays")
        XCTAssertTrue(renderer.ctx.imageQuads.allSatisfy(\.isEmpty), "Production ZeroKit rendering must not churn legacy imageQuads arrays")
        XCTAssertEqual(renderer.zeroKitEncodedFrameCount, expectedFrames)
        let ext = renderer.zeroKitExtension
        XCTAssertGreaterThan(ext.backgroundPassCount, 0, "hooks.background must encode Living Backdrop")
        XCTAssertGreaterThan(ext.orbSpritePassCount, 0, "hooks.postGlass must bake exact-painter-order overlay Living Orb sprites")

        // Verify idle reclaim forwards cleanly to both ZeroKitCore.Compositor and SuperspaceCompositorExtension
        // AND genuinely deallocates retained orb sprite MTLTextures (weak ref becomes nil, not just a Boolean flag!).
        weak let weakOrbSpriteTex: MTLTexture? = ext.frameParams.overlayOrbSpriteJobs.first?.texture
        XCTAssertNotNil(weakOrbSpriteTex, "Expected live overlay orb sprite texture before idle reclaim")
        renderer.enterIdleMemoryReclaim()
        XCTAssertFalse(ext.hasAllocatedScratchTextures, "Idle reclaim must clear all extension Cloud Mist & orb sprite caches")
        XCTAssertTrue(ext.frameParams.overlayOrbSpriteJobs.isEmpty, "Idle reclaim must drop strong orb job references from frameParams")
        XCTAssertNil(weakOrbSpriteTex, "Idle reclaim must genuinely release retained orb sprite MTLTexture allocations")
        _ = renderer.wakeFromIdleMemoryReclaim()
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.companionSlots = [.diffs]
        state.snapSpaceSlotTransitions()
        let recoveredScene = renderer.prepareScene(state: state, windowW: 640, windowH: 480, scale: 2.0, publishScene: false)
        let recovered = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: recoveredScene, state: state))
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(recovered.image).passed)

        // Verify explicit-size offscreen encode rebuilds full UI geometry (not backdrop-only synthesis)
        // AND does not clobber live desktop `isCompactPhoneLayout` state when rebuilding at narrow width (320pt).
        let fallbackScene = renderer.prepareScene(state: state, windowW: 1200, windowH: 800, scale: 2.0, publishScene: false)
        XCTAssertFalse(state.isCompactPhoneLayout)
        let fallbackOut = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: fallbackScene, state: state, widthPx: 640, heightPx: 480))
        XCTAssertEqual(fallbackOut.image.width, 640)
        XCTAssertEqual(fallbackOut.image.height, 480)
        XCTAssertFalse(state.isCompactPhoneLayout, "Explicit-size offscreen encode must not mutate live isCompactPhoneLayout")
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(fallbackOut.image).passed)
        XCTAssertGreaterThan(renderer.zeroKitCompositor.lastMetrics.uiInstances, 10, "Explicit-size offscreen encode must preserve full UI draw lists")
        XCTAssertGreaterThan(renderer.zeroKitCompositor.lastMetrics.glyphQuads, 20, "Explicit-size offscreen encode must preserve full glyph draw lists")

        // Verify fractional scale rounding (1205x800 @ 1.3x) produces exact ZeroKit-aligned pixel dimensions and preserves UI geometry
        let fracScene = renderer.prepareScene(state: state, windowW: 1205, windowH: 800, scale: 1.3, publishScene: false)
        let fracOut = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: fracScene, state: state))
        XCTAssertEqual(fracScene.windowSizePx.width, fracOut.image.width, "SceneBuilder and ZeroKit must agree on exact fractional-scale pixel width")
        XCTAssertEqual(fracScene.windowSizePx.height, fracOut.image.height, "SceneBuilder and ZeroKit must agree on exact fractional-scale pixel height")
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(fracOut.image).passed)
        XCTAssertGreaterThan(renderer.zeroKitCompositor.lastMetrics.uiInstances, 10, "Fractional-scale encode must preserve prepared UI instances")
        XCTAssertGreaterThan(renderer.zeroKitCompositor.lastMetrics.glyphQuads, 20, "Fractional-scale encode must preserve prepared glyphs")

        // Verify monotonic sceneIDs distinguish distinct prepared scenes at identical dimensions
        let sceneA = renderer.prepareScene(state: state, windowW: 800, windowH: 600, scale: 2.0, publishScene: false)
        let sceneB = renderer.prepareScene(state: state, windowW: 800, windowH: 600, scale: 2.0, publishScene: false)
        XCTAssertNotEqual(sceneA.sceneID, 0)
        XCTAssertNotEqual(sceneA.sceneID, sceneB.sceneID)

        // Verify mismatched injected MTLCommandQueue is rejected cleanly to guarantee single-queue FIFO serialization
        if let foreignQueue = device.makeCommandQueue() {
            XCTAssertThrowsError(
                try MetalRenderer(
                    device: device,
                    commandQueue: foreignQueue,
                    webProvider: StubWebProvider(),
                    terminalProvider: StubTerminalProvider()
                ),
                "MetalRenderer must reject a foreign MTLCommandQueue that does not match ZeroKit's shared FIFO queue"
            )
        }
    }

    // MARK: - 2. Cloud Mist + Live Overlay Living Orb + External Texture RetainedRefs under ZeroKitCompositor

    @MainActor
    func testCloudMistHookAndExternalSlotTextureRetainedTokenCompletion() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let ext = try SuperspaceCompositorExtension(device: device)
        let compositor = try ZeroKitCore.Compositor(device: device)
        ext.attach(to: compositor)
        defer { ext.detach(from: compositor) }

        let ctx = ZeroKitCore.RenderContext(atlas: compositor.atlas)
        ctx.theme = SuperspaceZeroKitTheme.obsidianOpal

        let previewTex = try makeSolidTexture(device: device, width: 128, height: 128, bgra: (180, 120, 230, 255))
        let completed = expectation(description: "External slot GPUCompletionRetainedToken completed")
        try autoreleasepool {
            let token = GPUCompletionRetainedToken {
                completed.fulfill()
            }
            ext.frameParams = SuperspaceCompositorFrameParams(
                backdrop: .default,
                elapsedTime: 2.0,
                lightMode: 0.0,
                activePulse: 0.3,
                backdropAlpha: 1.0,
                cloudRegions: [
                    CloudRegionGPU(
                        rect: SIMD4<Float>(40, 40, 280, 220),
                        params: SIMD4<Float>(28, 0.9, 0, 0)
                    )
                ],
                overlayTopCustomUIInstances: [
                    UIInstanceGPU(
                        rect: SIMD4<Float>(420, 260, 88, 88),
                        clipRect: .zero,
                        fillColor: SIMD4<Float>(0, 0, 0, 0),
                        borderColor: .zero,
                        params0: SIMD4<Float>(44, 0, 2, 1.0),
                        params1: SIMD4<Float>(0, 0.3, 2.0, 0)
                    )
                ]
            )
            ctx.beginFrame(viewportPt: CGSize(width: 320, height: 220), scale: 2.0, isLightMode: false, time: 2.0)
            ctx.addTexture(
                previewTex,
                in: CGRect(x: 160, y: 24, width: 136, height: 120),
                radiusPt: 14,
                contentMode: .stretch,
                alphaMode: .opaque,
                retainedRefs: [token],
                layer: .baseChrome
            )
            ctx.addLiquidGlass(CGRect(x: 24, y: 150, width: 180, height: 42), radiusPt: 18, layer: .glassChrome)
            let scene = ctx.finishScene()
            ctx.releaseFrameResources()
            let (img, _) = try compositor.encodeOffscreen(scene: scene)
            XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(img).passed)
        }
        wait(for: [completed], timeout: 3.0)
        XCTAssertEqual(ext.backgroundPassCount, 1)
        XCTAssertEqual(ext.cloudMistPassCount, 1, "Cloud Mist pass must run cleanly inside hooks.background")
        XCTAssertEqual(ext.overlayPassCount, 1, "Top Sky Capsule / Voice Living Orb must run cleanly inside hooks.overlay")
    }

    // MARK: - 3. Orb-Only Refraction Activates ZeroKit Blur Pyramid via registerGlassBandPx

    @MainActor
    func testLivingOrbOnlyActivatesZeroKitBlurPyramidViaRegisterGlassBand() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let compositor = try ZeroKitCore.Compositor(device: device)
        let ext = try SuperspaceCompositorExtension(device: device)
        ext.attach(to: compositor)
        defer { ext.detach(from: compositor) }

        let atlas = CoreTextAtlas(device: device)
        let ssCtx = SuperspaceCore.RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        let zkCtx = ZeroKitCore.RenderContext(atlas: compositor.atlas)
        zkCtx.theme = SuperspaceZeroKitTheme.obsidianOpal

        ssCtx.clearFrameLists()
        ssCtx.beginFrame(scale: 2.0, light: 0.0)
        zkCtx.beginFrame(viewportPt: CGSize(width: 320, height: 220), scale: 2.0, isLightMode: false, time: 1.5)
        ssCtx.zeroKitContext = zkCtx

        // Emit ONLY a Living Orb on `.skyFront` (zero `addSkyGlassRect`, zero `addSmokeHalo`, zero `scrollEdgePocket`).
        ssCtx.activeLayer = .skyFront
        ssCtx.addLivingOrb(
            x: 116,
            y: 66,
            size: 88,
            time: 1.5,
            params: .steady(.calm),
            opacity: 1.0
        )
        ssCtx.zeroKitContext = nil

        ext.frameParams = SuperspaceCompositorFrameParams(
            backdrop: .default,
            elapsedTime: 1.5,
            lightMode: 0.0,
            activePulse: 0.3,
            backdropAlpha: 1.0,
            overlayTopCustomUIInstances: ssCtx.zeroKitOverlayTopCustomUI
        )
        let zkScene = zkCtx.finishScene()
        XCTAssertTrue(zkScene.needsBlurPyramid, "Living Orb must trigger ZeroKit's 6-mip blur pyramid via registerGlassBandPx")
        XCTAssertEqual(ssCtx.zeroKitOverlayTopCustomUI.count, 1)

        let (img, metrics) = try compositor.encodeOffscreen(scene: zkScene)
        zkCtx.releaseFrameResources()
        XCTAssertGreaterThanOrEqual(metrics.blurPyramidPasses, 1)
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(img).passed)
        XCTAssertEqual(ext.overlayPassCount, 1)
    }

    // MARK: - 4. Production Scrolled Split Chat Inset Scroll Pocket + Header Pixel Isolation

    @MainActor
    func testProductionScrolledSplitChatInsetScrollPocketRespectsTopInsetAndHeaderIsolation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.setLightMode(false, immediate: true)
        state.companionSlots = [.diffs]
        state.snapSpaceSlotTransitions()
        // Add enough entries so the split chat overflows well past the top of its viewport.
        let baseEntries = state.entries
        for i in 0..<24 {
            state.entries.append(ChatEntry(
                id: "scroll-pocket-\(i)",
                kind: i % 2 == 0 ? "user" : "assistant",
                text: "Scroll pocket test entry \(i) with sufficient content to guarantee vertical scroll overflow past the top viewport edge.",
                toolName: nil,
                isError: false,
                toolUseId: nil,
                ts: nil
            ))
        }
        defer { state.entries = baseEntries }

        // Bottom-anchored (`threadScrollY == 0.0`): content overflows above top -> production `SceneBuilder` emits inset pocket!
        state.threadScrollY = 0.0
        let scrolledScene = renderer.prepareScene(state: state, windowW: 1200, windowH: 760, scale: 2.0, publishScene: false)
        let maxScroll = try XCTUnwrap(scrolledScene.threadMaxScrollY)
        XCTAssertGreaterThan(maxScroll, 100.0, "Long thread must overflow vertically")
        let pocket = try XCTUnwrap(scrolledScene.scrollEdgePocket, "Overflowing split chat must emit a production scrollEdgePocket")
        XCTAssertGreaterThan(pocket.topInsetPt, 12.0, "Split chat pocket must sit below the chat header bar (topInsetPt > 0)")

        let ext = renderer.zeroKitExtension
        XCTAssertEqual(ext.frameParams.insetScrollEdgePocket, pocket, "MetalRenderer must route topInsetPt > 0 pocket through hooks.postGlass")
        let beforeCount = ext.insetScrollEdgePocketPassCount
        let scrolledOut = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scrolledScene, state: state))
        XCTAssertEqual(ext.insetScrollEdgePocketPassCount, beforeCount + 1, "Production inset scroll pocket pass must execute")
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(scrolledOut.image).passed)

        // Render the EXACT same scroll position with `insetScrollEdgePocket = nil` to prove pixel isolation:
        // header pixels ABOVE `topInsetPt` stay identical while pixels INSIDE the pocket band change!
        let scrolledSceneNoPocket = renderer.prepareScene(state: state, windowW: 1200, windowH: 760, scale: 2.0, publishScene: false)
        ext.frameParams.insetScrollEdgePocket = nil
        let noPocketOut = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scrolledSceneNoPocket, state: state))

        let dp0 = try XCTUnwrap(noPocketOut.image.dataProvider?.data)
        let dp1 = try XCTUnwrap(scrolledOut.image.dataProvider?.data)
        let b0 = CFDataGetBytePtr(dp0)!
        let b1 = CFDataGetBytePtr(dp1)!
        let w = scrolledOut.image.width
        let h = scrolledOut.image.height
        let bpr = scrolledOut.image.bytesPerRow
        let bpp = scrolledOut.image.bitsPerPixel / 8

        func maxAbsDiff(xRange: Range<Int>, yRange: Range<Int>) -> Int {
            var best = 0
            for y in yRange {
                for x in xRange {
                    let o = y * bpr + x * bpp
                    for c in 0..<3 {
                        let d = abs(Int(b0[o + c]) - Int(b1[o + c]))
                        if d > best { best = d }
                    }
                }
            }
            return best
        }

        let pocketMinX = max(0, Int(floor(pocket.leadingInsetPt * 2.0)))
        let pocketMaxX = min(w, Int(ceil((1200.0 - pocket.trailingInsetPt) * 2.0)))
        let pocketMinY = max(0, Int(floor(pocket.topInsetPt * 2.0)))
        let pocketMaxY = min(h, Int(ceil((pocket.topInsetPt + pocket.pocketExtentPt) * 2.0)))

        XCTAssertGreaterThan(
            maxAbsDiff(xRange: pocketMinX..<pocketMaxX, yRange: pocketMinY..<pocketMaxY),
            2,
            "Inset scroll pocket must visibly modulate pixels inside [topInsetPt ..< topInsetPt + pocketExtentPt]"
        )
        XCTAssertEqual(
            maxAbsDiff(xRange: pocketMinX..<pocketMaxX, yRange: 10..<max(16, pocketMinY - 4)),
            0,
            "Inset scroll pocket must NEVER fog or tint the chat header above topInsetPt"
        )
        XCTAssertEqual(
            maxAbsDiff(xRange: 8..<max(16, pocketMinX - 8), yRange: pocketMinY..<pocketMaxY),
            0,
            "Inset scroll pocket must NOT leak horizontally into Sidebar"
        )
        XCTAssertEqual(
            maxAbsDiff(xRange: pocketMinX..<pocketMaxX, yRange: (pocketMaxY + 8)..<min(h, pocketMaxY + 120)),
            0,
            "Inset scroll pocket must NOT leak below pocketExtentPt"
        )

        // Scrolled all the way to the top -> pocket must deactivate cleanly.
        state.threadScrollY = maxScroll
        let topScene = renderer.prepareScene(state: state, windowW: 1200, windowH: 760, scale: 2.0, publishScene: false)
        XCTAssertNil(topScene.scrollEdgePocket)
    }

    // MARK: - 5. Leak-Free GPU Completion Box Unblocks Idle Reclaim When onGpuCompleted Is Skipped

    @MainActor
    func testZeroKitCompletionBoxReleasesInflightAndTriggersIdleReclaimWhenOnGpuCompletedSkipped() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let initialPurgeCount = renderer.idlePurgeCount

        // Simulate an armed ZeroKit submission where Metal completes with an error / invalid GPU timestamp
        // (so ZeroKit's `onGpuCompleted` is skipped and only `retainedRefs` deinit runs).
        autoreleasepool {
            let box = renderer.debugArmZeroKitCompletionBoxForTest()
            XCTAssertEqual(renderer.currentInflightGPUFrames, 1)
            XCTAssertEqual(renderer.pendingZeroKitCompletionBoxCount, 1)

            // Request idle memory reclaim while GPU frame is still in flight -> must defer until completion!
            renderer.enterIdleMemoryReclaim()
            XCTAssertEqual(renderer.idlePurgeCount, initialPurgeCount, "Idle reclaim must defer while frame is in flight")
            _ = box
        }

        XCTAssertEqual(renderer.currentInflightGPUFrames, 0, "Deinit of armed completion box must decrement inflightGPUFrames")
        XCTAssertEqual(renderer.pendingZeroKitCompletionBoxCount, 0, "Deinit must remove armed completion box")

        let reclaimed = expectation(description: "Deferred idle reclaim executed on main queue")
        DispatchQueue.main.async {
            reclaimed.fulfill()
        }
        wait(for: [reclaimed], timeout: 2.0)
        XCTAssertEqual(renderer.idlePurgeCount, initialPurgeCount + 1, "Deferred idle reclaim must complete once inflightGPUFrames hits 0")
    }

    // MARK: - 6. Fullscreen Aspect-Fit External Preview Preserves Aspect Ratio & Opaque Matte Gutters

    @MainActor
    func testExternalPreviewTexturePreservesAspectRatioAndOpaqueGutterUnderZeroKitCompositor() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let web = StubWebProvider()
        // Deliberately wide 4:1 texture with dark corners and bright cyan center so the 4-corner trimmed-mean
        // matte differs sharply from the fitted center AND remains 100% opaque (alpha == 255) in fullscreen gutters!
        let texW = 256
        let texH = 64
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: texW, height: texH, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = device.zkCPUAccessibleTextureStorageMode
        let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        var pixels = [UInt8](repeating: 0, count: texW * texH * 4)
        for y in 0..<texH {
            for x in 0..<texW {
                let o = (y * texW + x) * 4
                let isCorner = (x < 8 || x >= texW - 8) && (y < 8 || y >= texH - 8)
                if isCorner {
                    pixels[o + 0] = 30; pixels[o + 1] = 32; pixels[o + 2] = 38; pixels[o + 3] = 255
                } else {
                    pixels[o + 0] = 255; pixels[o + 1] = 220; pixels[o + 2] = 40; pixels[o + 3] = 255
                }
            }
        }
        pixels.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, texW, texH), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: texW * 4)
        }
        web.latestTexture = tex
        web.isAvailable = true
        web.isRunning = true

        let renderer = try MetalRenderer(
            device: device,
            webProvider: web,
            terminalProvider: StubTerminalProvider()
        )

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.setLightMode(false, immediate: true)
        state.companionSlots = [.web]
        state.expansionSpring.snap(to: 1.0)
        state.snapSpaceSlotTransitions()

        let scene = renderer.prepareScene(
            state: state,
            windowW: 960,
            windowH: 640,
            scale: 2.0,
            publishScene: false
        )
        let webGeo = try XCTUnwrap(scene.webSlotGeo, "Expected active .web companion slot geometry")
        let out = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
        let img = out.image

        let dp = try XCTUnwrap(img.dataProvider?.data)
        let bytes = CFDataGetBytePtr(dp)!
        let bpr = img.bytesPerRow
        let bpp = img.bitsPerPixel / 8

        let midX = min(img.width - 1, max(0, Int((webGeo.rectPx.x + webGeo.rectPx.z * 0.5))))
        let topY = min(img.height - 1, max(0, Int(webGeo.rectPx.y + 24)))
        let midY = min(img.height - 1, max(0, Int(webGeo.rectPx.y + webGeo.rectPx.w * 0.5)))

        let topOffset = topY * bpr + midX * bpp
        let midOffset = midY * bpr + midX * bpp
        let topAlpha = bytes[topOffset + 3]
        XCTAssertEqual(topAlpha, 255, "Fullscreen aspect-fit gutter must stay 100% opaque (4-corner trimmed-mean matte), never transparent")
        let topMaxDiff = max(
            abs(Int(bytes[midOffset + 0]) - Int(bytes[topOffset + 0])),
            max(
                abs(Int(bytes[midOffset + 1]) - Int(bytes[topOffset + 1])),
                abs(Int(bytes[midOffset + 2]) - Int(bytes[topOffset + 2]))
            )
        )
        XCTAssertGreaterThan(
            topMaxDiff,
            80,
            "4:1 external preview texture must aspect-fit inside slot with matte gutter instead of stretching edge-to-edge"
        )
    }

    // MARK: - 7. Shared FIFO Command Queue, Symbol Rasterizer Sync, & Encode-Time SwiftUI Lease Safety

    private final class StubSwiftUIProvider: SwiftUIPreviewTextureProvider {
        var latestTexture: MTLTexture?
        var buildPhase: SwiftUIBuildPhase = .running
        var activeRunKey: String? = "run-1"
        var textureRunKey: String? = "run-1"
        var statusNote: String = "Running"
        var diagnostics: [SwiftUICompileDiagnostic] = []
        var frameCount: UInt64 = 1
        var compileDurationMs: Int = 120
        var isSimulatorStreaming: Bool = false
        var acquireCount: Int = 0
        var completeCount: Int = 0

        init(texture: MTLTexture) {
            self.latestTexture = texture
        }

        func acquireFrameForGPU(expectedRunKey: String) -> (texture: MTLTexture, onGPUComplete: @Sendable () -> Void)? {
            guard expectedRunKey == textureRunKey, let tex = latestTexture else { return nil }
            acquireCount += 1
            return (tex, { [weak self] in
                self?.completeCount += 1
            })
        }
    }

    @MainActor
    func testSharedCommandQueueSymbolRasterizerPropagationAndEncodeTimeSwiftUILease() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let sharedQ = try XCTUnwrap(MetalRenderer.preferredCommandQueue(for: device))
        let swTex = try makeSolidTexture(device: device, width: 128, height: 128, bgra: (90, 210, 140, 255))
        let swProvider = StubSwiftUIProvider(texture: swTex)
        let renderer = try MetalRenderer(
            device: device,
            commandQueue: sharedQ,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider(),
            swiftuiProvider: swProvider
        )

        // Install a deterministic symbol rasterizer on `renderer.atlas` and restore the shared ZeroKit atlas
        // rasterizer on exit so subsequent tests never observe a leaked stub.
        let savedZKRasterizer = renderer.zeroKitCompositor.atlas.symbolRasterizer
        defer { renderer.zeroKitCompositor.atlas.symbolRasterizer = savedZKRasterizer }
        let symColorSpace = CGColorSpaceCreateDeviceRGB()
        var rasterizerCallCount = 0
        renderer.atlas.symbolRasterizer = { _, _, _, _ in
            rasterizerCallCount += 1
            guard let cg = CGContext(
                data: nil,
                width: 16,
                height: 16,
                bitsPerComponent: 8,
                bytesPerRow: 16 * 4,
                space: symColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            cg.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            cg.fill(CGRect(x: 2, y: 2, width: 12, height: 12))
            return cg.makeImage()
        }

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.companionSlots = [.swiftui]
        state.swiftuiPreviewMode = .simulator
        state.selectedSimulatorUDID = "TEST-SIM-UDID-001"
        state.snapSpaceSlotTransitions()
        let canonicalRunKey = try XCTUnwrap(state.expectedSwiftUIRunKey, "Simulator mode must produce a canonical expectedSwiftUIRunKey")
        swProvider.activeRunKey = canonicalRunKey
        swProvider.textureRunKey = canonicalRunKey
        swProvider.isSimulatorStreaming = true

        // 1. Discard a prepared scene (simulating composer reflow) -> SwiftUI lease MUST NOT be acquired or acked!
        let discardedScene = renderer.prepareScene(state: state, windowW: 960, windowH: 640, scale: 2.0, publishScene: false)
        XCTAssertNotNil(discardedScene.swiftuiSlotGeo, "Expected real SwiftUI preview slot geometry matching canonical run key")
        XCTAssertEqual(swProvider.acquireCount, 0, "SwiftUI preview lease must NEVER be acquired during prepareScene")
        XCTAssertEqual(swProvider.completeCount, 0, "Discarding a prepared scene must NEVER send premature frameAck")

        // 2. Verify ZeroKit shares the exact same FIFO commandQueue and received the platform symbolRasterizer.
        let zkComp = renderer.zeroKitCompositor
        XCTAssertTrue(renderer.commandQueue === zkComp.commandQueue, "MetalRenderer & ZeroKitCore.Compositor must share ONE FIFO commandQueue")
        XCTAssertNotNil(zkComp.atlas.symbolRasterizer, "Platform symbolRasterizer must propagate to ZeroKit's GlyphAtlas")
        // Exercise an uncached unique symbol name directly on ZeroKit's atlas to prove end-to-end rasterizer propagation.
        let uniqueSymbolName = "superspace.test.symbol.\(UUID().uuidString)"
        let zkCtx = ZeroKitCore.RenderContext(atlas: zkComp.atlas)
        zkCtx.beginFrame(viewportPt: CGSize(width: 120, height: 60), scale: 2.0, isLightMode: false, time: 0)
        let drewSymbol = zkCtx.drawSymbol(
            uniqueSymbolName,
            centerXPt: 30,
            centerYPt: 30,
            pointSize: 16,
            role: .medium,
            color: SIMD4<Float>(1, 1, 1, 1),
            opacity: 1.0,
            layer: .cards
        )
        zkCtx.releaseFrameResources()
        XCTAssertTrue(drewSymbol, "ZeroKit atlas must rasterize SF Symbols via the propagated platform rasterizer")
        XCTAssertGreaterThan(rasterizerCallCount, 0, "Mirrored SF Symbols must invoke the platform rasterizer")

        // 3. Re-prepare and actually encode offscreen -> lease is acquired strictly at encode time and completed after GPU finishes!
        let scene = renderer.prepareScene(state: state, windowW: 960, windowH: 640, scale: 2.0, publishScene: false)
        XCTAssertNotNil(scene.swiftuiSlotGeo, "Expected real SwiftUI preview slot geometry")
        XCTAssertEqual(swProvider.acquireCount, 0)
        let out = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(out.image).passed)
        XCTAssertEqual(swProvider.acquireCount, 1, "SwiftUI lease must be acquired strictly during GPU encode")
        XCTAssertEqual(swProvider.completeCount, 1, "SwiftUI lease must complete when command buffer finishes")
    }

    // MARK: - 8. 20 Hz + Static Backdrop Throttling Under Default ZeroKit Engine

    @MainActor
    func testZeroKitBackdropThrottlesStaticAndSub50msFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        XCTAssertTrue(renderer.isZeroKitCompositorActive)
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.setLightMode(false, immediate: true)
        state.backdropConfig.speed = 0.0 // static backdrop

        // Frame 1 renders contoursFragment once.
        state.elapsedTime = 1.0
        let s1 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s1, state: state, forceContoursRefresh: false))
        let ext = renderer.zeroKitExtension
        XCTAssertEqual(ext.backdropShaderRenderCount, 1)

        // Frame 2 (static speed=0, 10s later, forceContoursRefresh=false): MUST reuse cached backdrop (0 extra draws!).
        state.elapsedTime = 11.0
        let s2 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s2, state: state, forceContoursRefresh: false))
        XCTAssertEqual(ext.backdropShaderRenderCount, 1, "Static backdrop (speed=0) must reuse cached backdrop texture")

        // Explicit forceContoursRefresh=true MUST force a fresh backdrop render even when static!
        let s2Force = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s2Force, state: state, forceContoursRefresh: true))
        XCTAssertEqual(ext.backdropShaderRenderCount, 2, "Explicit forceContoursRefresh=true must bypass 20 Hz cache")

        // Animated backdrop: frame at +16ms (< 50ms 20 Hz interval) reuses cache; frame at +60ms re-renders!
        state.backdropConfig.speed = 1.0
        state.elapsedTime = 11.0
        let s3 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s3, state: state, forceContoursRefresh: false))
        XCTAssertEqual(ext.backdropShaderRenderCount, 3)

        state.elapsedTime = 11.016
        let s4 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s4, state: state, forceContoursRefresh: false))
        XCTAssertEqual(ext.backdropShaderRenderCount, 3, "Sub-50ms animated frame must reuse 20 Hz cached backdrop")

        state.elapsedTime = 11.070
        let s5 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s5, state: state, forceContoursRefresh: false))
        XCTAssertEqual(ext.backdropShaderRenderCount, 4, "Frame >= 50ms later must refresh 20 Hz cached backdrop")

        // Tiny positive speed (0 < speed <= 0.001) must still advance past 50ms (matches legacy Pass 0A).
        state.backdropConfig.speed = 0.0005
        state.elapsedTime = 12.0
        let s6 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s6, state: state, forceContoursRefresh: false))
        let afterTinySpeed = ext.backdropShaderRenderCount
        state.elapsedTime = 12.1
        let s7 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s7, state: state, forceContoursRefresh: false))
        XCTAssertEqual(ext.backdropShaderRenderCount, afterTinySpeed + 1, "Any positive speed > 0 must refresh past 50ms")

        // Aborted encode on static backdrop must invalidate cache so returning to the previous viewport never samples uninitialized memory.
        state.backdropConfig.speed = 0.0
        state.elapsedTime = 13.0
        let s8 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s8, state: state, forceContoursRefresh: false))
        let afterStaticCommit = ext.backdropShaderRenderCount
        // Simulate an aborted encode that reallocates a larger bucket (1200x800) without committing.
        let s9 = renderer.prepareScene(state: state, windowW: 1200, windowH: 800, scale: 2.0, publishScene: false)
        _ = s9
        ext.trimOversizedTargets(currentPxW: 200, currentPxH: 200)
        // Return to 800x540 static -> MUST re-render cleanly.
        let s10 = renderer.prepareScene(state: state, windowW: 800, windowH: 540, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s10, state: state, forceContoursRefresh: false))
        XCTAssertEqual(ext.backdropShaderRenderCount, afterStaticCommit + 1, "Static backdrop must re-render after cache invalidation/resize")
        XCTAssertTrue(ext.backdropFadePipelineCache !== ext.contoursFadePipelineCache, "Blended blit and direct contours fade must use separate pipeline caches")
    }

    // MARK: - 9. ZeroKit v2.0.1 Scene Invariant Audit, GPU Suspension, Error Recovery & Accessibility Forwarding

    @MainActor
    func testZeroKitSceneAuditInvariantsAcrossDarkAndLight() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        for isLight in [false, true] {
            for mode in ["workspace", "settings", "palette"] {
                let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
                state.populateOfflineFallbackIfEmpty()
                state.setPresentationMode(.window, summoned: true, immediate: true)
                state.setLightMode(isLight, immediate: true)
                if mode == "settings" {
                    state.setPrimarySlot(.settings)
                    state.snapSpaceSlotTransitions()
                } else if mode == "palette" {
                    renderer.commandPalette.open(state: state)
                }
                _ = renderer.prepareScene(state: state, windowW: 1120, windowH: 720, scale: 2.0, publishScene: false)
                let report = try XCTUnwrap(
                    renderer.auditLastZeroKitScene(),
                    "auditLastZeroKitScene() must return a report right after prepareScene (light=\(isLight), mode=\(mode))"
                )
                XCTAssertTrue(
                    report.allPassed,
                    "ZeroKit RenderScene invariants must pass (light=\(isLight), mode=\(mode)): \(report.violations)"
                )
                XCTAssertTrue(
                    report.designViolations.isEmpty,
                    "ZeroKit GPU design polarity audit must report 0 violations (light=\(isLight), mode=\(mode)): \(report.designViolations)"
                )
                if mode == "settings" {
                    XCTAssertGreaterThan(
                        report.interactiveRegionCount, 0,
                        "Settings scene must emit native ZeroKitUI interactive controls so structural auditing is non-vacuous (light=\(isLight))"
                    )
                }
                if mode == "palette" {
                    renderer.commandPalette.close()
                }
            }
        }
    }

    @MainActor
    func testGPUSuspensionBlocksOffscreenEncodeAndResumesCleanly() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.setLightMode(false, immediate: true)

        XCTAssertFalse(renderer.isGPUWorkSuspended)
        renderer.suspendGPUWork()
        defer { renderer.resumeGPUWork() }
        XCTAssertTrue(renderer.isGPUWorkSuspended)

        let suspendedScene = renderer.prepareScene(state: state, windowW: 640, windowH: 420, scale: 2.0, publishScene: false)
        XCTAssertNil(
            renderer.encodeOffscreenDisplayP3(scene: suspendedScene, state: state),
            "Offscreen GPU submission must fail closed while GPU work is suspended"
        )
        XCTAssertEqual(renderer.pendingZeroKitCompletionBoxCount, 0)

        renderer.resumeGPUWork()
        XCTAssertFalse(renderer.isGPUWorkSuspended)

        let resumedScene = renderer.prepareScene(state: state, windowW: 640, windowH: 420, scale: 2.0, publishScene: false)
        let out = try XCTUnwrap(
            renderer.encodeOffscreenDisplayP3(scene: resumedScene, state: state),
            "Offscreen GPU submission must succeed cleanly immediately after resumeGPUWork()"
        )
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(out.image).passed)
    }

    @MainActor
    func testLiveGPUErrorRecoveryAndCommandBufferErrorInvalidation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.setLightMode(false, immediate: true)
        state.backdropConfig.speed = 0.0

        // 1. Unit-verify submission-aware LiveGPUErrorRecoveryTracker state transitions
        //    (nil-session & modal-epoch fail-closed rollback, overlapping failures reaching exhaustion,
        //    overlapping deferred completions publishing each scene, stale late completion rejection,
        //    and resetRetryBudgetForRecovery preserving deferral until a validated GPU completion).
        let tracker = LiveGPUErrorRecoveryTracker(maxConsecutiveRetries: 2)
        let s1 = renderer.prepareScene(state: state, windowW: 640, windowH: 420, scale: 2.0, publishScene: false)
        let s2 = renderer.prepareScene(state: state, windowW: 640, windowH: 420, scale: 2.0, publishScene: false)
        let s3 = renderer.prepareScene(state: state, windowW: 640, windowH: 420, scale: 2.0, publishScene: false)
        let curSession = s2.activeSessionId

        // Error before any confirmed scene -> fail-closed (no rollback scene, interaction suspended, retry permitted).
        tracker.recordSubmitted(submissionID: 1, scene: s1, modalEpoch: 1, deferredPublication: false)
        let e1 = tracker.recordError(submissionID: 1, currentSessionId: curSession, currentModalEpoch: 1)
        XCTAssertTrue(e1.isLatestSubmission)
        XCTAssertNil(e1.rollbackScene)
        XCTAssertTrue(e1.shouldRetry)
        XCTAssertFalse(e1.isRetryExhausted)
        XCTAssertTrue(e1.interactionSuspended)
        XCTAssertTrue(tracker.shouldDeferUnconfirmedScenePublication)

        // Overlapping deferred recovery submissions (2 and 3): BOTH must publish when confirmed on GPU!
        tracker.recordSubmitted(submissionID: 2, scene: s2, modalEpoch: 1, deferredPublication: true)
        tracker.recordSubmitted(submissionID: 3, scene: s3, modalEpoch: 1, deferredPublication: true)
        let c2 = tracker.recordCompleted(submissionID: 2, currentSessionId: curSession, currentModalEpoch: 1)
        XCTAssertTrue(c2.isFreshCompletion)
        XCTAssertEqual(c2.confirmedScene?.sceneID, s2.sceneID)
        XCTAssertTrue(c2.shouldPublishConfirmedScene, "First deferred recovery submission must publish on completion")
        XCTAssertTrue(tracker.shouldDeferUnconfirmedScenePublication, "Remaining deferred submission #3 keeps recovery deferral active")

        let c3 = tracker.recordCompleted(submissionID: 3, currentSessionId: curSession, currentModalEpoch: 1)
        XCTAssertTrue(c3.isFreshCompletion)
        XCTAssertEqual(c3.confirmedScene?.sceneID, s3.sceneID)
        XCTAssertTrue(c3.shouldPublishConfirmedScene, "Second overlapping deferred recovery submission MUST also publish on completion")
        XCTAssertEqual(tracker.consecutiveErrorCount, 0)
        XCTAssertFalse(tracker.shouldDeferUnconfirmedScenePublication)

        // Nil-session mismatch rollback MUST fail closed (confirmed scene has non-nil activeSessionId; current session is nil).
        tracker.recordSubmitted(submissionID: 4, scene: s3, modalEpoch: 1, deferredPublication: false)
        let nilSessionErr = tracker.recordError(submissionID: 4, currentSessionId: nil, currentModalEpoch: 1)
        XCTAssertNil(nilSessionErr.rollbackScene, "Rollback when currentSessionId is nil must fail closed instead of restoring a stale session")
        XCTAssertTrue(nilSessionErr.interactionSuspended)
        XCTAssertTrue(tracker.shouldDeferUnconfirmedScenePublication)

        // Deliberate recovery reset clears exhaustion/count while PRESERVING deferred publication until a validated completion!
        tracker.resetRetryBudgetForRecovery()
        XCTAssertFalse(tracker.isRetryExhausted)
        XCTAssertTrue(
            tracker.shouldDeferUnconfirmedScenePublication,
            "resetRetryBudgetForRecovery must preserve publication deferral until a validated GPU completion arrives"
        )

        // Late completion from a mismatched session/modal MUST NOT publish stale interaction.
        tracker.recordSubmitted(submissionID: 5, scene: s2, modalEpoch: 1, deferredPublication: true)
        let mismatchedComp = tracker.recordCompleted(submissionID: 5, currentSessionId: "other-session", currentModalEpoch: 1)
        XCTAssertFalse(mismatchedComp.shouldPublishConfirmedScene)
        XCTAssertNil(mismatchedComp.confirmedScene)
        XCTAssertTrue(tracker.shouldDeferUnconfirmedScenePublication)

        // Continuous overlapping GPU failures (each with a newer submission pending) MUST still reach exhaustion!
        for subID: UInt64 in 6...10 {
            tracker.recordSubmitted(submissionID: subID, scene: s3, modalEpoch: 1, deferredPublication: true)
            tracker.recordSubmitted(submissionID: subID + 1, scene: s3, modalEpoch: 1, deferredPublication: true)
            let overlapErr = tracker.recordError(submissionID: subID, currentSessionId: curSession, currentModalEpoch: 1)
            XCTAssertFalse(overlapErr.isLatestSubmission)
        }
        XCTAssertTrue(tracker.isRetryExhausted, "Overlapping consecutive failures must reach isRetryExhausted")
        XCTAssertGreaterThanOrEqual(tracker.consecutiveErrorCount, 5)

        // Mismatched completion while exhausted MUST NOT silently restore the exhausted retry budget!
        let staleCompWhileExhausted = tracker.recordCompleted(submissionID: 11, currentSessionId: "wrong-session", currentModalEpoch: 1)
        XCTAssertFalse(staleCompWhileExhausted.shouldPublishConfirmedScene)
        XCTAssertTrue(tracker.isRetryExhausted, "Stale/mismatched completion must NEVER clear retry exhaustion")

        // Published submission failing while a newer *deferred* submission is pending MUST still trigger rollback!
        let overlapTracker = LiveGPUErrorRecoveryTracker(maxConsecutiveRetries: 3)
        overlapTracker.recordSubmitted(submissionID: 1, scene: s1, modalEpoch: 1, deferredPublication: false)
        _ = overlapTracker.recordCompleted(submissionID: 1, currentSessionId: curSession, currentModalEpoch: 1)
        overlapTracker.recordSubmitted(submissionID: 2, scene: s2, modalEpoch: 1, deferredPublication: false)
        overlapTracker.recordSubmitted(submissionID: 3, scene: s3, modalEpoch: 1, deferredPublication: false)
        _ = overlapTracker.recordError(submissionID: 2, currentSessionId: curSession, currentModalEpoch: 1)
        overlapTracker.recordSubmitted(submissionID: 4, scene: s3, modalEpoch: 1, deferredPublication: true)
        let err3 = overlapTracker.recordError(submissionID: 3, currentSessionId: curSession, currentModalEpoch: 1)
        XCTAssertTrue(err3.shouldRollbackPublishedScene, "Failed currently-published scene #3 must roll back even with deferred #4 pending")
        XCTAssertEqual(err3.rollbackScene?.sceneID, s1.sceneID)

        // 2. Deterministic error callback injection on MetalRenderer:
        //    verifies error count increment, forwarded callback, and static backdrop cache invalidation!
        let primeScene = renderer.prepareScene(state: state, windowW: 640, windowH: 420, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: primeScene, state: state, forceContoursRefresh: false))
        let countAfterPrime = renderer.zeroKitExtension.backdropShaderRenderCount

        // Sanity: static backdrop reuses cache before error.
        let cachedScene = renderer.prepareScene(state: state, windowW: 640, windowH: 420, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: cachedScene, state: state, forceContoursRefresh: false))
        XCTAssertEqual(renderer.zeroKitExtension.backdropShaderRenderCount, countAfterPrime)

        final class CallbackSpy: @unchecked Sendable {
            private let lock = NSLock()
            private var _ids: [UInt64] = []
            func record(_ id: UInt64) { lock.lock(); _ids.append(id); lock.unlock() }
            var ids: [UInt64] { lock.lock(); defer { lock.unlock() }; return _ids }
        }
        let spy = CallbackSpy()
        renderer.onCommandBufferError = { subID, _ in spy.record(subID) }

        XCTAssertEqual(renderer.gpuCommandBufferErrorCount, 0)
        renderer.zeroKitCompositor.onCommandBufferError?(77, nil)
        XCTAssertEqual(renderer.gpuCommandBufferErrorCount, 1)
        XCTAssertEqual(spy.ids, [77])

        // Next static frame MUST re-render contoursFragment because onCommandBufferError invalidated the cache!
        let recoveredScene = renderer.prepareScene(state: state, windowW: 640, windowH: 420, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: recoveredScene, state: state, forceContoursRefresh: false))
        XCTAssertEqual(
            renderer.zeroKitExtension.backdropShaderRenderCount,
            countAfterPrime + 1,
            "onCommandBufferError must invalidate the cached Living Backdrop so the next frame re-renders cleanly"
        )
    }

    @MainActor
    func testAccessibilityDisplayOptionsForwardAndRenderCleanly() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )

        func cgImagePixelBytes(_ image: CGImage) -> Data? {
            let w = image.width
            let h = image.height
            guard w > 0, h > 0 else { return nil }
            let bpr = w * 4
            var data = Data(count: bpr * h)
            let ok = data.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: w,
                          height: h,
                          bitsPerComponent: 8,
                          bytesPerRow: bpr,
                          space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      ) else { return false }
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            return ok ? data : nil
        }

        for isLight in [false, true] {
            // Positive & negative control on Command Palette (Liquid Glass + vibrant labels -> Reduce Transparency opaque fallback).
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            state.populateOfflineFallbackIfEmpty()
            state.setPresentationMode(.window, summoned: true, immediate: true)
            state.setLightMode(isLight, immediate: true)
            renderer.commandPalette.open(state: state)
            defer { renderer.commandPalette.close() }

            // Baseline: Reduce Transparency OFF, Increase Contrast OFF -> emits vibrant glyphs over Liquid Glass.
            state.reduceTransparencyEnabled = false
            state.increaseContrastEnabled = false
            let glassScene = renderer.prepareScene(state: state, windowW: 960, windowH: 640, scale: 2.0, publishScene: false)
            XCTAssertFalse(renderer.zeroKitReduceTransparencyActive)
            XCTAssertFalse(renderer.zeroKitIncreaseContrastActive)
            XCTAssertGreaterThan(
                renderer.lastZeroKitVibrantGlyphCount, 0,
                "Baseline Command Palette over Liquid Glass must emit vibrant glyphs (light=\(isLight))"
            )
            let glassAudit = try XCTUnwrap(renderer.auditLastZeroKitScene())
            XCTAssertTrue(glassAudit.allPassed, "Baseline palette audit must pass (light=\(isLight)): \(glassAudit.violations)")
            let glassOut = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: glassScene, state: state))
            let glassBytes = try XCTUnwrap(cgImagePixelBytes(glassOut.image))

            // Isolated Reduce Transparency toggle ONLY: MUST suppress 100% of vibrant glyphs on opaque fallback!
            state.reduceTransparencyEnabled = true
            state.increaseContrastEnabled = false
            let reducedOnlyScene = renderer.prepareScene(state: state, windowW: 960, windowH: 640, scale: 2.0, publishScene: false)
            XCTAssertTrue(renderer.zeroKitReduceTransparencyActive, "reduceTransparency must forward into ZeroKit RenderContext")
            XCTAssertFalse(renderer.zeroKitIncreaseContrastActive)
            XCTAssertEqual(
                renderer.lastZeroKitVibrantGlyphCount, 0,
                "Isolated Reduce Transparency MUST emit zero vibrant glyphs over opaque fallback (light=\(isLight))"
            )
            let reducedOnlyAudit = try XCTUnwrap(renderer.auditLastZeroKitScene())
            XCTAssertTrue(
                reducedOnlyAudit.allPassed,
                "Command Palette under isolated Reduce Transparency must pass GPU polarity audit (light=\(isLight)): \(reducedOnlyAudit.violations)"
            )
            let reducedOnlyOut = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: reducedOnlyScene, state: state))
            let reducedOnlyBytes = try XCTUnwrap(cgImagePixelBytes(reducedOnlyOut.image))
            XCTAssertNotEqual(
                glassBytes, reducedOnlyBytes,
                "Isolated Reduce Transparency toggle must visibly change rendered glass to opaque backing (light=\(isLight))"
            )

            // Combined Reduce Transparency ON + Increase Contrast ON
            state.increaseContrastEnabled = true
            state.reduceMotionEnabled = true
            let opaqueScene = renderer.prepareScene(state: state, windowW: 960, windowH: 640, scale: 2.0, publishScene: false)
            XCTAssertTrue(renderer.zeroKitIncreaseContrastActive, "increaseContrast must forward into ZeroKit RenderContext")
            XCTAssertEqual(renderer.lastZeroKitVibrantGlyphCount, 0)
            let opaqueAudit = try XCTUnwrap(renderer.auditLastZeroKitScene())
            XCTAssertTrue(
                opaqueAudit.allPassed,
                "Command Palette under Reduce Transparency + Increase Contrast must pass GPU polarity & vibrancy audit (light=\(isLight)): \(opaqueAudit.violations)"
            )
            let opaqueOut = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: opaqueScene, state: state))
            XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(opaqueOut.image).passed)
        }
    }
}
