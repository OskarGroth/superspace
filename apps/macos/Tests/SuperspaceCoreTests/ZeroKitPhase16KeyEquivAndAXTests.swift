import XCTest
import CoreGraphics
import Metal
@testable import SuperspaceCore

final class ZeroKitPhase16KeyEquivAndAXTests: XCTestCase {
    private func makeController() throws -> (WorkspaceState, CommandPaletteController, WorkspaceController) {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4399")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()
        let palette = CommandPaletteController()
        let selection = NativeTextSelectionController()
        let client = try SuperspaceClient(baseURL: state.hostURL, stateDir: nil, state: state, offlineOnly: true)
        let controller = WorkspaceController(
            state: state,
            client: client,
            selection: selection,
            commandPalette: palette
        )
        return (state, palette, controller)
    }

    func testSystemMenuAndUnrecognizedCommandShortcutsReturnUnhandled() throws {
        let (state, _, controller) = try makeController()

        // macOS system shortcuts (`⌘H`, `⌘⌥H`, `⌘M`, `⌘W`) and unrecognized shortcuts (`⌘B`) must return `.unhandled`.
        let passThroughEvents: [KeyEvent] = [
            KeyEvent(keyCode: 4, characters: "h", charactersIgnoringModifiers: "h", modifiers: [.command]),
            KeyEvent(keyCode: 4, characters: "h", charactersIgnoringModifiers: "h", modifiers: [.command, .option]),
            KeyEvent(keyCode: 46, characters: "m", charactersIgnoringModifiers: "m", modifiers: [.command]),
            KeyEvent(keyCode: 13, characters: "w", charactersIgnoringModifiers: "w", modifiers: [.command])
        ]
        for ev in passThroughEvents {
            XCTAssertTrue(KeyEventRouter.isSystemMenuPassThroughCommand(ev))
            XCTAssertEqual(KeyEventRouter.route(event: ev, controller: controller, scene: nil), .unhandled)
        }

        let unrecognized = KeyEvent(keyCode: 11, characters: "b", charactersIgnoringModifiers: "b", modifiers: [.command])
        XCTAssertEqual(KeyEventRouter.route(event: unrecognized, controller: controller, scene: nil), .unhandled,
                       "Unrecognized Command shortcut must return .unhandled so AppKit menus/responders can handle it")

        // Voice Mode also lets unrecognized/system shortcuts fall through without firing `.main` shortcuts.
        state.voiceModeActive = true
        XCTAssertEqual(KeyEventRouter.route(event: passThroughEvents[0], controller: controller, scene: nil), .unhandled)
        state.voiceModeActive = false

        // Superspace-owned shortcuts (`⌘⇧H`, `⌘⇧M`, `⌘K`, `⌘F`, `⌘Q`) must NOT be classified as system pass-through.
        let ownedEvents: [KeyEvent] = [
            KeyEvent(keyCode: 4, characters: "H", charactersIgnoringModifiers: "h", modifiers: [.command, .shift]),
            KeyEvent(keyCode: 46, characters: "M", charactersIgnoringModifiers: "m", modifiers: [.command, .shift]),
            KeyEvent(keyCode: 40, characters: "k", charactersIgnoringModifiers: "k", modifiers: [.command]),
            KeyEvent(keyCode: 3, characters: "f", charactersIgnoringModifiers: "f", modifiers: [.command]),
            KeyEvent(keyCode: 12, characters: "q", charactersIgnoringModifiers: "q", modifiers: [.command])
        ]
        for ev in ownedEvents {
            XCTAssertFalse(KeyEventRouter.isSystemMenuPassThroughCommand(ev))
        }
    }

