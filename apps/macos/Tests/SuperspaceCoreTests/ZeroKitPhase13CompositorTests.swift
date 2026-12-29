import CoreGraphics
import Foundation
import Metal
import XCTest
@testable import SuperspaceCore

final class ZeroKitPhase13CompositorTests: XCTestCase {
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

    func testPrecompiledMetallibLoadedAndLazyPSOCreation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let isolated = try MetalPipelineLibrary.makeIsolatedForTesting(device: device)
        XCTAssertTrue(isolated.precompiledMetallibLoaded, "Embedded hash-verified .metallib must load without runtime MSL compile")
        XCTAssertEqual(isolated.compiledPipelineCount, 0, "PSOs must be created lazily on first access, not eagerly at init")

        _ = isolated.uiPipeline
        XCTAssertEqual(isolated.compiledPipelineCount, 1)

        _ = isolated.inkRibbonPipeline
        XCTAssertEqual(isolated.compiledPipelineCount, 2, "DesktopInk shader must load from precompiled MetalPipelineLibrary")
    }

    func test256pxBucketedTargetsZeroIntraBucketReallocsAndTrimOversized() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: DummyWebProvider(),
            terminalProvider: DummyTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4399")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.companionSlots = [.diffs]
        state.snapSpaceSlotTransitions()

        // First render at 900x600@2x = 1800x1200px -> bucket 2048x1280
        let s0 = renderer.prepareScene(state: state, windowW: 900, windowH: 600, scale: 2.0)
        let img0 = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: s0, state: state))
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(img0.image).passed)
        XCTAssertEqual(renderer.currentBucketSizePx.width, 2048)
        XCTAssertEqual(renderer.currentBucketSizePx.height, 1280)
        let allocsAfterFirst = renderer.activeTargetAllocationCount
        let extAllocsAfterFirst = renderer.zeroKitExtension?.extensionBucketAllocationCount ?? 0
        XCTAssertEqual(allocsAfterFirst, 1)

        // Intra-bucket live-resize drag (all inside 2048x1280): MUST cause ZERO offscreen reallocations!
        let intraBucketSizes: [(Float, Float)] = [
            (912, 608), (930, 616), (960, 624), (1000, 636), (945, 610), (890, 595)
        ]
        for (w, h) in intraBucketSizes {
            let scene = renderer.prepareScene(state: state, windowW: w, windowH: h, scale: 2.0)
            let out = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
            XCTAssertEqual(out.image.width, Int((w * 2.0).rounded()))
            XCTAssertEqual(out.image.height, Int((h * 2.0).rounded()))
            XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(out.image).passed)
        }
        XCTAssertEqual(renderer.activeTargetAllocationCount, allocsAfterFirst, "Intra-bucket live resizes must trigger ZERO offscreen target allocations")
        XCTAssertEqual(
            renderer.zeroKitExtension?.extensionBucketAllocationCount ?? 0,
            extAllocsAfterFirst,
            "Intra-bucket live resizes must trigger ZERO extension backdrop/cloud scratch reallocations"
        )

        // Shrink significantly (>512px) and call trimOversizedTargets -> releases oversized bucket
        renderer.trimOversizedTargets(currentPxW: 800, currentPxH: 500)
        XCTAssertNil(renderer.sceneTextureSizePx)
        XCTAssertEqual(renderer.currentBucketSizePx.width, 0)

        let sSmall = renderer.prepareScene(state: state, windowW: 400, windowH: 250, scale: 2.0)
        let outSmall = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: sSmall, state: state))
        XCTAssertEqual(outSmall.image.width, 800)
        XCTAssertEqual(outSmall.image.height, 500)
        XCTAssertEqual(renderer.currentBucketSizePx.width, 1024)
        XCTAssertEqual(renderer.currentBucketSizePx.height, 512)
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(outSmall.image).passed)
    }

    func testFrameTimingRingSummaryAndDrain() {
        let ring = FrameTimingRing(capacity: 16)
        let t0 = ring.beginFrameSlot(cpuMs: 0.8, drawableWaitMs: 0.2)
        ring.recordPresented(token: t0, time: 100.000, expectedVsyncMs: 8.333)
        let t1 = ring.beginFrameSlot(cpuMs: 0.9, drawableWaitMs: 0.4)
        ring.recordPresented(token: t1, time: 100.0083, expectedVsyncMs: 8.333)
        ring.recordCompletedGpu(token: t1, gpuMs: 1.6)
        let t2 = ring.beginFrameSlot(cpuMs: 1.1, drawableWaitMs: 0.3)
        // 16.67ms at 120Hz (expectedVsyncMs=8.333) MUST count as a dropped frame (no 18ms floor hiding 120Hz drops!)
        ring.recordPresented(token: t2, time: 100.0250, expectedVsyncMs: 8.333)

        let summary = ring.summary()
        XCTAssertEqual(summary.sampleCount, 3)
        XCTAssertEqual(summary.droppedFrames, 1, "16.67ms interval at 120Hz must be flagged as a dropped frame")
        XCTAssertEqual(summary.maxDrawableWaitMs, 0.4, accuracy: 0.001)
        XCTAssertGreaterThan(summary.p95PresentedMs, 15.0)

        let drained1 = ring.drainPendingMetrics()
        XCTAssertEqual(drained1.presentedIntervalsMs.count, 2)
        XCTAssertEqual(drained1.gpuTimesMs, [1.6])
        let drained2 = ring.drainPendingMetrics()
        XCTAssertTrue(drained2.presentedIntervalsMs.isEmpty)
        XCTAssertTrue(drained2.gpuTimesMs.isEmpty)
    }
}
