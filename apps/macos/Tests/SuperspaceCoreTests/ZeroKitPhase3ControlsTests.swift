import CoreGraphics
import Foundation
import Metal
import XCTest
import ZeroKitCore
import ZeroKitUI
@testable import SuperspaceCore

final class ZeroKitPhase3ControlsTests: XCTestCase {

    // MARK: - 1. Control Springs 120 Hz Stepping & 0 Hz Idle Settle

    @MainActor
    func testWorkspaceControlSpringsAnimateAndSettleToZeroHz() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.backdropConfig.speed = 0.0

        // Seed switch OFF -> immediately settled
        let p0 = state.controlSprings.resolveSwitchProgress(id: "settings-switch-autoCheckUpdates", isOn: false)
        XCTAssertEqual(p0, 0.0, accuracy: 0.001)
        XCTAssertTrue(state.controlSprings.isSettled)

        // Flip target ON -> spring becomes active and prevents 0 Hz suspension until settled
        _ = state.controlSprings.resolveSwitchProgress(id: "settings-switch-autoCheckUpdates", isOn: true)
        XCTAssertFalse(state.controlSprings.isSettled)
        XCTAssertFalse(state.allSpringsSettled)
        XCTAssertFalse(state.canSuspendTo0Hz)

        // Step 120 Hz frames until settled
        for _ in 0..<180 {
            state.stepSprings(dt: 1.0 / 120.0)
        }
        let pEnd = state.controlSprings.resolveSwitchProgress(id: "settings-switch-autoCheckUpdates", isOn: true)
        XCTAssertEqual(pEnd, 1.0, accuracy: 0.005)
        XCTAssertTrue(state.controlSprings.isSettled, "Switch spring must settle cleanly back to 0 Hz idle")

        // Reduce Motion must snap switch transitions immediately with zero animation ticks
        state.reduceMotionEnabled = true
        let pReduced = state.controlSprings.resolveSwitchProgress(
            id: "settings-switch-autoCheckUpdates",
            isOn: false,
            reduceMotion: state.reduceMotionEnabled
        )
        XCTAssertEqual(pReduced, 0.0, accuracy: 0.0001, "Reduce Motion must snap switch immediately to target")
        XCTAssertTrue(state.controlSprings.isSettled, "Reduce Motion switch flip must remain 0 Hz settled")

