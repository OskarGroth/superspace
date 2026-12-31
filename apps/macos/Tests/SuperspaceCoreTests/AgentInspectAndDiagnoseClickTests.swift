import XCTest
import CoreGraphics
import Metal
import SuperspaceCore

final class AgentInspectAndDiagnoseClickTests: XCTestCase {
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

    func testDiagnoseClickAllReasonsAndZOrderClipSemantics() {
        let btnRect = CGRect(x: 40, y: 40, width: 120, height: 36)
        let blockerRect = CGRect(x: 80, y: 30, width: 140, height: 80)
        let clippedRect = CGRect(x: 240, y: 40, width: 120, height: 36)
        let ancestorClip = CGRect(x: 240, y: 40, width: 40, height: 36)
        let disabledRect = CGRect(x: 40, y: 120, width: 120, height: 36)

        let regions: [HitRegion] = [
            HitRegion(id: "btn.primary", rectPt: btnRect, zOrder: 10, action: .toggleSettings, accessibilityLabel: "Settings"),
            HitRegion(id: "overlay.blocker", rectPt: blockerRect, zOrder: 50, action: .dismissOrbQuickMenu, accessibilityLabel: "Overlay"),
            HitRegion(id: "btn.clipped", rectPt: clippedRect, clipRectPt: ancestorClip, zOrder: 10, action: .toggleTheme, accessibilityLabel: "Theme"),
            HitRegion(id: "btn.disabled", rectPt: disabledRect, zOrder: 10, action: .sendPrompt, accessibilityLabel: "Send", isEnabled: false)
        ]

        // 1. Clean unobstructed hit -> ok
        let okDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 55, y: 58), intendedTargetID: "btn.primary")
        XCTAssertTrue(okDiag.reachable)
        XCTAssertTrue(okDiag.visible)
        XCTAssertTrue(okDiag.enabled)
        XCTAssertEqual(okDiag.reason, "ok")
        XCTAssertEqual(okDiag.actualWinner, "btn.primary")
        XCTAssertNil(okDiag.interceptedBy)

        // 2. Intercepted by higher zOrder overlay -> higherZOrder
        let blockedDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 110, y: 58), intendedTargetID: "btn.primary")
        XCTAssertFalse(blockedDiag.reachable)
        XCTAssertEqual(blockedDiag.reason, "higherZOrder")
        XCTAssertEqual(blockedDiag.actualWinner, "overlay.blocker")
        XCTAssertEqual(blockedDiag.interceptedBy, "overlay.blocker")
        XCTAssertEqual(blockedDiag.candidateCount, 2)

        // 3. Clipped outside ancestor clipRectPt -> clippedByAncestor
        let clippedDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 320, y: 58), intendedTargetID: "btn.clipped")
        XCTAssertFalse(clippedDiag.reachable)
        XCTAssertEqual(clippedDiag.reason, "clippedByAncestor")

        // 4. Inside ancestor clipRectPt -> ok
        let unclippedDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 255, y: 58), intendedTargetID: "btn.clipped")
        XCTAssertTrue(unclippedDiag.reachable)
        XCTAssertEqual(unclippedDiag.reason, "ok")

        // 5. Disabled button -> targetDisabled
        let disabledDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 90, y: 138), intendedTargetID: "btn.disabled")
        XCTAssertFalse(disabledDiag.reachable)
        XCTAssertFalse(disabledDiag.enabled)
        XCTAssertEqual(disabledDiag.reason, "targetDisabled")

        // 6. Point outside target bounds -> pointOutsideTargetBounds
        let outsideDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 5, y: 5), intendedTargetID: "btn.primary")
        XCTAssertFalse(outsideDiag.reachable)
        XCTAssertEqual(outsideDiag.reason, "pointOutsideTargetBounds")

        // 7. Missing target -> targetNotInScene
        let missingDiag = RenderScene.diagnoseClick(in: regions, at: CGPoint(x: 55, y: 58), intendedTargetID: "does.not.exist")
        XCTAssertFalse(missingDiag.reachable)
        XCTAssertFalse(missingDiag.visible)
        XCTAssertEqual(missingDiag.reason, "targetNotInScene")
    }

    func testTopHitRegionHonorsExplicitZOrderAndClipRect() {
        let sharedRect = CGRect(x: 10, y: 10, width: 100, height: 40)
        let scene = RenderScene(
            hitRegions: [
                HitRegion(id: "high", rectPt: sharedRect, zOrder: 100, action: .toggleSettings),
                HitRegion(id: "low_later", rectPt: sharedRect, zOrder: 5, action: .toggleTheme),
                HitRegion(id: "clipped_highest", rectPt: sharedRect, clipRectPt: CGRect(x: 0, y: 0, width: 20, height: 20), zOrder: 200, action: .promptNewSession)
            ],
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

        // At (60, 30), clipped_highest is outside its clipRectPt, and high (z=100) beats low_later (z=5)
        XCTAssertEqual(scene.topHitRegion(at: CGPoint(x: 60, y: 30))?.id, "high")
        // At (15, 15), clipped_highest (z=200) is inside clipRectPt and wins
        XCTAssertEqual(scene.topHitRegion(at: CGPoint(x: 15, y: 15))?.id, "clipped_highest")
    }

    func testDeduplicatedHitRegionIDsReserveExplicitIDsWithoutCollision() {
        let r = CGRect(x: 0, y: 0, width: 50, height: 20)
        let ids = RenderScene.deduplicatedHitRegionIDs(for: [
            HitRegion(rectPt: r, action: .toggleSettings),
            HitRegion(rectPt: r, action: .toggleSettings),
            HitRegion(id: "topbar.settings#2", rectPt: r, action: .toggleTheme),
            HitRegion(rectPt: r, action: .toggleSettings)
        ])
        XCTAssertEqual(Set(ids).count, ids.count, "All resolved IDs must be globally unique")
        XCTAssertEqual(ids[2], "topbar.settings#2", "Explicit ID must never be stolen by a generated suffix")
        XCTAssertEqual(ids, ["topbar.settings", "topbar.settings#3", "topbar.settings#2", "topbar.settings#4"])
    }

    func testScopedClickAndDiagnoseClickRespectCommandPaletteAndDocumentReviewOverlays() {
        let bgBtn = HitRegion(
            id: "bg.send",
            rectPt: CGRect(x: 20, y: 20, width: 100, height: 40),
            action: .sendPrompt
        )
        let paletteItem = HitRegion(
            id: "palette.item.1",
            rectPt: CGRect(x: 200, y: 120, width: 220, height: 32),
            action: .executePaletteItem(.toggleTheme)
        )
        let paletteRect = CGRect(x: 180, y: 80, width: 260, height: 240)
        let regions = [bgBtn, paletteItem]

        // Background button under open Command Palette must be reported intercepted, NOT reachable.
        let bgDiag = RenderScene.diagnoseClick(
            in: regions,
            at: CGPoint(x: 50, y: 40),
            intendedTargetID: "bg.send",
            commandPaletteOpen: true,
            commandPaletteRectPt: paletteRect
        )
        XCTAssertFalse(bgDiag.reachable)
        XCTAssertEqual(bgDiag.reason, "interceptedByOverlay")
        XCTAssertEqual(bgDiag.interceptedBy, "command-palette.backdrop")

        // Palette item inside open Command Palette IS reachable.
        let palDiag = RenderScene.diagnoseClick(
            in: regions,
            at: CGPoint(x: 250, y: 135),
            intendedTargetID: "palette.item.1",
            commandPaletteOpen: true,
            commandPaletteRectPt: paletteRect
        )
        XCTAssertTrue(palDiag.reachable)
        XCTAssertEqual(palDiag.reason, "ok")

        // Background button under Document Review modal must also be intercepted.
        let reviewDiag = RenderScene.diagnoseClick(
            in: regions,
            at: CGPoint(x: 50, y: 40),
            intendedTargetID: "bg.send",
            documentReviewActive: true
        )
        XCTAssertFalse(reviewDiag.reachable)
        XCTAssertEqual(reviewDiag.reason, "interceptedByOverlay")
        XCTAssertEqual(reviewDiag.interceptedBy, "document-review.modal")
    }

    func testDisplayP3ZeroCopyCGImageAndNonBlankVerification() throws {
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
        state.setLightMode(false, immediate: true)

        let scene = renderer.prepareScene(state: state, windowW: 960, windowH: 640, scale: 2.0)
        let out = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
        XCTAssertEqual(out.image.width, 1920)
        XCTAssertEqual(out.image.height, 1280)
        XCTAssertEqual(out.image.colorSpace?.name as String?, CGColorSpace.displayP3 as String)

        let fbCheck = MetalRenderer.verifyNonBlankFramebuffer(out.image)
        XCTAssertTrue(fbCheck.passed, "Rendered split workspace must pass non-blank framebuffer check (lumaRange=\(fbCheck.lumaRange))")
        XCTAssertGreaterThan(fbCheck.lumaRange, 0.05)

        // Verify solid-black texture fails the non-blank framebuffer check.
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
        desc.usage = [.shaderRead]
        #if os(macOS)
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        desc.storageMode = .shared
        #endif
        let blankTex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let blankPixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
        blankTex.replace(region: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0, withBytes: blankPixels, bytesPerRow: 64 * 4)
        let blankImg = try XCTUnwrap(renderer.makeDisplayP3CGImage(from: blankTex))
        XCTAssertFalse(MetalRenderer.verifyNonBlankFramebuffer(blankImg).passed)

        // Verify unsupported private or non-BGRA8 textures are rejected cleanly instead of trapping.
        let privDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 16, height: 16, mipmapped: false)
        privDesc.usage = [.shaderRead]
        privDesc.storageMode = .private
        let privTex = try XCTUnwrap(device.makeTexture(descriptor: privDesc))
        XCTAssertNil(renderer.makeDisplayP3CGImage(from: privTex))
    }
}
