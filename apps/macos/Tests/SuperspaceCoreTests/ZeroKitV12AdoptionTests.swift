import XCTest
import Metal
import simd
import ZeroKitCore
import ZeroKitTestKit
#if os(macOS)
import ZeroKitMac
#endif
@testable import SuperspaceCore

final class ZeroKitV12AdoptionTests: XCTestCase {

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

    private func makeTestRenderer(device: MTLDevice) throws -> MetalRenderer {
        try MetalRenderer(device: device, webProvider: StubWebProvider(), terminalProvider: StubTerminalProvider())
    }

    // MARK: - 1. IEEE-Safe -fno-fast-math + Bitwise zkSanitize4 (.rgba32Float GPU ShaderProbe)

    func testZeroKitShaderProbeVerifiesZkSanitize4NeutralizesNaNAndInfInBlurPyramid() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }

        // Verify precompiled -fno-fast-math .metallib matches current MetalShaderSource FNV-1a hash
        let pipelines = try MetalPipelineLibrary.makeIsolatedForTesting(device: device)
        XCTAssertTrue(
            pipelines.precompiledMetallibLoaded,
            "SuperspaceCompiledShaders.swift must be up to date with MetalShaderSource.source"
        )

        // Create an 8x8 .rgba16Float source texture poisoned with NaN and +Inf in the top-left 2x2 corner
        let texSize = 8
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: texSize,
            height: texSize,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let poisonedTex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        var halfPixels = [UInt16](repeating: 0, count: texSize * texSize * 4)
        let f16Half: UInt16 = 0x3800 // 0.5
        let f16One: UInt16 = 0x3C00  // 1.0
        let f16NaN: UInt16 = 0x7E00  // qNaN
        let f16Inf: UInt16 = 0x7C00  // +Inf
        for y in 0..<texSize {
            for x in 0..<texSize {
                let base = (y * texSize + x) * 4
                if x < 2 && y < 2 {
                    halfPixels[base + 0] = f16NaN
                    halfPixels[base + 1] = f16Inf
                    halfPixels[base + 2] = f16NaN
                    halfPixels[base + 3] = f16One
                } else {
                    halfPixels[base + 0] = f16Half
                    halfPixels[base + 1] = f16Half
                    halfPixels[base + 2] = f16Half
                    halfPixels[base + 3] = f16One
                }
            }
        }
        halfPixels.withUnsafeBytes { raw in
            poisonedTex.replace(
                region: MTLRegionMake2D(0, 0, texSize, texSize),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: texSize * 4 * MemoryLayout<UInt16>.stride
            )
        }

        // Probe Superspace's canonical `appleBlurCopyFragment` & `appleBlurDownsampleFragment` directly via ZeroKitShaderProbe!
        // (`FullscreenOut` matches `_ZKProbeVertexOut` 1:1: `float4 position [[position]]; float2 uv;`)
        let probe = try ShaderProbe(device: device)
        struct ProbeBlurUniforms {
            var texelSize: SIMD2<Float>
            var offset: Float
            var pad: Float
            var maxUV: SIMD2<Float>
        }
        let inv = Float(1.0 / Double(texSize))
        let blurU = ProbeBlurUniforms(texelSize: SIMD2<Float>(inv, inv), offset: 1.0, pad: 0.0, maxUV: SIMD2<Float>(1.0, 1.0))

        let copyOut = try probe.evaluate(
            mslSource: MetalShaderSource.source,
            fragmentFunction: "appleBlurCopyFragment",
            width: texSize,
            height: texSize,
            uniforms: blurU,
            textures: [poisonedTex]
        )
        XCTAssertEqual(copyOut.count, texSize * texSize)
        for px in copyOut {
            XCTAssertTrue(px.x.isFinite && px.y.isFinite && px.z.isFinite && px.w.isFinite, "appleBlurCopyFragment leaked non-finite value: \(px)")
        }
        XCTAssertGreaterThan(copyOut.map(\.x).max() ?? 0, 0.35)

        let downOut = try probe.evaluate(
            mslSource: MetalShaderSource.source,
            fragmentFunction: "appleBlurDownsampleFragment",
            width: texSize,
            height: texSize,
            uniforms: blurU,
            textures: [poisonedTex]
        )
        XCTAssertEqual(downOut.count, texSize * texSize)
        for px in downOut {
            XCTAssertTrue(px.x.isFinite && px.y.isFinite && px.z.isFinite && px.w.isFinite, "appleBlurDownsampleFragment leaked non-finite value: \(px)")
        }
        // Clean region must still retain bright luminance after sanitizing poisoned neighbors
        XCTAssertGreaterThan(downOut.map(\.x).max() ?? 0, 0.20)
    }

    // MARK: - 2. Specialized Zero-Texture `uiSolidPipeline` Parity (ZeroKitPixelOracle)

    func testUISolidPipelineFastPathMatchesUISurfaceFragmentBitForBit() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try makeTestRenderer(device: device)
        // Exercise legacy MetalRenderer's uiSolidPipeline fast-path parity directly (ZeroKit's own fast-solid path is tested upstream).
        renderer.useZeroKitCompositor = false
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()

        for isLight in [false, true] {
            state.setLightMode(isLight, immediate: true)
            let scene = renderer.prepareScene(
                state: state,
                windowW: 640,
                windowH: 480,
                scale: 2.0,
                useNativeOverlayComposer: false,
                publishScene: false
            )

            renderer.allowFastSolidUIPath = true
            let fastResult = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
            XCTAssertGreaterThan(renderer.lastSolidFastPathDrawCount, 0, "Mode 0 solid UI batches must dispatch to uiSolidPipeline")

            renderer.allowFastSolidUIPath = false
            let generalResult = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
            XCTAssertEqual(renderer.lastSolidFastPathDrawCount, 0, "Disabling fast path must route all UI draws through uiSurfacePipeline")

            let mae = try XCTUnwrap(PixelOracle.meanAbsoluteError(between: fastResult.image, and: generalResult.image))
            XCTAssertEqual(mae, 0.0, "uiSolidPipeline must be bit-for-bit identical to uiSurfaceFragment (light=\(isLight))")
        }
    }

    // MARK: - 3. ScrollEdgePocket Horizontal Feather Uniform Parity

    func testScrollEdgePocketHorizontalFeatherProducesSmoothEdgeTransition() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try makeTestRenderer(device: device)
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.threadScrollY = 180.0
        state.scrollSpring.snap(to: 180.0)

        let scene = renderer.prepareScene(
            state: state,
            windowW: 820,
            windowH: 520,
            scale: 2.0,
            useNativeOverlayComposer: false,
            publishScene: false
        )
        let pocket = try XCTUnwrap(scene.scrollEdgePocket)
        XCTAssertEqual(pocket.horizontalFeatherPt, 16.0, accuracy: 0.01)

        // Encode cleanly with feathered pocket and verify non-blank Display P3 image
        let rendered = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
        XCTAssertEqual(rendered.image.width, 1640)
        XCTAssertEqual(rendered.image.height, 1040)
        XCTAssertGreaterThan(PixelOracle.averageLuminance(in: rendered.image), 0.005)
    }

    // MARK: - 4. Hardened FrameTimingRing (Missed Refresh Accounting + Idle Final Frame Reset)

    func testFrameTimingRingMissedRefreshAccountingAndIdleFinalFrameReset() {
        let ring = SuperspaceCore.FrameTimingRing(capacity: 32)
        let vsync120 = 1000.0 / 120.0 // 8.3333 ms

        let t0 = ring.beginFrameSlot()
        ring.recordPresented(token: t0, time: 100.000, expectedVsyncMs: vsync120)
        XCTAssertEqual(ring.summary().droppedFrames, 0)

        // Exact 120 Hz step -> 0 drops
        let t1 = ring.beginFrameSlot()
        ring.recordPresented(token: t1, time: 100.008333, expectedVsyncMs: vsync120)
        XCTAssertEqual(ring.summary().droppedFrames, 0)

        // 2-refresh interval (16.666 ms) -> 1 missed refresh
        let t2 = ring.beginFrameSlot()
        ring.recordPresented(token: t2, time: 100.025000, expectedVsyncMs: vsync120)
        XCTAssertEqual(ring.summary().droppedFrames, 1)

        // 3-refresh interval (25.0 ms) -> 2 additional missed refreshes (total 3)
        let t3 = ring.beginFrameSlot()
        ring.recordPresented(token: t3, time: 100.050000, expectedVsyncMs: vsync120)
        XCTAssertEqual(ring.summary().droppedFrames, 3)

        // NaN, Inf, and out-of-order callbacks must be rejected without corrupting baseline or drops
        let tBad = ring.beginFrameSlot()
        ring.recordPresented(token: tBad, time: .nan, expectedVsyncMs: vsync120)
        ring.recordPresented(token: tBad, time: .infinity, expectedVsyncMs: vsync120)
        ring.recordPresented(token: tBad, time: 100.010, expectedVsyncMs: vsync120)
        XCTAssertEqual(ring.summary().droppedFrames, 3)

        // Idle final frame resets presentation baseline AND rejects a delayed older callback
        // arriving out of order (`idle-final -> delayed older frame -> wake`) so 0 phantom drops occur!
        let tDelayedOlder = ring.beginFrameSlot()
        let tIdle = ring.beginFrameSlot()
        ring.recordPresented(token: tIdle, time: 100.058333, expectedVsyncMs: vsync120, isIdleFinalFrame: true)
        ring.recordPresented(token: tDelayedOlder, time: 100.054000, expectedVsyncMs: vsync120)
        let tWake = ring.beginFrameSlot()
        ring.recordPresented(token: tWake, time: 105.058333, expectedVsyncMs: vsync120)
        XCTAssertEqual(ring.summary().droppedFrames, 3, "Waking after idle-final + delayed older callback must not log bogus drops")

        // Reset clears counters and rejects both stale presentations AND stale GPU completions from leaking into drained metrics
        let stale = ring.beginFrameSlot()
        ring.reset()
        XCTAssertEqual(ring.summary().sampleCount, 0)
        XCTAssertEqual(ring.summary().droppedFrames, 0)
        ring.recordPresented(token: stale, time: 106.0, expectedVsyncMs: vsync120)
        ring.recordCompletedGpu(token: stale, gpuMs: 4.2)
        let drained = ring.drainPendingMetrics()
        XCTAssertTrue(drained.gpuTimesMs.isEmpty, "Stale GPU completion after reset() must not contaminate producer queue")
        XCTAssertEqual(ring.summary().droppedFrames, 0)
    }

    // MARK: - 5. ZeroKitCore v1.2 + 7082d84 SwiftPM Integration Smoke

    func testZeroKitCoreLatestMainPrimitivesWorkCleanlyAlongsideSuperspaceCore() {
        let darkGlass = ZeroKitCore.SurfaceMaterial.liquidGlass(isLight: false)
        let lightGlass = ZeroKitCore.SurfaceMaterial.liquidGlass(isLight: true)
        let midGlass = ZeroKitCore.SurfaceMaterial.lerp(darkGlass, lightGlass, t: 0.5)
        XCTAssertGreaterThan(midGlass.blurRadiusPt, 0)

        var list = ZeroKitCore.VirtualListLayout()
        list.rebuild(heights: [40, 40, 40, 40], spacing: 4)
        XCTAssertEqual(list.totalHeight, 172, accuracy: 0.01)
        list.updateHeight(at: 1, to: 100)
        XCTAssertEqual(list.totalHeight, 232, accuracy: 0.01)
        XCTAssertEqual(list.topY(for: 2), 148, accuracy: 0.01)

        // ZeroKit #19 (`f82e956`): MorphGroup live retuning preserves velocity + isSettled(id:) checks all 6 channels
        let morph = ZeroKitCore.MorphGroup(response: 0.34, dampingFraction: 0.86)
        _ = morph.resolve(id: "pill", targetRect: CGRect(x: 0, y: 0, width: 100, height: 32), targetRadiusPt: 16, targetOpacity: 1)
        XCTAssertTrue(morph.isSettled(id: "pill"))
        _ = morph.resolve(id: "pill", targetRect: CGRect(x: 80, y: 0, width: 140, height: 32), targetRadiusPt: 16, targetOpacity: 1)
        XCTAssertTrue(morph.step(dt: 1.0 / 120.0))
        XCTAssertFalse(morph.isSettled(id: "pill"))
        morph.setTiming(response: 0.22, dampingFraction: 0.90)
        XCTAssertFalse(morph.isSettled(id: "pill"), "In-place retuning must preserve live velocity without snapping")
        for _ in 0..<240 {
            if !morph.step(dt: 1.0 / 120.0) { break }
        }
        XCTAssertTrue(morph.isSettled(id: "pill"))
    }

    // MARK: - 6. ZeroKitCore Navigation Gesture Deduplication

    func testNavigationGestureRecognizersForwardCanonicallyToZeroKitCore() {
        XCTAssertTrue(SuperspaceCore.ForceTouchStageLatch.self == ZeroKitCore.ForceTouchStageLatch.self)
        XCTAssertTrue(SuperspaceCore.TrackpadScrollGesturePhase.self == ZeroKitCore.TrackpadScrollGesturePhase.self)
        XCTAssertTrue(SuperspaceCore.TrackpadSwipeBackRecognizer.self == ZeroKitCore.TrackpadSwipeBackRecognizer.self)

        var rec = TrackpadSwipeBackRecognizer(triggerThresholdPt: 50.0, horizontalDominanceRatio: 1.5)
        XCTAssertEqual(rec.progress, 0.0, accuracy: 0.001)
        XCTAssertFalse(rec.processScroll(
            deltaX: 25.0,
            deltaY: 0.0,
            isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true,
            phase: .began,
            isMomentum: false,
            isEligibleSurface: true
        ))
        XCTAssertEqual(rec.progress, 0.5, accuracy: 0.001, "ZeroKitCore recognizer exposes normalized swipe-back progress")
        XCTAssertTrue(rec.processScroll(
            deltaX: 30.0,
            deltaY: 0.0,
            isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true,
            phase: .changed,
            isMomentum: false,
            isEligibleSurface: true
        ))
        XCTAssertEqual(rec.progress, 1.0, accuracy: 0.001)
    }

    // MARK: - 7. Superspace SurfaceMaterial Calibration & Adaptive Luma Polarity

    func testSuperspaceMaterialsPreserveObsidianAndLightOpalCalibrationAndFallbacks() {
        let pairs: [(SurfaceMaterial, SurfaceMaterial)] = [
            (SuperspaceMaterials.floatingCoach(isLight: false), SuperspaceMaterials.floatingCoach(isLight: true)),
            (SuperspaceMaterials.calloutPill(isLight: false), SuperspaceMaterials.calloutPill(isLight: true)),
            (SuperspaceMaterials.ambientOrbCapsule(isLight: false), SuperspaceMaterials.ambientOrbCapsule(isLight: true))
        ]

        for (dark, light) in pairs {
            XCTAssertGreaterThan(dark.blurRadiusPt, 16)
            XCTAssertGreaterThan(light.blurRadiusPt, 16)
            // Dark Obsidian stays deep dark; Light Opal stays airy light
            XCTAssertLessThan(dark.tintFill.x, 0.12)
            XCTAssertGreaterThan(light.tintFill.x, 0.90)
            // Reduce Transparency fallbacks must always be 100% opaque
            XCTAssertEqual(dark.reduceTransparencyFill.w, 1.0, accuracy: 0.001)
            XCTAssertEqual(light.reduceTransparencyFill.w, 1.0, accuracy: 0.001)
            // Inactive window fallbacks must stay legible and calm
            XCTAssertGreaterThanOrEqual(dark.inactiveFill.w, 0.94)
            XCTAssertGreaterThanOrEqual(light.inactiveFill.w, 0.94)
            XCTAssertTrue(dark.continuousCorners)
            XCTAssertTrue(light.continuousCorners)

            // 120 Hz interpolation must stay finite and smooth
            let mid = SurfaceMaterial.lerp(dark, light, t: 0.5)
            XCTAssertTrue(mid.blurRadiusPt.isFinite)
            XCTAssertGreaterThan(mid.tintFill.x, dark.tintFill.x)
            XCTAssertLessThan(mid.tintFill.x, light.tintFill.x)
        }

        // Adaptive luma polarity resolution
        XCTAssertFalse(SuperspaceMaterials.resolveEffectiveLightMode(themeIsLight: false, backdropIsLight: nil))
        XCTAssertTrue(SuperspaceMaterials.resolveEffectiveLightMode(themeIsLight: true, backdropIsLight: nil))
        XCTAssertTrue(SuperspaceMaterials.resolveEffectiveLightMode(themeIsLight: false, backdropIsLight: true))
        XCTAssertFalse(SuperspaceMaterials.resolveEffectiveLightMode(themeIsLight: true, backdropIsLight: false))
        XCTAssertFalse(SuperspaceMaterials.resolveEffectiveLightMode(themeIsLight: false, backdropIsLight: true, respectsBackdropLuma: false))
        XCTAssertTrue(SuperspaceMaterials.resolveEffectiveLightMode(themeIsLight: true, backdropIsLight: false, respectsBackdropLuma: false))
    }

    #if os(macOS)
    @MainActor
    func testZeroKitBackdropBlurViewWithSuperspaceMaterialsAndReduceTransparency() {
        let view = ZeroKitBackdropBlurView(frame: NSRect(x: 0, y: 0, width: 220, height: 34))
        view.windowServerAware = true
        view.reduceTransparencyOverride = false

        let darkPill = SuperspaceMaterials.calloutPill(isLight: false)
        view.apply(darkPill, cornerRadius: 17, isWindowActive: true)
        XCTAssertEqual(view.appliedMaterial, darkPill)
        XCTAssertEqual(view.cornerRadius, 17, accuracy: 0.01)
        XCTAssertTrue(view.continuousCorners)
        XCTAssertNil(view.hitTest(NSPoint(x: 40, y: 17)), "Backdrop view must remain strictly pass-through")

        // Reduce Transparency must immediately disable live blur in favor of opaque fallback
        view.reduceTransparencyOverride = true
        XCTAssertFalse(view.isLiveBlurActive)

        // ZeroKit v1.3 (`df5c86d`): `tracksLuma` + `onLumaCleared` + late-callback rejection under Reduce Transparency
        view.reduceTransparencyOverride = false
        view.tracksLuma = true
        var observedSamples: [Bool] = []
        var clearedCount = 0
        view.onLumaChanged = { _, isLight in
            observedSamples.append(isLight)
        }
        view.onLumaCleared = {
            clearedCount += 1
        }
        view.ingestLumaSampleForTesting(0.75)
        XCTAssertEqual(observedSamples, [true], "Live backdrop must report light luminance when Reduce Transparency is off")
        XCTAssertEqual(clearedCount, 0)

        view.reduceTransparencyOverride = true
        XCTAssertEqual(clearedCount, 1, "Turning on Reduce Transparency must clear cached luma and fire onLumaCleared")

        // Late CABackdropLayer delegate callbacks arriving after Reduce Transparency enabled must be ignored
        view.simulateLateBackdropCallbackForTesting(0.10)
        view.ingestLumaSampleForTesting(0.10)
        XCTAssertEqual(observedSamples, [true], "Late callbacks must not mutate polarity while Reduce Transparency is active")

        // Hysteresis + deadband luma observer preserves 0 Hz idle and prevents mid-tone flicker
        var callbackCount = 0
        var lastLight = false
        let observer = ZeroKitBackdropLumaObserver(initialIsLight: false) { _, isLight in
            callbackCount += 1
            lastLight = isLight
        }
        observer.ingestLuma(0.20)
        XCTAssertEqual(callbackCount, 1)
        XCTAssertFalse(lastLight)
        observer.ingestLuma(0.205) // inside 0.015 deadband -> suppressed
        XCTAssertEqual(callbackCount, 1)
        observer.ingestLuma(0.65) // above 0.58 threshold -> flips to light
        XCTAssertEqual(callbackCount, 2)
        XCTAssertTrue(lastLight)
        observer.ingestLuma(0.50) // hysteresis band (0.46...0.58) -> remains light
        XCTAssertTrue(lastLight)
        observer.ingestLuma(0.35) // below 0.46 -> flips back to dark
        XCTAssertFalse(lastLight)
    }
    #endif

    // MARK: - 8. ZeroKit v1.3 AgentRefusalCode & Deterministic Blur Pyramid Telemetry

    func testAgentRefusalCodesAndAmbiguousTargetResolutionAlignWithZeroKitV13() {
        XCTAssertTrue(SuperspaceCore.AgentRefusalCode.self == ZeroKitCore.RenderScene.AgentRefusalCode.self)

        let r1 = HitRegion(id: "dup.button", rectPt: CGRect(x: 10, y: 10, width: 80, height: 30), action: .toggleTheme)
        let r2 = HitRegion(id: "dup.button", rectPt: CGRect(x: 100, y: 10, width: 80, height: 30), action: .toggleSettings)
        let ok = HitRegion(id: "btn.ok", rectPt: CGRect(x: 200, y: 10, width: 80, height: 30), action: .sendPrompt)
        let disabled = HitRegion(id: "btn.disabled", rectPt: CGRect(x: 300, y: 10, width: 80, height: 30), action: .sendPrompt, isEnabled: false)
        let regions = [r1, r2, ok, disabled]

        XCTAssertEqual(RenderScene.resolveTarget(in: regions, id: "dup.button"), .ambiguous(matchCount: 2))
        XCTAssertEqual(RenderScene.resolveTarget(in: regions, id: "missing"), .notFound)

        // Every published canonical ID must round-trip cleanly through resolveTarget & diagnoseClick,
        // while the un-disambiguated colliding explicit ID ("dup.button") is refused as ambiguous.
        let publishedIDs = RenderScene.deduplicatedHitRegionIDs(for: regions)
        XCTAssertEqual(publishedIDs, ["dup.button#1", "dup.button#2", "btn.ok", "btn.disabled"])
        for (expectedIndex, publishedID) in publishedIDs.enumerated() {
            if case .resolved(let resolvedIndex, _) = RenderScene.resolveTarget(in: regions, id: publishedID) {
                XCTAssertEqual(resolvedIndex, expectedIndex, "Published canonical ID \(publishedID) must round-trip")
            } else {
                XCTFail("Expected published canonical ID \(publishedID) to resolve cleanly")
            }
        }
        let firstDupDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 30, y: 20), intendedTargetID: "dup.button#1")
        XCTAssertTrue(firstDupDiag.reachable)
        XCTAssertNil(firstDupDiag.refusalCode)

        // Nested explicit suffix collisions (`x, x, x#1, x#1`): generated suffixes must skip ALL explicit IDs
        // so every published canonical ID still round-trips cleanly while both raw colliding IDs stay ambiguous.
        let nestedRegions: [SuperspaceCore.HitRegion] = [
            SuperspaceCore.HitRegion(id: "x", rectPt: CGRect(x: 0, y: 0, width: 20, height: 20), action: .toggleTheme),
            SuperspaceCore.HitRegion(id: "x", rectPt: CGRect(x: 30, y: 0, width: 20, height: 20), action: .toggleSettings),
            SuperspaceCore.HitRegion(id: "x#1", rectPt: CGRect(x: 60, y: 0, width: 20, height: 20), action: .sendPrompt),
            SuperspaceCore.HitRegion(id: "x#1", rectPt: CGRect(x: 90, y: 0, width: 20, height: 20), action: .promptNewSession)
        ]
        let nestedPublished = RenderScene.deduplicatedHitRegionIDs(for: nestedRegions)
        XCTAssertEqual(nestedPublished, ["x#2", "x#3", "x#1#1", "x#1#2"])
        XCTAssertEqual(RenderScene.resolveTarget(in: nestedRegions, id: "x"), .ambiguous(matchCount: 2))
        XCTAssertEqual(RenderScene.resolveTarget(in: nestedRegions, id: "x#1"), .ambiguous(matchCount: 2))
        for (expectedIndex, publishedID) in nestedPublished.enumerated() {
            if case .resolved(let resolvedIndex, _) = RenderScene.resolveTarget(in: nestedRegions, id: publishedID) {
                XCTAssertEqual(resolvedIndex, expectedIndex)
            } else {
                XCTFail("Expected nested published ID \(publishedID) to round-trip")
            }
        }

        let ambigDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 30, y: 20), intendedTargetID: "dup.button")
        XCTAssertFalse(ambigDiag.reachable)
        XCTAssertEqual(ambigDiag.reason, "ambiguousElement")
        XCTAssertEqual(ambigDiag.refusalCode, .ambiguousElement)

        let missingDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 30, y: 20), intendedTargetID: "missing")
        XCTAssertEqual(missingDiag.refusalCode, .elementNotFound)

        let disabledDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 320, y: 20), intendedTargetID: "btn.disabled")
        XCTAssertEqual(disabledDiag.refusalCode, .targetDisabled)

        let okDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 220, y: 20), intendedTargetID: "btn.ok")
        XCTAssertTrue(okDiag.reachable)
        XCTAssertNil(okDiag.refusalCode)

        let coveredDiag = RenderScene.diagnoseClick(
            in: regions,
            at: CGPoint(x: 220, y: 20),
            intendedTargetID: "btn.ok",
            commandPaletteOpen: true,
            commandPaletteRectPt: CGRect(x: 0, y: 0, width: 100, height: 100)
        )
        XCTAssertEqual(coveredDiag.refusalCode, .targetCovered)
    }

    func testAgentInspectActionRedactorProtectsPairingAndSecureFields() {
        let emptyScene = RenderScene(
            hitRegions: [],
            composerRectPt: .zero,
            capsuleRectPt: .zero,
            modalPromptRectPt: nil,
            webSlotRectPt: nil,
            terminalSlotRectPt: nil,
            diffsSlotRectPt: nil,
            surfaceSlotRectPt: nil,
            slotRectsPt: [],
            activeArtifactRectPt: .zero,
            chatColumnRectPt: .zero,
            sidebarWidthPt: 0,
            webSlotGeo: nil,
            shaderSlotGeo: nil,
            glassBandsPx: [],
            fullyCoveredByOpaqueSlot: false,
            webSlotSizePt: nil,
            terminalGridSize: nil
        )

        // Both pairing fields (.pairHostCode & .pairHostURL) must redact text AND key logs (including rejected keys)
        for sensitiveField in [SecondaryTextFieldID.pairHostCode, SecondaryTextFieldID.pairHostURL] {
            let textOut = AgentInspectActionRedactor.redactedText("849201", fieldID: sensitiveField, in: emptyScene)
            XCTAssertEqual(textOut.text, "[redacted]")
            XCTAssertTrue(textOut.redacted)

            let keyOut = AgentInspectActionRedactor.redactedKey("unsupported_secret_key", fieldID: sensitiveField, in: emptyScene)
            XCTAssertEqual(keyOut.key, "[redacted]")
            XCTAssertTrue(keyOut.redacted)

            XCTAssertTrue(
                AgentInspectActionRedactor.shouldRedactAXValue(
                    identifier: "superspace-field-\(sensitiveField.rawValue)",
                    isSecureSubrole: false,
                    in: emptyScene
                ),
                "AX serialization must also redact \(sensitiveField.rawValue)"
            )
        }

        // Ordinary composer / search inputs remain visible for debugging
        let composerText = AgentInspectActionRedactor.redactedText("hello", fieldID: nil, in: emptyScene)
        XCTAssertEqual(composerText.text, "hello")
        XCTAssertFalse(composerText.redacted)

        let searchKey = AgentInspectActionRedactor.redactedKey("k", fieldID: .commandPaletteQuery, in: emptyScene)
        XCTAssertEqual(searchKey.key, "k")
        XCTAssertFalse(searchKey.redacted)
        XCTAssertFalse(
            AgentInspectActionRedactor.shouldRedactAXValue(
                identifier: "superspace-field-\(SecondaryTextFieldID.commandPaletteQuery.rawValue)",
                isSecureSubrole: false,
                in: emptyScene
            )
        )
        XCTAssertTrue(
            AgentInspectActionRedactor.shouldRedactAXValue(
                identifier: "custom-secret",
                isSecureSubrole: true,
                in: emptyScene
            )
        )
    }

    func testScrollEdgePocketUsesAtMostSingleBlurPyramidPass() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try makeTestRenderer(device: device)
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.threadScrollY = 180.0
        state.scrollSpring.snap(to: 180.0)

        let scene = renderer.prepareScene(
            state: state,
            windowW: 820,
            windowH: 520,
            scale: 2.0,
            useNativeOverlayComposer: false,
            publishScene: false
        )
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
        XCTAssertEqual(renderer.lastBlurPyramidPassCount, 1, "ScrollEdgePocket must execute exactly one 6-mip blur pyramid pass")
        XCTAssertTrue(renderer.lastGlassPyramidValid)
        XCTAssertFalse(renderer.lastGlassPyramidUsedFallback)

        // When blur pyramid encoder creation fails at mip 0 on the legacy path, telemetry must report 0 completed pyramids and fallback active
        renderer.useZeroKitCompositor = false
        let legacyScene = renderer.prepareScene(
            state: state,
            windowW: 820,
            windowH: 520,
            scale: 2.0,
            useNativeOverlayComposer: false,
            publishScene: false
        )
        renderer.debugFailGlassEncoderAtStage = 0
        defer { renderer.debugFailGlassEncoderAtStage = nil }
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: legacyScene, state: state))
        XCTAssertEqual(renderer.lastBlurPyramidPassCount, 0, "Failed blur pyramid must report 0 completed pyramid passes")
        XCTAssertFalse(renderer.lastGlassPyramidValid)
        XCTAssertTrue(renderer.lastGlassPyramidUsedFallback)
    }
}