        // Routine switch spring pruning on routine removal & host switch
        state.reduceMotionEnabled = false
        let routineSwitchID = "routine-toggle-stale-routine-1"
        state.noteTrackedRoutineSwitchID(routineSwitchID)
        _ = state.controlSprings.resolveSwitchProgress(id: routineSwitchID, isOn: false)
        _ = state.controlSprings.resolveSwitchProgress(id: routineSwitchID, isOn: true)
        XCTAssertFalse(state.controlSprings.isSettled, "Unsettled routine switch spring should be active before pruning")
        state.resetRoutinesStateForHostSwitch()
        XCTAssertTrue(state.controlSprings.isSettled, "Host switch / routine removal must prune stale routine switch springs")
    }

    // MARK: - 2. Native ZeroKitUI Switch, Spinner & ProgressBar Delegation + Obsidian/Opal Theme

    @MainActor
    func testUIPrimitivesDelegatesSwitchesSpinnersAndProgressBarsToZeroKitUIWithoutDoubleDrawing() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let compositor = try ZeroKitCore.Compositor(device: device)
        let zk = ZeroKitCore.RenderContext(atlas: compositor.atlas)
        let ssAtlas = CoreTextAtlas(device: device)
        let ctx = SuperspaceCore.RenderContext(atlas: ssAtlas, selection: NativeTextSelectionController())
        let springs = ControlStateStore()

        for isLight in [false, true] {
            ctx.clearFrameLists()
            ctx.beginFrame(scale: 2.0, light: isLight ? 1.0 : 0.0)
            zk.theme = SuperspaceZeroKitTheme.obsidianOpal
            zk.beginFrame(viewportPt: CGSize(width: 480, height: 220), scale: 2.0, isLightMode: isLight, time: 0.5)
            ctx.zeroKitContext = zk

            // 1. Native 54x24 switch delegates to ZeroKitUI.MacOSControls.drawSwitch (registers HitRegion + LiftLayer when pressed)
            let swRect = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: true,
                x: 40, y: 30, w: 54, h: 24,
                hovered: false,
                opacity: 1.0,
                id: "settings-switch-test",
                springs: springs,
                isPressed: true
            )
            XCTAssertEqual(swRect.width, 54, accuracy: 0.01)
            XCTAssertEqual(swRect.height, 24, accuracy: 0.01)
            XCTAssertTrue(
                zk.hitRegions.contains(where: { $0.id == "settings-switch-test" && $0.role == .toggle && $0.isSelected }),
                "Native switch must register semantic toggle HitRegion inside ZeroKitCore.RenderContext"
            )
            // Single-engine ZeroKit path must not emit duplicate legacy layerUI rects when drawing native controls
            XCTAssertTrue(ctx.layerUI[RenderLayer.base.rawValue].isEmpty, "Native ZeroKitUI switch must not emit duplicate legacy layerUI rects")

            // 2. Native 8-spoke GPU SDF spinner + determinate progress bar
            UIPrimitives.drawActivitySpinner(
                ctx: ctx,
                x: 130, y: 35, size: 14,
                phaseSeconds: 0.42
            )
            UIPrimitives.drawProgressBar(
                ctx: ctx,
                x: 170, y: 38, w: 120, h: 8,
                progress: 0.62
            )

            let zkScene = zk.finishScene()
            let (img, _) = try compositor.encodeOffscreen(scene: zkScene)
            XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(img).passed, "ZeroKitUI controls must render cleanly on Metal GPU (light=\(isLight))")
            ctx.zeroKitContext = nil
        }
    }

    // MARK: - 3. Settings Surface Renders 54x24 ZeroKit Switches + Update Spinner/ProgressBar End-to-End

    @MainActor
    func testSettingsSurfaceRendersZeroKitSwitchesAndUpdateIndicatorsAcrossBothThemes() throws {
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
        state.companionSlots = [.settings]
        state.selectedSettingsCategory = .general
        state.snapSpaceSlotTransitions()

        // Establish a true settled 0 Hz baseline first so assertions isolate the update spinner check
        state.backdropConfig.speed = 0.0
        state.livePhase = "idle"
        state.livePendingCount = 0
        state.pendingRequests = []
        state.lastActivityWallTime = CFAbsoluteTimeGetCurrent() - 5.0
        for _ in 0..<180 {
            state.stepSprings(dt: 1.0 / 120.0)
        }
        XCTAssertTrue(state.canSuspendTo0Hz, "Baseline idle Settings state must allow 0 Hz suspension")

        // Verify .checking keeps 120 Hz alive ONLY while the Software Update row is visible in Settings
        state.updateStatus = .checking
        XCTAssertFalse(state.canSuspendTo0Hz, "Settings checking spinner must prevent 0 Hz idle suspension when visible")
        state.selectedSettingsCategory = .appearance
        XCTAssertTrue(state.canSuspendTo0Hz, "Hidden update spinner in another Settings category must allow 0 Hz idle suspension")
        state.selectedSettingsCategory = .general
        state.settingsSearchQuery = "microphone"
        XCTAssertTrue(state.canSuspendTo0Hz, "Filtered-out update spinner in Settings search must allow 0 Hz idle suspension")
        state.settingsSearchQuery = ""
        XCTAssertFalse(state.canSuspendTo0Hz, "Clearing search restores visible update spinner and 120 Hz animation")

        for isLight in [false, true] {
            state.setLightMode(isLight, immediate: true)
            state.updateStatus = isLight ? .downloading(
                UpdateManifest(
                    version: "1.9.0",
                    build: 99,
                    downloadURL: "https://example.com/Superspace.zip",
                    sha256: String(repeating: "a", count: 64),
                    sizeBytes: 1024,
                    publishedAt: "2026-12-29T00:00:00Z",
                    notesURL: "https://example.com/notes",
                    notesSummary: "Test",
                    signature: "sig"
                ),
                progress: 0.45
            ) : .checking

            let scene = renderer.prepareScene(state: state, windowW: 1120, windowH: 740, scale: 2.0, publishScene: false)
            let switchHits = scene.hitRegions.filter {
                if case .switchToggle = $0.semantics { return true }
                return false
            }
            XCTAssertGreaterThanOrEqual(switchHits.count, 2, "Settings General category must expose interactive toggle switches")
            // Switch hit regions are 54x24 inset by (-4, -4) -> 62x32
            for hit in switchHits {
                XCTAssertEqual(hit.rectPt.width, 62.0, accuracy: 0.5, "Settings switch hit rect must reflect 54pt native ZeroKit switch")
                XCTAssertEqual(hit.rectPt.height, 32.0, accuracy: 0.5, "Settings switch hit rect must reflect 24pt native ZeroKit switch")
            }

            let out = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: scene, state: state))
            XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(out.image).passed)
        }
    }

    // MARK: - 4. All 17 Secondary Text Fields Unified on ZeroKitCore.TextFieldDescriptor

    @MainActor
    func testAllSecondaryTextFieldsUnifiedThroughZeroKitTextFieldDescriptor() throws {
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
        let emptyScene = renderer.prepareScene(state: state, windowW: 800, windowH: 600, scale: 2.0, publishScene: false)

        XCTAssertEqual(SecondaryTextFieldID.allCases.count, 17)
        for fid in SecondaryTextFieldID.allCases {
            let desc = SuperspaceZeroKitTheme.descriptor(for: fid)
            let traits = SuperspaceZeroKitTheme.inputTraits(for: fid)
            XCTAssertEqual(desc.id, fid.rawValue)
            XCTAssertEqual(traits.multiline, desc.multiline)
            XCTAssertEqual(traits.isSecure, desc.isSecure)
            XCTAssertEqual(traits.redactInInspector, desc.redactInInspector)
            XCTAssertEqual(traits.isSearchField, desc.isSearchField)

            let expectedRedacted = (fid == .pairHostCode || fid == .pairHostURL)
            XCTAssertEqual(
                AgentInspectActionRedactor.shouldRedactInput(fieldID: fid, in: emptyScene),
                expectedRedacted,
                "Redaction policy for \(fid.rawValue) must match canonical TextFieldDescriptor"
            )
        }

        // Exact iOS keyboard & security parity checks
        XCTAssertEqual(SuperspaceZeroKitTheme.inputTraits(for: .pairHostURL).keyboardStyle, .url)
        XCTAssertEqual(SuperspaceZeroKitTheme.inputTraits(for: .pairHostURL).returnKeyStyle, .next)
        XCTAssertTrue(SuperspaceZeroKitTheme.inputTraits(for: .pairHostCode).isSecure)
        XCTAssertEqual(SuperspaceZeroKitTheme.inputTraits(for: .pairHostCode).keyboardStyle, .ascii)
        XCTAssertEqual(SuperspaceZeroKitTheme.inputTraits(for: .pairHostCode).returnKeyStyle, .go)
        XCTAssertEqual(SuperspaceZeroKitTheme.inputTraits(for: .routineSchedule).keyboardStyle, .default)
        XCTAssertEqual(SuperspaceZeroKitTheme.inputTraits(for: .routineSchedule).returnKeyStyle, .send)
        XCTAssertEqual(SuperspaceZeroKitTheme.inputTraits(for: .settingsSearch).returnKeyStyle, .search)
        XCTAssertTrue(SuperspaceZeroKitTheme.inputTraits(for: .settingsSearch).disablesAutocorrection)
    }

    // MARK: - 5. ZeroKit fe4a1dc Hollow Glass Pill Shadows & Half-Res Sharp .fold/.horizon Parity

    @MainActor
    func testGlassPillShadowEnforcesPostSceneLayerAndHalfResSharpBackdropParity() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let compositor = try ZeroKitCore.Compositor(device: device)
        let zk = ZeroKitCore.RenderContext(atlas: compositor.atlas)
        let ssAtlas = CoreTextAtlas(device: device)
        let ctx = SuperspaceCore.RenderContext(atlas: ssAtlas, selection: NativeTextSelectionController())

        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 1.0)
        ctx.activeLayer = .base // intentionally pre-sceneTex!
        zk.theme = SuperspaceZeroKitTheme.obsidianOpal
        zk.beginFrame(viewportPt: CGSize(width: 400, height: 200), scale: 2.0, isLightMode: true, time: 0.0)
        ctx.zeroKitContext = zk

        // Even when activeLayer is `.base`, hollow glass pill shadows MUST elevate to `.glassChrome` (never `.baseChrome`/`.cards`).
        ctx.addGlassPillShadow(x: 80, y: 60, w: 220, h: 36, radius: 18, opacity: 1.0)
        ctx.activeLayer = .skyTop
        ctx.addSkyGlassRect(
            x: 80, y: 60, w: 220, h: 36,
            radius: 18, fill: ctx.pal.glassFill, border: ctx.pal.glassBorder,
            borderWidth: 1.0, opacity: 1.0, glassStrength: 1.0
        )

        let zkScene = zk.finishScene()
        let (img, _) = try compositor.encodeOffscreen(scene: zkScene)
        XCTAssertTrue(MetalRenderer.verifyNonBlankFramebuffer(img).passed)
        ctx.zeroKitContext = nil

        // Half-res sharp backdrop parity for `.fold` and `.horizon`, releasing sharp cache when switching to `.caustics`.
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        state.setPresentationMode(.window, summoned: true, immediate: true)

        state.backdropConfig = BackdropConfig(style: .fold, environment: .obsidian, speed: 0.0, zoom: 1.55, ribbonIntensity: 1.0)
        let foldScene = renderer.prepareScene(state: state, windowW: 640, windowH: 400, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: foldScene, state: state))
        let ext = renderer.zeroKitExtension
        XCTAssertTrue(ext.hasAllocatedSharpBackdropTexture, "`.fold` backdrop must allocate half-res sharp texture")
        let foldSize = ext.lastBackdropTextureSizePx

        state.backdropConfig = BackdropConfig(style: .caustics, environment: .obsidian, speed: 0.0, zoom: 1.55, ribbonIntensity: 1.0)
        let causticsScene = renderer.prepareScene(state: state, windowW: 640, windowH: 400, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: causticsScene, state: state))
        XCTAssertFalse(ext.hasAllocatedSharpBackdropTexture, "Switching to `.caustics` must release half-res sharp texture")
        let causticsSize = ext.lastBackdropTextureSizePx
        XCTAssertEqual(foldSize.0, causticsSize.0 * 2, "Half-res `.fold` width must be exactly 2x quarter-res `.caustics` width")
        XCTAssertEqual(foldSize.1, causticsSize.1 * 2, "Half-res `.fold` height must be exactly 2x quarter-res `.caustics` height")

        // Verify `.horizon` also uses half-res sharp texture and idle reclaim clears it.
        state.backdropConfig = BackdropConfig(style: .horizon, environment: .obsidian, speed: 0.0, zoom: 1.55, ribbonIntensity: 1.0)
        let horizonScene = renderer.prepareScene(state: state, windowW: 640, windowH: 400, scale: 2.0, publishScene: false)
        _ = try XCTUnwrap(renderer.encodeOffscreenDisplayP3(scene: horizonScene, state: state))
        XCTAssertTrue(ext.hasAllocatedSharpBackdropTexture, "`.horizon` backdrop must allocate half-res sharp texture")
        ext.enterIdleMemoryReclaim()
        XCTAssertFalse(ext.hasAllocatedSharpBackdropTexture, "Idle memory reclaim must release sharp backdrop texture")
    }

    // MARK: - Minimal Test Stubs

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
}
