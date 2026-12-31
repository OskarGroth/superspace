import CoreGraphics
import Foundation
import Metal
import XCTest
import ZeroKitCore
import ZeroKitTestKit
import ZeroKitUI
import simd
@testable import SuperspaceCore

final class ZeroKitConvergenceFoundationTests: XCTestCase {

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

    // MARK: - 1. Superspace Obsidian / Opal Theme + ZeroKitUI Stateless MacOSControls

    @MainActor
    func testObsidianOpalThemePreservesMonochromeContrastAndRendersZeroKitUIMacOSControls() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let compositor = try ZeroKitCore.Compositor(device: device)
        let ctx = ZeroKitCore.RenderContext(atlas: compositor.atlas)
        let liveBlueSystemAccent = SIMD4<Float>(0.10, 0.45, 1.0, 1.0)

        XCTAssertFalse(SuperspaceZeroKitTheme.obsidianOpal.respectsSystemAccent)
        ctx.theme = SuperspaceZeroKitTheme.obsidianOpal

        for isLight in [false, true] {
            ctx.beginFrame(
                viewportPt: CGSize(width: 420, height: 240),
                scale: 2.0,
                isLightMode: isLight,
                time: 0,
                systemAccentColor: liveBlueSystemAccent
            )
            let metrics = MacOSControlMetrics.resolved(for: ctx)

            // Ceramic monochrome accent must NEVER be hijacked by live blue macOS systemAccentColor
            XCTAssertLessThan(
                abs(metrics.accentBlue.x - metrics.accentBlue.z),
                0.06,
                "Obsidian/Opal accent must stay monochrome ceramic (light=\(isLight))"
            )
            XCTAssertGreaterThanOrEqual(
                ZeroKitCore.Theme.contrastRatio(metrics.foregroundColor(on: metrics.accentBlue), metrics.accentBlue),
                7.0,
                "Obsidian/Opal prominent control foreground must meet WCAG AAA >= 7:1 (light=\(isLight))"
            )
            XCTAssertGreaterThanOrEqual(
                ZeroKitCore.Theme.contrastRatio(metrics.foregroundColor(on: metrics.accentBluePressed), metrics.accentBluePressed),
                7.0,
                "Obsidian/Opal pressed control foreground must meet WCAG AAA >= 7:1 (light=\(isLight))"
            )
            XCTAssertGreaterThanOrEqual(
                ZeroKitCore.Theme.contrastRatio(ctx.palette.textMuted, ctx.palette.surfaceSubtle),
                4.5,
                "Obsidian/Opal muted placeholder text must meet WCAG AA >= 4.5:1 on surfaceSubtle (light=\(isLight))"
            )

            MacOSControls.drawPushButton(into: ctx, id: "ss.apply", rectPt: CGRect(x: 20, y: 20, width: 112, height: 26), title: "Apply", style: .borderedProminent)
            MacOSControls.drawSwitch(into: ctx, id: "ss.ambient", origin: CGPoint(x: 20, y: 62), label: "Ambient Sky", isOn: true)
            MacOSControls.drawSlider(into: ctx, id: "ss.intensity", rectPt: CGRect(x: 20, y: 100, width: 180, height: 18), value: 0.62)
            MacOSControls.drawSegmentedControl(into: ctx, idPrefix: "ss.mode", rectPt: CGRect(x: 20, y: 134, width: 210, height: 26), segments: ["Discuss", "Decide", "Observe"], selectedIndex: 1)
            MacOSControls.drawPopUpButton(into: ctx, id: "ss.backend", rectPt: CGRect(x: 20, y: 176, width: 164, height: 26), selectedTitle: "Claude Opus")

            let scene = ctx.finishScene()
            XCTAssertGreaterThanOrEqual(scene.hitRegions.count, 7)

            let (img, _) = try compositor.encodeOffscreen(scene: scene)
            let fb = MetalRenderer.verifyNonBlankFramebuffer(img)
            XCTAssertTrue(fb.passed, "ZeroKitUI controls under Obsidian/Opal theme must render non-blank GPU output (light=\(isLight))")
        }
    }

    // MARK: - 2. Backdrop-Style CompositorRenderHooks (SDR + XDR) & ctx.addTexture + retainedRefs

    @MainActor
    func testSuperspaceCompositorExtensionHooksAndAddTextureRetainedRefsAcrossSDRAndEDR() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let compositor = try ZeroKitCore.Compositor(device: device)
        let ext = try SuperspaceCompositorExtension(device: device)
        ext.attach(to: compositor)
        defer { ext.detach(from: compositor) }

        let ctx = ZeroKitCore.RenderContext(atlas: compositor.atlas)
        ctx.theme = SuperspaceZeroKitTheme.obsidianOpal

        let slotTex = try makeSolidTexture(device: device, width: 128, height: 128, bgra: (210, 140, 60, 255))

        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int = 0
            func increment() -> Int {
                lock.lock()
                value += 1
                let v = value
                lock.unlock()
                return v
            }
            var current: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        // Verify both SDR (.bgra8Unorm via encodeOffscreen) and XDR/EDR (.rgba16Float via encodeOffscreenHalfFloat)
        // compile cleanly via CompositorFormatPipelineCache and fire GPUCompletionRetainedToken strictly once!
        for useHalfFloatEDR in [false, true] {
            compositor.enableEDR = useHalfFloatEDR
            ext.frameParams = SuperspaceCompositorFrameParams(
                backdrop: .default,
                elapsedTime: 3.5,
                lightMode: useHalfFloatEDR ? 1.0 : 0.0,
                activePulse: 0.4,
                backdropAlpha: 1.0,
                preGlassShaderRectPx: CGRect(x: 40, y: 40, width: 160, height: 120),
                preGlassCornerRadiusPx: 24,
                preGlassSceneIndex: 0,
                preGlassExpansion: 0
            )

            let gpuDone = expectation(description: "GPUCompletionRetainedToken released after GPU completion (edr=\(useHalfFloatEDR))")
            let counter = AtomicCounter()
            try autoreleasepool {
                let token = GPUCompletionRetainedToken {
                    _ = counter.increment()
                    gpuDone.fulfill()
                }
                ctx.beginFrame(viewportPt: CGSize(width: 320, height: 200), scale: 2.0, isLightMode: useHalfFloatEDR, time: 3.5)
                ctx.addTexture(
                    slotTex,
                    in: CGRect(x: 150, y: 30, width: 140, height: 120),
                    radiusPt: 16,
                    contentMode: .fill,
                    alphaMode: .opaque,
                    retainedRefs: [token]
                )
                ctx.addLiquidGlass(
                    CGRect(x: 70, y: 120, width: 180, height: 48),
                    radiusPt: 20,
                    layer: .glassChrome
                )
                let scene = ctx.finishScene()
                XCTAssertTrue(scene.needsBlurPyramid, "Floating glassChrome over addTexture + hooks must trigger blur pyramid")
                ctx.releaseFrameResources()
                XCTAssertEqual(counter.current, 0, "Token must stay alive until GPU finishes")

                if useHalfFloatEDR {
                    let hdr = try compositor.encodeOffscreenHalfFloat(scene: scene)
                    XCTAssertEqual(hdr.width, 640)
                    XCTAssertEqual(hdr.height, 400)
                    XCTAssertEqual(hdr.rgbaFloat.count, 640 * 400 * 4)
                    var minRGBLuma: Float = .greatestFiniteMagnitude
                    var maxRGBLuma: Float = 0
                    for p in stride(from: 0, to: hdr.rgbaFloat.count, by: 64) {
                        let luma = 0.2126 * hdr.rgbaFloat[p] + 0.7152 * hdr.rgbaFloat[p + 1] + 0.0722 * hdr.rgbaFloat[p + 2]
                        if luma < minRGBLuma { minRGBLuma = luma }
                        if luma > maxRGBLuma { maxRGBLuma = luma }
                    }
                    XCTAssertGreaterThan(maxRGBLuma - minRGBLuma, 0.025, "Half-float EDR offscreen pass must produce non-blank RGB luminance variation")
                } else {
                    let (img, _) = try compositor.encodeOffscreen(scene: scene)
                    let fb = MetalRenderer.verifyNonBlankFramebuffer(img)
                    XCTAssertTrue(fb.passed, "SDR offscreen pass must produce non-blank output")
                }
            }
            wait(for: [gpuDone], timeout: 3.0)
            XCTAssertEqual(counter.current, 1, "GPUCompletionRetainedToken must fire exactly once")
        }

        XCTAssertEqual(ext.backgroundPassCount, 2)
        XCTAssertEqual(ext.preGlassPassCount, 2)
        XCTAssertEqual(ext.backdropPipelineCache.count, 2, "Backdrop cache must hold both .bgra8Unorm and .rgba16Float variants")
        XCTAssertEqual(ext.preGlassPipelineCache.count, 2, "PreGlass cache must hold both .bgra8Unorm and .rgba16Float variants")

        // Verify transparent sky mode (`backdropAlpha = 0`) clears transparent without ZeroKit default backdrop,
        // and intermediate `backdropAlpha = 0.5` executes the hardware constant-alpha blend path cleanly.
        for alphaVal in [Float(0.0), Float(0.5)] {
            ext.frameParams.backdropAlpha = alphaVal
            ext.frameParams.preGlassShaderRectPx = nil
            ctx.beginFrame(viewportPt: CGSize(width: 120, height: 80), scale: 1.0, isLightMode: false, time: 1.0)
            let scene = ctx.finishScene()
            let hdr = try compositor.encodeOffscreenHalfFloat(scene: scene)
            let centerOffset = ((40 * hdr.width) + 60) * 4
            let sampledAlpha = hdr.rgbaFloat[centerOffset + 3]
            if alphaVal < 0.01 {
                XCTAssertEqual(sampledAlpha, 0.0, accuracy: 0.02, "Transparent ambient sky mode must clear to alpha 0")
            } else {
                XCTAssertEqual(sampledAlpha, 0.5, accuracy: 0.05, "Intermediate backdropAlpha must hardware-blend to ~0.5 alpha")
            }
        }
        XCTAssertEqual(ext.backdropFadePipelineCache.count, 1)

        // Verify aborted / uncommitted frame releases retainedRefs immediately on releaseFrameResources()
        let abortedCounter = AtomicCounter()
        autoreleasepool {
            let token = GPUCompletionRetainedToken { _ = abortedCounter.increment() }
            ctx.beginFrame(viewportPt: CGSize(width: 120, height: 120), scale: 1.0, isLightMode: false, time: 0)
            ctx.addTexture(slotTex, in: CGRect(x: 10, y: 10, width: 80, height: 80), retainedRefs: [token])
            _ = ctx.finishScene()
            ctx.releaseFrameResources()
        }
        XCTAssertEqual(abortedCounter.current, 1, "Aborted frame must immediately release GPUCompletionRetainedToken")
    }

    // MARK: - 3. Cross-Platform Multi-Field TextFieldGroup + Inspector Redaction

    @MainActor
    func testPairHostTextFieldGroupPreservesSecureAndInspectorRedactionInvariants() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let compositor = try ZeroKitCore.Compositor(device: device)
        let ctx = ZeroKitCore.RenderContext(atlas: compositor.atlas)
        ctx.theme = SuperspaceZeroKitTheme.obsidianOpal

        let secretURL = "https://studio.ts.net/?pair=TOPSECRET42"
        let secretCode = "849201"
        let group = SuperspaceZeroKitTheme.makePairHostFieldGroup(initialURL: secretURL, initialCode: secretCode)

        XCTAssertEqual(group.fields.map(\.id), [
            SecondaryTextFieldID.pairHostURL.rawValue,
            SecondaryTextFieldID.pairHostCode.rawValue
        ])
        XCTAssertEqual(group.descriptor(for: SecondaryTextFieldID.pairHostURL.rawValue)?.isSecure, false)
        XCTAssertEqual(group.descriptor(for: SecondaryTextFieldID.pairHostURL.rawValue)?.redactInInspector, true)
        XCTAssertEqual(group.descriptor(for: SecondaryTextFieldID.pairHostCode.rawValue)?.isSecure, true)
        XCTAssertTrue(SuperspaceZeroKitTheme.descriptor(for: .goalObjective).multiline)
        XCTAssertTrue(SuperspaceZeroKitTheme.descriptor(for: .newSessionPrompt).multiline)
        XCTAssertTrue(SuperspaceZeroKitTheme.descriptor(for: .documentReviewNote).multiline)

        // Tab traversal cycles cleanly between URL -> Code -> URL
        XCTAssertTrue(group.focus(SecondaryTextFieldID.pairHostURL.rawValue))
        XCTAssertEqual(group.focusedFieldID, SecondaryTextFieldID.pairHostURL.rawValue)
        XCTAssertTrue(group.handleTab(shift: false, wrap: true))
        XCTAssertEqual(group.focusedFieldID, SecondaryTextFieldID.pairHostCode.rawValue)
        XCTAssertTrue(group.handleTab(shift: true, wrap: true))
        XCTAssertEqual(group.focusedFieldID, SecondaryTextFieldID.pairHostURL.rawValue)

        // Render via ZeroKitUI TextInputAtom and confirm dumpSceneJSON() NEVER leaks either secret!
        ctx.beginFrame(viewportPt: CGSize(width: 400, height: 180), scale: 2.0, isLightMode: false, time: 0)
        TextInputAtom.draw(
            into: ctx,
            group: group,
            id: SecondaryTextFieldID.pairHostURL.rawValue,
            rectPt: CGRect(x: 20, y: 20, width: 340, height: 32)
        )
        TextInputAtom.draw(
            into: ctx,
            group: group,
            id: SecondaryTextFieldID.pairHostCode.rawValue,
            rectPt: CGRect(x: 20, y: 68, width: 340, height: 32)
        )
        let scene = ctx.finishScene()
        let dumpedJSON = scene.dumpSceneJSON()
        XCTAssertFalse(dumpedJSON.contains("TOPSECRET42"), "pairHostURL with redactInInspector=true must never leak into dumpSceneJSON()")
        XCTAssertFalse(dumpedJSON.contains("849201"), "pairHostCode with isSecure=true must never leak into dumpSceneJSON()")
    }
}
