import Foundation
import CoreGraphics

/// Pure-Swift modifier mask matching macOS key event modifiers without importing AppKit.
public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let shift   = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option  = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
}

/// Pure-Swift keyboard event snapshot translated from `NSEvent` in the AppKit shell.
public struct KeyEvent: Equatable, Sendable {
    public let keyCode: UInt16
    public let characters: String
    public let charactersIgnoringModifiers: String
    public let modifiers: KeyModifiers
    public let isRepeat: Bool

    public init(
        keyCode: UInt16,
        characters: String = "",
        charactersIgnoringModifiers: String = "",
        modifiers: KeyModifiers = [],
        isRepeat: Bool = false
    ) {
        self.keyCode = keyCode
        self.characters = characters
        self.charactersIgnoringModifiers = charactersIgnoringModifiers
        self.modifiers = modifiers
        self.isRepeat = isRepeat
    }

    public var noMeaningfulMods: Bool {
        !modifiers.contains(.command) && !modifiers.contains(.control) && !modifiers.contains(.option)
    }

    /// True for non-printable navigation / function / control keys that must NEVER auto-focus the Composer.
    public var isNonPrintableNavigationKey: Bool {
        switch keyCode {
        case 36, 48, 51, 53, 76,           // Return, Tab, Backspace, Escape, Keypad Enter
             114, 115, 116, 117, 119, 121, // Help, Home, PageUp, ForwardDelete, End, PageDown
             123, 124, 125, 126,           // Left, Right, Down, Up
             122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, // F1–F12
             105, 107, 113, 106, 64, 79, 80, 90:                     // F13–F20
            return true
        default:
            break
        }
        if characters.isEmpty {
            // Dead keys (e.g. Option+E, Option+U, Option+N) arrive with empty `characters` and printable `charactersIgnoringModifiers`.
            guard !charactersIgnoringModifiers.isEmpty else { return true }
            for scalar in charactersIgnoringModifiers.unicodeScalars {
                if scalar.value >= 0xF700 && scalar.value <= 0xF8FF { return true }
                if scalar.value < 0x20 || scalar.value == 0x7F { return true }
            }
            return false
        }
        for scalar in characters.unicodeScalars {
            // Private-use Unicode (macOS function keys 0xF700...0xF8FF) or ASCII control chars (< 0x20, 0x7F)
            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF { return true }
            if scalar.value < 0x20 || scalar.value == 0x7F { return true }
        }
        return false
    }
}

public enum TextInputRouteTarget: Equatable, Sendable {
    case composer
    case secondary(SecondaryTextFieldID)
}

public enum EditMenuAction: Equatable, Sendable {
    case copy
    case cut
    case paste
    case selectAll
    case undo
    case redo
}

public struct KeyRoutingEnvironment: Equatable, Sendable {
    public var isVoiceRecordingActive: Bool
    public var isVoiceOutputSpeaking: Bool
    public var isOSRRunning: Bool
    public var isSwiftUIRunning: Bool
    public var hasMarkedText: Bool
    public var activeFocusedSecondaryField: SecondaryTextFieldID?
    public var activeDocumentReviewTarget: (artifactId: String, revision: Int)?

    public init(
        isVoiceRecordingActive: Bool = false,
        isVoiceOutputSpeaking: Bool = false,
        isOSRRunning: Bool = false,
        isSwiftUIRunning: Bool = false,
        hasMarkedText: Bool = false,
        activeFocusedSecondaryField: SecondaryTextFieldID? = nil,
        activeDocumentReviewTarget: (artifactId: String, revision: Int)? = nil
    ) {
        self.isVoiceRecordingActive = isVoiceRecordingActive
        self.isVoiceOutputSpeaking = isVoiceOutputSpeaking
        self.isOSRRunning = isOSRRunning
        self.isSwiftUIRunning = isSwiftUIRunning
        self.hasMarkedText = hasMarkedText
        self.activeFocusedSecondaryField = activeFocusedSecondaryField
        self.activeDocumentReviewTarget = activeDocumentReviewTarget
    }

    public static func == (lhs: KeyRoutingEnvironment, rhs: KeyRoutingEnvironment) -> Bool {
        lhs.isVoiceRecordingActive == rhs.isVoiceRecordingActive
            && lhs.isVoiceOutputSpeaking == rhs.isVoiceOutputSpeaking
            && lhs.isOSRRunning == rhs.isOSRRunning
            && lhs.isSwiftUIRunning == rhs.isSwiftUIRunning
            && lhs.hasMarkedText == rhs.hasMarkedText
            && lhs.activeFocusedSecondaryField == rhs.activeFocusedSecondaryField
            && lhs.activeDocumentReviewTarget?.artifactId == rhs.activeDocumentReviewTarget?.artifactId
            && lhs.activeDocumentReviewTarget?.revision == rhs.activeDocumentReviewTarget?.revision
    }
}

public enum KeyRouteResult: Equatable {
    case handled(resetCaret: Bool = false)
    case terminateApp
    case interpretTextInput(TextInputRouteTarget)
    case handleSecurePairCode
    case performEditAction(EditMenuAction)
    case executePaletteSelection(PaletteCommandID)
    case submitComposer
    case submitNewSessionSheet
    case submitPairHostSheet
    case submitGoalLauncherSheet
    case forwardToTerminal
    case forwardToWebOSR
    case forwardToSwiftUI
    case cancelVoiceRecording
    case stopVoiceOutput
    case unhandled
}

/// Pure AppKit-free keyboard router for the entire Superspace workspace.
/// Centralizes scope isolation, focus restoration, Tab/Ctrl+Tab/arrow navigation, modal Return/Space semantics,
/// and global shortcuts so 100% of keyboard behavior is deterministically unit-testable in `SuperspaceCoreTests`.
public enum KeyEventRouter {
    // macOS virtual keyCodes
    public static let keyReturn: UInt16 = 36
    public static let keyTab: UInt16 = 48
    public static let keySpace: UInt16 = 49
    public static let keyBackspace: UInt16 = 51
    public static let keyEscape: UInt16 = 53
    public static let keyKeypadEnter: UInt16 = 76
    public static let keyF2: UInt16 = 120
    public static let keyLeft: UInt16 = 123
    public static let keyRight: UInt16 = 124
    public static let keyDown: UInt16 = 125
    public static let keyUp: UInt16 = 126