    func testActiveCJKIMECancelMarkedTextEscapeAndDocumentReviewGuards() throws {
        let (state, palette, controller) = try makeController()
        controller.setFocus(.composer)

        // 1. TextEditorState.cancelMarkedText() restores exact pre-composition draft without committing preedit.
        state.composerEditor.reset(text: "hello ")
        state.composerEditor.setMarkedText("かんじ", selectedRangeUTF16: NSRange(location: 3, length: 0), replacementRangeUTF16: nil)
        XCTAssertTrue(state.composerEditor.hasMarkedText)
        XCTAssertEqual(state.composerEditor.text, "hello かんじ")
        state.composerEditor.cancelMarkedText()
        XCTAssertFalse(state.composerEditor.hasMarkedText)
        XCTAssertEqual(state.composerEditor.text, "hello ", "cancelMarkedText must restore pre-composition draft without committing preedit")

        // 2. Escape during active IME composition routes to `.interpretTextInput` FIRST before dismissing overlays.
        let esc = KeyEvent(keyCode: KeyEventRouter.keyEscape)
        XCTAssertEqual(
            KeyEventRouter.route(event: esc, controller: controller, scene: nil, env: KeyRoutingEnvironment(hasMarkedText: true)),
            .interpretTextInput(.composer)
        )

        palette.open(state: state)
        let paletteRes = KeyEventRouter.route(
            event: esc,
            controller: controller,
            scene: nil,
            env: KeyRoutingEnvironment(hasMarkedText: true, activeFocusedSecondaryField: .commandPaletteQuery)
        )
        XCTAssertEqual(paletteRes, .interpretTextInput(.secondary(.commandPaletteQuery)))
        XCTAssertTrue(palette.isOpen, "Escape during active IME composition must NOT close Command Palette")
        palette.close()

        // 3. Document Review: ⌘Return MUST NOT submit unconfirmed CJK preedit; ⌘Q returns .terminateApp; unrecognized ⌘B returns .unhandled.
        state.documentReviewNoteEditor.reset(text: "fix ")
        state.documentReviewNoteEditor.setMarkedText("てすと", selectedRangeUTF16: NSRange(location: 3, length: 0), replacementRangeUTF16: nil)
        let reviewEnv = KeyRoutingEnvironment(
            hasMarkedText: true,
            activeFocusedSecondaryField: .documentReviewNote,
            activeDocumentReviewTarget: (artifactId: "doc-1", revision: 2)
        )
        let cmdRet = KeyEvent(keyCode: KeyEventRouter.keyReturn, characters: "\r", charactersIgnoringModifiers: "\r", modifiers: [.command])
        XCTAssertEqual(
            KeyEventRouter.route(event: cmdRet, controller: controller, scene: nil, env: reviewEnv),
            .interpretTextInput(.secondary(.documentReviewNote)),
            "⌘Return in Document Review must not submit unconfirmed CJK preedit"
        )
        let cmdQ = KeyEvent(keyCode: 12, characters: "q", charactersIgnoringModifiers: "q", modifiers: [.command])
        XCTAssertEqual(KeyEventRouter.route(event: cmdQ, controller: controller, scene: nil, env: reviewEnv), .terminateApp)
        let cmdB = KeyEvent(keyCode: 11, characters: "b", charactersIgnoringModifiers: "b", modifiers: [.command])
        XCTAssertEqual(KeyEventRouter.route(event: cmdB, controller: controller, scene: nil, env: reviewEnv), .unhandled)
    }

    func testExpandedControlSemanticsAndContainerRoleParity() throws {
        let allSemantics: [(ControlSemantics, String)] = [
            (.button, "button"),
            (.switchToggle(isOn: true), "switch"),
            (.radioOption(selected: true, groupId: "g"), "radio"),
            (.disclosure(expanded: false), "disclosure"),
            (.tab(selected: true, groupId: "t"), "tab"),
            (.link, "link"),
            (.slider(value: 0.5, min: 0.0, max: 1.0), "slider"),
            (.popUpButton(selectedValue: "Super"), "popUpButton"),
            (.menuItem(checked: true), "menuItem"),
            (.progressIndicator(value: 0.75, min: 0.0, max: 1.0), "progressIndicator"),
            (.image, "image")
        ]
        for (sem, expectedName) in allSemantics {
            XCTAssertEqual(sem.kindName, expectedName)
        }

        let containerRoles: [AXContainerRole] = [.group, .list, .scrollArea, .sheet, .popover, .menu, .table, .row, .cell]
        XCTAssertEqual(Set(containerRoles.map(\.rawValue)).count, 9)

        // Verify live SceneBuilder emits `.menuItem` for Orb Quick Menu rows.
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: selection)
        let (state, palette, _) = try makeController()
        state.showOrbQuickMenu = true
        state.companionSlots = [.diffs]
        state.snapSpaceSlotTransitions()

        let scene = SceneBuilder.build(
            ctx: ctx,
            state: state,
            chatVirtualizer: ChatVirtualizer(),
            commandPalette: palette,
            webProvider: DummyWeb(),
            terminalProvider: DummyTerm(),
            imageCache: ChatImageTextureCache(device: device),
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 1280,
            windowH: 800,
            scale: 2.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        XCTAssertTrue(scene.hitRegions.contains(where: {
            if case .menuItem = $0.semantics { return true }
            return false
        }), "Orb Quick Menu must emit .menuItem semantics")
    }

    private final class DummyWeb: WebTextureProvider {
        var latestTexture: MTLTexture? = nil
        var isAvailable: Bool = false
        var isRunning: Bool = false
        var frameCount: UInt64 = 0
        var statusNote: String = ""
    }

    private final class DummyTerm: TerminalSurfaceProvider {
        let emulator = TerminalEmulator(cols: 80, rows: 24, maxScrollback: 100)
        var isRunning: Bool = false
        var title: String = "Terminal"
        func snapshot() -> TerminalSnapshot { emulator.snapshot() }
        func resize(cols: Int, rows: Int) { emulator.resize(cols: cols, rows: rows) }
        func extractCommandOutput(blockId: UInt64, maxLines: Int) -> String? { nil }
        func formatAskAgentDraft(blockId: UInt64) -> String? { nil }
    }
}