    /// True for macOS system/window menu shortcuts (`⌘H`, `⌘⌥H`, `⌘M`, `⌘W`) that Superspace does NOT own
    /// so `NSView.performKeyEquivalent(with:)` can let AppKit's main menu handle them cleanly.
    /// Note: `⌘⇧H` (HUD toggle) and `⌘⇧M` (Top Bar focus) carry `.shift` and remain Superspace-owned.
    public static func isSystemMenuPassThroughCommand(_ event: KeyEvent) -> Bool {
        let flags = event.modifiers
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.shift) else {
            return false
        }
        let lower = event.charactersIgnoringModifiers.lowercased()
        if !flags.contains(.option) {
            return lower == "h" || lower == "m" || lower == "w"
        }
        // `⌘⌥H` = Hide Others
        return lower == "h"
    }

    public static func route(
        event: KeyEvent,
        controller: WorkspaceController,
        scene: RenderScene?,
        env: KeyRoutingEnvironment = KeyRoutingEnvironment()
    ) -> KeyRouteResult {
        let state = controller.state
        let palette = controller.commandPalette
        let selection = controller.selection
        let flags = event.modifiers
        let chars = event.charactersIgnoringModifiers
        let lower = chars.lowercased()
        let activeScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: palette)
        let hasBlockingModalOpen = state.newSessionSheet.isOpen || state.pairHostSheet.isOpen || state.goalLauncherSheet.isOpen || palette.isOpen

        // 00. Active CJK/dead-key IME composition: Escape MUST cancel marked text FIRST before closing modals or blurring focus!
        if env.hasMarkedText && event.keyCode == keyEscape && event.noMeaningfulMods {
            if let fid = env.activeFocusedSecondaryField, fid != .pairHostCode {
                return .interpretTextInput(.secondary(fid))
            }
            if activeScope == .main && state.composerFocused {
                return .interpretTextInput(.composer)
            }
        }

        // 0. Global macOS Top Bar keyboard reachability (`Ctrl+F2` or `⌘⇧M`) in `.main` scope
        if activeScope == .main && !env.hasMarkedText {
            let isCtrlF2 = (event.keyCode == keyF2 && flags.contains(.control) && !flags.contains(.command))
            let isCmdShiftM = (lower == "m" && flags.contains(.command) && flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control))
            if (isCtrlF2 || isCmdShiftM), let scene {
                _ = controller.focusTopBar(in: scene)
                return .handled(resetCaret: true)
            }
        }

        // 0A. `Ctrl+Tab` / `Ctrl+Shift+Tab` major-region cycling in `.main` scope (also escapes Terminal cleanly!)
        if event.keyCode == keyTab
            && flags.contains(.control)
            && !flags.contains(.command)
            && !flags.contains(.option)
            && !env.hasMarkedText
            && activeScope == .main,
           let scene {
            _ = controller.stepRegionFocus(direction: flags.contains(.shift) ? -1 : 1, in: scene)
            return .handled(resetCaret: true)
        }

        // 0B. Focused Document Review feedback note editor isolated ahead of global shortcuts
        if env.activeFocusedSecondaryField == .documentReviewNote,
           let reviewTarget = env.activeDocumentReviewTarget {
            let composing = state.documentReviewNoteEditor.hasMarkedText
            if !composing && event.keyCode == keyEscape {
                controller.handle(action: .cancelDocumentReviewFeedback)
                return .handled(resetCaret: false)
            }
            if !composing && event.keyCode == keyTab && event.noMeaningfulMods {
                if let scene {
                    _ = controller.stepKeyboardFocus(direction: flags.contains(.shift) ? -1 : 1, in: scene)
                }
                return .handled(resetCaret: true)
            }
            if flags.contains(.command) {
                if lower == "q" && !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
                    return .terminateApp
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter || lower == "\r" {
                    // Never submit unconfirmed CJK IME preedit text via ⌘Return!
                    if composing {
                        return .interpretTextInput(.secondary(.documentReviewNote))
                    }
                    guard state.documentReviewSubmittingKey == nil else { return .handled(resetCaret: false) }
                    controller.handle(action: .submitDocumentReview(
                        artifactId: reviewTarget.artifactId,
                        action: "changes_requested",
                        expectedRevision: reviewTarget.revision
                    ))
                    return .handled(resetCaret: false)
                }
                if let edit = standardEditAction(lower: lower, flags: flags) { return .performEditAction(edit) }
                if isEditingNavOrDeleteKey(event.keyCode) {
                    return .interpretTextInput(.secondary(.documentReviewNote))
                }
                return .unhandled
            }
            if !composing && (event.keyCode == keyReturn || event.keyCode == keyKeypadEnter) {
                if !flags.contains(.shift) && !flags.contains(.option) {
                    guard state.documentReviewSubmittingKey == nil else { return .handled(resetCaret: false) }
                    controller.handle(action: .submitDocumentReview(
                        artifactId: reviewTarget.artifactId,
                        action: "changes_requested",
                        expectedRevision: reviewTarget.revision
                    ))
                    return .handled(resetCaret: false)
                }
                state.documentReviewNoteEditor.insertText("\n")
                state.markDirty()
                return .handled(resetCaret: true)
            }
            return .interpretTextInput(.secondary(.documentReviewNote))
        }

        // 1. Command-modifier shortcuts (`⌘...`)
        if flags.contains(.command) {
            if isEditingNavOrDeleteKey(event.keyCode) {
                if let fid = env.activeFocusedSecondaryField {
                    if fid == .pairHostCode {
                        return .handleSecurePairCode
                    }
                    return .interpretTextInput(.secondary(fid))
                }
                if activeScope == .main && state.composerFocused {
                    return .interpretTextInput(.composer)
                }
            }

            if let globalRes = routeGlobalCommandShortcut(event: event, controller: controller, activeScope: activeScope) {
                return globalRes
            }
            if lower == "z"
                && !flags.contains(.shift)
                && !flags.contains(.option)
                && !flags.contains(.control)
                && activeScope == .main
                && !state.composerFocused
                && env.activeFocusedSecondaryField == nil
                && !state.terminalFocused
                && !state.webSlotFocused
                && !state.swiftuiSlotFocused
                && !state.workQuickCaptureFocused
                && !state.blocksComposerForRoutines
                && !state.settingsSearchFocused
                && state.companionSlots.contains(.flow)
                && state.activeWorkUndoToastIfVisible != nil {
                controller.handle(action: .workSurfaceAction(.undoWorkMutation))
                return .handled(resetCaret: false)
            }
            if let edit = standardEditAction(lower: lower, flags: flags) {
                return .performEditAction(edit)
            }
            return .unhandled
        }

        // 2. Universal `Tab` / `Shift+Tab` scope-aware keyboard navigation
        if event.keyCode == keyTab
            && event.noMeaningfulMods
            && !env.hasMarkedText {
            // Strictly gated `@` mention autocomplete `Tab` acceptance ONLY when composer is focused & popup is actually rendered
            if activeScope == .main
                && !flags.contains(.shift)
                && !palette.isOpen
                && state.focusTarget == .composer
                && state.isMentionPopupEffectivelyVisible
                && !state.composerEditor.hasMarkedText {
                if controller.acceptSelectedMentionAutocomplete() {
                    return .handled(resetCaret: true)
                }
            }
            let foreignViewportFocused = !hasBlockingModalOpen
                && !state.showOrbQuickMenu
                && !state.voiceModeActive
                && (state.terminalFocused || state.webSlotFocused || state.swiftuiSlotFocused)
            if !foreignViewportFocused, let scene {
                _ = controller.stepKeyboardFocus(direction: flags.contains(.shift) ? -1 : 1, in: scene)
                return .handled(resetCaret: true)
            }
        }

        // 3. Keyboard-focused non-text control handling (`Esc`, `Space`, `Return`, `←/→`, `↑/↓`)
        if case .control(let focusedKey) = state.keyboardFocusTarget, let scene {
            // 3A. New Session folder browser takes priority over modal dismissal & arrows even when a control/Local~ has focus!
            if state.newSessionSheet.isOpen && state.newSessionSheet.folderBrowserOpen {
                if event.keyCode == keyEscape {
                    state.newSessionSheet.folderBrowserOpen = false
                    state.keyboardFocusTarget = .secondaryTextField(.newSessionPrompt)
                    state.markDirty()
                    return .handled(resetCaret: true)
                }
                if (event.keyCode == keyDown || event.keyCode == keyUp) && event.noMeaningfulMods {
                    state.newSessionSheet.stepFolderHighlight(delta: event.keyCode == keyDown ? 1 : -1)
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
                if (event.keyCode == keyReturn || event.keyCode == keyKeypadEnter) && event.noMeaningfulMods {
                    // Always activate the keyboard-focused control (folder row, Local ~, Use, Done, Cancel, Start Session)
                    // rather than blindly committing `folderHighlightIndex`!
                    if controller.activateKeyboardFocus(in: scene) {
                        return .handled(resetCaret: true)
                    }
                    state.clearKeyboardFocus()
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
            }

            if event.keyCode == keyEscape {
                if state.showOrbQuickMenu {
                    controller.handle(action: .dismissOrbQuickMenu)
                } else if state.desktopPilotActive {
                    controller.handle(action: .exitDesktopPilotMode)
                } else if state.voiceModeActive {
                    controller.handle(action: .exitVoiceMode)
                } else if state.newSessionSheet.isOpen || state.pairHostSheet.isOpen || state.goalLauncherSheet.isOpen {
                    controller.dismissActiveOverlay()
                } else if palette.isOpen {
                    if !controller.exitCommandPaletteActionPanel() {
                        controller.dismissActiveOverlay()
                    }
                } else if activeScope == .documentReview {
                    controller.handle(action: .cancelDocumentReviewFeedback)
                } else if activeScope == .settings {
                    controller.handle(action: .closeSettings)
                } else if selection.searchOpen {
                    // Fix Find-in-Thread Esc: close Find bar cleanly instead of clearing keyboardFocusTarget and snapping back
                    controller.dismissActiveOverlay()
                } else {
                    state.clearKeyboardFocus()
                }
                return .handled(resetCaret: true)
            }

            // Space activates/toggles the focused control.
            // Return on a non-button control (e.g. radio segment) inside New Session / Pair Host submits the modal default CTA when enabled;
            // Return on a push button presses that button.
            if (event.keyCode == keySpace || event.keyCode == keyReturn || event.keyCode == keyKeypadEnter) && event.noMeaningfulMods {
                let isReturn = (event.keyCode == keyReturn || event.keyCode == keyKeypadEnter)
                if isReturn && event.isRepeat && (activeScope == .commandPalette || activeScope == .goalLauncher) {
                    return .handled(resetCaret: false)
                }
                if isReturn && (activeScope == .newSession || activeScope == .pairHost || activeScope == .goalLauncher) {
                    let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: palette)
                    if let focusedItem = items.first(where: { $0.target == .control(focusedKey) }) {
                        if case .radioOption = focusedItem.semantics {
                            if activeScope == .newSession {
                                if !state.newSessionSheet.isSubmitting && !state.newSessionSheet.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    return .submitNewSessionSheet
                                }
                                // If prompt is empty, focus the prompt field instead of silently doing nothing
                                controller.focusSecondaryTextField(.newSessionPrompt, fromKeyboard: true)
                                return .handled(resetCaret: true)
                            } else if activeScope == .goalLauncher {
                                if state.goalLauncherSheet.canSubmit {
                                    return .submitGoalLauncherSheet
                                }
                                controller.focusSecondaryTextField(.goalObjective, fromKeyboard: true)
                                return .handled(resetCaret: true)
                            } else {
                                return .submitPairHostSheet
                            }
                        }
                    }
                }
                if controller.activateKeyboardFocus(in: scene) {
                    return .handled(resetCaret: true)
                }
                // SECURITY (P1-6): If focused control disappeared, clear stale focus and consume Space/Return
                state.clearKeyboardFocus()
                state.markDirty()
                return .handled(resetCaret: false)
            }

            // Command palette Left/Right stage switching
            if palette.isOpen && event.noMeaningfulMods {
                if event.keyCode == keyRight && !palette.isInActionPanel {
                    if controller.enterCommandPaletteActionPanel() {
                        return .handled(resetCaret: true)
                    }
                } else if event.keyCode == keyLeft && palette.isInActionPanel {
                    if controller.exitCommandPaletteActionPanel() {
                        return .handled(resetCaret: true)
                    }
                }
            }

            // Left / Right on radio/tab/horizontal control groups
            if (event.keyCode == keyLeft || event.keyCode == keyRight) && event.noMeaningfulMods {
                let delta = (event.keyCode == keyRight) ? 1 : -1
                if controller.stepHorizontalControlFocus(delta: delta, in: scene) {
                    return .handled(resetCaret: false)
                }
                // Consume horizontal arrows on focused controls so they NEVER fall through to Composer!
                return .handled(resetCaret: false)
            }

            // Up / Down directional navigation
            if (event.keyCode == keyDown || event.keyCode == keyUp) && event.noMeaningfulMods {
                let delta = (event.keyCode == keyDown) ? 1 : -1
                if palette.isOpen {
                    palette.moveSelection(delta: delta)
                    if let selItem = palette.selectedItem() {
                        let key = "palette:\(String(describing: selItem.action))"
                        state.keyboardFocusTarget = .control(key)
                    }
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
                if controller.stepDirectionalKeyboardFocus(delta: delta, in: scene) {
                    return .handled(resetCaret: false)
                }
                // Consume vertical arrows on focused controls so they NEVER fall through to Composer!
                return .handled(resetCaret: false)
            }

            // In modals/palette/orbQuickMenu/documentReview/settings/voiceMode, consume stray keys so background never fires!
            if activeScope != .main {
                return .handled(resetCaret: false)
            }
            // In `.main` scope, NEVER let non-printable navigation keys (Home/End/PageUp/Down/F-keys) hijack focus to Composer!
            if event.isNonPrintableNavigationKey {
                return .handled(resetCaret: false)
            }
        }

        // 4. Orb Quick Menu isolation
        if activeScope == .orbQuickMenu {
            if event.keyCode == keyEscape {
                controller.handle(action: .dismissOrbQuickMenu)
            } else if (event.keyCode == keyDown || event.keyCode == keyUp), let scene {
                _ = controller.stepDirectionalKeyboardFocus(delta: event.keyCode == keyDown ? 1 : -1, in: scene)
            }
            return .handled(resetCaret: false)
        }

        // 5. Voice Mode isolation (blocks background shortcuts/composer; Esc exits on first press; Space taps orb)
        if activeScope == .voiceMode {
            if event.keyCode == keyEscape {
                controller.handle(action: .exitVoiceMode)
                return .handled(resetCaret: true)
            }
            if event.keyCode == keySpace && flags.isEmpty {
                controller.handle(action: .voiceModeOrbTap)
                return .handled(resetCaret: false)
            }
            if (event.keyCode == keyDown || event.keyCode == keyUp), let scene {
                _ = controller.stepDirectionalKeyboardFocus(delta: event.keyCode == keyDown ? 1 : -1, in: scene)
                return .handled(resetCaret: false)
            }
            return .handled(resetCaret: false)
        }

        // 5B. Stop active TTS speech on Escape
        if event.keyCode == keyEscape && env.isVoiceOutputSpeaking {
            return .stopVoiceOutput
        }

        // 6. Active "New Session" sheet
        if state.newSessionSheet.isOpen {
            let fieldId: SecondaryTextFieldID = (state.newSessionSheet.folderBrowserOpen && !state.newSessionSheet.browsingLocalDisk)
                ? .newSessionFolderSearch
                : .newSessionPrompt
            let composing = (fieldId == .newSessionFolderSearch)
                ? state.newSessionSheet.folderSearchEditor.hasMarkedText
                : state.newSessionSheet.promptEditor.hasMarkedText
            if state.newSessionSheet.folderBrowserOpen {
                if !composing {
                    if event.keyCode == keyEscape {
                        state.newSessionSheet.folderBrowserOpen = false
                        if state.keyboardFocusTarget == .secondaryTextField(.newSessionFolderSearch) {
                            state.keyboardFocusTarget = .secondaryTextField(.newSessionPrompt)
                        }
                        state.markDirty()
                        return .handled(resetCaret: true)
                    }
                    if event.keyCode == keyDown {
                        state.newSessionSheet.stepFolderHighlight(delta: 1)
                        state.markDirty()
                        return .handled(resetCaret: false)
                    }
                    if event.keyCode == keyUp {
                        state.newSessionSheet.stepFolderHighlight(delta: -1)
                        state.markDirty()
                        return .handled(resetCaret: false)
                    }
                    if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                        state.newSessionSheet.commitHighlightedFolder()
                        if state.keyboardFocusTarget == .secondaryTextField(.newSessionFolderSearch) {
                            state.keyboardFocusTarget = .secondaryTextField(.newSessionPrompt)
                        }
                        state.markDirty()
                        return .handled(resetCaret: true)
                    }
                }
                if !state.newSessionSheet.browsingLocalDisk {
                    return .interpretTextInput(.secondary(.newSessionFolderSearch))
                }
                return .handled(resetCaret: false)
            }
            if !composing {
                if event.keyCode == keyEscape {
                    controller.dismissActiveOverlay()
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    if flags.contains(.shift) || flags.contains(.option) {
                        state.newSessionSheet.promptEditor.apply(.insertNewline)
                        state.markDirty()
                        return .handled(resetCaret: true)
                    }
                    return .submitNewSessionSheet
                }
            }
            return .interpretTextInput(.secondary(.newSessionPrompt))
        }

        // 7. Active "Pair Host" sheet
        if state.pairHostSheet.isOpen {
            let isHostURLField = (state.pairHostSheet.focusedField == .hostURL)
            let composing = isHostURLField && state.pairHostSheet.hostURLEditor.hasMarkedText
            if !composing {
                if event.keyCode == keyEscape {
                    controller.dismissActiveOverlay()
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    return .submitPairHostSheet
                }
            }
            if isHostURLField {
                if !state.pairHostSheet.isSubmitting {
                    return .interpretTextInput(.secondary(.pairHostURL))
                }
                return .handled(resetCaret: false)
            }
            return .handleSecurePairCode
        }

        // 7B. Active "Start Goal" launcher sheet
        if state.goalLauncherSheet.isOpen {
            let isCheckField = (state.goalLauncherSheet.focusedField == .checkCommand)
            let fieldId: SecondaryTextFieldID = isCheckField ? .goalCheckCommand : .goalObjective
            let composing = isCheckField
                ? state.goalLauncherSheet.checkCommandEditor.hasMarkedText
                : state.goalLauncherSheet.objectiveEditor.hasMarkedText
            if !composing {
                if event.keyCode == keyEscape {
                    controller.dismissActiveOverlay()
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    if !isCheckField && (flags.contains(.shift) || flags.contains(.option)) {
                        state.goalLauncherSheet.objectiveEditor.apply(.insertNewline)
                        state.markDirty()
                        return .handled(resetCaret: true)
                    }
                    if event.isRepeat {
                        return .handled(resetCaret: false)
                    }
                    return .submitGoalLauncherSheet
                }
            }
            if !state.goalLauncherSheet.isSubmitting {
                return .interpretTextInput(.secondary(fieldId))
            }
            return .handled(resetCaret: false)
        }

        // 8. Active Command Palette
        if palette.isOpen {
            let fieldId: SecondaryTextFieldID = palette.isInActionPanel ? .commandPaletteSubAction : .commandPaletteQuery
            let editor = palette.isInActionPanel ? palette.subActionQueryEditor : palette.queryEditor
            let composing = editor.hasMarkedText
            if !composing {
                if event.keyCode == keyEscape {
                    if !controller.exitCommandPaletteActionPanel() {
                        controller.dismissActiveOverlay()
                    }
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyRight && event.noMeaningfulMods {
                    if !palette.isInActionPanel,
                       !editor.hasSelection,
                       editor.caretUTF16 == editor.utf16Length,
                       let sel = palette.selectedItem(),
                       palette.supportsActionPanel(for: sel),
                       controller.enterCommandPaletteActionPanel() {
                        return .handled(resetCaret: true)
                    }
                }
                if event.keyCode == keyLeft && event.noMeaningfulMods {
                    if palette.isInActionPanel,
                       !editor.hasSelection,
                       editor.caretUTF16 == 0,
                       controller.exitCommandPaletteActionPanel() {
                        return .handled(resetCaret: true)
                    }
                }
                if event.keyCode == keyUp && event.noMeaningfulMods {
                    palette.moveSelection(delta: -1)
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyDown && event.noMeaningfulMods {
                    palette.moveSelection(delta: 1)
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    if event.isRepeat {
                        return .handled(resetCaret: false)
                    }
                    if let item = palette.selectedItem() {
                        return .executePaletteSelection(item.action)
                    }
                    controller.dismissActiveOverlay()
                    return .handled(resetCaret: false)
                }
            }
            return .interpretTextInput(.secondary(fieldId))
        }

        // 9. Active Settings search bar
        if state.companionSlots.contains(.settings) && state.settingsSearchFocused {
            let composing = state.settingsSearchEditor.hasMarkedText
            if !composing {
                if event.keyCode == keyEscape {
                    if !state.settingsSearchQuery.isEmpty {
                        state.settingsSearchQuery = ""
                        state.settingsScrollSpring.snap(to: 0)
                        state.settingsScrollY = 0
                    } else {
                        state.settingsSearchFocused = false
                        state.clearKeyboardFocus()
                        if state.focusTarget == .settings {
                            controller.setFocus(.none)
                        }
                    }
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    // Fix ghost focus ring: exit search focus AND move keyboard focus to first matching Settings control (or clear)
                    state.settingsSearchFocused = false
                    if let scene {
                        let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: palette)
                        if let firstMatch = items.first(where: {
                            if case .control(let k) = $0.target {
                                return k.hasPrefix("settings:") && !k.hasPrefix("settings:cat:") && k != "settings:close"
                            }
                            return false
                        }) {
                            controller.focusKeyboardControl(
                                { if case .control(let k) = firstMatch.target { return k }; return "" }(),
                                action: firstMatch.action,
                                region: firstMatch.region
                            )
                        } else {
                            state.clearKeyboardFocus()
                        }
                    } else {
                        state.clearKeyboardFocus()
                    }
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
            }
            return .interpretTextInput(.secondary(.settingsSearch))
        }

        // 9A2. Settings inline new-profile name input (strictly requires Settings open + .settings focus)
        if state.companionSlots.contains(.settings) && state.focusTarget == .settings && state.settingsNewProfileFocused {
            let composing = state.settingsNewProfileEditor.hasMarkedText
            if !composing {
                if event.keyCode == keyEscape {
                    if !state.settingsNewProfileEditor.text.isEmpty {
                        state.settingsNewProfileEditor.reset(text: "")
                    } else {
                        state.settingsNewProfileFocused = false
                        state.clearKeyboardFocus()
                        if state.focusTarget == .settings {
                            controller.setFocus(.none)
                        }
                    }
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    controller.handle(action: .settingsSurfaceAction(.submitSettingsNewProfile))
                    return .handled(resetCaret: false)
                }
            }
            return .interpretTextInput(.secondary(.settingsNewProfileName))
        }

        // 9B. Settings scope without search focused
        if activeScope == .settings {
            if event.keyCode == keyEscape {
                controller.handle(action: .closeSettings)
                return .handled(resetCaret: false)
            }
            if (event.keyCode == keyDown || event.keyCode == keyUp) && event.noMeaningfulMods, let scene {
                _ = controller.stepDirectionalKeyboardFocus(delta: event.keyCode == keyDown ? 1 : -1, in: scene)
                return .handled(resetCaret: false)
            }
            return .handled(resetCaret: false)
        }

        // 10. Active AppWindow filter search bar
        if state.companionSlots.contains(.appWindow) && state.selectedAppWindowID == nil && state.appWindowFilterFocused {
            let composing = state.appWindowFilterEditor.hasMarkedText
            if !composing {
                if event.keyCode == keyEscape {
                    if !state.appWindowFilterQuery.isEmpty {
                        state.appWindowFilterQuery = ""
                        state.appWindowScrollY = 0
                    } else {
                        state.appWindowFilterFocused = false
                        state.clearKeyboardFocus()
                    }
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    // Fix ghost focus ring: exit filter focus AND focus first matching appwin row (or clear)
                    state.appWindowFilterFocused = false
                    if let scene {
                        let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: palette)
                        if let firstRow = items.first(where: {
                            if case .control(let k) = $0.target { return k.hasPrefix("appwin:") }
                            return false
                        }), case .control(let rowKey) = firstRow.target {
                            controller.focusKeyboardControl(rowKey, action: firstRow.action, region: firstRow.region)
                        } else {
                            state.clearKeyboardFocus()
                        }
                    } else {
                        state.clearKeyboardFocus()
                    }
                    state.markDirty()
                    return .handled(resetCaret: false)
                }
            }
            return .interpretTextInput(.secondary(.appWindowFilter))
        }

        // 10B. Active Tasks Quick Capture editor (available on both `Now` and `Milestones` when unfolded via `+` or `C`)
        if state.companionSlots.contains(.flow)
            && state.activeWorkDetailId == nil
            && state.activeNowTriageFlowItemId == nil
            && state.workQuickCaptureFocused {
            let composing = state.workQuickCaptureEditor.hasMarkedText
            if !composing {
                if event.keyCode == keyEscape {
                    if state.workQuickCaptureSubmitting {
                        // Never clear the draft or invalidate its retry operationId while submission is in flight.
                        state.workQuickCaptureFocused = false
                        state.workQuickCaptureOpen = false
                        state.clearKeyboardFocus()
                        state.markDirty()
                    } else {
                        controller.handle(action: .workSurfaceAction(.closeQuickCapture))
                    }
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    if !state.workQuickCaptureSubmitting {
                        controller.handle(action: .workSurfaceAction(.submitQuickCapture))
                    }
                    return .handled(resetCaret: false)
                }
            }
            if !state.workQuickCaptureSubmitting {
                return .interpretTextInput(.secondary(.workQuickCapture))
            }
            return .handled(resetCaret: false)
        }

        // 10C. Active Routine Composer fields (strictly gated by `routinesTabActive && composerOpen && focusedField != nil`
        // so typing NEVER steals chat composer focus when the Routine Composer is closed or another tab is active!)
        if state.isRoutinesTabActive
            && state.routineComposer.isOpen,
           let activeField = state.routineComposer.focusedField {
            let fieldId = activeField.secondaryFieldID
            let composing: Bool = {
                switch activeField {
                case .prompt: return state.routineComposer.promptEditor.hasMarkedText
                case .schedule: return state.routineComposer.scheduleEditor.hasMarkedText
                case .checkCommand: return state.routineComposer.checkCommandEditor.hasMarkedText
                }
            }()
            if !composing {
                if event.keyCode == keyEscape {
                    if !state.routineComposer.isSubmitting {
                        controller.handle(action: .routineSurfaceAction(.closeComposer))
                    } else {
                        state.routineComposer.focusedField = nil
                        state.clearKeyboardFocus()
                        state.markDirty()
                    }
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    if !state.routineComposer.isSubmitting {
                        if state.routineComposer.canSubmit {
                            controller.handle(action: .routineSurfaceAction(.submitComposer))
                        } else if activeField == .prompt {
                            controller.focusSecondaryTextField(.routineSchedule, fromKeyboard: false)
                        } else if activeField == .schedule {
                            controller.focusSecondaryTextField(.routinePrompt, fromKeyboard: false)
                        }
                    }
                    return .handled(resetCaret: false)
                }
            }
            if !state.routineComposer.isSubmitting {
                return .interpretTextInput(.secondary(fieldId))
            }
            return .handled(resetCaret: false)
        }

        // 11. Active Find-in-Thread search bar
        if selection.searchOpen && !state.composerFocused {
            let composing = selection.searchEditor.hasMarkedText
            if !composing {
                if event.keyCode == keyEscape {
                    return routeEscape(controller: controller, env: env)
                }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter {
                    controller.stepFindMatch(delta: flags.contains(.shift) ? -1 : 1)
                    return .handled(resetCaret: false)
                }
            }
            return .interpretTextInput(.secondary(.findInThread))
        }

        // 12. Terminal PTY forwarding (never leak keystrokes when a workspace control has keyboard focus!)
        if state.keyboardFocusTarget == nil && state.terminalFocused && state.companionSlots.contains(.terminal) {
            return .forwardToTerminal
        }

        // 13. Web OSR forwarding
        if state.keyboardFocusTarget == nil && state.webSlotFocused && state.hasWebSlotOpen && env.isOSRRunning {
            if event.keyCode == keyEscape {
                controller.setFocus(.none)
                return routeEscape(controller: controller, env: env)
            }
            return .forwardToWebOSR
        }

        // 14. SwiftUI Preview forwarding
        if state.keyboardFocusTarget == nil && state.swiftuiSlotFocused && state.companionSlots.contains(.swiftui) && env.isSwiftUIRunning {
            if event.keyCode == keyEscape {
                controller.setFocus(.none)
                return routeEscape(controller: controller, env: env)
            }
            return .forwardToSwiftUI
        }

        // 15. Adaptive Tasks Surface keyboard velocity (`J`/`K`, `Space`, `H`, `C`, `Return`, `Esc`)
        if state.companionSlots.contains(.flow) && state.focusTarget == .none && event.noMeaningfulMods {
            let flowCmd: FlowKeyCommand? = {
                if event.keyCode == keyEscape { return .escape }
                if event.keyCode == keyDown || lower == "j" { return .nextItem }
                if event.keyCode == keyUp || lower == "k" { return .prevItem }
                if event.keyCode == keySpace { return .peekProof }
                if lower == "h" { return .snooze }
                if lower == "c" { return .openQuickCapture }
                if event.keyCode == keyReturn || event.keyCode == keyKeypadEnter { return .openThread }
                return nil
            }()
            if let cmd = flowCmd, controller.handleFlowKeyCommand(cmd) {
                return .handled(resetCaret: false)
            }
        }

        // 16. Changes / Diffs keyboard velocity
        if state.companionSlots.contains(.diffs) && state.focusTarget == .diffs && event.noMeaningfulMods {
            if event.keyCode == keyEscape {
                controller.setFocus(.none)
                return .handled(resetCaret: false)
            }
            let diffCmd: DiffsKeyCommand? = {
                if chars == "]" { return .nextHunk }
                if chars == "[" { return .prevHunk }
                if lower == "n" { return .nextUnreviewedFile }
                return nil
            }()
            if let cmd = diffCmd, controller.handleDiffsKeyCommand(cmd) {
                return .handled(resetCaret: false)
            }
        }

        // 17. Composer typing & auto-focus in `.main` scope (NEVER hijack while Quick Capture or Routine Composer owns focus!)
        if !flags.contains(.command) && activeScope == .main && !state.blocksComposerForWorkQuickCapture && !state.blocksComposerForRoutines {
            if !state.composerFocused {
                if event.keyCode == keyEscape {
                    return routeEscape(controller: controller, env: env)
                }
                // NEVER hijack focus into Composer for Control-modified keys or non-printable navigation keys (arrows, Home/End, PageUp/Down, F-keys)!
                guard !flags.contains(.control), !event.isNonPrintableNavigationKey else {
                    return .handled(resetCaret: false)
                }
                controller.setFocus(.composer)
            }
            // Strictly gated `@` mention autocomplete keyboard navigation (`↑`/`↓`/`Return`/`Escape`)
            // ONLY when composer is focused AND mention popup is effectively visible (never hijacking ⌘K, Settings, Flow, ambient, or normal multiline typing!).
            if state.focusTarget == .composer
                && !palette.isOpen
                && state.isMentionPopupEffectivelyVisible
                && !state.composerEditor.hasMarkedText
                && !env.hasMarkedText {
                if event.keyCode == keyUp && event.noMeaningfulMods && !flags.contains(.shift) {
                    _ = controller.stepMentionAutocompleteSelection(delta: -1)
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyDown && event.noMeaningfulMods && !flags.contains(.shift) {
                    _ = controller.stepMentionAutocompleteSelection(delta: 1)
                    return .handled(resetCaret: false)
                }
                if (event.keyCode == keyReturn || event.keyCode == keyKeypadEnter)
                    && event.noMeaningfulMods
                    && !flags.contains(.shift)
                    && !flags.contains(.option) {
                    if controller.acceptSelectedMentionAutocomplete() {
                        return .handled(resetCaret: true)
                    }
                }
                if event.keyCode == keyEscape && event.noMeaningfulMods {
                    controller.dismissMentionPopup()
                    return .handled(resetCaret: false)
                }
            }
            if !state.composerEditor.hasMarkedText && (event.keyCode == keyReturn || event.keyCode == keyKeypadEnter) {
                if flags.contains(.shift) || flags.contains(.option) {
                    state.composerEditor.apply(.insertNewline, layout: scene?.composerLayout, atlas: nil)
                    state.markDirty()
                    return .handled(resetCaret: true)
                }
                return .submitComposer
            }
            if !state.composerEditor.hasMarkedText && event.keyCode == keyEscape {
                return routeEscape(controller: controller, env: env)
            }
            return .interpretTextInput(.composer)
        }

        if event.keyCode == keyEscape {
            return routeEscape(controller: controller, env: env)
        }
        return .unhandled
    }

    /// Layered Escape handler shared across `.main`, Find bar, Composer, Fullscreen, Selection, Flow, and Ambient Summon.
    public static func routeEscape(
        controller: WorkspaceController,
        env: KeyRoutingEnvironment = KeyRoutingEnvironment()
    ) -> KeyRouteResult {
        if env.isVoiceRecordingActive {
            return .cancelVoiceRecording
        }
        let state = controller.state
        if state.voiceModeActive {
            controller.handle(action: .exitVoiceMode)
            return .handled(resetCaret: false)
        }
        if state.newSessionSheet.isOpen || state.pairHostSheet.isOpen || state.goalLauncherSheet.isOpen || controller.commandPalette.isOpen || controller.selection.searchOpen {
            controller.dismissActiveOverlay()
            return .handled(resetCaret: false)
        }
        if state.composerFocused {
            if state.composerEditor.hasMarkedText {
                state.composerEditor.cancelMarkedText()
                state.markDirty()
                return .handled(resetCaret: true)
            } else if !state.composerEditor.isEmpty {
                state.composerEditor.clear()
                state.composerHeightPt = 44
                state.markDirty()
                return .handled(resetCaret: true)
            } else {
                controller.setFocus(.none)
                if state.presentationMode == .osPlane && !state.isSummonedTarget && !state.ambientDialogueOpen {
                    state.ambientPointerHovering = false
                    state.syncAmbientPillSpring()
                    controller.hostDelegate?.didDismissFloatingOverlay()
                }
                return .handled(resetCaret: false)
            }
        }
        if state.expansionSpring.target > 0.5 {
            state.setFullscreen(false)
            return .handled(resetCaret: false)
        }
        if controller.selection.hasSelection {
            controller.selection.clearSelection()
            state.markDirty()
            return .handled(resetCaret: false)
        }
        if controller.handleFlowKeyCommand(.escape) {
            return .handled(resetCaret: false)
        }
        if state.presentationMode == .osPlane && state.isSummonedTarget {
            controller.handle(action: .toggleSpaceSummon)
            return .handled(resetCaret: false)
        }
        if state.presentationMode == .osPlane && !state.isSummonedTarget {
            if state.ambientDialogueOpen {
                controller.handle(action: .dismissAmbientDialogue)
            } else {
                state.ambientPointerHovering = false
                state.syncAmbientPillSpring()
                controller.hostDelegate?.didDismissFloatingOverlay()
                state.markDirty()
            }
            return .handled(resetCaret: false)
        }
        return .handled(resetCaret: false)
    }

    // MARK: - Private Helpers

    private static func isEditingNavOrDeleteKey(_ keyCode: UInt16) -> Bool {
        keyCode == keyLeft || keyCode == keyRight || keyCode == keyDown || keyCode == keyUp || keyCode == keyBackspace
    }

    private static func standardEditAction(lower: String, flags: KeyModifiers) -> EditMenuAction? {
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else { return nil }
        switch lower {
        case "c" where !flags.contains(.shift): return .copy
        case "x" where !flags.contains(.shift): return .cut
        case "v" where !flags.contains(.shift): return .paste
        case "a" where !flags.contains(.shift): return .selectAll
        case "z": return flags.contains(.shift) ? .redo : .undo
        default: return nil
        }
    }

    private static func routeGlobalCommandShortcut(
        event: KeyEvent,
        controller: WorkspaceController,
        activeScope: ActiveNavigationScope
    ) -> KeyRouteResult? {
        let state = controller.state
        let palette = controller.commandPalette
        let flags = event.modifiers
        let chars = event.charactersIgnoringModifiers.lowercased()
        let plainCmd = !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control)

        // Isolate blocking modals/popovers/review forms/Voice Mode: never execute background shortcuts behind them!
        switch activeScope {
        case .newSession, .pairHost, .goalLauncher, .orbQuickMenu, .documentReview:
            if chars == "q" && plainCmd { return .terminateApp }
            return nil

        case .voiceMode:
            if chars == "q" && plainCmd { return .terminateApp }
            if chars == "v" && flags.contains(.option) {
                controller.handle(action: .exitVoiceMode)
                return .handled(resetCaret: false)
            }
            if isSystemMenuPassThroughCommand(event) {
                return nil
            }
            // Intentionally suppress `.main` workspace shortcuts while Voice Mode is active.
            return .handled(resetCaret: false)

        case .commandPalette:
            if chars == "q" && plainCmd { return .terminateApp }
            if chars == "k" {
                if palette.isInActionPanel {
                    _ = controller.exitCommandPaletteActionPanel()
                } else if controller.enterCommandPaletteActionPanel() {
                    return .handled(resetCaret: true)
                } else {
                    controller.toggleCommandPalette()
                }
                return .handled(resetCaret: false)
            }
            return nil

        case .settings:
            if chars == "q" && plainCmd { return .terminateApp }
            if chars == "," && plainCmd {
                controller.toggleSettingsSheet()
                return .handled(resetCaret: false)
            }
            if chars == "f" && plainCmd {
                controller.focusSettingsSearch()
                return .handled(resetCaret: true)
            }
            return nil

        case .main:
            break
        }

        // Terminal semantic prompt jump (`⌘↑` / `⌘↓`) and keyboard block actions (`⌘⇧C` copy last block, `⌘⇧A` ask agent)
        if state.terminalFocused && state.companionSlots.contains(.terminal) {
            if plainCmd {
                if event.keyCode == keyUp {
                    controller.jumpTerminalPrompt(direction: -1)
                    return .handled(resetCaret: false)
                }
                if event.keyCode == keyDown {
                    controller.jumpTerminalPrompt(direction: 1)
                    return .handled(resetCaret: false)
                }
            }
            if flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
                if chars == "c" && controller.copyLatestTerminalBlockOutput() {
                    return .handled(resetCaret: false)
                }
                if chars == "a" && controller.askAgentAboutLatestTerminalBlock() {
                    return .handled(resetCaret: true)
                }
            }
        }

        switch chars {
        case "\r":
            controller.handle(action: .toggleFullscreen)
            return .handled(resetCaret: false)
        case ",":
            controller.toggleSettingsSheet()
            return .handled(resetCaret: false)
        case "v" where flags.contains(.option):
            controller.handle(action: state.voiceModeActive ? .exitVoiceMode : .enterVoiceMode)
            return .handled(resetCaret: false)
        case "p" where flags.contains(.option):
            controller.handle(action: .toggleDesktopPilotMode)
            return .handled(resetCaret: false)
        case "v" where flags.contains(.shift):
            controller.handle(action: .toggleVoice)
            return .handled(resetCaret: false)
        case "k":
            controller.toggleCommandPalette()
            return .handled(resetCaret: true)
        case "f" where flags.contains(.shift):
            guard !state.companionSlots.contains(.settings) else { return nil }
            controller.handle(action: .toggleFollowProof)
            return .handled(resetCaret: false)
        case "f":
            if !controller.selection.searchOpen
                && state.companionSlots.contains(.settings)
                && !state.composerFocused
                && !state.terminalFocused {
                controller.focusSettingsSearch()
            } else if state.isChatVisible {
                controller.toggleFindBar()
            }
            return .handled(resetCaret: true)
        case "g" where controller.selection.searchOpen:
            if flags.contains(.shift) {
                controller.prevFindMatch()
            } else {
                controller.nextFindMatch()
            }
            return .handled(resetCaret: false)
        case "g" where plainCmd:
            controller.openGoalLauncherSheet()
            return .handled(resetCaret: true)
        case "n":
            controller.openNewSessionSheet()
            return .handled(resetCaret: true)
        case "r":
            controller.handle(action: .retryOutbox)
            controller.handle(action: .refreshDiffs)
            return .handled(resetCaret: false)
        case "t":
            controller.handle(action: .toggleSlot(.terminal))
            if state.companionSlots.contains(.terminal) {
                controller.setFocus(.terminal)
            }
            return .handled(resetCaret: false)
        case "1":
            controller.handle(action: .toggleSlot(.flow))
            return .handled(resetCaret: false)
        case "2":
            guard !state.terminalFocused,
                  !state.webSlotFocused,
                  state.focusTarget != .swiftuiPreview,
                  state.focusTarget != .findBar,
                  state.focusTarget != .documentReviewNote,
                  !state.settingsSearchFocused,
                  !state.workQuickCaptureFocused,
                  !state.blocksComposerForRoutines else {
                return nil
            }
            controller.handle(action: .toggleSlot(.orchestration))
            return .handled(resetCaret: false)
        case "[" where flags.contains(.shift), "{" where flags.contains(.shift):
            guard !state.terminalFocused,
                  !state.webSlotFocused,
                  state.focusTarget != .swiftuiPreview,
                  state.focusTarget != .findBar,
                  state.focusTarget != .documentReviewNote,
                  !state.settingsSearchFocused,
                  !state.workQuickCaptureFocused,
                  !state.blocksComposerForRoutines else {
                return nil
            }
            return controller.stepRootSession(direction: -1) ? .handled(resetCaret: false) : nil
        case "]" where flags.contains(.shift), "}" where flags.contains(.shift):
            guard !state.terminalFocused,
                  !state.webSlotFocused,
                  state.focusTarget != .swiftuiPreview,
                  state.focusTarget != .findBar,
                  state.focusTarget != .documentReviewNote,
                  !state.settingsSearchFocused,
                  !state.workQuickCaptureFocused,
                  !state.blocksComposerForRoutines else {
                return nil
            }
            return controller.stepRootSession(direction: 1) ? .handled(resetCaret: false) : nil
        case "d":
            controller.handle(action: .toggleSlot(.diffs))
            return .handled(resetCaret: false)
        case "l" where flags.contains(.shift):
            controller.handle(action: .toggleTheme)
            return .handled(resetCaret: false)
        case "h" where flags.contains(.shift), "i":
            controller.executePaletteCommand(.toggleHud)
            return .handled(resetCaret: false)
        case "p" where flags.contains(.shift):
            controller.handle(action: .toggleSlot(.swiftui))
            return .handled(resetCaret: false)
        case "p":
            controller.openFilePicker()
            return .handled(resetCaret: true)
        case "q" where plainCmd:
            return .terminateApp
        default:
            return nil
        }
    }
}
