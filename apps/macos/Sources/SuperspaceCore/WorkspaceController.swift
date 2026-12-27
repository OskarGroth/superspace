import Foundation
import CoreGraphics

/// Platform hooks implemented by the native host shell (`MetalWorkspaceView` on macOS).
/// Strictly AppKit-free so `WorkspaceController` stays 100% testable and portable across Apple platforms.
public protocol WorkspaceHostDelegate: AnyObject {
    func focusComposer()
    func blurComposer()
    func copyToClipboard(_ text: String)
    func openExternalURL(_ url: URL)
    func toggleVoiceRecording()
    func enterVoiceMode()
    func exitVoiceMode()
    func toggleDesktopPilotMode()
    func exitDesktopPilotMode()
    func toggleVoiceModeMute()
    func handleVoiceModeOrbTap()
    func performCompanionHaptic()
    func syncOSRLifecycle()
    func shutdownOSR()
    func selectPreviewURL(_ url: URL)
    func notifyWebSlotResized(_ size: CGSize)
    func notifyTerminalGridResized(cols: Int, rows: Int)
    func resetTerminalSession()
    func openPairingSheet()
    func openNewSessionSheet()

    // Optional platform helpers with safe defaults
    func submitComposer()
    func prefillComposer(_ text: String)
    func syncWebContent()
    func syncTerminalLifecycle()
    func startResizeDivider(_ divider: String)
    func removePendingAttachment(id: String)
    func handleModalSheetAction(_ action: ModalSheetHitAction)
    func makeWorkspaceFirstResponder()
    func discardIMEIfNeeded()
    func chatViewportHeightPt() -> Float
    func insertChatImageData(_ data: Data, sessionId: String, imageKey: String)
    func syncPresentationMode(summoning: Bool)
    func runActiveSwiftUIPreview()
    func selectSwiftUIProjectPreview(_ id: String, confirmedPackageBuild: Bool)
    func selectSwiftUISimulator(_ udid: String)
    func refreshLocalSwiftUISimulators()
    func stopSwiftUIPreview()
    func captureSwiftUISimulatorScreenshot(_ udid: String)
    func sendSwiftUISimulatorButton(_ name: String)
    func setSwiftUISimulatorAppearance(lightMode: Bool)
    func buildAndRunMacApp(packageDir: String, targetName: String)
    func stopMacApp()
    func sendSwiftUIDiagnosticsToAgent()
    func checkForUpdates()
    func downloadAvailableUpdate()
    func installReadyUpdate()
    func syncAutoCheckUpdatesPreference()
    func openDesktopPermissionsCoach()
    func openMicrophoneSettings()
    func toggleDesktopInk()
    func grantFrontmostExternalApp()
    func confirmBiometricApproval(reason: String, completion: @escaping (Bool) -> Void)
    func openQRScanner()
    func didDismissFloatingOverlay()
}

public extension WorkspaceHostDelegate {
    func submitComposer() {}
    func prefillComposer(_ text: String) {}
    func syncWebContent() {}
    func syncTerminalLifecycle() {}
    func startResizeDivider(_ divider: String) {}
    func removePendingAttachment(id: String) {}
    func handleModalSheetAction(_ action: ModalSheetHitAction) {}
    func makeWorkspaceFirstResponder() {}
    func discardIMEIfNeeded() {}
    func chatViewportHeightPt() -> Float { 0 }
    func insertChatImageData(_ data: Data, sessionId: String, imageKey: String) {}
    func syncPresentationMode(summoning: Bool) {}
    func enterVoiceMode() {}
    func exitVoiceMode() {}
    func toggleDesktopPilotMode() {}
    func exitDesktopPilotMode() {}
    func toggleVoiceModeMute() {}
    func handleVoiceModeOrbTap() {}
    func performCompanionHaptic() {}
    func runActiveSwiftUIPreview() {}
    func selectSwiftUIProjectPreview(_ id: String, confirmedPackageBuild: Bool) {}
    func selectSwiftUISimulator(_ udid: String) {}
    func refreshLocalSwiftUISimulators() {}
    func stopSwiftUIPreview() {}
    func captureSwiftUISimulatorScreenshot(_ udid: String) {}
    func sendSwiftUISimulatorButton(_ name: String) {}
    func setSwiftUISimulatorAppearance(lightMode: Bool) {}
    func buildAndRunMacApp(packageDir: String, targetName: String) {}
    func stopMacApp() {}
    func sendSwiftUIDiagnosticsToAgent() {}
    func checkForUpdates() {}
    func downloadAvailableUpdate() {}
    func installReadyUpdate() {}
    func syncAutoCheckUpdatesPreference() {}
    func openDesktopPermissionsCoach() {}
    func openMicrophoneSettings() {}
    func toggleDesktopInk() {}
    func grantFrontmostExternalApp() {}
    func confirmBiometricApproval(reason: String, completion: @escaping (Bool) -> Void) {
        // Fail closed by default if a host shell does not implement biometric confirmation.
        completion(false)
    }
    func openQRScanner() {}
    func didDismissFloatingOverlay() {}
}

/// Keyboard navigation commands routed to the Adaptive Flow Surface when open and no text input is focused.
public enum FlowKeyCommand: Equatable, Sendable {
    case nextItem
    case prevItem
    case peekProof
    case snooze
    case openThread
    case openQuickCapture
    case escape
}

/// Keyboard navigation commands routed to the Changes / Diffs surface when focused
/// and no text editor, search input, or modal sheet is active.
public enum DiffsKeyCommand: Equatable, Sendable {
    case nextHunk
    case prevHunk
    case nextUnreviewedFile
}

/// Single canonical action & focus coordinator for the Superspace native workspace.
/// Owns mutually exclusive `FocusTarget` transitions, safe permission-mode cycling,
/// session-switch terminal reset, outbox retry, and unified `HitAction` / `PaletteCommandID` dispatch.
public final class WorkspaceController {
    /// Strict safe permission mode cycle order — NEVER cycles into `"super"` / `"bypassPermissions"`.
    public static let safePermissionModes: [String] = ["default", "acceptEdits", "auto", "plan"]

    public let state: WorkspaceState
    public let client: SuperspaceClient?
    public let selection: NativeTextSelectionController
    public let commandPalette: CommandPaletteController
    public let chatVirtualizer: ChatVirtualizer?
    public weak var terminalProvider: TerminalSurfaceProvider?
    public weak var hostDelegate: WorkspaceHostDelegate?
    /// Optional override for local UI preferences persistence (defaults to `AppPreferences.defaultFileURL`).
    public var preferencesURL: URL? = nil
    /// Explicit 1-click ambient context pull: reads clipboard image or text into composer/attachments (NEVER auto-sends).
    public var onStageClipboardContext: (() -> Void)?
    /// Explicit 1-click ambient context pull: captures a single still PNG of the frontmost external macOS app (NEVER auto-sends).
    public var onSnapFrontmostExternalApp: (() -> Void)?

    private var lastNotifiedTerminalGrid: (cols: Int, rows: Int) = (0, 0)
    private var lastChatViewportHeightPt: Float = 0

    /// Snapshot of focus state prior to opening a modal, sheet, popover, Settings, Find bar, or Voice Mode.
    public struct SavedFocusState: Equatable, Sendable {
        public let focusTarget: FocusTarget
        public let keyboardFocusTarget: KeyboardFocusTarget?
        public let settingsSearchFocused: Bool
        public let appWindowFilterFocused: Bool
        public let workQuickCaptureFocused: Bool
        public let routineComposerFocusedField: RoutineComposerField?

        public init(
            focusTarget: FocusTarget,
            keyboardFocusTarget: KeyboardFocusTarget?,
            settingsSearchFocused: Bool = false,
            appWindowFilterFocused: Bool = false,
            workQuickCaptureFocused: Bool = false,
            routineComposerFocusedField: RoutineComposerField? = nil
        ) {
            self.focusTarget = focusTarget
            self.keyboardFocusTarget = keyboardFocusTarget
            self.settingsSearchFocused = settingsSearchFocused
            self.appWindowFilterFocused = appWindowFilterFocused
            self.workQuickCaptureFocused = workQuickCaptureFocused
            self.routineComposerFocusedField = routineComposerFocusedField
        }
    }

    /// Unified focus restoration stack so dismissing any overlay returns focus cleanly to the prior target.
    public private(set) var focusRestorationStack: [SavedFocusState] = []

    public func pushFocusRestorationPoint() {
        let snapshot = SavedFocusState(
            focusTarget: state.focusTarget,
            keyboardFocusTarget: state.keyboardFocusTarget,
            settingsSearchFocused: state.settingsSearchFocused,
            appWindowFilterFocused: state.appWindowFilterFocused,
            workQuickCaptureFocused: state.workQuickCaptureFocused,
            routineComposerFocusedField: state.isRoutinesTabActive && state.routineComposer.isOpen ? state.routineComposer.focusedField : nil
        )
        if focusRestorationStack.last != snapshot {
            focusRestorationStack.append(snapshot)
            if focusRestorationStack.count > 8 {
                focusRestorationStack.removeFirst(focusRestorationStack.count - 8)
            }
        }
    }

    /// Pops and restores the most recent valid focus target from `focusRestorationStack`.
    @discardableResult
    public func popAndRestoreFocus() -> Bool {
        while let saved = focusRestorationStack.popLast() {
            if isSavedFocusStillValid(saved) {
                switch saved.focusTarget {
                case .composer:
                    setFocus(.composer, preserveKeyboardFocus: true, keepFindBarOpen: true)
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .terminal:
                    setFocus(.terminal, preserveKeyboardFocus: true, keepFindBarOpen: true)
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .diffs:
                    setFocus(.diffs, preserveKeyboardFocus: true, keepFindBarOpen: true)
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .webPreview:
                    setFocus(.webPreview, preserveKeyboardFocus: true, keepFindBarOpen: true)
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .swiftuiPreview:
                    setFocus(.swiftuiPreview, preserveKeyboardFocus: true, keepFindBarOpen: true)
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .settings:
                    setFocus(.settings, preserveKeyboardFocus: true, keepFindBarOpen: true)
                    state.settingsSearchFocused = saved.settingsSearchFocused
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .findBar:
                    setFocus(.findBar, preserveKeyboardFocus: true, keepFindBarOpen: true)
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .documentReviewNote:
                    setFocus(.documentReviewNote, preserveKeyboardFocus: true, keepFindBarOpen: true)
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .none:
                    setFocus(.none, preserveKeyboardFocus: true, keepFindBarOpen: selection.searchOpen)
                    if saved.appWindowFilterFocused && state.companionSlots.contains(.appWindow) && state.selectedAppWindowID == nil {
                        state.appWindowFilterFocused = true
                    }
                    if saved.workQuickCaptureFocused
                        && state.companionSlots.contains(.flow)
                        && state.workQuickCaptureOpen
                        && state.activeWorkDetailId == nil
                        && state.activeNowTriageFlowItemId == nil
                        && !state.workQuickCaptureSubmitting {
                        state.workQuickCaptureFocused = true
                    }
                    if let savedRoutineField = saved.routineComposerFocusedField,
                       state.isRoutinesTabActive,
                       state.routineComposer.isOpen,
                       !state.routineComposer.isSubmitting {
                        state.routineComposer.focusedField = savedRoutineField
                    }
                    state.keyboardFocusTarget = saved.keyboardFocusTarget
                case .commandPalette, .newSessionSheet, .pairHostSheet, .goalLauncherSheet:
                    continue
                }
                state.markDirty()
                return true
            }
        }
        return false
    }

    private func isSavedFocusStillValid(_ saved: SavedFocusState) -> Bool {
        switch saved.focusTarget {
        case .composer:
            let willBeFullscreenSlot = state.expansionSpring.target > 0.5 && !state.companionSlots.isEmpty
            return !state.voiceModeActive && !willBeFullscreenSlot
        case .terminal:
            return state.companionSlots.contains(.terminal)
        case .diffs:
            return state.companionSlots.contains(.diffs)
        case .webPreview:
            return state.hasWebSlotOpen
        case .swiftuiPreview:
            return state.companionSlots.contains(.swiftui)
        case .settings:
            return state.companionSlots.contains(.settings)
        case .findBar:
            return selection.searchOpen
        case .documentReviewNote:
            return state.companionSlots.contains(.surface) && state.documentReviewFeedbackOpenForKey != nil
        case .commandPalette, .newSessionSheet, .pairHostSheet, .goalLauncherSheet:
            return false
        case .none:
            return true
        }
    }

    /// Dismisses the active modal/overlay/find bar and restores the previous valid focus target from the stack.
    public func dismissActiveOverlay() {
        let hadModalOrOverlay = state.newSessionSheet.isOpen
            || state.pairHostSheet.isOpen
            || state.goalLauncherSheet.isOpen
            || commandPalette.isOpen
            || state.showOrbQuickMenu
            || selection.searchOpen
        setFocus(.none)
        if hadModalOrOverlay {
            _ = popAndRestoreFocus()
        }
    }

    public var currentTerminalGridSize: (cols: Int, rows: Int) {
        (lastNotifiedTerminalGrid.cols > 0 && lastNotifiedTerminalGrid.rows > 0)
            ? lastNotifiedTerminalGrid
            : (100, 28)
    }

    public init(
        state: WorkspaceState,
        client: SuperspaceClient? = nil,
        selection: NativeTextSelectionController = NativeTextSelectionController(),
        commandPalette: CommandPaletteController = CommandPaletteController(),
        chatVirtualizer: ChatVirtualizer? = nil,
        terminalProvider: TerminalSurfaceProvider? = nil,
        hostDelegate: WorkspaceHostDelegate? = nil
    ) {
        self.state = state
        self.client = client
        self.selection = selection
        self.commandPalette = commandPalette
        self.chatVirtualizer = chatVirtualizer
        self.terminalProvider = terminalProvider
        self.hostDelegate = hostDelegate
    }

    // MARK: - Active Session Helper

    /// Jumps the terminal scrollback to the previous (`direction < 0`, `⌘↑`) or next (`direction > 0`, `⌘↓`)
    /// semantic `OSC 133` prompt boundary. Returns `true` if the scroll offset changed.
    @discardableResult
    public func jumpTerminalPrompt(direction: Int) -> Bool {
        guard let nextScroll = terminalProvider?.adjacentPromptScrollOffset(
            fromCurrentScrollLines: state.terminalScrollLines,
            direction: direction
        ), nextScroll != state.terminalScrollLines else {
            return false
        }
        state.terminalScrollLines = nextScroll
        state.markDirty()
        return true
    }

    private var activeSessionId: String? {
        state.activeSessionId ?? state.sessions.first?.id
    }

    // MARK: - Centralized Mutually Exclusive Focus Transitions

    public func setFocus(_ target: FocusTarget, preserveKeyboardFocus: Bool = false, keepFindBarOpen: Bool = false) {
        let previous = state.focusTarget
        if previous != target {
            hostDelegate?.discardIMEIfNeeded()
        }

        if !preserveKeyboardFocus {
            state.keyboardFocusTarget = nil
            if state.menuBarKeyboardPinned {
                state.menuBarKeyboardPinned = false
                state.syncMenuBarSpring()
            }
        }

        // Close competing modal/overlay states when focus moves away
        if target != .commandPalette && commandPalette.isOpen {
            commandPalette.close()
            state.bumpModalInstanceEpoch()
        }
        if target != .settings {
            if state.settingsSearchFocused {
                state.settingsSearchFocused = false
            }
            if state.settingsNewProfileFocused {
                state.settingsNewProfileFocused = false
            }
        }
        if state.appWindowFilterFocused {
            state.appWindowFilterFocused = false
        }
        if state.workQuickCaptureFocused {
            state.workQuickCaptureFocused = false
        }
        if state.routineComposer.focusedField != nil {
            state.routineComposer.focusedField = nil
        }
        if target != .newSessionSheet && state.newSessionSheet.isOpen {
            state.newSessionSheet.isOpen = false
            state.bumpModalInstanceEpoch()
        }
        if target != .pairHostSheet && state.pairHostSheet.isOpen {
            state.pairHostSheet.isOpen = false
            state.pairHostSheet.clearSecretImmediately()
            state.bumpModalInstanceEpoch()
        }
        if target != .goalLauncherSheet && state.goalLauncherSheet.isOpen {
            state.goalLauncherSheet.isOpen = false
            state.goalLauncherSheet.clearDraft()
            state.bumpModalInstanceEpoch()
        }
        if !keepFindBarOpen && target != .findBar && selection.searchOpen {
            clearFindBarState()
        }
        if state.showOrbQuickMenu {
            state.showOrbQuickMenu = false
        }

        // Update focus target BEFORE calling `blurComposer()` so any AppKit `resignFirstResponder`
        // callback sees the new target and never overwrites it with `.none`.
        state.focusTarget = target

        if previous == .composer && target != .composer {
            hostDelegate?.blurComposer()
        }

        switch target {
        case .composer:
            selection.clearSelection()
            hostDelegate?.focusComposer()
        case .terminal:
            selection.clearSelection()
            if let tIdx = state.companionSlots.firstIndex(of: .terminal) {
                state.activeFullscreenSlotIndex = tIdx
            }
            hostDelegate?.syncTerminalLifecycle()
            hostDelegate?.makeWorkspaceFirstResponder()
        case .diffs:
            if let dIdx = state.companionSlots.firstIndex(of: .diffs) {
                state.activeFullscreenSlotIndex = dIdx
            }
            hostDelegate?.makeWorkspaceFirstResponder()
        case .webPreview, .swiftuiPreview:
            selection.clearSelection()
            hostDelegate?.makeWorkspaceFirstResponder()
        case .commandPalette, .findBar, .newSessionSheet, .pairHostSheet, .goalLauncherSheet, .settings, .documentReviewNote:
            hostDelegate?.makeWorkspaceFirstResponder()
        case .none:
            break
        }

        state.markDirty()
    }

    // MARK: - Secondary Text Field Focus & Scope-Aware Keyboard Navigation

    /// Focuses a specific secondary text field cleanly (used by pointer click, `Tab` traversal, and AX `setAccessibilityFocused`).
    public func focusSecondaryTextField(_ id: SecondaryTextFieldID, fromKeyboard: Bool = false) {
        hostDelegate?.discardIMEIfNeeded()
        if state.menuBarKeyboardPinned {
            state.menuBarKeyboardPinned = false
            state.syncMenuBarSpring()
        }
        switch id {
        case .commandPaletteQuery:
            guard commandPalette.isOpen else { return }
            if commandPalette.isInActionPanel {
                _ = exitCommandPaletteActionPanel()
            }
            state.focusTarget = .commandPalette
            hostDelegate?.makeWorkspaceFirstResponder()
        case .commandPaletteSubAction:
            guard commandPalette.isOpen, commandPalette.isInActionPanel else { return }
            state.focusTarget = .commandPalette
            hostDelegate?.makeWorkspaceFirstResponder()
        case .settingsSearch:
            guard state.companionSlots.contains(.settings) else { return }
            setFocus(.settings, preserveKeyboardFocus: fromKeyboard)
            state.settingsSearchFocused = true
            state.settingsNewProfileFocused = false
        case .settingsNewProfileName:
            guard state.companionSlots.contains(.settings) else { return }
            setFocus(.settings, preserveKeyboardFocus: fromKeyboard)
            state.settingsSearchFocused = false
            state.settingsNewProfileFocused = true
        case .findInThread:
            guard selection.searchOpen else { return }
            setFocus(.findBar, preserveKeyboardFocus: fromKeyboard, keepFindBarOpen: true)
        case .appWindowFilter:
            guard state.companionSlots.contains(.appWindow), state.selectedAppWindowID == nil else { return }
            setFocus(.none, preserveKeyboardFocus: fromKeyboard, keepFindBarOpen: true)
            state.appWindowFilterFocused = true
            hostDelegate?.makeWorkspaceFirstResponder()
        case .documentReviewNote:
            guard state.companionSlots.contains(.surface), state.documentReviewFeedbackOpenForKey != nil else { return }
            setFocus(.documentReviewNote, preserveKeyboardFocus: fromKeyboard, keepFindBarOpen: true)
        case .newSessionFolderSearch:
            guard state.newSessionSheet.isOpen else { return }
            if !state.newSessionSheet.folderBrowserOpen {
                state.newSessionSheet.toggleFolderBrowser()
            }
            state.newSessionSheet.browsingLocalDisk = false
            state.focusTarget = .newSessionSheet
            hostDelegate?.makeWorkspaceFirstResponder()
        case .newSessionPrompt:
            guard state.newSessionSheet.isOpen else { return }
            state.newSessionSheet.folderBrowserOpen = false
            state.focusTarget = .newSessionSheet
            hostDelegate?.makeWorkspaceFirstResponder()
        case .pairHostURL:
            guard state.pairHostSheet.isOpen else { return }
            state.pairHostSheet.focusedField = .hostURL
            state.focusTarget = .pairHostSheet
            hostDelegate?.makeWorkspaceFirstResponder()
        case .pairHostCode:
            guard state.pairHostSheet.isOpen else { return }
            state.pairHostSheet.focusedField = .code
            state.focusTarget = .pairHostSheet
            hostDelegate?.makeWorkspaceFirstResponder()
        case .goalObjective:
            guard state.goalLauncherSheet.isOpen else { return }
            state.goalLauncherSheet.focusedField = .objective
            state.focusTarget = .goalLauncherSheet
            hostDelegate?.makeWorkspaceFirstResponder()
        case .goalCheckCommand:
            guard state.goalLauncherSheet.isOpen else { return }
            state.goalLauncherSheet.focusedField = .checkCommand
            state.focusTarget = .goalLauncherSheet
            hostDelegate?.makeWorkspaceFirstResponder()
        case .workQuickCapture:
            guard state.companionSlots.contains(.flow),
                  state.activeWorkDetailId == nil,
                  state.activeNowTriageFlowItemId == nil,
                  !state.workQuickCaptureSubmitting else { return }
            setFocus(.none, preserveKeyboardFocus: fromKeyboard, keepFindBarOpen: true)
            state.workQuickCaptureOpen = true
            state.workQuickCaptureFocused = true
            if state.isCompactPhoneLayout || !state.supportsLocalDesktopPreviews {
                revealQuickCaptureInViewport()
            }
            hostDelegate?.makeWorkspaceFirstResponder()
        case .routinePrompt, .routineSchedule, .routineCheckCommand:
            guard state.isRoutinesTabActive,
                  state.routineComposer.isOpen,
                  !state.routineComposer.isSubmitting else { return }
            setFocus(.none, preserveKeyboardFocus: fromKeyboard, keepFindBarOpen: true)
            switch id {
            case .routinePrompt: state.routineComposer.focusedField = .prompt
            case .routineSchedule: state.routineComposer.focusedField = .schedule
            case .routineCheckCommand: state.routineComposer.focusedField = .checkCommand
            default: break
            }
            hostDelegate?.makeWorkspaceFirstResponder()
        }
        state.keyboardFocusTarget = fromKeyboard ? .secondaryTextField(id) : nil
        state.caretBlinkVisible = true
        state.markDirty()
    }

    /// Advances deterministic `Tab` (`direction = +1`) / `Shift+Tab` (`direction = -1`) keyboard focus
    /// strictly within the active navigation scope, updating underlying text-field focus as needed.
    @discardableResult
    public func stepKeyboardFocus(direction: Int, in scene: RenderScene) -> KeyboardFocusItem? {
        let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: commandPalette)
        guard !items.isEmpty else {
            state.clearKeyboardFocus()
            return nil
        }

        let currentTarget = KeyboardFocusNavigator.inferredCurrentTarget(
            state: state,
            commandPalette: commandPalette,
            selection: selection
        )
        let step = direction < 0 ? -1 : 1
        let nextIndex: Int
        if let cur = currentTarget, let idx = items.firstIndex(where: { $0.target == cur }) {
            nextIndex = ((idx + step) % items.count + items.count) % items.count
        } else {
            nextIndex = step >= 0 ? 0 : (items.count - 1)
        }

        let next = items[nextIndex]
        applyKeyboardFocusItem(next, in: scene)
        return next
    }

    /// Focuses a non-text keyboard control using the exact same scope-aware transition as `Tab` traversal
    /// (releasing competing text-field editing focus such as `.documentReviewNote` or `.composer` cleanly).
    public func focusKeyboardControl(_ controlKey: String, action: HitAction? = nil, region: FocusRegion? = nil) {
        hostDelegate?.discardIMEIfNeeded()
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: commandPalette)
        state.settingsSearchFocused = false
        state.appWindowFilterFocused = false
        state.workQuickCaptureFocused = false
        let pinTopBar = (region == .topBar)
        if state.menuBarKeyboardPinned != pinTopBar {
            state.menuBarKeyboardPinned = pinTopBar
            state.syncMenuBarSpring()
        }
        switch scope {
        case .newSession:
            state.focusTarget = .newSessionSheet
        case .pairHost:
            state.focusTarget = .pairHostSheet
        case .goalLauncher:
            state.focusTarget = .goalLauncherSheet
        case .commandPalette:
            state.focusTarget = .commandPalette
            if case .executePaletteItem(let cmd) = action {
                if commandPalette.isInActionPanel,
                   let idx = commandPalette.filteredSubActions.firstIndex(where: { $0.action == cmd }) {
                    commandPalette.subActionSelectedIndex = idx
                } else if !commandPalette.isInActionPanel,
                          let idx = commandPalette.results.firstIndex(where: { $0.action == cmd }) {
                    commandPalette.selectedIndex = idx
                }
            }
        case .orbQuickMenu, .voiceMode:
            if state.focusTarget == .composer {
                state.focusTarget = .none
                hostDelegate?.blurComposer()
            }
        case .settings:
            state.focusTarget = .settings
        case .documentReview:
            if state.focusTarget == .documentReviewNote {
                state.focusTarget = .none
            }
        case .main:
            if state.focusTarget == .composer {
                state.focusTarget = .none
                hostDelegate?.blurComposer()
            } else if state.focusTarget == .findBar
                || state.focusTarget == .documentReviewNote
                || state.focusTarget == .terminal
                || state.focusTarget == .webPreview
                || state.focusTarget == .swiftuiPreview {
                state.focusTarget = .none
            }
        }
        state.keyboardFocusTarget = .control(controlKey)
        hostDelegate?.makeWorkspaceFirstResponder()
        state.markDirty()
    }

    private func applyKeyboardFocusItem(_ item: KeyboardFocusItem, in scene: RenderScene) {
        switch item.target {
        case .composer:
            setFocus(.composer, preserveKeyboardFocus: true, keepFindBarOpen: true)
            state.keyboardFocusTarget = .composer
            if state.menuBarKeyboardPinned {
                state.menuBarKeyboardPinned = false
                state.syncMenuBarSpring()
            }
            state.markDirty()
        case .secondaryTextField(let fieldId):
            focusSecondaryTextField(fieldId, fromKeyboard: true)
        case .control(let key):
            focusKeyboardControl(key, action: item.action, region: item.region)
        }
        scrollToRevealFocusedItem(item, in: scene)
    }

    /// Pins the top ribbon open via keyboard (`Ctrl+F2` / `⌘⇧M`) and focuses the first `.topBar` control.
    @discardableResult
    public func focusTopBar(in scene: RenderScene) -> Bool {
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: commandPalette)
        guard scope == .main else { return false }
        state.menuBarKeyboardPinned = true
        state.syncMenuBarSpring()
        let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: commandPalette)
        if let firstTop = items.first(where: { $0.region == .topBar }) {
            applyKeyboardFocusItem(firstTop, in: scene)
            return true
        }
        state.markDirty()
        return true
    }

    /// Cycles keyboard focus across major `.main` regions (`Sidebar ⇄ Chat/Composer ⇄ Companion Slot ⇄ Top Bar`)
    /// for `Ctrl+Tab` / `Ctrl+Shift+Tab`, cleanly escaping Terminal PTY as well.
    @discardableResult
    public func stepRegionFocus(direction: Int, in scene: RenderScene) -> KeyboardFocusItem? {
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: commandPalette)
        guard scope == .main else { return nil }
        let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: commandPalette)
        guard !items.isEmpty else { return nil }

        enum MajorRegion: Int, CaseIterable {
            case sidebar = 0
            case chat = 1
            case slot = 2
            case topBar = 3
        }
        func majorRegion(for r: FocusRegion) -> MajorRegion {
            switch r {
            case .sidebar: return .sidebar
            case .chatHeader, .chatBody, .composer, .approval: return .chat
            case .slot: return .slot
            case .topBar: return .topBar
            case .modal, .popover, .voiceMode: return .chat
            }
        }

        var buckets: [(MajorRegion, [KeyboardFocusItem])] = []
        for reg in MajorRegion.allCases {
            let group = items.filter { majorRegion(for: $0.region) == reg }
            if !group.isEmpty {
                buckets.append((reg, group))
            }
        }
        guard !buckets.isEmpty else { return nil }

        let currentMajor: MajorRegion? = {
            if state.terminalFocused || state.webSlotFocused || state.swiftuiSlotFocused || state.focusTarget == .diffs || state.appWindowFilterFocused {
                return .slot
            }
            if let cur = KeyboardFocusNavigator.inferredCurrentTarget(state: state, commandPalette: commandPalette, selection: selection),
               let item = items.first(where: { $0.target == cur }) {
                return majorRegion(for: item.region)
            }
            return nil
        }()

        let step = direction < 0 ? -1 : 1
        let nextBucketIdx: Int
        if let cur = currentMajor, let idx = buckets.firstIndex(where: { $0.0 == cur }) {
            nextBucketIdx = ((idx + step) % buckets.count + buckets.count) % buckets.count
        } else {
            nextBucketIdx = step >= 0 ? 0 : (buckets.count - 1)
        }
        let chosenBucket = buckets[nextBucketIdx]
        // Prefer Composer when jumping into Chat region, otherwise first control in bucket
        let targetItem: KeyboardFocusItem = {
            if chosenBucket.0 == .chat, let comp = chosenBucket.1.first(where: { $0.target == .composer }) {
                return comp
            }
            return chosenBucket.1[0]
        }()
        applyKeyboardFocusItem(targetItem, in: scene)
        return targetItem
    }

    /// Handles `←` / `→` directional stepping for segmented controls, radio groups, tabs, and horizontal button bars.
    @discardableResult
    public func stepHorizontalControlFocus(delta: Int, in scene: RenderScene) -> Bool {
        guard case .control(let key) = state.keyboardFocusTarget else { return false }
        let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: commandPalette)
        guard let currentItem = items.first(where: { $0.target == .control(key) }) else { return false }
        let step = delta < 0 ? -1 : 1

        // 1. Grouped radio options or tabs share an explicit groupId — cycle & select like macOS NSSegmentedControl
        let groupId: String? = {
            switch currentItem.semantics {
            case .radioOption(_, let gid), .tab(_, let gid): return gid
            default: return nil
            }
        }()
        if let gid = groupId {
            let siblings = items.filter { item in
                switch item.semantics {
                case .radioOption(_, let g), .tab(_, let g): return g == gid
                default: return false
                }
            }
            if siblings.count > 1, let curIdx = siblings.firstIndex(where: { $0.target == currentItem.target }) {
                let nextIdx = ((curIdx + step) % siblings.count + siblings.count) % siblings.count
                let next = siblings[nextIdx]
                if let act = next.action {
                    handle(action: act)
                }
                applyKeyboardFocusItem(next, in: scene)
                return true
            }
        }

        // 2. Horizontal regions (top bar, approval button bar, chat header): step within same region & row
        if currentItem.region == .topBar || currentItem.region == .approval || currentItem.region == .chatHeader {
            let rowSiblings = items.filter {
                $0.region == currentItem.region && abs($0.rectPt.midY - currentItem.rectPt.midY) <= 18
            }.sorted { $0.rectPt.minX < $1.rectPt.minX }
            if rowSiblings.count > 1, let curIdx = rowSiblings.firstIndex(where: { $0.target == currentItem.target }) {
                let nextIdx = ((curIdx + step) % rowSiblings.count + rowSiblings.count) % rowSiblings.count
                applyKeyboardFocusItem(rowSiblings[nextIdx], in: scene)
                return true
            }
        }
        return false
    }

    /// Scrolls the enclosing scroll container so a keyboard-focused control stays cleanly visible.
    public func scrollToRevealFocusedItem(_ item: KeyboardFocusItem, in scene: RenderScene) {
        let rect = item.rectPt
        guard !rect.isEmpty else { return }

        if item.region == .sidebar && state.sidebarMaxScrollY > 0 {
            let vpTop: CGFloat = 56
            let vpBottom: CGFloat = max(vpTop + 80, CGFloat(scene.windowSizePx.height) / CGFloat(max(1, scene.scale)) - 36)
            var nextScroll = state.sidebarScrollY
            if rect.minY < vpTop {
                nextScroll -= Double(vpTop - rect.minY + 16)
            } else if rect.maxY > vpBottom {
                nextScroll += Double(rect.maxY - vpBottom + 16)
            }
            let clamped = max(0, min(state.sidebarMaxScrollY, nextScroll))
            if abs(clamped - state.sidebarScrollY) > 1 {
                state.sidebarScrollY = clamped
                state.sidebarScrollSpring.animate(to: clamped)
            }
        } else if item.region == .slot {
            let slotRect = scene.activeArtifactRectPt
            guard !slotRect.isEmpty else { return }
            let vpTop = slotRect.minY + 48
            let vpBottom = max(vpTop + 60, slotRect.maxY - 24)
            if state.companionSlots.contains(.settings) && state.settingsMaxScrollY > 0 {
                var nextScroll = state.settingsScrollY
                if rect.minY < vpTop {
                    nextScroll -= Double(vpTop - rect.minY + 20)
                } else if rect.maxY > vpBottom {
                    nextScroll += Double(rect.maxY - vpBottom + 20)
                }
                let clamped = max(0, min(state.settingsMaxScrollY, nextScroll))
                if abs(clamped - state.settingsScrollY) > 1 {
                    state.settingsScrollY = clamped
                    state.settingsScrollSpring.animate(to: clamped)
                }
            } else if state.companionSlots.contains(.appWindow) && state.appWindowMaxScrollY > 0 {
                var nextScroll = state.appWindowScrollY
                if rect.minY < vpTop {
                    nextScroll -= Float(vpTop - rect.minY + 20)
                } else if rect.maxY > vpBottom {
                    nextScroll += Float(rect.maxY - vpBottom + 20)
                }
                let clamped = max(0, min(Float(state.appWindowMaxScrollY), nextScroll))
                if abs(clamped - state.appWindowScrollY) > 1 {
                    state.appWindowScrollY = clamped
                }
            } else if state.companionSlots.contains(.surface) && state.artifactMaxScrollY > 0 {
                var nextScroll = state.artifactScrollY
                if rect.minY < vpTop {
                    nextScroll -= Double(vpTop - rect.minY + 20)
                } else if rect.maxY > vpBottom {
                    nextScroll += Double(rect.maxY - vpBottom + 20)
                }
                let clamped = max(0, min(state.artifactMaxScrollY, nextScroll))
                if abs(clamped - state.artifactScrollY) > 1 {
                    state.artifactScrollY = clamped
                    state.artifactScrollSpring.animate(to: clamped)
                }
            }
        }
    }

    /// Copies the latest semantic terminal command block output (for keyboard / AX reachability without mouse hover).
    @discardableResult
    public func copyLatestTerminalBlockOutput() -> Bool {
        guard let block = terminalProvider?.snapshot().commandBlocks.last else { return false }
        handle(action: .copyTerminalBlockOutput(block.id))
        return true
    }

    /// Stages the latest semantic terminal command block into the Composer (for keyboard / AX reachability without mouse hover).
    @discardableResult
    public func askAgentAboutLatestTerminalBlock() -> Bool {
        guard let block = terminalProvider?.snapshot().commandBlocks.last else { return false }
        handle(action: .askAgentTerminalBlock(block.id))
        return true
    }

    /// Handles `↑` / `↓` directional navigation for Orb Quick Menu, Settings category rail & rows,
    /// Sidebar lists, AppWindow picker, Decision/Question options, Diff files, Flow items, and Voice Mode.
    @discardableResult
    public func stepDirectionalKeyboardFocus(delta: Int, in scene: RenderScene) -> Bool {
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: commandPalette)
        let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: commandPalette)
        guard !items.isEmpty else { return false }
        let step = delta < 0 ? -1 : 1

        switch scope {
        case .orbQuickMenu, .voiceMode:
            let curIdx = state.keyboardFocusTarget.flatMap { cur in items.firstIndex(where: { $0.target == cur }) }
            let nextIdx: Int
            if let curIdx {
                nextIdx = ((curIdx + step) % items.count + items.count) % items.count
            } else {
                nextIdx = step >= 0 ? 0 : (items.count - 1)
            }
            applyKeyboardFocusItem(items[nextIdx], in: scene)
            return true

        case .settings:
            guard !state.settingsSearchFocused else { return false }
            let railItems = items.filter {
                if case .control(let k) = $0.target { return k.hasPrefix("settings:cat:") }
                return false
            }
            let onRail: Bool = {
                if case .control(let k) = state.keyboardFocusTarget { return k.hasPrefix("settings:cat:") }
                return state.keyboardFocusTarget == nil
            }()
            if onRail && !railItems.isEmpty {
                let curIdx: Int = {
                    if let focused = state.keyboardFocusTarget,
                       let focusedIdx = railItems.firstIndex(where: { $0.target == focused }) {
                        return focusedIdx
                    }
                    let curCatKey = "settings:cat:\(state.selectedSettingsCategory.rawValue)"
                    return railItems.firstIndex(where: { $0.target == .control(curCatKey) }) ?? 0
                }()
                let nextIdx = ((curIdx + step) % railItems.count + railItems.count) % railItems.count
                let targetItem = railItems[nextIdx]
                if let act = targetItem.action {
                    handle(action: act)
                }
                state.keyboardFocusTarget = targetItem.target
                scrollToRevealFocusedItem(targetItem, in: scene)
                state.markDirty()
                return true
            }
            // Otherwise step through non-category Settings rows vertically
            let rowItems = items.filter {
                if case .control(let k) = $0.target { return k.hasPrefix("settings:") && !k.hasPrefix("settings:cat:") }
                return false
            }
            guard !rowItems.isEmpty else { return false }
            let curIdx = rowItems.firstIndex(where: { $0.target == state.keyboardFocusTarget }) ?? 0
            let nextIdx = ((curIdx + step) % rowItems.count + rowItems.count) % rowItems.count
            applyKeyboardFocusItem(rowItems[nextIdx], in: scene)
            return true

        case .main:
            guard case .control(let key) = state.keyboardFocusTarget else {
                return false
            }
            let listPrefixes = [
                "session:", "artifact:", "appwin:", "decision-opt:",
                "qopt:", "diff-file:", "flow-item:", "settings:"
            ]
            guard let matchedPrefix = listPrefixes.first(where: { key.hasPrefix($0) }) else {
                return false
            }
            let listItems = items.filter {
                if case .control(let k) = $0.target { return k.hasPrefix(matchedPrefix) }
                return false
            }
            guard !listItems.isEmpty else { return false }
            let curIdx = listItems.firstIndex(where: { $0.target == state.keyboardFocusTarget }) ?? 0
            let nextIdx = ((curIdx + step) % listItems.count + listItems.count) % listItems.count
            applyKeyboardFocusItem(listItems[nextIdx], in: scene)
            return true

        default:
            return false
        }
    }

    /// Activates the currently keyboard-focused button/toggle/segment/row (`Space` or `Return`).
    /// Returns `true` if a non-text control was activated.
    @discardableResult
    public func activateKeyboardFocus(in scene: RenderScene) -> Bool {
        guard case .control(let key) = state.keyboardFocusTarget else { return false }
        let scopeBefore = KeyboardFocusNavigator.activeScope(state: state, commandPalette: commandPalette)
        let items = KeyboardFocusNavigator.focusableItems(in: scene, state: state, commandPalette: commandPalette)
        guard let item = items.first(where: { $0.target == .control(key) }),
              let action = item.action else {
            return false
        }
        let preservedKey = item.target
        handle(action: action)
        let scopeAfter = KeyboardFocusNavigator.activeScope(state: state, commandPalette: commandPalette)
        let textFieldTookFocus = state.composerFocused
            || state.settingsSearchFocused
            || state.appWindowFilterFocused
            || state.workQuickCaptureFocused
            || (state.isRoutinesTabActive && state.routineComposer.isOpen && state.routineComposer.focusedField != nil)
            || state.focusTarget == .documentReviewNote
            || state.focusTarget == .findBar
        // NEVER restore a previous control after an action transitions navigation scope or focuses a text field!
        if scopeAfter == scopeBefore && !textFieldTookFocus && state.keyboardFocusTarget == nil {
            state.keyboardFocusTarget = preservedKey
        }
        state.markDirty()
        return true
    }

    // MARK: - Safe Permission Mode Cycling

    public static func nextSafePermissionMode(after current: String) -> String {
        let order = safePermissionModes
        let nextIdx = ((order.firstIndex(of: current) ?? -1) + 1) % order.count
        return order[nextIdx]
    }

    // MARK: - Scene Layout Side-Effect Dispatch (Outside GPU Encode)

    /// Dispatches settled OSR viewport and PTY grid resize notifications strictly AFTER `prepareScene`
    /// and OUTSIDE `MetalRenderer.encode(...)`.
    public func notifySceneLayoutIfNeeded(
        _ scene: RenderScene,
        osrRunning: Bool,
        terminalActive: Bool
    ) {
        let chatH = Float(scene.chatColumnRectPt.height)
        if chatH > 80 {
            lastChatViewportHeightPt = max(80, chatH - Float(state.composerHeightPt) - 88)
        }
        if let webSize = scene.webSlotSizePt, osrRunning {
            hostDelegate?.notifyWebSlotResized(webSize)
        }
        if let grid = scene.terminalGridSize, terminalActive,
           (grid.cols != lastNotifiedTerminalGrid.cols || grid.rows != lastNotifiedTerminalGrid.rows) {
            lastNotifiedTerminalGrid = grid
            hostDelegate?.notifyTerminalGridResized(cols: grid.cols, rows: grid.rows)
        }
        for field in scene.secondaryTextFields {
            switch field.id {
            case .commandPaletteQuery:
                commandPalette.queryEditor.scrollX = field.scrollX
            case .commandPaletteSubAction:
                commandPalette.subActionQueryEditor.scrollX = field.scrollX
            case .findInThread:
                selection.searchEditor.scrollX = field.scrollX
            default:
                break
            }
        }
    }

    // MARK: - Find-in-Thread Helpers

    public func toggleFindBar() {
        if selection.searchOpen {
            dismissActiveOverlay()
        } else {
            pushFocusRestorationPoint()
            state.bumpModalInstanceEpoch()
            selection.searchOpen = true
            setFocus(.findBar)
            if !selection.searchQuery.isEmpty {
                selection.searchDocument(query: selection.searchQuery, entries: state.entries)
                revealActiveFindMatch()
            }
        }
    }

    public func updateFindQuery(_ query: String) {
        let clean = TextEditorState.sanitizeSingleLine(query)
        if clean != selection.searchEditor.text {
            selection.searchEditor.setText(clean, selectEnd: true, recordUndo: false)
        }
        refreshFindMatches()
    }

    public func refreshFindMatches() {
        let query = selection.searchEditor.text
        if query.isEmpty {
            selection.searchMatches.removeAll(keepingCapacity: true)
            selection.documentSearchMatches.removeAll(keepingCapacity: true)
            selection.activeSearchMatchIndex = 0
            selection.activeDocumentSearchMatchIndex = 0
        } else {
            selection.searchDocument(query: query, entries: state.entries)
            revealActiveFindMatch()
        }
        state.markDirty()
    }

    public func nextFindMatch() {
        stepFindMatch(delta: 1)
    }

    public func prevFindMatch() {
        stepFindMatch(delta: -1)
    }

    public func stepFindMatch(delta: Int) {
        if delta < 0 {
            selection.prevSearchMatch()
            selection.prevDocumentSearchMatch()
        } else {
            selection.nextSearchMatch()
            selection.nextDocumentSearchMatch()
        }
        revealActiveFindMatch()
        state.markDirty()
    }

    /// Animates `state.scrollSpring` so the active full-document `⌘F` match scrolls smoothly into view.
    public func revealActiveFindMatch(viewportHeight: Float? = nil) {
        guard let match = selection.activeDocumentSearchMatch,
              let virtualizer = chatVirtualizer else {
            return
        }
        let resolvedViewportH: Float = {
            if let vp = viewportHeight, vp > 0 { return vp }
            if let hostVP = hostDelegate?.chatViewportHeightPt(), hostVP > 0 { return hostVP }
            if lastChatViewportHeightPt > 0 { return lastChatViewportHeightPt }
            return 520
        }()
        if let targetOffset = virtualizer.scrollOffsetToReveal(
            entryId: match.entryId,
            viewportHeight: resolvedViewportH,
            blockIndex: match.blockIndex,
            withinBlockFraction: match.withinBlockFraction
        ) {
            state.scrollSpring.animate(to: Double(targetOffset))
            state.markDirty()
        }
    }

    private func clearFindBarState() {
        let wasOpen = selection.searchOpen
        selection.searchOpen = false
        selection.searchEditor.reset(text: "")
        selection.searchMatches = []
        selection.documentSearchMatches = []
        selection.activeSearchMatchIndex = 0
        selection.activeDocumentSearchMatchIndex = 0
        if wasOpen {
            state.bumpModalInstanceEpoch()
        }
    }

    // MARK: - Command Palette & Settings Sheet Helpers

    public func toggleCommandPalette() {
        if commandPalette.isOpen {
            dismissActiveOverlay()
        } else {
            pushFocusRestorationPoint()
            setFocus(.commandPalette)
            state.bumpModalInstanceEpoch()
            commandPalette.open(state: state)
            state.markDirty()
        }
    }

    /// Cycles smoothly across visible root sessions in exact Sidebar lineage order
    /// (`direction`: `-1` previous, `+1` next), resolving nested workers/auditors recursively with cycle protection.
    @discardableResult
    public func stepRootSession(direction: Int) -> Bool {
        let orderedRows = SidebarView.orderedLineageRows(from: state.sessions, collapsedRootIds: [])
        let roots = orderedRows.filter { $0.depth == 0 }.map { $0.session }
        guard roots.count > 1 else { return false }
        let byId = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0) })
        let step = direction < 0 ? -1 : 1
        let activeRootId: String? = {
            guard var cur = state.activeSession else { return nil }
            var seen = Set<String>([cur.id])
            while let pid = cur.parentOrReviewId,
                  pid != cur.id,
                  let parent = byId[pid],
                  seen.insert(pid).inserted {
                cur = parent
            }
            return cur.id
        }()
        let curIdx = activeRootId.flatMap { id in roots.firstIndex(where: { $0.id == id }) } ?? 0
        let nextIdx = ((curIdx + step) % roots.count + roots.count) % roots.count
        let target = roots[nextIdx]
        guard target.id != state.activeSessionId else { return false }
        handle(action: .selectSession(target.id))
        return true
    }

    /// Opens the `⌘P` Quick File Picker inside the Liquid Glass Command Palette.
    /// Guarded by caller against active modal sheets / Voice Mode; toggles closed if already open in file mode.
    public func openFilePicker() {
        if commandPalette.isOpen && commandPalette.isFileMode {
            dismissActiveOverlay()
            return
        }
        pushFocusRestorationPoint()
        setFocus(.commandPalette)
        state.bumpModalInstanceEpoch()
        commandPalette.openFilePicker(state: state)
        if let client, let sid = activeSessionId, !sid.isEmpty, !sid.hasPrefix("offline-") {
            let gen = client.beginSessionFilesFetch()
            Task { _ = await client.fetchSessionFiles(sessionId: sid, query: "", generation: gen) }
        }
        state.markDirty()
    }

    /// Updates the root Command Palette query and triggers debounced server file search when applicable.
    public func updateCommandPaletteQuery(_ query: String) {
        commandPalette.updateQuery(query, state: state)
        if commandPalette.isFileMode,
           let client,
           let sid = activeSessionId,
           !sid.isEmpty,
           !sid.hasPrefix("offline-") {
            client.scheduleSessionFilesFetch(sessionId: sid, query: query)
        }
        state.markDirty()
    }

    /// Synchronizes Command Palette results and server-side file search after an in-place `queryEditor` mutation
    /// (typing, paste, undo, deletion, or AX value write) WITHOUT resetting editor cursor/selection.
    public func syncCommandPaletteQueryFromEditor() {
        commandPalette.refreshQueryResults(state: state)
        if commandPalette.isFileMode,
           let client,
           let sid = activeSessionId,
           !sid.isEmpty,
           !sid.hasPrefix("offline-") {
            client.scheduleSessionFilesFetch(sessionId: sid, query: commandPalette.query)
        }
        state.markDirty()
    }

    /// Enters the Stage-2 Command Palette Action Panel, bumping the modal epoch and synchronizing keyboard focus
    /// onto `.commandPaletteSubAction` so typing/caret works immediately even when triggered from a Tab-focused result row.
    @discardableResult
    public func enterCommandPaletteActionPanel() -> Bool {
        guard commandPalette.enterActionPanel() else { return false }
        state.bumpModalInstanceEpoch()
        if state.keyboardFocusTarget != nil {
            state.keyboardFocusTarget = .secondaryTextField(.commandPaletteSubAction)
        }
        state.markDirty()
        return true
    }

    /// Exits the Stage-2 Command Palette Action Panel, bumping the modal epoch and synchronizing keyboard focus
    /// back to `.commandPaletteQuery` when navigating by keyboard.
    @discardableResult
    public func exitCommandPaletteActionPanel() -> Bool {
        guard commandPalette.exitActionPanel() else { return false }
        state.bumpModalInstanceEpoch()
        if state.keyboardFocusTarget != nil {
            state.keyboardFocusTarget = .secondaryTextField(.commandPaletteQuery)
        }
        state.markDirty()
        return true
    }

    public func toggleSettingsSheet() {
        if state.companionSlots.contains(.settings) {
            closeSettingsSlot()
        } else {
            openSettingsSlot()
        }
    }

    private func openSettingsSlot() {
        pauseFollowIfUserNavigated(reason: "settings")
        pushFocusRestorationPoint()
        state.showOrbQuickMenu = false
        state.bumpModalInstanceEpoch()
        setFocus(.settings)
        let hadWeb = state.hasWebSlotOpen
        let hadAppWindow = state.hasAppWindowSlotOpen
        if !state.companionSlots.contains(.settings) {
            if state.companionSlots.count < 2 {
                state.companionSlots.append(.settings)
            } else {
                state.companionSlots[1] = .settings
            }
        }
        if let idx = state.companionSlots.firstIndex(of: .settings) {
            state.activeFullscreenSlotIndex = idx
        }
        state.settingsScrollSpring.snap(to: 0)
        state.settingsScrollY = 0
        if hadWeb != state.hasWebSlotOpen {
            state.onWebContentChanged?()
        }
        if hadAppWindow && !state.hasAppWindowSlotOpen {
            state.onStopAppWindowCapture?()
        }
        hostDelegate?.syncOSRLifecycle()
        hostDelegate?.syncTerminalLifecycle()
        client?.fetchQuota()
        client?.fetchStartOptions()
        state.markDirty()
    }

    private func openAppWindowSlotIfNeeded() {
        let hadWeb = state.hasWebSlotOpen
        if !state.companionSlots.contains(.appWindow) {
            if state.companionSlots.count < 2 {
                state.companionSlots.append(.appWindow)
            } else {
                state.companionSlots[1] = .appWindow
            }
        }
        if let idx = state.companionSlots.firstIndex(of: .appWindow) {
            state.activeFullscreenSlotIndex = idx
        }
        if hadWeb != state.hasWebSlotOpen {
            state.onWebContentChanged?()
        }
        hostDelegate?.syncOSRLifecycle()
        hostDelegate?.syncTerminalLifecycle()
    }

    public func focusSettingsSearch() {
        if !state.companionSlots.contains(.settings) {
            openSettingsSlot()
        }
        setFocus(.settings)
        state.settingsSearchFocused = true
        state.markDirty()
    }

    private func closeSettingsSlot() {
        pauseFollowIfUserNavigated(reason: "closeSettings")
        state.settingsSearchFocused = false
        state.settingsNewProfileFocused = false
        state.settingsSearchQuery = ""
        state.bumpModalInstanceEpoch()
        let hadWeb = state.hasWebSlotOpen
        state.companionSlots.removeAll { $0 == .settings }
        if state.companionSlots.isEmpty && (state.expansionSpring.target > 0.5 || state.expansionSpring.position > 0.05) {
            state.expansionSpring.animate(to: 0.0)
        }
        state.activeFullscreenSlotIndex = max(0, min(state.activeFullscreenSlotIndex, max(0, state.companionSlots.count - 1)))
        if state.focusTarget == .settings || state.focusTarget == .none {
            setFocus(.none)
            _ = popAndRestoreFocus()
        }
        if hadWeb != state.hasWebSlotOpen {
            state.onWebContentChanged?()
        }
        hostDelegate?.syncOSRLifecycle()
        hostDelegate?.syncTerminalLifecycle()
        state.markDirty()
    }

    public func openNewSessionSheet() {
        pushFocusRestorationPoint()
        setFocus(.newSessionSheet)
        state.bumpModalInstanceEpoch()
        state.newSessionSheet.reset(
            folders: state.startOptions.folders,
            activeCwd: state.activeSessionCwd,
            backends: state.startOptions.backends,
            profiles: state.startOptions.profiles
        )
        state.newSessionSheet.isOpen = true
        client?.fetchStartOptions()
        hostDelegate?.openNewSessionSheet()
        state.markDirty()
    }

    public func openPairHostSheet() {
        pushFocusRestorationPoint()
        setFocus(.pairHostSheet)
        state.bumpModalInstanceEpoch()
        state.pairHostSheet.reset(hostURL: state.hostURL.absoluteString)
        state.pairHostSheet.isOpen = true
        hostDelegate?.openPairingSheet()
        state.markDirty()
    }

    private final class WeakControllerBox: @unchecked Sendable {
        weak var controller: WorkspaceController?
        init(_ controller: WorkspaceController) { self.controller = controller }
    }

    public func openGoalLauncherSheet(forWorkItem workItem: FlowWorkItemModel? = nil, createWorktree: Bool = true) {
        pushFocusRestorationPoint()
        setFocus(.goalLauncherSheet)
        state.bumpModalInstanceEpoch()
        if let workItem {
            state.goalLauncherSheet.resetForWorkItem(workItem, createWorktree: createWorktree)
        } else {
            let exactActiveSession: SessionItem? = state.activeSessionId.flatMap { sid in
                state.sessions.first(where: { $0.id == sid })
            }
            state.goalLauncherSheet.reset(activeSession: exactActiveSession)
        }
        state.goalLauncherSheet.isOpen = true
        state.markDirty()
    }

    public func submitGoalLauncherSheet() {
        hostDelegate?.discardIMEIfNeeded()
        guard state.goalLauncherSheet.isOpen, !state.goalLauncherSheet.isSubmitting else { return }
        if let blocker = state.goalLauncherSheet.validationBlocker {
            state.goalLauncherSheet.errorMessage = blocker
            state.markDirty()
            return
        }
        let targetWorkId = state.goalLauncherSheet.targetWorkId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasTargetWork = (targetWorkId?.isEmpty == false)
        let targetSessionId = state.goalLauncherSheet.targetSessionId
        if !hasTargetWork {
            guard let sessionId = targetSessionId, !sessionId.isEmpty else {
                state.goalLauncherSheet.errorMessage = "Open or start a thread first to launch a Goal."
                state.markDirty()
                return
            }
        }
        let objective = state.goalLauncherSheet.objectiveText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !objective.isEmpty else {
            state.goalLauncherSheet.errorMessage = "Enter an objective to start the Goal."
            state.markDirty()
            return
        }
        let checkCmd = state.goalLauncherSheet.trimmedCheckCommand
        if let checkCmd, checkCmd.utf16.count > GoalLauncherSheetState.maxCheckCommandUTF16Length {
            state.goalLauncherSheet.errorMessage = "Verification command must be \(GoalLauncherSheetState.maxCheckCommandUTF16Length) characters or fewer (\(checkCmd.utf16.count)/\(GoalLauncherSheetState.maxCheckCommandUTF16Length))."
            state.markDirty()
            return
        }
        let maxTurns = state.goalLauncherSheet.selectedMaxTurns
        let verifyBackend = state.goalLauncherSheet.selectedVerifyBackend
        let createWorktree = state.goalLauncherSheet.targetWorkCreateWorktree
        let targetBuilderBackend = state.goalLauncherSheet.targetSessionBackend

        guard let client else {
            state.goalLauncherSheet.errorMessage = "Connect to your host to start a Goal."
            state.markDirty()
            return
        }

        let submitEpoch = state.modalInstanceEpoch
        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        state.goalLauncherSheet.isSubmitting = true
        state.goalLauncherSheet.errorMessage = nil
        state.markDirty()

        Task {
            if let workId = targetWorkId, !workId.isEmpty {
                let result = await client.launchGoalOnWorkItem(
                    workId: workId,
                    objective: objective,
                    checkCommand: checkCmd,
                    maxTurns: maxTurns,
                    backend: targetBuilderBackend,
                    verifyBackend: verifyBackend,
                    createWorktree: createWorktree,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller,
                          ctrl.state.modalInstanceEpoch == submitEpoch,
                          client.currentHostSwitchGen == pinnedHostGen else { return }
                    ctrl.state.goalLauncherSheet.isSubmitting = false
                    if result.ok {
                        ctrl.state.goalLauncherSheet.clearDraft()
                        ctrl.dismissActiveOverlay()
                        ctrl.state.composerStatusNote = createWorktree ? "Goal started in worktree (\(maxTurns) turns)" : "Goal started (\(maxTurns) turns)"
                        ctrl.state.composerStatusExpiry = ctrl.state.elapsedTime + 3.0
                    } else {
                        ctrl.state.goalLauncherSheet.errorMessage = result.message
                    }
                    ctrl.state.markDirty()
                }
            } else if let sessionId = targetSessionId, !sessionId.isEmpty {
                let result = await client.createGoal(
                    sessionId: sessionId,
                    objective: objective,
                    checkCommand: checkCmd,
                    maxTurns: maxTurns,
                    verifyBackend: verifyBackend,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller,
                          ctrl.state.modalInstanceEpoch == submitEpoch,
                          client.currentHostSwitchGen == pinnedHostGen else { return }
                    ctrl.state.goalLauncherSheet.isSubmitting = false
                    if result.ok {
                        ctrl.state.goalLauncherSheet.clearDraft()
                        ctrl.dismissActiveOverlay()
                        ctrl.state.composerStatusNote = "Goal started (\(maxTurns) turns)"
                        ctrl.state.composerStatusExpiry = ctrl.state.elapsedTime + 3.0
                    } else {
                        ctrl.state.goalLauncherSheet.errorMessage = result.message
                    }
                    ctrl.state.markDirty()
                }
            }
        }
    }

    public func retryOutbox() {
        guard let sid = activeSessionId, !sid.isEmpty else { return }
        client?.retryOutbox(sessionId: sid)
        state.markDirty()
    }

    // MARK: - Canonical HitAction Dispatcher

    public func handle(action: HitAction) {
        switch action {
        case .selectSession(let sid):
            if state.compactDrawerOpen {
                state.setCompactDrawerOpen(false)
            }
            selectSessionInternal(sid, dismissStandalonePostures: true)

        case .carryOverActiveThread(let sourceSid, let targetBackend, let profile):
            guard let sid = state.activeSessionId,
                  !sid.isEmpty,
                  sid == sourceSid,
                  !sid.hasPrefix("offline-") else { break }
            guard let limitMsg = state.liveLimit, !limitMsg.isEmpty else { break }
            if let rev = state.activeSession?.reviewOf, !rev.isEmpty { break }
            guard !state.threadSwitchInFlightSessionIds.contains(sid) else { break }
            guard state.livePhase != "working" && state.livePhase != "starting" && state.pendingRequests.isEmpty else {
                state.composerStatusNote = "Finish current turn or pending approvals before switching"
                state.composerStatusExpiry = state.elapsedTime + 3.0
                state.markDirty()
                break
            }
            // Revalidate that the requested destination is still a valid, ready carry-over target for this session.
            let normReqProf = (profile?.isEmpty == false && profile != "main") ? profile : nil
            guard let candidate = state.bestCarryOverCandidate(for: state.activeSession),
                  candidate.backend.lowercased() == targetBackend.lowercased(),
                  ((candidate.profile?.isEmpty == false && candidate.profile != "main") ? candidate.profile : nil) == normReqProf else {
                break
            }
            guard let reservation = client?.tryReserveThreadSwitch(sessionId: sid), reservation.reserved else { break }
            state.threadSwitchInFlightSessionIds.insert(sid)
            state.markDirty()
            let apiClient = self.client
            Task {
                _ = await apiClient?.switchThread(
                    sessionId: sid,
                    targetBackend: targetBackend,
                    profile: profile,
                    expectedHostGen: reservation.hostGen,
                    expectedSelectionGen: reservation.selectionGen
                )
            }

        case .selectArtifact(let aid):
            if state.compactDrawerOpen {
                state.setCompactDrawerOpen(false)
            }
            if aid != state.selectedArtifactId {
                pauseFollowIfUserNavigated(reason: "selectArtifact")
            }
            state.showOrbQuickMenu = false
            setFocus(.none)
            state.selectArtifact(aid)
            hostDelegate?.syncOSRLifecycle()

        case .undoArtifactRevision(let artifactId, let targetRevision, let expectedRevision):
            if let client {
                client.restoreArtifactRevision(
                    artifactId: artifactId,
                    targetRevision: targetRevision,
                    expectedRevision: expectedRevision
                )
            } else {
                state.undoableArtifactEdit = nil
                state.composerStatusNote = "Artifact undo requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .focusComposer:
            setFocus(.composer)

        case .selectScene(let mode):
            pauseFollowIfUserNavigated(reason: "selectScene")
            state.showOrbQuickMenu = false
            setFocus(.none)
            state.selectScene(mode)
            hostDelegate?.syncOSRLifecycle()

        case .toggleFullscreen:
            state.toggleFullscreen()

        case .toggleTheme:
            state.toggleTheme()
            state.currentPreferences.save(to: preferencesURL)
            if state.hasWebSlotOpen {
                hostDelegate?.syncWebContent()
            }

        case .toggleDeckFan:
            state.toggleDeckFan()

        case .toggleSkyCards:
            state.toggleSkyCards()

        case .promptPairing:
            if state.compactDrawerOpen {
                state.setCompactDrawerOpen(false)
            }
            openPairHostSheet()

        case .sendPrompt:
            // Never submit background Composer while a blocking modal, popover, or Document Review owns input
            let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: commandPalette)
            guard scope == .main else { return }
            hostDelegate?.submitComposer()

        case .toggleSlot(let kind):
            pauseFollowIfUserNavigated(reason: "toggleSlot:\(kind.rawValue)")
            state.showOrbQuickMenu = false
            if state.focusTarget == .composer {
                setFocus(.none)
            }
            let hadAppWindow = state.hasAppWindowSlotOpen
            let openingFlowFromCollapsedAmbient = (
                kind == .flow
                && state.presentationMode == .osPlane
                && !state.isSummonedTarget
            )
            if openingFlowFromCollapsedAmbient {
                if !state.companionSlots.contains(.flow) {
                    state.toggleCompanionSlot(.flow)
                }
                if let flowIdx = state.companionSlots.firstIndex(of: .flow) {
                    state.activeFullscreenSlotIndex = flowIdx
                }
                state.toggleSpaceSummon()
                hostDelegate?.syncPresentationMode(summoning: true)
            } else {
                state.toggleCompanionSlot(kind)
            }
            // Clear stale Settings / Diffs focus whenever those slots leave the stage
            if !state.companionSlots.contains(.settings) {
                state.settingsSearchFocused = false
                state.settingsNewProfileFocused = false
                if state.focusTarget == .settings {
                    setFocus(.none)
                }
            }
            if !state.companionSlots.contains(.diffs) && state.focusTarget == .diffs {
                setFocus(.none)
            }
            if !state.companionSlots.contains(.flow) {
                state.workQuickCaptureFocused = false
                state.routineComposer.focusedField = nil
            }
            // Clear stale Flow proof ownership whenever that slot leaves the layout
            if let peeked = state.flowPeekedSlotKind, !state.companionSlots.contains(peeked) {
                state.flowPeekedSlotKind = nil
            }
            if kind == .flow {
                if state.companionSlots.contains(.flow) {
                    if let snap = state.effectiveFlowSnapshot, state.selectedFlowItemId == nil {
                        state.selectedFlowItemId = state.navigableFlowIds(in: snap).first
                    }
                    if let client {
                        Task { _ = await client.fetchFlowSnapshot() }
                    }
                }
            } else if kind == .diffs {
                if state.companionSlots.contains(.diffs) {
                    setFocus(.diffs)
                    if let sid = activeSessionId {
                        client?.fetchChanges(sessionId: sid)
                    }
                }
            } else if kind == .orchestration, state.companionSlots.contains(.orchestration), let sid = activeSessionId {
                client?.fetchOrchestration(sessionId: sid)
            } else if kind == .swiftui {
                if state.companionSlots.contains(.swiftui) {
                    if let sid = activeSessionId {
                        client?.fetchSwiftUIPreviews(sessionId: sid)
                    }
                    client?.fetchSwiftUISimulators()
                } else {
                    hostDelegate?.stopSwiftUIPreview()
                }
            }
            if kind == .appWindow {
                if state.hasAppWindowSlotOpen {
                    if let idx = state.companionSlots.firstIndex(of: .appWindow) {
                        state.activeFullscreenSlotIndex = idx
                    }
                    state.onRefreshAppWindows?()
                } else if hadAppWindow {
                    state.onStopAppWindowCapture?()
                }
            } else if hadAppWindow && !state.hasAppWindowSlotOpen {
                state.onStopAppWindowCapture?()
            }
            hostDelegate?.syncOSRLifecycle()
            hostDelegate?.syncTerminalLifecycle()

        case .approveRequest(let reqId, let remember, let mode, let revision, let ended):
            guard !state.isApprovalTapGuardedByRecentMentionSelection() else { return }
            let liveReq = state.pendingRequests.first(where: { $0.requestId == reqId })
            let isEnded = ended || (liveReq?.ended ?? false)
            guard !isEnded else {
                state.composerStatusNote = "Request ended — can only dismiss"
                state.composerStatusExpiry = state.elapsedTime + 3.0
                state.markDirty()
                return
            }
            guard let sid = activeSessionId else { return }
            let dispatchAllow = { [weak self] in
                guard let self else { return }
                if let current = self.state.pendingRequests.first(where: { $0.requestId == reqId }), current.ended {
                    return
                }
                self.client?.answerRequest(
                    sessionId: sid,
                    requestId: reqId,
                    behavior: "allow",
                    remember: remember,
                    mode: mode,
                    expectedRevision: revision,
                    ended: ended
                )
            }
            if liveReq?.requiresBiometric == true || liveReq?.defaultToNo == true {
                // Fail closed if no biometric confirmation delegate is wired — NEVER silently bypass Touch ID / Face ID!
                guard let delegate = hostDelegate else {
                    state.composerStatusNote = "Biometric confirmation unavailable — approval blocked"
                    state.composerStatusExpiry = state.elapsedTime + 3.0
                    state.markDirty()
                    return
                }
                let expectedSessionId = sid
                let expectedRevision = revision ?? liveReq?.revision
                delegate.confirmBiometricApproval(reason: "Approve sensitive Superspace action") { [weak self] allowed in
                    guard let self else { return }
                    guard allowed else {
                        self.state.composerStatusNote = "Biometric confirmation cancelled"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.6
                        self.state.markDirty()
                        return
                    }
                    // Post-auth staleness check: re-verify the EXACT same sessionId, requestId, and revision
                    // are STILL the active non-ended pending request before dispatching allow!
                    guard self.activeSessionId == expectedSessionId,
                          let currentReq = self.state.pendingRequests.first(where: { $0.requestId == reqId }),
                          !currentReq.ended,
                          currentReq.revision == expectedRevision else {
                        return
                    }
                    dispatchAllow()
                }
            } else {
                dispatchAllow()
            }

        case .denyRequest(let reqId, let cancel, let revision, let ended):
            guard !state.isApprovalTapGuardedByRecentMentionSelection() else { return }
            guard let sid = activeSessionId else { return }
            client?.answerRequest(
                sessionId: sid,
                requestId: reqId,
                behavior: "deny",
                cancel: cancel,
                expectedRevision: revision,
                ended: ended
            )

        case .selectQuestionOption(let reqId, let question, let option, let revision, let ended):
            guard !state.isApprovalTapGuardedByRecentMentionSelection() else { return }
            if ended { return }
            guard let liveReq = state.pendingRequests.first(where: { $0.requestId == reqId }),
                  !liveReq.ended,
                  (revision == nil || liveReq.revision == revision) else {
                return
            }
            state.selectQuestionOption(requestId: reqId, question: question, option: option)

        case .submitQuestionAnswers(let reqId, let revision, let ended):
            guard !state.isApprovalTapGuardedByRecentMentionSelection() else { return }
            let isEnded = ended || (state.pendingRequests.first(where: { $0.requestId == reqId })?.ended ?? false)
            guard !isEnded else {
                state.composerStatusNote = "Request ended — can only dismiss"
                state.composerStatusExpiry = state.elapsedTime + 3.0
                state.markDirty()
                return
            }
            guard let sid = activeSessionId else { return }
            let answers = state.questionDraftAnswers[reqId] ?? [:]
            client?.answerRequest(
                sessionId: sid,
                requestId: reqId,
                behavior: "answer",
                answers: answers,
                expectedRevision: revision,
                ended: ended
            )

        case .selectDiffFile(let path):
            pauseFollowIfUserNavigated(reason: "selectDiffFile")
            state.selectedDiffFilePath = path
            state.activeDiffHunkIndex = 0
            state.diffScrollSpring.snap(to: 0)
            state.diffScrollY = 0
            if state.companionSlots.contains(.diffs) {
                setFocus(.diffs)
            }
            if let sid = activeSessionId,
               let file = state.sessionChanges?.files.first(where: { $0.path == path }),
               file.hunks.isEmpty && !file.binary {
                fetchActiveDiffs(sessionId: sid, file: path)
            }
            state.markDirty()

        case .refreshDiffs:
            if state.companionSlots.contains(.diffs) {
                setFocus(.diffs)
            }
            if let sid = activeSessionId {
                fetchActiveDiffs(sessionId: sid)
            }

        case .toggleDiffFilesExpanded:
            state.diffFilesExpanded.toggle()
            if state.companionSlots.contains(.diffs) {
                setFocus(.diffs)
            }
            state.markDirty()

        case .toggleDiffFileReviewed(let path):
            toggleDiffFileReviewed(path: path)
            if state.companionSlots.contains(.diffs) {
                setFocus(.diffs)
            }

        case .stepDiffHunk(let direction):
            stepDiffHunk(direction: direction)
            if state.companionSlots.contains(.diffs) {
                setFocus(.diffs)
            }

        case .jumpToNextUnreviewedDiffFile:
            jumpToNextUnreviewedDiffFile()
            if state.companionSlots.contains(.diffs) {
                setFocus(.diffs)
            }

        case .askAgentDiffHunk(let filePath, let hunkIndex):
            // Strictly draft-only: populate composer with capped fenced diff excerpt & focus `.composer` — NEVER auto-send!
            guard let changes = state.resolvedSessionChanges(),
                  let file = changes.files.first(where: { $0.path == filePath }),
                  hunkIndex >= 0, hunkIndex < file.hunks.count else {
                return
            }
            let draft = DiffsView.formatAskAgentHunkDraft(filePath: file.path, hunk: file.hunks[hunkIndex])
            state.composerEditor.setText(draft, selectEnd: true, recordUndo: true)
            state.composerContainsRepoCode = true
            setFocus(.composer)
            state.markDirty()

        case .toggleDiffChapter(let chapterId):
            toggleDiffChapter(chapterId)

        case .mentionDiffFileInChat(let path):
            _ = mentionDiffFileInChat(path: path)

        case .toggleDiffCollapseUnchanged:
            toggleDiffCollapseUnchanged()

        case .stageClipboardContext:
            onStageClipboardContext?()

        case .snapFrontmostExternalApp:
            onSnapFrontmostExternalApp?()

        case .cyclePermissionMode:
            let nextMode = Self.nextSafePermissionMode(after: state.activePermissionMode)
            if let client, let sid = activeSessionId {
                client.setPermissionMode(sessionId: sid, mode: nextMode)
            } else {
                state.activePermissionMode = nextMode
                state.composerStatusNote = "Mode: \(permissionModeLabel(nextMode))"
                state.composerStatusExpiry = state.elapsedTime + 2.5
                state.markDirty()
            }

        case .interruptTurn:
            if let sid = activeSessionId {
                client?.interruptSession(sessionId: sid)
            }

        case .promptNewSession:
            if state.compactDrawerOpen {
                state.setCompactDrawerOpen(false)
            }
            openNewSessionSheet()

        case .archiveActiveSession:
            if let sid = activeSessionId {
                client?.archiveSession(sessionId: sid)
            }

        case .activatePreviewPort(let port):
            state.undoableArtifactEdit = nil
            if let client {
                client.activatePreview(port: port)
            } else if let url = URL(string: "http://localhost:\(port)") {
                hostDelegate?.selectPreviewURL(url)
            }

        case .triggerSurfaceAction(let action, let label):
            client?.sendSurfaceIntent(action: action, label: label)

        case .focusTerminal:
            setFocus(.terminal)

        case .copyTerminalBlockOutput(let blockId):
            if let output = terminalProvider?.extractCommandOutput(blockId: blockId, maxLines: 120), !output.isEmpty {
                hostDelegate?.copyToClipboard(output)
                state.composerStatusNote = "Copied output"
                state.composerStatusExpiry = state.elapsedTime + 2.5
                state.markDirty()
            } else if let block = terminalProvider?.snapshot().commandBlocks.first(where: { $0.id == blockId }),
                      !block.commandText.isEmpty {
                hostDelegate?.copyToClipboard(block.commandText)
                state.composerStatusNote = "Copied output"
                state.composerStatusExpiry = state.elapsedTime + 2.5
                state.markDirty()
            } else {
                state.composerStatusNote = "No output to copy"
                state.composerStatusExpiry = state.elapsedTime + 2.0
                state.markDirty()
            }

        case .askAgentTerminalBlock(let blockId):
            // Strictly draft-only: populate composer and focus it — NEVER auto-send!
            guard let draft = terminalProvider?.formatAskAgentDraft(blockId: blockId), !draft.isEmpty else {
                return
            }
            state.composerEditor.setText(draft, selectEnd: true, recordUndo: true)
            setFocus(.composer)
            state.markDirty()

        case .copyText(let str):
            hostDelegate?.copyToClipboard(str)
            state.composerStatusNote = "Copied to clipboard"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            state.markDirty()

        case .copyTextWithBadge(let str, let badgeId):
            hostDelegate?.copyToClipboard(str)
            state.copiedBadgeId = badgeId
            state.copiedBadgeExpiry = state.elapsedTime + 1.6
            state.markDirty()

        case .scrollToLatest:
            state.scrollSpring.animate(to: 0)
            state.chatScrollActivityTime = state.elapsedTime
            state.markDirty()

        case .speakEntry(let entryId, let text):
            state.onSpeakEntry?(entryId, text)

        case .stopSpeaking:
            state.onStopSpeaking?()

        case .openURL(let urlStr):
            if let url = URL(string: urlStr),
               let scheme = url.scheme?.lowercased(),
               (scheme == "http" || scheme == "https") {
                hostDelegate?.openExternalURL(url)
            } else {
                state.composerStatusNote = "Blocked non-HTTP URL"
                state.composerStatusExpiry = state.elapsedTime + 2.5
                state.markDirty()
            }

        case .executePaletteItem(let cmd):
            executePaletteCommand(cmd)

        case .toggleToolExpand(let entryId):
            if state.expandedToolIds.contains(entryId) {
                state.expandedToolIds.remove(entryId)
            } else {
                state.expandedToolIds.insert(entryId)
            }
            state.markDirty()

        case .toggleActivityGroup(let groupId):
            if state.expandedActivityGroupIds.contains(groupId) {
                state.expandedActivityGroupIds.remove(groupId)
            } else {
                state.expandedActivityGroupIds.insert(groupId)
            }
            state.markDirty()

        case .toggleOverflowExpand(let overflowId):
            if state.expandedOverflowIds.contains(overflowId) {
                state.expandedOverflowIds.remove(overflowId)
            } else {
                state.expandedOverflowIds.insert(overflowId)
            }
            if selection.activeSurface == "chat" {
                selection.clearSelection()
            }
            state.markDirty()

        case .toggleLiveThoughtPreview:
            state.liveThoughtExpanded.toggle()
            state.markDirty()

        case .toggleChecklistExpanded:
            state.checklistExpanded.toggle()
            state.markDirty()

        case .revertCheckpoint(let turn):
            if let client, let sid = activeSessionId, !sid.isEmpty {
                client.revertCheckpoint(sessionId: sid, turn: turn)
            } else {
                state.composerStatusNote = "Reverting turn \(turn) requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .toggleVoice:
            hostDelegate?.toggleVoiceRecording()

        case .enterVoiceMode:
            if state.compactDrawerOpen {
                state.setCompactDrawerOpen(false)
            }
            pushFocusRestorationPoint()
            state.showOrbQuickMenu = false
            state.voiceModeActive = true
            state.voiceModeMuted = false
            state.voiceModePeekVisible = false
            state.voiceCaptureActive = false
            state.voiceModeSetupStatus = nil
            state.voiceModeErrorMessage = nil
            state.voiceModeNeedsMicPermission = false
            state.bumpModalInstanceEpoch()
            state.voiceModeSpring.target = 1.0
            state.syncVoiceModePeekSpring()
            state.syncAmbientPillSpring()
            setFocus(.none)
            if state.desktopPilotActive {
                hostDelegate?.exitDesktopPilotMode()
            }
            hostDelegate?.enterVoiceMode()
            state.markDirty()

        case .toggleDesktopPilotMode:
            hostDelegate?.toggleDesktopPilotMode()

        case .exitDesktopPilotMode:
            hostDelegate?.exitDesktopPilotMode()

        case .exitVoiceMode:
            state.voiceModeActive = false
            state.voiceModeMuted = false
            state.voiceModePeekVisible = false
            state.voiceCaptureActive = false
            state.voiceModeSetupStatus = nil
            state.voiceModeErrorMessage = nil
            state.voiceModeNeedsMicPermission = false
            state.bumpModalInstanceEpoch()
            state.voiceModeSpring.target = 0.0
            state.voiceModePeekSpring.target = 0.0
            state.syncAmbientPillSpring()
            hostDelegate?.exitVoiceMode()
            if !popAndRestoreFocus() {
                state.clearKeyboardFocus()
            }
            if state.presentationMode == .osPlane && !state.isSummonedTarget {
                hostDelegate?.didDismissFloatingOverlay()
            }
            state.markDirty()

        case .openMicrophoneSettings:
            hostDelegate?.openMicrophoneSettings()
            state.markDirty()

        case .dismissAmbientDialogue:
            state.ambientDialogueOpen = false
            state.skyDeckFanned = false
            state.deckFanSpring.animate(to: 0.0)
            state.ambientPointerHovering = false
            state.syncAmbientPillSpring()
            hostDelegate?.didDismissFloatingOverlay()
            state.markDirty()

        case .voiceModeToggleMute:
            hostDelegate?.toggleVoiceModeMute()
            state.markDirty()

        case .voiceModeOrbTap:
            state.orbTapRecoilSpring.velocity = -3.4
            state.orbTapRecoilSpring.animate(to: 0.0)
            hostDelegate?.performCompanionHaptic()
            hostDelegate?.handleVoiceModeOrbTap()
            state.markDirty()

        case .tapCompanionOrb:
            handleTapCompanionOrb(atNormalizedOffset: nil)

        case .voiceModeToggleCaptions:
            state.voiceModeShowCaptions.toggle()
            state.markDirty()

        case .voiceModeTogglePeek:
            if !state.voiceModePeekVisible, state.pendingPeekOffer != nil {
                handle(action: .acceptPendingPeekOffer)
                if state.hasPeekableCompanionSlot {
                    state.voiceModePeekVisible = true
                    state.syncVoiceModePeekSpring()
                }
                state.markDirty()
            } else if state.hasPeekableCompanionSlot {
                state.voiceModePeekVisible.toggle()
                if !state.voiceModePeekVisible {
                    setFocus(.none)
                }
                state.syncVoiceModePeekSpring()
                state.markDirty()
            }

        case .voiceModeCyclePersona:
            let allPersonas: [VoiceReplyPersona] = [.ari, .jarvis, .alba, .marius]
            let idx = allPersonas.firstIndex(of: state.voiceReplyPersona) ?? 0
            state.voiceReplyPersona = allPersonas[(idx + 1) % allPersonas.count]
            state.currentPreferences.save(to: preferencesURL)
            state.onVoicePreferencesChanged?()
            state.composerStatusNote = "Voice: \(state.voiceReplyPersona.displayName)"
            state.composerStatusExpiry = state.elapsedTime + 2.0
            state.markDirty()

        case .triggerVoicePulse:
            let brief = state.composeVoicePulseBrief()
            state.voiceModeLastSpokenText = brief
            state.composerStatusNote = "Voice Pulse"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            state.onTriggerVoicePulse?(brief)
            state.markDirty()

        case .toggleSettings:
            if state.compactDrawerOpen {
                state.setCompactDrawerOpen(false)
            }
            toggleSettingsSheet()

        case .closeSettings:
            if state.companionSlots.contains(.settings) {
                closeSettingsSlot()
            }

        case .settingsSurfaceAction(let settingsAction):
            handleSettingsSurfaceAction(settingsAction)

        case .shutdownOSR:
            hostDelegate?.shutdownOSR()
            state.composerStatusNote = "Chromium OSR shut down (0 MB)"
            state.composerStatusExpiry = state.elapsedTime + 3.0
            state.markDirty()

        case .startResizeDivider(let which):
            setFocus(.none)
            state.activeResizeDivider = which
            hostDelegate?.startResizeDivider(which)
            state.markDirty()

        case .modalSheetAction(let action):
            if let host = hostDelegate {
                host.handleModalSheetAction(action)
            } else {
                // Pure-Core fallback for headless tests and non-AppKit hosts
                switch action {
                case .dismissSheet:
                    dismissActiveOverlay()
                case .selectNewSessionFolder(let idx):
                    state.newSessionSheet.selectFolder(at: idx)
                    state.markDirty()
                case .cycleNewSessionFolder(let delta):
                    state.newSessionSheet.cycleFolder(delta: delta)
                    state.markDirty()
                case .toggleNewSessionFolderBrowser:
                    state.newSessionSheet.toggleFolderBrowser()
                    state.markDirty()
                case .focusNewSessionFolderSearch:
                    focusSecondaryTextField(.newSessionFolderSearch)
                case .toggleNewSessionLocalBrowse:
                    if state.newSessionSheet.browsingLocalDisk {
                        state.newSessionSheet.browsingLocalDisk = false
                    } else {
                        let startDir = state.newSessionSheet.selectedFolder.isEmpty ? NSHomeDirectory() : state.newSessionSheet.selectedFolder
                        state.newSessionSheet.navigateLocalDirectory(startDir)
                    }
                    state.markDirty()
                case .navigateLocalDir(let path):
                    state.newSessionSheet.navigateLocalDirectory(path)
                    state.markDirty()
                case .selectLocalDirAsFolder(let path):
                    state.newSessionSheet.selectLocalDirectoryAsFolder(path)
                    state.markDirty()
                case .selectNewSessionBackend(let idx):
                    state.newSessionSheet.selectBackend(at: idx)
                    state.markDirty()
                case .selectNewSessionProfile(let name):
                    _ = state.newSessionSheet.selectProfile(named: name)
                    state.markDirty()
                case .refreshNewSessionOptions:
                    client?.fetchStartOptions()
                    client?.fetchQuota()
                case .openProfileLogin(let name, let backend):
                    let apiClient = self.client
                    let pinnedHostGen = apiClient?.currentHostSwitchGen
                    Task {
                        _ = await apiClient?.openProfileLogin(name: name, backend: backend, expectedHostGen: pinnedHostGen)
                    }
                case .copyProfileLoginCommand(let cmd):
                    hostDelegate?.copyToClipboard(cmd)
                case .selectNewSessionMode(let idx):
                    state.newSessionSheet.selectMode(at: idx)
                    state.markDirty()
                case .focusNewSessionPrompt:
                    focusSecondaryTextField(.newSessionPrompt)
                case .focusPairHostURL:
                    focusSecondaryTextField(.pairHostURL)
                case .focusPairCode:
                    focusSecondaryTextField(.pairHostCode)
                case .focusGoalObjective:
                    focusSecondaryTextField(.goalObjective)
                case .focusGoalCheckCommand:
                    focusSecondaryTextField(.goalCheckCommand)
                case .selectGoalTurnBudget(let idx):
                    state.goalLauncherSheet.selectTurnBudget(at: idx)
                    state.markDirty()
                case .selectGoalVerifyBackend(let idx):
                    state.goalLauncherSheet.selectVerifyBackend(at: idx)
                    state.markDirty()
                case .submitGoalLauncher:
                    submitGoalLauncherSheet()
                case .openNewSessionFromGoalLauncher:
                    openNewSessionSheet()
                case .submitNewSession, .submitPairCode:
                    break
                }
            }

        case .removePendingAttachment(let id):
            state.pendingAttachments.removeAll { $0.id == id }
            hostDelegate?.removePendingAttachment(id: id)
            state.markDirty()

        case .retryOutbox:
            retryOutbox()

        case .setPresentationMode(let mode):
            let summoning = (mode == .osPlane)
            state.setPresentationMode(mode, summoned: true)
            state.currentPreferences.save(to: preferencesURL)
            hostDelegate?.syncPresentationMode(summoning: summoning)

        case .toggleSpaceSummon:
            state.showOrbQuickMenu = false
            let willSummon = (state.presentationMode == .window) || !state.isSummonedTarget
            let prevMode = state.presentationMode
            state.toggleSpaceSummon()
            if prevMode != state.presentationMode {
                state.currentPreferences.save(to: preferencesURL)
            }
            hostDelegate?.syncPresentationMode(summoning: willSummon)

        case .toggleAmbientAutoTuck:
            state.ambientAutoTuck.toggle()
            state.syncAmbientPillSpring()
            state.currentPreferences.save(to: preferencesURL)
            state.markDirty()

        case .setAmbientOrbMode(let mode):
            state.ambientOrbMode = mode
            if mode != .autoTuck {
                state.ambientPointerHovering = false
            }
            state.syncAmbientPillSpring()
            state.currentPreferences.save(to: preferencesURL)
            state.markDirty()

        case .resetAmbientAnchor:
            state.resetAmbientAnchor()
            state.currentPreferences.save(to: preferencesURL)

        case .toggleCommandPalette:
            toggleCommandPalette()

        case .exitPaletteActionPanel:
            _ = exitCommandPaletteActionPanel()

        case .toggleSidebarSubtree(let rootId):
            if state.collapsedSidebarRootIds.contains(rootId) {
                state.collapsedSidebarRootIds.remove(rootId)
            } else {
                state.collapsedSidebarRootIds.insert(rootId)
            }
            state.markDirty()

        case .toggleSidebarArtifactsExpanded:
            state.sidebarArtifactsExpanded.toggle()
            state.markDirty()

        case .selectAppWindow(let windowID):
            if state.focusTarget == .composer {
                setFocus(.none)
            }
            state.appWindowFilterFocused = false
            openAppWindowSlotIfNeeded()
            state.selectedAppWindowID = windowID
            if let matched = state.availableAppWindows.first(where: { $0.windowID == windowID }) {
                state.capturedAppWindow = matched
            }
            state.onSelectAppWindow?(windowID)
            state.markDirty()

        case .refreshAppWindows:
            state.onRefreshAppWindows?()
            state.markDirty()

        case .requestScreenCapturePermission:
            state.onRequestScreenCapturePermission?()
            state.markDirty()

        case .focusCapturedApp:
            state.onFocusCapturedApp?()
            state.markDirty()

        case .clearSelectedAppWindow:
            state.selectedAppWindowID = nil
            state.capturedAppWindow = nil
            state.appWindowScrollY = 0
            state.onStopAppWindowCapture?()
            state.onRefreshAppWindows?()
            state.markDirty()

        case .snapCapturedAppWindowToChat:
            state.onSnapCapturedAppWindow?()
            state.markDirty()

        case .grantCapturedAppWindow:
            state.onGrantCapturedAppWindow?()
            state.markDirty()

        case .focusAppWindowFilter:
            setFocus(.none)
            state.appWindowFilterFocused = true
            hostDelegate?.makeWorkspaceFirstResponder()
            state.markDirty()

        case .clearAppWindowFilter:
            state.appWindowFilterQuery = ""
            state.appWindowScrollY = 0
            state.markDirty()

        case .revokeDesktopControl:
            state.clearDesktopGrantState()
            state.onRevokeDesktopControl?()
            state.markDirty()

        case .focusSlot(let idx):
            pauseFollowIfUserNavigated(reason: "focusSlot")
            if state.workQuickCaptureFocused {
                state.workQuickCaptureFocused = false
                state.markDirty()
            }
            if idx >= 0 && idx < state.companionSlots.count {
                state.activeFullscreenSlotIndex = idx
                state.markDirty()
            }

        case .selectOrchestrationNode(let nodeId):
            state.selectedOrchestrationNodeId = nodeId
            state.markDirty()

        case .selectOrchestrationEvent(let eventId):
            state.selectedOrchestrationEventId = eventId
            if let eid = eventId,
               let snap = state.orchestrationSnapshot ?? (state.demoMode ? WorkspaceState.demoOrchestrationSnapshot : nil),
               let ev = snap.events.first(where: { $0.id == eid }) {
                if let focus = ev.toSession ?? ev.fromSession {
                    state.selectedOrchestrationNodeId = focus
                }
            }
            state.markDirty()

        case .openOrchestrationThread(let sessionId):
            state.selectedOrchestrationNodeId = sessionId
            if state.activeSessionId != sessionId {
                handle(action: .selectSession(sessionId))
            } else {
                state.markDirty()
            }

        case .setOrchestrationReplayStep(let step):
            state.orchestrationReplayPlaying = false
            if let s = step, let snap = state.orchestrationSnapshot ?? (state.demoMode ? WorkspaceState.demoOrchestrationSnapshot : nil), !snap.events.isEmpty {
                let clamped = max(0, min(snap.events.count - 1, s))
                state.orchestrationReplayStep = clamped
                let ev = snap.events[clamped]
                if let focus = ev.toSession ?? ev.fromSession {
                    state.selectedOrchestrationNodeId = focus
                }
            } else {
                state.orchestrationReplayStep = nil
            }
            state.markDirty()

        case .toggleOrchestrationReplayPlay:
            guard let snap = state.orchestrationSnapshot ?? (state.demoMode ? WorkspaceState.demoOrchestrationSnapshot : nil), !snap.events.isEmpty else {
                break
            }
            if state.orchestrationReplayPlaying {
                state.orchestrationReplayPlaying = false
            } else {
                if state.orchestrationReplayStep == nil || (state.orchestrationReplayStep ?? 0) >= snap.events.count - 1 {
                    state.orchestrationReplayStep = 0
                    if let focus = snap.events[0].toSession ?? snap.events[0].fromSession {
                        state.selectedOrchestrationNodeId = focus
                    }
                }
                state.orchestrationReplayPlaying = true
                state.orchestrationReplayAdvanceAt = state.elapsedTime + 2.4
            }
            state.markDirty()

        case .orchestrationGoalAction(let goalId, let action, let expectedRevision):
            client?.performGoalAction(goalId: goalId, action: action, expectedRevision: expectedRevision)
            state.markDirty()

        case .closeOrchestrationSlot:
            pauseFollowIfUserNavigated(reason: "closeOrchestration")
            state.companionSlots.removeAll { $0 == .orchestration }
            state.orchestrationReplayPlaying = false
            if state.companionSlots.isEmpty && (state.expansionSpring.target > 0.5 || state.expansionSpring.position > 0.05) {
                state.setFullscreen(false)
            }
            state.activeFullscreenSlotIndex = max(0, min(state.activeFullscreenSlotIndex, max(0, state.companionSlots.count - 1)))
            state.markDirty()

        case .swiftuiSetMode(let mode):
            pauseFollowIfUserNavigated(reason: "swiftuiSetMode")
            let changed = (state.swiftuiPreviewMode != mode)
            if changed {
                if state.focusTarget == .swiftuiPreview {
                    state.focusTarget = .none
                }
                hostDelegate?.stopSwiftUIPreview()
                state.swiftuiPreviewMode = mode
                state.swiftuiPendingPackageBuildPreviewId = nil
                state.swiftuiScrollY = 0
            }
            if mode == .projectPreview, let sid = state.activeSessionId {
                client?.fetchSwiftUIPreviews(sessionId: sid)
            } else if mode == .simulator {
                hostDelegate?.refreshLocalSwiftUISimulators()
                if let client {
                    Task { _ = await client.fetchSimGrants() }
                }
            } else if mode == .macApp {
                refreshMacAppExecutableTargets()
            }
            state.markDirty()

        case .swiftuiApproveAndRun(let artifactId, let revision, let contentDigest):
            // Strictly bind approval to the exact artifact id, revision, and SHA-256 content digest that was reviewed.
            guard state.swiftuiPreviewMode == .artifact,
                  let art = state.activeSwiftUIArtifact,
                  art.id == artifactId,
                  art.revision == revision,
                  SwiftUISourceExtractor.contentDigest(art.content) == contentDigest else {
                state.markDirty()
                return
            }
            state.approvedSwiftUIRevisions[art.id] = WorkspaceState.ApprovedSwiftUIRevision(
                revision: revision,
                contentDigest: contentDigest
            )
            state.swiftuiShowSource = false
            hostDelegate?.runActiveSwiftUIPreview()
            state.markDirty()

        case .swiftuiRetryBuild(let runKey):
            guard state.expectedSwiftUIRunKey == runKey else {
                state.markDirty()
                return
            }
            if state.swiftuiPreviewMode == .projectPreview,
               let selId = state.selectedSwiftUIProjectPreviewId,
               let item = state.swiftuiProjectPreviews.first(where: { $0.id == selId }),
               state.isSwiftPMTargetApproved(for: item) {
                hostDelegate?.selectSwiftUIProjectPreview(selId, confirmedPackageBuild: true)
            } else if state.swiftuiPreviewMode != .projectPreview {
                hostDelegate?.runActiveSwiftUIPreview()
            }
            state.markDirty()

        case .swiftuiToggleShowSource:
            state.swiftuiShowSource.toggle()
            if state.swiftuiShowSource && state.focusTarget == .swiftuiPreview {
                state.focusTarget = .none
            }
            state.swiftuiScrollY = 0
            state.markDirty()

        case .swiftuiRefreshProjectPreviews:
            if let sid = state.activeSessionId {
                client?.fetchSwiftUIPreviews(sessionId: sid)
            }
            state.markDirty()

        case .swiftuiSelectProjectPreview(let previewId):
            guard let item = state.swiftuiProjectPreviews.first(where: { $0.id == previewId }) else {
                state.markDirty()
                return
            }
            state.selectedSwiftUIProjectPreviewId = previewId
            state.swiftuiPreviewMode = .projectPreview
            state.swiftuiScrollY = 0
            // Xcode schemes and SwiftPM targets require explicit human confirmation before building
            // (both locally on this Mac and remotely on the paired host Mac over Tailscale).
            if item.platformHint != .ios, item.requiresProjectBuildConfirmation, !state.isSwiftPMTargetApproved(for: item) {
                state.swiftuiPendingPackageBuildPreviewId = previewId
                hostDelegate?.stopSwiftUIPreview()
            } else {
                state.swiftuiPendingPackageBuildPreviewId = nil
                hostDelegate?.selectSwiftUIProjectPreview(previewId, confirmedPackageBuild: true)
            }
            state.markDirty()

        case .swiftuiConfirmPackageBuild(let previewId):
            guard state.selectedSwiftUIProjectPreviewId == previewId,
                  state.swiftuiPendingPackageBuildPreviewId == previewId,
                  let item = state.swiftuiProjectPreviews.first(where: { $0.id == previewId }) else {
                state.markDirty()
                return
            }
            if let key = state.projectBuildApprovalKey(for: item) {
                state.approvedSwiftPMPackageTargets.insert(key)
            }
            state.swiftuiPendingPackageBuildPreviewId = nil
            hostDelegate?.selectSwiftUIProjectPreview(previewId, confirmedPackageBuild: true)
            state.markDirty()

        case .swiftuiClearSelectedProjectPreview:
            state.selectedSwiftUIProjectPreviewId = nil
            state.swiftuiPendingPackageBuildPreviewId = nil
            if state.focusTarget == .swiftuiPreview {
                state.focusTarget = .none
            }
            hostDelegate?.stopSwiftUIPreview()
            state.markDirty()

        case .swiftuiRefreshSimulators:
            hostDelegate?.refreshLocalSwiftUISimulators()
            if let client {
                Task { _ = await client.fetchSimGrants() }
            }
            state.markDirty()

        case .swiftuiSelectSimulator(let udid):
            state.selectedSimulatorUDID = udid
            state.swiftuiPreviewMode = .simulator
            hostDelegate?.selectSwiftUISimulator(udid)
            if let client {
                Task { _ = await client.fetchSimGrants() }
            }
            state.markDirty()

        case .swiftuiClearSelectedSimulator:
            state.selectedSimulatorUDID = nil
            hostDelegate?.stopSwiftUIPreview()
            state.markDirty()

        case .swiftuiCaptureSimulatorScreenshot(let udid):
            hostDelegate?.captureSwiftUISimulatorScreenshot(udid)
            state.markDirty()

        case .swiftuiSimulatorButton(let name):
            hostDelegate?.sendSwiftUISimulatorButton(name)
            state.markDirty()

        case .swiftuiSimulatorToggleAppearance:
            let nextLight = !(state.simulatorAppearanceLight ?? state.lightModeTarget)
            state.simulatorAppearanceLight = nextLight
            hostDelegate?.setSwiftUISimulatorAppearance(lightMode: nextLight)
            state.markDirty()

        case .swiftuiGrantSimAccess(let sessionId, let udid):
            guard !sessionId.isEmpty, !udid.isEmpty else {
                state.markDirty()
                return
            }
            if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                Task {
                    _ = await client.grantSimAccess(
                        sessionId: sessionId,
                        udid: udid,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen
                    )
                }
            } else {
                let nowMs = Date().timeIntervalSince1970 * 1000.0
                let devName = state.swiftuiSimulators.first(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame })?.name
                let localGrant = SimGrantModel(
                    id: "local-grant-\(UUID().uuidString.prefix(8))",
                    sessionId: sessionId,
                    udid: udid,
                    deviceName: devName,
                    grantedBy: "human",
                    createdAt: nowMs,
                    expiresAt: nowMs + 900_000,
                    revokedAt: nil
                )
                state.simGrants.removeAll { $0.sessionId == sessionId && $0.udid.caseInsensitiveCompare(udid) == .orderedSame }
                state.simGrants.append(localGrant)
                state.composerStatusNote = "Agent granted Simulator access for 15m"
                state.composerStatusExpiry = state.elapsedTime + 2.8
            }
            state.markDirty()

        case .swiftuiRevokeSimGrant(let grantId):
            if let client {
                // Keep grant visible until host confirms DELETE 2xx (never falsely display revoked on network failure!)
                state.composerStatusNote = "Revoking Simulator access…"
                state.composerStatusExpiry = state.elapsedTime + 2.5
                let captured = client.snapshotRequestContextWithHostGen()
                Task {
                    _ = await client.revokeSimGrant(
                        grantId: grantId,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen
                    )
                }
            } else {
                state.simGrants.removeAll { $0.id == grantId }
                state.composerStatusNote = "Simulator access revoked"
                state.composerStatusExpiry = state.elapsedTime + 2.6
            }
            state.markDirty()

        case .swiftuiRefreshMacAppTargets:
            refreshMacAppExecutableTargets()
            state.markDirty()

        case .swiftuiSelectMacAppTarget(let targetId):
            if state.swiftpmExecutableTargets.contains(where: { $0.id == targetId }) {
                if state.selectedMacAppTargetId != targetId {
                    hostDelegate?.stopMacApp()
                    state.selectedMacAppTargetId = targetId
                    state.macAppBuildPhase = .idle
                    state.macAppRunningPID = nil
                    state.macAppStatusNote = ""
                    state.macAppBuildDiagnostics = []
                    state.macAppRawErrorOutput = ""
                }
            }
            state.markDirty()

        case .buildAndRunMacApp(let packageDir, let targetName):
            guard SwiftPMExecutableScanner.isValidTargetName(targetName) else {
                state.markDirty()
                return
            }
            // Fail closed: require exact membership in currently discovered local targets AND local loopback host.
            let host = state.hostURL.host?.lowercased() ?? ""
            let isLocalHost = (host == "localhost" || host == "127.0.0.1" || host == "::1")
            guard isLocalHost,
                  let match = state.swiftpmExecutableTargets.first(where: { $0.packageDir == packageDir && $0.name == targetName }) else {
                state.macAppBuildPhase = .error
                state.macAppStatusNote = isLocalHost ? "Target not found in active local workspace" : "Mac App runner is local-host only"
                state.triggerErrorWince()
                state.markDirty()
                return
            }
            state.selectedMacAppTargetId = match.id
            state.swiftuiPreviewMode = .macApp
            state.macAppBuildPhase = .compiling
            state.macAppRunningPID = nil
            state.macAppStatusNote = "Building \(targetName)…"
            state.macAppBuildDiagnostics = []
            state.macAppRawErrorOutput = ""
            hostDelegate?.buildAndRunMacApp(packageDir: packageDir, targetName: targetName)
            state.markDirty()

        case .stopMacApp:
            hostDelegate?.stopMacApp()
            state.macAppBuildPhase = .idle
            state.macAppRunningPID = nil
            state.macAppStatusNote = ""
            state.markDirty()

        case .swiftuiSendDiagnosticsToAgent:
            hostDelegate?.sendSwiftUIDiagnosticsToAgent()
            state.markDirty()

        case .setFlowDisplayMode(let mode):
            if state.flowDisplayMode != mode {
                state.flowDisplayMode = mode
                state.workQuickCaptureFocused = false
                state.workQuickCaptureOpen = false
                state.routineComposer.focusedField = nil
                state.activeNowTriageFlowItemId = nil
                state.activeWorkDetailId = nil
                state.workDetailFinishConfirmOpen = false
                if mode == .routines {
                    state.routinesScrollSpring.snap(to: 0)
                    state.routinesScrollY = 0
                    if let client {
                        Task { _ = await client.fetchRoutines() }
                    }
                } else {
                    state.flowScrollSpring.snap(to: 0)
                    state.flowScrollY = 0
                }
                if let snap = state.effectiveFlowSnapshot {
                    let ids = state.navigableFlowIds(in: snap)
                    if mode == .work && state.shouldRenderWorkSurface(in: snap) {
                        if let curW = state.selectedWorkId, ids.contains(curW) {
                            state.selectedFlowItemId = curW
                        } else {
                            state.selectedWorkId = ids.first
                            state.selectedFlowItemId = ids.first
                        }
                    } else if mode == .routines {
                        state.selectedRoutineId = state.nonDraftRoutines.first?.id
                    } else if let cur = state.selectedFlowItemId, ids.contains(cur) {
                        // Keep stable ID
                    } else {
                        state.selectedFlowItemId = ids.first
                    }
                } else if mode == .routines {
                    state.selectedRoutineId = state.nonDraftRoutines.first?.id
                }
                state.markDirty()
            } else if state.activeNowTriageFlowItemId != nil || state.activeWorkDetailId != nil {
                state.activeNowTriageFlowItemId = nil
                state.activeWorkDetailId = nil
                state.workDetailFinishConfirmOpen = false
                state.markDirty()
            }

        case .selectFlowItem(let itemId):
            state.selectedFlowItemId = itemId
            state.markDirty()

        case .snoozeFlowItem(let itemId, let revision, let durationMs):
            state.recentlyActedFlowItemIds.insert(itemId)
            optimisticallySnoozeFlowItem(itemId: itemId, durationMs: durationMs)
            state.composerStatusNote = "Snoozed for 15m"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            state.markDirty()
            if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                Task {
                    _ = await client.snoozeFlowItem(
                        itemId: itemId,
                        revision: revision,
                        durationMs: durationMs,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen
                    )
                }
            }

        case .unsnoozeFlowItem(let itemId):
            optimisticallyUnsnoozeFlowItem(itemId: itemId)
            state.markDirty()
            if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                Task {
                    _ = await client.unsnoozeFlowItem(
                        itemId: itemId,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen
                    )
                }
            }

        case .peekFlowProof(let proof):
            pauseFollowIfUserNavigated(reason: "peekFlowProof")
            peekFlowProof(proof)

        case .selectDecisionOption(let artifactId, let optionId):
            state.selectedDecisionOptions[artifactId] = optionId
            state.markDirty()

        case .submitDecisionChoice(let artifactId, let optionId, let expectedRevision):
            state.recentlyActedFlowItemIds.insert("dec:\(artifactId)")
            state.selectedDecisionOptions["\(artifactId)#\(expectedRevision)"] = optionId
            if client == nil || (state.demoMode && !state.connected) {
                optimisticallyResolveDecision(artifactId: artifactId, optionId: optionId)
                state.composerStatusNote = "Choice confirmed"
                state.composerStatusExpiry = state.elapsedTime + 2.2
                state.markDirty()
            } else if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                let targetState = state
                Task { [weak targetState] in
                    let ok = await client.submitDecisionChoice(
                        artifactId: artifactId,
                        optionId: optionId,
                        expectedRevision: expectedRevision,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen
                    )
                    if ok {
                        DispatchQueue.main.async {
                            guard let targetState else { return }
                            targetState.composerStatusNote = "Choice confirmed"
                            targetState.composerStatusExpiry = targetState.elapsedTime + 2.2
                            targetState.markDirty()
                        }
                    }
                }
            }

        case .peekComparisonArtifact(let artifactId):
            pauseFollowIfUserNavigated(reason: "peekComparisonArtifact")
            let kind = state.resolvedSpaceArtifact(id: artifactId)?.kind
            let proof = FlowProofRefModel(
                kind: .artifact,
                label: "Comparison",
                sessionId: activeSessionId ?? "",
                artifactId: artifactId,
                artifactKind: kind
            )
            peekFlowProof(proof)

        case .acceptPendingPeekOffer:
            pauseFollowIfUserNavigated(reason: "acceptPeekOffer")
            guard let offer = state.pendingPeekOffer else { return }
            state.pendingPeekOffer = nil
            let normalizedOfferKind = offer.kind.lowercased()
            if normalizedOfferKind == "diffs" {
                openProofSlotBesideFlow(.diffs)
                if let sid = activeSessionId {
                    client?.fetchChanges(sessionId: sid)
                }
                state.markDirty()
            } else if normalizedOfferKind == "simulator" {
                state.swiftuiPreviewMode = .simulator
                openProofSlotBesideFlow(.swiftui)
                hostDelegate?.refreshLocalSwiftUISimulators()
                state.markDirty()
            } else if normalizedOfferKind == "macapp" {
                state.swiftuiPreviewMode = .macApp
                openProofSlotBesideFlow(.swiftui)
                state.markDirty()
            } else if normalizedOfferKind == "swiftui" && offer.artifactId.isEmpty {
                if state.swiftuiPreviewMode == .macApp || state.swiftuiPreviewMode == .simulator {
                    state.swiftuiPreviewMode = .projectPreview
                }
                openProofSlotBesideFlow(.swiftui)
                state.markDirty()
            } else if state.companionSlots.contains(.flow) {
                let proof = FlowProofRefModel(
                    kind: offer.kind == "swiftui" ? .swiftui : .artifact,
                    label: offer.title,
                    sessionId: activeSessionId ?? "",
                    artifactId: offer.artifactId,
                    artifactKind: offer.kind
                )
                peekFlowProof(proof)
            } else {
                let hadAppWindow = state.hasAppWindowSlotOpen
                state.selectArtifact(offer.artifactId)
                if hadAppWindow && !state.hasAppWindowSlotOpen {
                    state.selectedAppWindowID = nil
                    state.capturedAppWindow = nil
                    state.onStopAppWindowCapture?()
                }
                hostDelegate?.syncOSRLifecycle()
                state.markDirty()
            }

        case .dismissPendingPeekOffer:
            state.pendingPeekOffer = nil
            state.markDirty()

        case .closeFlowSlot:
            pauseFollowIfUserNavigated(reason: "closeFlow")
            closeFlowSlot()

        case .toggleFlowShowSnoozed:
            state.flowShowSnoozed.toggle()
            state.markDirty()

        case .toggleFlowCatchUp:
            state.flowCatchUpExpanded.toggle()
            state.markDirty()

        case .speakFlowCatchUp:
            // Speak strictly from trusted host-owned counts & templates (never untrusted agent titles),
            // and pin the spoken brief's 1-based ordinal -> workId mapping for follow-up voice navigation.
            let snap = state.effectiveFlowSnapshot
            pinSpokenWorkBriefOrdinals(from: snap)
            let brief = Self.composeTrustedSpokenCatchUpBrief(snapshot: snap)
            state.voiceModeLastSpokenText = brief
            state.composerStatusNote = "Speaking brief"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            if let speak = state.onSpeakVoicePulse {
                speak(brief)
            } else {
                state.onTriggerVoicePulse?(brief)
            }
            state.markDirty()

        case .selectFlowProjectFilter(let project):
            state.flowSelectedProjectFilter = project
            state.flowScrollSpring.snap(to: 0)
            state.flowScrollY = 0
            if let snap = state.effectiveFlowSnapshot, state.flowDisplayMode == .overview {
                let ids = state.navigableFlowIds(in: snap)
                if let cur = state.selectedFlowItemId, ids.contains(cur) {
                    // Keep stable ID within filtered view
                } else {
                    state.selectedFlowItemId = ids.first
                }
            }
            state.markDirty()

        case .launchFlowBlindAudit(let sessionId, let sourceBackend):
            guard !sessionId.isEmpty,
                  !state.blindAuditLaunchingSessionIds.contains(sessionId) else {
                return
            }
            if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                state.blindAuditLaunchingSessionIds.insert(sessionId)
                state.markDirty()
                Task {
                    _ = await client.launchBlindAudit(
                        sessionId: sessionId,
                        sourceBackend: sourceBackend,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen
                    )
                }
            } else {
                let targetLabel = SuperspaceClient.displayAuditBackendLabel(
                    SuperspaceClient.contrastingAuditBackend(for: sourceBackend)
                )
                state.composerStatusNote = "Blind audit with \(targetLabel) requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .resumeFlowGoal(let goalId, let expectedRevision):
            guard !goalId.isEmpty,
                  state.goalActionInFlightIds.isEmpty,
                  state.elapsedTime >= state.flowGoalActionCooldownUntil else { return }
            guard let client else {
                state.composerStatusNote = "Resume Goal requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
                return
            }
            let pinnedHostGen = client.currentHostSwitchGen
            let targetState = state
            state.goalActionInFlightIds.insert(goalId)
            state.markDirty()
            Task { [weak targetState] in
                let res = await client.resumeGoal(goalId: goalId, expectedRevision: expectedRevision, expectedHostGen: pinnedHostGen)
                DispatchQueue.main.async {
                    guard let targetState else { return }
                    targetState.goalActionInFlightIds.remove(goalId)
                    targetState.flowGoalActionCooldownUntil = targetState.elapsedTime + 0.35
                    guard client.currentHostSwitchGen == pinnedHostGen else { return }
                    targetState.composerStatusNote = res.message
                    targetState.composerStatusExpiry = targetState.elapsedTime + 2.8
                    targetState.markDirty()
                }
            }

        case .continueFlowGoal(let goalId, let addTurns, let expectedRevision, let shouldChainResume):
            guard !goalId.isEmpty,
                  addTurns > 0,
                  state.goalActionInFlightIds.isEmpty,
                  state.elapsedTime >= state.flowGoalActionCooldownUntil else { return }
            guard let client else {
                state.composerStatusNote = "Continue +\(addTurns) requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
                return
            }
            let pinnedHostGen = client.currentHostSwitchGen
            let targetState = state
            state.goalActionInFlightIds.insert(goalId)
            state.markDirty()
            Task { [weak targetState] in
                let res = await client.continueGoalWithExtraTurns(
                    goalId: goalId,
                    addTurns: addTurns,
                    expectedRevision: expectedRevision,
                    shouldChainResume: shouldChainResume,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let targetState else { return }
                    targetState.goalActionInFlightIds.remove(goalId)
                    targetState.flowGoalActionCooldownUntil = targetState.elapsedTime + 0.35
                    guard client.currentHostSwitchGen == pinnedHostGen else { return }
                    targetState.composerStatusNote = res.message
                    targetState.composerStatusExpiry = targetState.elapsedTime + 3.0
                    targetState.markDirty()
                }
            }

        case .stopFlowGoal(let goalId, let expectedRevision):
            guard !goalId.isEmpty,
                  state.goalActionInFlightIds.isEmpty,
                  state.elapsedTime >= state.flowGoalActionCooldownUntil else { return }
            guard let client else {
                state.composerStatusNote = "Stop Goal requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
                return
            }
            let pinnedHostGen = client.currentHostSwitchGen
            let targetState = state
            state.goalActionInFlightIds.insert(goalId)
            state.markDirty()
            Task { [weak targetState] in
                let res = await client.stopGoal(goalId: goalId, expectedRevision: expectedRevision, expectedHostGen: pinnedHostGen)
                DispatchQueue.main.async {
                    guard let targetState else { return }
                    targetState.goalActionInFlightIds.remove(goalId)
                    targetState.flowGoalActionCooldownUntil = targetState.elapsedTime + 0.35
                    guard client.currentHostSwitchGen == pinnedHostGen else { return }
                    targetState.composerStatusNote = res.message
                    targetState.composerStatusExpiry = targetState.elapsedTime + 2.8
                    targetState.markDirty()
                }
            }

        case .openFlowGoalDiffs(let sid):
            guard !sid.isEmpty else { return }
            if state.activeSessionId != sid {
                selectSessionInternal(sid, dismissStandalonePostures: true)
            } else if state.companionSlots.contains(.flow) {
                closeFlowSlot()
            }
            if !state.companionSlots.contains(.diffs) {
                handle(action: .toggleSlot(.diffs))
            } else {
                if let idx = state.companionSlots.firstIndex(of: .diffs) {
                    state.activeFullscreenSlotIndex = idx
                }
                client?.fetchChanges(sessionId: sid)
                state.markDirty()
            }

        case .openFlowGoalConstellation(let sid):
            guard !sid.isEmpty else { return }
            if state.activeSessionId != sid {
                selectSessionInternal(sid, dismissStandalonePostures: true)
            } else if state.companionSlots.contains(.flow) {
                closeFlowSlot()
            }
            if !state.companionSlots.contains(.orchestration) {
                handle(action: .toggleSlot(.orchestration))
            } else {
                if let idx = state.companionSlots.firstIndex(of: .orchestration) {
                    state.activeFullscreenSlotIndex = idx
                }
                client?.fetchOrchestration(sessionId: sid)
                state.markDirty()
            }

        case .voiceModeOpenFlowItem(let sessionId, let itemId):
            handle(action: .exitVoiceMode)
            if !sessionId.isEmpty {
                handle(action: .selectSession(sessionId))
            }
            if !itemId.isEmpty {
                state.selectedFlowItemId = itemId
                if let snap = state.effectiveFlowSnapshot,
                   snap.decisions.contains(where: { $0.id == itemId }) {
                    state.flowDisplayMode = .focus
                    if !state.companionSlots.contains(.flow) {
                        state.toggleCompanionSlot(.flow)
                        hostDelegate?.syncOSRLifecycle()
                        hostDelegate?.syncTerminalLifecycle()
                    }
                }
            }
            state.markDirty()

        case .voiceModeNextFlowItem:
            let eligible = VoiceModeView.eligibleCompanionDecisions(state: state)
            guard eligible.count > 1 else { return }
            let currentId = state.currentFocusedFlowItem?.id ?? state.selectedFlowItemId
            let curIdx = currentId.flatMap { id in eligible.firstIndex(where: { $0.id == id }) } ?? 0
            let nextIdx = (curIdx + 1) % eligible.count
            state.selectedFlowItemId = eligible[nextIdx].id
            state.markDirty()

        case .toggleFollowProof:
            state.followProofEnabled.toggle()
            state.lastFollowedProofKey = nil
            state.composerStatusNote = state.followProofEnabled ? "Follow on" : "Follow off"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            state.markDirty()

        case .toggleOrbQuickMenu:
            if !state.voiceModeActive
                && !state.newSessionSheet.isOpen
                && !state.pairHostSheet.isOpen
                && !state.goalLauncherSheet.isOpen
                && !commandPalette.isOpen {
                if !state.showOrbQuickMenu {
                    pushFocusRestorationPoint()
                    hostDelegate?.discardIMEIfNeeded()
                    state.clearKeyboardFocus()
                    state.bumpModalInstanceEpoch()
                    state.showOrbQuickMenu = true
                } else {
                    state.showOrbQuickMenu = false
                    state.bumpModalInstanceEpoch()
                    state.clearKeyboardFocus()
                    _ = popAndRestoreFocus()
                }
                state.markDirty()
            }

        case .dismissOrbQuickMenu:
            if state.showOrbQuickMenu {
                state.showOrbQuickMenu = false
                state.bumpModalInstanceEpoch()
                state.clearKeyboardFocus()
                _ = popAndRestoreFocus()
                state.markDirty()
            }

        case .cycleOrbVesselFinish:
            let all = LivingOrbVesselFinish.allCases
            let idx = all.firstIndex(of: state.companionVesselFinish) ?? 0
            let next = all[(idx + 1) % all.count]
            state.setCompanionVesselFinish(next)
            state.currentPreferences.save(to: preferencesURL)
            state.composerStatusNote = "Vessel · \(next.label)"
            state.composerStatusExpiry = state.elapsedTime + 2.0
            state.markDirty()

        case .openCompanionSettings:
            state.showOrbQuickMenu = false
            executePaletteCommand(.openSettingsCategory(.companion))

        case .openWorkspaceFile(let path):
            openWorkspaceFileImpl(path: path, jumpToLine: nil)

        case .openWorkspaceFileAtLine(let path, let line):
            openWorkspaceFileImpl(path: path, jumpToLine: max(1, line))

        case .askAgentFileViewer(let startLine, let endLine):
            // Strictly draft-only: stages bounded fenced Markdown excerpt (<= 80 lines, <= 4,000 chars)
            // into `state.composerEditor` and focuses `.composer` — NEVER auto-sends!
            guard let preview = state.filePreview,
                  preview.error == nil,
                  preview.isInlineTextKind,
                  !preview.lines.isEmpty else {
                return
            }
            let draft = FileViewerView.formatAskAgentExcerpt(
                filePath: preview.path,
                language: preview.language,
                lines: preview.lines,
                startLine: startLine,
                endLine: endLine
            )
            state.composerEditor.setText(draft, selectEnd: true, recordUndo: true)
            state.composerContainsRepoCode = true
            setFocus(.composer)
            state.markDirty()

        case .closeFileViewer:
            pauseFollowIfUserNavigated(reason: "closeFileViewer")
            let hadWeb = state.hasWebSlotOpen
            state.companionSlots.removeAll { $0 == .fileViewer }
            if state.companionSlots.isEmpty && (state.expansionSpring.target > 0.5 || state.expansionSpring.position > 0.05) {
                state.expansionSpring.animate(to: 0.0)
            }
            state.activeFullscreenSlotIndex = max(0, min(state.activeFullscreenSlotIndex, max(0, state.companionSlots.count - 1)))
            if hadWeb != state.hasWebSlotOpen {
                state.onWebContentChanged?()
            }
            hostDelegate?.syncOSRLifecycle()
            hostDelegate?.syncTerminalLifecycle()
            state.markDirty()

        case .openDocumentReviewFeedback(let artifactId, let revision):
            let key = "\(artifactId)#\(revision)"
            if state.documentReviewFeedbackOpenForKey == key {
                state.documentReviewFeedbackOpenForKey = nil
                state.bumpModalInstanceEpoch()
                state.documentReviewNoteEditor.reset(text: "")
                if state.focusTarget == .documentReviewNote {
                    setFocus(.none)
                }
                _ = popAndRestoreFocus()
            } else {
                pushFocusRestorationPoint()
                state.documentReviewFeedbackOpenForKey = key
                state.bumpModalInstanceEpoch()
                state.documentReviewNoteEditor.reset(text: "")
                setFocus(.documentReviewNote)
                if state.artifactMaxScrollY > 0 {
                    state.artifactScrollY = state.artifactMaxScrollY
                    state.artifactScrollSpring.animate(to: state.artifactMaxScrollY)
                }
            }
            state.markDirty()

        case .cancelDocumentReviewFeedback:
            state.documentReviewFeedbackOpenForKey = nil
            state.bumpModalInstanceEpoch()
            state.documentReviewNoteEditor.reset(text: "")
            if state.focusTarget == .documentReviewNote {
                setFocus(.none)
            }
            _ = popAndRestoreFocus()
            state.markDirty()

        case .focusDocumentReviewNote:
            setFocus(.documentReviewNote)

        case .submitDocumentReview(let artifactId, let action, let expectedRevision):
            guard state.documentReviewSubmittingKey == nil else { return }
            let normalizedAction = (action == "request_changes" || action == "changes_requested")
                ? "changes_requested"
                : "approve"
            // Verify artifact is still active and at expectedRevision when present in current snapshot
            if let currentArt = state.spaceArtifacts.first(where: { $0.id == artifactId }),
               currentArt.reviewState == "withdrawn" || currentArt.revision != expectedRevision {
                if state.documentReviewFeedbackOpenForKey == "\(artifactId)#\(expectedRevision)" {
                    state.documentReviewFeedbackOpenForKey = nil
                    if state.focusTarget == .documentReviewNote {
                        setFocus(.none)
                    }
                }
                state.composerStatusNote = (currentArt.reviewState == "withdrawn")
                    ? "Document withdrawn"
                    : "Document updated — refreshing"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
                return
            }
            let noteText: String? = (normalizedAction == "changes_requested")
                ? state.documentReviewNoteEditor.text.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            if normalizedAction == "changes_requested" && (noteText?.isEmpty != false) {
                state.composerStatusNote = "Add a brief note describing the requested changes"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                setFocus(.documentReviewNote)
                state.markDirty()
                return
            }
            if let noteText, noteText.utf16.count > SuperspaceClient.maxDocumentReviewNoteUTF16 {
                state.composerStatusNote = "Feedback exceeds 2,000 characters (\(noteText.utf16.count)/2,000)"
                state.composerStatusExpiry = state.elapsedTime + 3.2
                setFocus(.documentReviewNote)
                state.markDirty()
                return
            }
            if state.focusTarget == .documentReviewNote {
                setFocus(.none)
            }
            if let client {
                Task {
                    _ = await client.submitDocumentReview(
                        artifactId: artifactId,
                        action: normalizedAction,
                        note: noteText,
                        expectedRevision: expectedRevision
                    )
                }
            } else {
                if state.documentReviewFeedbackOpenForKey == "\(artifactId)#\(expectedRevision)" {
                    state.documentReviewFeedbackOpenForKey = nil
                    state.documentReviewNoteEditor.setText("", selectEnd: true, recordUndo: false)
                }
                state.composerStatusNote = (normalizedAction == "approve")
                    ? "Review requires live host"
                    : "Feedback requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .retryDocumentReviewDelivery(let artifactId, let revision):
            // Revalidate against the live artifact snapshot before dispatching any retry so an older
            // pending banner can never re-apply a stale action onto a newer revision.
            let currentArt = state.spaceArtifacts.first(where: { $0.id == artifactId })
            if let currentArt,
               currentArt.reviewState == "withdrawn" || currentArt.revision != revision || !currentArt.reviewPendingDelivery {
                if state.documentReviewRetryBanner?.artifactId == artifactId {
                    state.documentReviewRetryBanner = nil
                }
                state.composerStatusNote = "Document updated — refresh to review"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
                return
            }
            let retryAction: String
            let retryNote: String?
            let retryClientId: String?
            if let banner = state.documentReviewRetryBanner,
               banner.artifactId == artifactId,
               banner.revision == revision,
               (currentArt?.reviewClientId == nil || currentArt?.reviewClientId == banner.clientId) {
                retryAction = banner.action
                retryNote = banner.note
                retryClientId = banner.clientId
            } else if let currentArt,
                      currentArt.revision == revision,
                      currentArt.reviewPendingDelivery,
                      let cid = currentArt.reviewClientId, !cid.isEmpty {
                retryAction = (currentArt.reviewState == "changes_requested") ? "changes_requested" : "approve"
                retryNote = currentArt.reviewNote
                retryClientId = cid
            } else {
                if state.documentReviewRetryBanner?.artifactId == artifactId {
                    state.documentReviewRetryBanner = nil
                    state.markDirty()
                }
                return
            }
            if let client {
                Task {
                    _ = await client.submitDocumentReview(
                        artifactId: artifactId,
                        action: retryAction,
                        note: retryNote,
                        expectedRevision: revision,
                        retryClientId: retryClientId
                    )
                }
            }

        case .setWebPreviewViewportMode(let mode):
            guard state.webPreviewViewportMode != mode else { return }
            state.webPreviewViewportMode = mode
            state.composerStatusNote = "Preview · \(mode.label)"
            state.composerStatusExpiry = state.elapsedTime + 2.0
            state.markDirty()
            hostDelegate?.syncOSRLifecycle()

        case .snapWebPreviewToChat:
            state.onSnapWebPreviewToChat?()

        case .snapSwiftUIPreviewToChat:
            state.onSnapSwiftUIPreviewToChat?()

        case .openReviewForwardPanel:
            guard let active = state.activeSession,
                  let reviewOf = active.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !reviewOf.isEmpty,
                  state.livePhase != "working",
                  state.livePhase != "starting" else {
                return
            }
            state.reviewForwardOpen = true
            state.reviewForwardOpenedAt = state.elapsedTime
            state.reviewForwardError = nil
            state.reviewForwardInfoStale = false
            state.reviewForwardAllowStale = false
            if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                let infoGen = client.beginReviewForwardInfoFetch()
                state.reviewForwardLoading = true
                state.markDirty()
                Task {
                    _ = await client.fetchReviewForwardInfo(
                        sessionId: active.id,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen,
                        capturedGen: infoGen,
                        preserveError: false
                    )
                }
            } else {
                state.markDirty()
            }

        case .closeReviewForwardPanel:
            guard !state.reviewForwardSending else { return }
            client?.invalidateReviewForwardGenerations()
            state.reviewForwardOpen = false
            state.reviewForwardLoading = false
            state.reviewForwardInfoStale = false
            state.reviewForwardAllowStale = false
            state.reviewForwardError = nil
            state.markDirty()

        case .refreshReviewForwardInfo:
            guard !state.reviewForwardLoading,
                  !state.reviewForwardSending,
                  state.reviewForwardUpdatingFindingId == nil,
                  let active = state.activeSession,
                  let reviewOf = active.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !reviewOf.isEmpty else {
                return
            }
            if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                let infoGen = client.beginReviewForwardInfoFetch()
                state.reviewForwardLoading = true
                state.reviewForwardError = nil
                state.markDirty()
                Task {
                    _ = await client.fetchReviewForwardInfo(
                        sessionId: active.id,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen,
                        capturedGen: infoGen,
                        preserveError: false
                    )
                }
            } else {
                state.markDirty()
            }

        case .toggleReviewFindingSelected(let findingId):
            guard !state.reviewForwardSending,
                  state.reviewForwardUpdatingFindingId == nil,
                  let info = state.reviewForwardInfo,
                  let finding = info.findings.first(where: { $0.id == findingId }),
                  finding.state != "dismissed" else { return }
            if state.reviewForwardSelectedFindingIds.contains(findingId) {
                state.reviewForwardSelectedFindingIds.remove(findingId)
            } else {
                state.reviewForwardSelectedFindingIds.insert(findingId)
            }
            state.markDirty()

        case .toggleReviewFindingExpanded(let findingId):
            if state.reviewForwardExpandedFindingIds.contains(findingId) {
                state.reviewForwardExpandedFindingIds.remove(findingId)
            } else {
                state.reviewForwardExpandedFindingIds.insert(findingId)
            }
            state.markDirty()

        case .toggleReviewSelectAll:
            guard !state.reviewForwardSending, let info = state.reviewForwardInfo else { return }
            let activeIds = Set(info.activeFindings.map(\.id))
            if !activeIds.isEmpty && activeIds.isSubset(of: state.reviewForwardSelectedFindingIds) {
                state.reviewForwardSelectedFindingIds.removeAll()
            } else {
                state.reviewForwardSelectedFindingIds = activeIds
            }
            state.markDirty()

        case .toggleReviewAllowStale:
            guard !state.reviewForwardSending, let info = state.reviewForwardInfo, info.stale else { return }
            state.reviewForwardAllowStale.toggle()
            state.markDirty()

        case .toggleReviewShowDismissed:
            state.reviewForwardShowDismissed.toggle()
            state.markDirty()

        case .setReviewFindingState(let findingId, let newState):
            guard !state.reviewForwardSending,
                  state.reviewForwardUpdatingFindingId == nil,
                  let active = state.activeSession else { return }
            _ = state.bumpReviewInfoFetchSeq(invalidatingLoading: true)
            if newState == "dismissed" {
                state.reviewForwardSelectedFindingIds.remove(findingId)
            }
            if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                state.reviewForwardUpdatingFindingId = findingId
                state.reviewForwardError = nil
                state.markDirty()
                Task {
                    _ = await client.updateReviewFindingState(
                        sessionId: active.id,
                        findingId: findingId,
                        newState: newState,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen
                    )
                }
            } else if var info = state.reviewForwardInfo,
                      let idx = info.findings.firstIndex(where: { $0.id == findingId }) {
                info.findings[idx].state = newState
                state.reviewForwardInfo = info
                state.markDirty()
            }

        case .confirmReviewFixSelected(let expectedSessionId, let expectedTargetId, let findingIds, let expectedAllowResume, let expectedAllowStale):
            guard (state.elapsedTime - state.reviewForwardOpenedAt) >= 0.35 || state.reviewForwardOpenedAt < 0 else {
                return
            }
            guard state.reviewForwardOpen,
                  !state.reviewForwardLoading,
                  !state.reviewForwardSending,
                  !state.reviewForwardInfoStale,
                  state.reviewForwardUpdatingFindingId == nil,
                  !findingIds.isEmpty,
                  let active = state.activeSession,
                  active.id == expectedSessionId,
                  let info = state.reviewForwardInfo,
                  info.sessionId == expectedSessionId,
                  info.reviewOf == expectedTargetId,
                  info.needsResume == expectedAllowResume,
                  info.blockedReason == nil else {
                return
            }
            let effectiveAllowStale = info.effectiveAllowStale(state.reviewForwardAllowStale)
            guard effectiveAllowStale == expectedAllowStale,
                  (!info.stale || effectiveAllowStale) else {
                return
            }
            if let client {
                _ = state.bumpReviewInfoFetchSeq()
                let staleKey = effectiveAllowStale
                    ? "stale:\(info.currentDiffDigest ?? ""):\(info.currentHeadOid ?? "")"
                    : "fresh"
                let opKey = "fix:\(expectedSessionId):\(expectedTargetId):\(findingIds.sorted().joined(separator: ",")):\(staleKey)"
                let stableClientId: String = {
                    if let existing = state.reviewForwardClientIdByOpKey[opKey], !existing.isEmpty {
                        return existing
                    }
                    let fresh = SuperspaceClient.makeForwardReviewClientId()
                    state.reviewForwardClientIdByOpKey[opKey] = fresh
                    return fresh
                }()
                let captured = client.snapshotRequestContextWithHostGen()
                let sendGen = client.beginReviewForwardSend()
                state.reviewForwardSending = true
                state.reviewForwardError = nil
                state.markDirty()
                Task {
                    _ = await client.submitFixSelectedFindings(
                        sessionId: active.id,
                        info: info,
                        findingIds: findingIds,
                        allowStale: effectiveAllowStale,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen,
                        capturedSendGen: sendGen,
                        clientId: stableClientId
                    )
                }
            } else {
                state.reviewForwardError = "Sending selected findings requires a live host connection."
                state.markDirty()
            }

        case .confirmReviewForward(let expectedSessionId, let expectedTargetId, let expectedDigest, let expectedAllowResume):
            // Guard against accidental double-click immediately after opening the Step-2 panel
            // AND strictly verify that every preview-bound field still matches the live authoritative info.
            guard (state.elapsedTime - state.reviewForwardOpenedAt) >= 0.35 || state.reviewForwardOpenedAt < 0 else {
                return
            }
            guard state.reviewForwardOpen,
                  !state.reviewForwardLoading,
                  !state.reviewForwardSending,
                  !state.reviewForwardInfoStale,
                  let active = state.activeSession,
                  active.id == expectedSessionId,
                  let info = state.reviewForwardInfo,
                  info.sessionId == expectedSessionId,
                  info.reviewOf == expectedTargetId,
                  info.replyDigest == expectedDigest,
                  info.needsResume == expectedAllowResume,
                  info.blockedReason == nil,
                  !expectedDigest.isEmpty else {
                return
            }
            let effectiveAllowStale = info.effectiveAllowStale(state.reviewForwardAllowStale)
            guard !info.stale || effectiveAllowStale else {
                return
            }
            if let client {
                _ = state.bumpReviewInfoFetchSeq()
                let opKey = SuperspaceClient.forwardReviewOperationKey(
                    sessionId: expectedSessionId,
                    targetId: expectedTargetId,
                    replyDigest: expectedDigest,
                    info: info,
                    allowStale: effectiveAllowStale
                )
                let stableClientId: String = {
                    if let existing = state.reviewForwardClientIdByOpKey[opKey], !existing.isEmpty {
                        return existing
                    }
                    let fresh = SuperspaceClient.makeForwardReviewClientId()
                    state.reviewForwardClientIdByOpKey[opKey] = fresh
                    return fresh
                }()
                let captured = client.snapshotRequestContextWithHostGen()
                let sendGen = client.beginReviewForwardSend()
                state.reviewForwardSending = true
                state.reviewForwardError = nil
                state.markDirty()
                Task {
                    _ = await client.submitForwardReview(
                        sessionId: active.id,
                        info: info,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen,
                        capturedSendGen: sendGen,
                        clientId: stableClientId,
                        allowStale: effectiveAllowStale
                    )
                }
            } else {
                state.reviewForwardError = "Forwarding findings requires a live host connection."
                state.markDirty()
            }

        case .launchCouncil(let sessionId):
            // Require an active, known, non-auditor session (fail closed on unknown or stale IDs).
            guard !sessionId.isEmpty,
                  state.activeSessionId == sessionId,
                  let known = state.sessions.first(where: { $0.id == sessionId }),
                  (known.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false),
                  !state.councilLaunchingSessionIds.contains(sessionId) else {
                return
            }
            if let client {
                let captured = client.snapshotRequestContextWithHostGen()
                guard client.tryReserveCouncilLaunch(sessionId: sessionId) else { return }
                state.councilLaunchingSessionIds.insert(sessionId)
                state.markDirty()
                Task {
                    _ = await client.launchCouncil(
                        sessionId: sessionId,
                        capturedContext: captured.context,
                        capturedHostGen: captured.hostGen,
                        alreadyReserved: true
                    )
                }
            } else {
                state.composerStatusNote = "Cross-model council requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .toggleReviewLinePin(let sessionId, let source, let path, let lineSide, let lineNumber, let snippet):
            guard !sessionId.isEmpty, state.activeReviewPinSessionKey == sessionId else { return }
            let res = state.toggleReviewPin(
                source: source,
                path: path,
                lineSide: lineSide,
                lineNumber: lineNumber,
                snippet: snippet
            )
            if res == .capacityReached {
                state.composerStatusNote = "Pin limit reached (\(ReviewPinModel.maxPinsPerSession) lines)"
                state.composerStatusExpiry = state.elapsedTime + 2.5
            }
            state.markDirty()

        case .insertReviewPinsToDraft:
            // Strictly draft-only: stages formatted Markdown review references into composer
            // and focuses `.composer` — NEVER auto-sends! Retains any pins omitted by the 4,000-char cap.
            let pins = state.currentReviewPins
            guard !pins.isEmpty else { return }
            let formatted = ReviewPinModel.formatDraftWithCount(pins: pins)
            guard formatted.insertedCount > 0, !formatted.draft.isEmpty else { return }
            let existing = state.composerEditor.text
            let combined: String
            if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                combined = formatted.draft
            } else if existing.hasSuffix("\n") {
                combined = existing + "\n" + formatted.draft
            } else {
                combined = existing + "\n\n" + formatted.draft
            }
            state.composerEditor.setText(combined, selectEnd: true, recordUndo: true)
            state.composerContainsRepoCode = true
            state.dropInsertedReviewPins(count: formatted.insertedCount)
            let remaining = state.currentReviewPins.count
            if remaining > 0 {
                state.composerStatusNote = "Inserted \(formatted.insertedCount) pinned lines (\(remaining) kept)"
            } else {
                state.composerStatusNote = "Inserted \(formatted.insertedCount) pinned \(formatted.insertedCount == 1 ? "line" : "lines") into draft"
            }
            state.composerStatusExpiry = state.elapsedTime + 2.5
            setFocus(.composer)
            state.markDirty()

        case .clearReviewPins:
            guard !state.currentReviewPins.isEmpty else { return }
            state.clearCurrentReviewPins()
            state.markDirty()

        case .swiftuiCycleAppearanceOverride:
            state.swiftuiAppearanceOverride = state.swiftuiAppearanceOverride.next(workspaceIsLight: state.lightModeTarget)
            hostDelegate?.setSwiftUISimulatorAppearance(lightMode: state.effectiveSwiftUIPreviewLightMode)
            let modeDesc = state.swiftuiAppearanceOverride == .match
                ? "Preview appearance: Match workspace"
                : "Preview appearance: \(state.swiftuiAppearanceOverride.label)"
            state.composerStatusNote = modeDesc
            state.composerStatusExpiry = state.elapsedTime + 2.2
            state.markDirty()

        case .checkForUpdates:
            hostDelegate?.checkForUpdates()

        case .downloadAvailableUpdate:
            hostDelegate?.downloadAvailableUpdate()

        case .installReadyUpdate:
            hostDelegate?.installReadyUpdate()

        case .openUpdateReleaseNotes:
            if let manifest = state.updateStatus.manifest,
               let url = URL(string: manifest.notesURL),
               AppUpdater.isAllowedDownloadURL(url) {
                hostDelegate?.openExternalURL(url)
            }

        case .toggleAutoCheckUpdates:
            state.autoCheckUpdates.toggle()
            state.currentPreferences.save(to: preferencesURL)
            hostDelegate?.syncAutoCheckUpdatesPreference()
            state.markDirty()

        case .toggleCompactDrawer:
            if !state.compactDrawerOpen {
                setFocus(.none)
            }
            state.toggleCompactDrawer()

        case .closeCompactDrawer:
            if state.compactDrawerOpen || state.compactDrawerSpring.target > 0.05 {
                state.setCompactDrawerOpen(false)
            }

        case .selectCompactPosture(let posture):
            if state.compactDrawerOpen {
                state.setCompactDrawerOpen(false)
            }
            state.showOrbQuickMenu = false
            setFocus(.none)
            switch posture {
            case .chat:
                let hadWeb = state.hasWebSlotOpen
                state.companionSlots = []
                state.activeFullscreenSlotIndex = 0
                if hadWeb { hostDelegate?.syncOSRLifecycle() }
                state.markDirty()
            case .flow:
                state.setPrimarySlot(.flow)
                if let client {
                    Task {
                        _ = await client.fetchFlowSnapshot()
                        if state.flowDisplayMode == .routines {
                            _ = await client.fetchRoutines()
                        }
                    }
                }
            case .diffs:
                state.setPrimarySlot(.diffs)
                if let sid = activeSessionId {
                    client?.fetchChanges(sessionId: sid)
                }
            case .orbit:
                state.setPrimarySlot(.orchestration)
                if let sid = activeSessionId {
                    client?.fetchOrchestration(sessionId: sid)
                }
            }

        case .openQRScanner:
            hostDelegate?.openQRScanner()

        case .workSurfaceAction(let workAction):
            handleWorkSurfaceAction(workAction)

        case .routineSurfaceAction(let routineAction):
            handleRoutineSurfaceAction(routineAction)

        case .inlineMentionAction(let mentionAction):
            handleInlineMentionAction(mentionAction)

        case .artifactArea:
            if state.workQuickCaptureFocused {
                state.workQuickCaptureFocused = false
                state.markDirty()
            }
            if state.routineComposer.focusedField != nil {
                state.routineComposer.focusedField = nil
                state.markDirty()
            }
        }
    }

    // MARK: - Inline @Mentions Actions, Autocomplete & Submission

    public func handleInlineMentionAction(_ action: InlineMentionHitAction) {
        switch action {
        case .selectAutocomplete(let handle):
            _ = applyMentionAutocompleteSelection(handle: handle)

        case .dismissAutocomplete:
            dismissMentionPopup()

        case .consumeBackdrop:
            // Intentionally absorbs clicks on popover/chip background so underlying approval/chat buttons never receive click-throughs.
            break

        case .toggleBypass:
            state.mentionBypassActive.toggle()
            state.markDirty()

        case .retryFailedDraft:
            guard let sid = state.activeSessionId,
                  let failed = state.failedMentionDraftsBySession[sid]?.first,
                  let parsed = InlineMentionHelper.parseLeadingMentions(failed.rawInput) else { return }
            // P2 #9: Recheck exact-session eligibility & host capability before retrying!
            guard state.exactActiveSessionEligibleForMentions else {
                state.composerStatusNote = "Session is not eligible for inline @mentions"
                state.composerStatusExpiry = state.elapsedTime + 3.2
                state.markDirty()
                return
            }
            guard state.inlineMentionsSupported else {
                state.composerStatusNote = "Host does not support inline @mentions"
                state.composerStatusExpiry = state.elapsedTime + 3.2
                state.markDirty()
                return
            }
            guard client != nil else { return }
            state.removeFailedMentionDraft(sessionId: sid, clientId: failed.clientId)
            dispatchInlineMentionSubmission(sessionId: sid, parsed: parsed, clientId: failed.clientId, clearComposer: false)

        case .restoreFailedDraft:
            guard let sid = state.activeSessionId,
                  let failed = state.popFirstFailedMentionDraft(for: sid) else { return }
            state.composerEditor.setText(failed.rawInput, selectEnd: true, recordUndo: true)
            // P1 #3: Preserve original clientId so resubmitting the restored draft reuses the exact deduplication key!
            state.restoredMentionClientId = RestoredMentionClientId(
                sessionId: sid,
                rawInput: failed.rawInput,
                clientId: failed.clientId
            )
            setFocus(.composer)
            state.markDirty()

        case .dismissFailedDraft:
            guard let sid = state.activeSessionId else { return }
            _ = state.popFirstFailedMentionDraft(for: sid)
            state.markDirty()

        case .openThread(let childSessionId):
            let trimmed = childSessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            selectSessionInternal(trimmed, dismissStandalonePostures: true)

        case .forward(let mentionId, let allowResume):
            guard let sid = state.activeSessionId, !sid.isEmpty else { return }
            guard !state.inlineMentionActionInFlightIds.contains(mentionId) else { return }
            guard let mention = state.visibleInlineMentions.first(where: { $0.id == mentionId }),
                  mention.isCompleted,
                  !mention.isForwarded else { return }

            // Explicit allowResume binding: ordinary "Send" sends allowResume=false; "Resume & send" passes allowResume=true.
            state.inlineMentionActionInFlightIds.insert(mentionId)
            state.inlineMentionErrorsById.removeValue(forKey: mentionId)
            state.markDirty()

            guard let client else {
                state.inlineMentionActionInFlightIds.remove(mentionId)
                state.inlineMentionErrorsById[mentionId] = "Host connection required to forward reply."
                state.markDirty()
                return
            }

            let pinnedHostGen = client.currentHostSwitchGen
            let controllerBox = WeakControllerBox(self)
            let clientId = InlineMentionHelper.forwardClientId(for: mentionId)
            Task {
                let res = await client.forwardInlineMention(
                    sessionId: sid,
                    mentionId: mentionId,
                    allowResume: allowResume,
                    clientId: clientId,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller,
                          client.currentHostSwitchGen == pinnedHostGen else { return }
                    ctrl.state.inlineMentionActionInFlightIds.remove(mentionId)
                    guard ctrl.state.activeSessionId == sid else { return }
                    if res.ok {
                        ctrl.state.inlineMentionNeedsResumeIds.remove(mentionId)
                        ctrl.state.inlineMentionErrorsById.removeValue(forKey: mentionId)
                        if let updated = res.mention {
                            ctrl.state.upsertInlineMentionIfFresh(updated)
                        } else {
                            let nowMs = Date().timeIntervalSince1970 * 1000.0
                            let patched = InlineMentionRecordModel(
                                id: mention.id,
                                parentSessionId: mention.parentSessionId,
                                childSessionId: mention.childSessionId,
                                handle: mention.handle,
                                backend: mention.backend,
                                profile: mention.profile,
                                model: mention.model,
                                prompt: mention.prompt,
                                rawInput: mention.rawInput,
                                replyToExcerpt: mention.replyToExcerpt,
                                status: mention.status,
                                replyText: mention.replyText,
                                error: mention.error,
                                forwardedAt: nowMs,
                                createdAt: mention.createdAt,
                                updatedAt: max(mention.updatedAt, nowMs),
                                finishedAt: mention.finishedAt,
                                dismissedAt: mention.dismissedAt
                            )
                            ctrl.state.upsertInlineMentionIfFresh(patched)
                        }
                    } else if res.needsResume && !allowResume {
                        ctrl.state.inlineMentionNeedsResumeIds.insert(mentionId)
                        ctrl.state.inlineMentionErrorsById[mentionId] = "Parent session is not running — click Resume & send to wake it."
                    } else {
                        ctrl.state.inlineMentionErrorsById[mentionId] = res.message
                    }
                    ctrl.state.markDirty()
                }
            }

        case .dismiss(let mentionId):
            guard let sid = state.activeSessionId, !sid.isEmpty else { return }
            guard !state.inlineMentionActionInFlightIds.contains(mentionId) else { return }

            // Optimistic placeholder that hasn't been confirmed by server yet: record per-target `(sessionId, clientId, handle)`
            // so in a dual-target `@Codex @Gemini` prompt dismissing `@Codex` cancels ONLY `@Codex` and NEVER `@Gemini`!
            if mentionId.hasPrefix("optimistic-mention-") {
                state.inlineMentionDismissedIds.insert(mentionId)
                for (cid, list) in state.inlineMentionOptimisticByClientId {
                    if let target = list.first(where: { $0.id == mentionId }) {
                        state.pendingDismissMentionTargets.insert(
                            PendingDismissMentionTargetKey(
                                sessionId: sid,
                                clientId: cid,
                                handle: target.handle
                            )
                        )
                    }
                    let filtered = list.filter { $0.id != mentionId }
                    if filtered.isEmpty {
                        state.inlineMentionOptimisticByClientId.removeValue(forKey: cid)
                    } else {
                        state.inlineMentionOptimisticByClientId[cid] = filtered
                    }
                }
                state.markDirty()
                return
            }

            state.inlineMentionActionInFlightIds.insert(mentionId)
            state.inlineMentionDismissedIds.insert(mentionId)
            state.inlineMentionErrorsById.removeValue(forKey: mentionId)
            state.markDirty()

            guard let client else {
                state.inlineMentionActionInFlightIds.remove(mentionId)
                state.inlineMentions.removeAll { $0.id == mentionId }
                state.markDirty()
                return
            }

            let pinnedHostGen = client.currentHostSwitchGen
            let controllerBox = WeakControllerBox(self)
            Task {
                let res = await client.dismissInlineMention(
                    sessionId: sid,
                    mentionId: mentionId,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller,
                          client.currentHostSwitchGen == pinnedHostGen else { return }
                    ctrl.state.inlineMentionActionInFlightIds.remove(mentionId)
                    guard ctrl.state.activeSessionId == sid else { return }
                    if res.ok {
                        ctrl.state.inlineMentions.removeAll { $0.id == mentionId }
                        ctrl.state.inlineMentionErrorsById.removeValue(forKey: mentionId)
                        ctrl.state.inlineMentionNeedsResumeIds.remove(mentionId)
                    } else {
                        // Rollback optimistic dismissal cleanly while preserving the authoritative record, then reconcile with host.
                        ctrl.state.inlineMentionDismissedIds.remove(mentionId)
                        ctrl.state.inlineMentionErrorsById[mentionId] = res.message
                        Task { _ = await client.fetchInlineMentions(sessionId: sid) }
                    }
                    ctrl.state.markDirty()
                }
            }
        }
    }

    @discardableResult
    public func stepMentionAutocompleteSelection(delta: Int) -> Bool {
        guard state.isMentionPopupEffectivelyVisible, let match = state.activeMentionAutocomplete, !match.candidates.isEmpty else {
            return false
        }
        let count = match.candidates.count
        let cur = max(0, min(count - 1, state.mentionPopupSelectedIndex))
        let next = ((cur + delta) % count + count) % count
        state.mentionPopupSelectedIndex = next
        // Keep keyboard-selected row cleanly inside the scrolled popup viewport
        let rowH: Float = state.usesTouchTargets ? 44.0 : 34.0
        let itemTop = Float(next) * rowH
        let itemBottom = itemTop + rowH
        let maxVisibleH = max(rowH, Float(state.mentionPopupRectPt.height) - 12.0)
        if state.mentionPopupMaxScrollY > 0.5 && state.mentionPopupRectPt.height > 20 {
            if itemTop < state.mentionPopupScrollY {
                state.mentionPopupScrollY = itemTop
            } else if itemBottom > state.mentionPopupScrollY + maxVisibleH {
                state.mentionPopupScrollY = min(state.mentionPopupMaxScrollY, itemBottom - maxVisibleH)
            }
        }
        state.markDirty()
        return true
    }

    @discardableResult
    public func acceptSelectedMentionAutocomplete() -> Bool {
        guard state.isMentionPopupEffectivelyVisible, let match = state.activeMentionAutocomplete, !match.candidates.isEmpty else {
            return false
        }
        let idx = max(0, min(match.candidates.count - 1, state.mentionPopupSelectedIndex))
        return applyMentionAutocompleteSelection(handle: match.candidates[idx].handle)
    }

    @discardableResult
    public func applyMentionAutocompleteSelection(handle: String) -> Bool {
        guard let match = state.activeMentionAutocomplete else { return false }
        let normalized = handle.hasPrefix("@") ? handle : "@\(handle)"
        let range = match.replaceRangeUTF16
        let fullText = state.composerEditor.text
        let afterEndIdx = state.composerEditor.stringIndex(forUTF16: range.upperBound)
        let alreadyHasTrailingSpace = afterEndIdx < fullText.endIndex && fullText[afterEndIdx] == " "
        // P2 #13: When a space already follows the caret (e.g. `@co| question`), replace the existing space
        // along with the token using `"\(normalized) "` so the caret advances strictly PAST the space and closes the popup!
        let replaceLen = alreadyHasTrailingSpace ? (range.count + 1) : range.count
        let nsRange = NSRange(location: range.lowerBound, length: replaceLen)
        state.composerEditor.insertText("\(normalized) ", replacementRangeUTF16: nsRange)
        // P0 #1: Record selection timestamp so a rapid double-click on a candidate row cannot fire an approval button beneath it.
        state.lastMentionPopupSelectionUptime = ProcessInfo.processInfo.systemUptime
        state.mentionPopupDismissedForQuery = nil
        state.mentionPopupSelectedIndex = 0
        state.mentionPopupScrollY = 0
        state.mentionBypassActive = false
        setFocus(.composer)
        state.markDirty()
        return true
    }

    public func dismissMentionPopup() {
        guard let match = state.activeMentionAutocomplete else { return }
        state.mentionPopupDismissedForQuery = match.fullPrefixBeforeCaret
        state.mentionPopupSelectedIndex = 0
        state.mentionPopupScrollY = 0
        state.markDirty()
    }

    /// Routes composer submission to `POST /api/sessions/:id/mentions` when a valid leading `@Handle <question>`
    /// is present and NOT bypassed. Returns `true` if handled OR blocked with a deliberate notice (caller must NOT call `sendMessage`).
    @discardableResult
    public func trySubmitComposerAsInlineMention(fromVoice: Bool = false) -> Bool {
        guard !fromVoice else { return false }
        guard !state.mentionBypassActive else { return false }
        // ONLY allow silent fallthrough to `sendMessage()` for known read-only `reviewOf` child sessions
        // (or explicit bypass above) — NEVER when `activeSessionId == nil`, metadata is loading, offline, or archived!
        guard !state.isExactActiveSessionKnownReviewChild else { return false }
        guard let parsed = InlineMentionHelper.parseLeadingMentions(state.composerEditor.text) else { return false }

        guard let exactSess = state.exactActiveSession, !exactSess.id.isEmpty else {
            state.composerStatusNote = "Loading session state — retry in a moment or click Send normally"
            state.composerStatusExpiry = state.elapsedTime + 3.5
            state.markDirty()
            return true
        }
        let sid = exactSess.id
        let parentName = InlineMentionHelper.backendDisplayName(exactSess.backend)

        guard state.exactActiveSessionEligibleForMentions else {
            state.composerStatusNote = "Inline @mentions unavailable in this session — click Send to \(parentName) instead"
            state.composerStatusExpiry = state.elapsedTime + 3.5
            state.markDirty()
            return true
        }

        guard state.pendingAttachments.isEmpty else {
            state.composerStatusNote = "Inline @mentions don’t support attachments — remove them or click Send to \(parentName) instead"
            state.composerStatusExpiry = state.elapsedTime + 3.8
            state.markDirty()
            return true
        }

        guard state.inlineMentionsSupported else {
            state.composerStatusNote = "Host doesn’t support @mentions — click Send to \(parentName) instead"
            state.composerStatusExpiry = state.elapsedTime + 3.5
            state.markDirty()
            return true
        }
        guard client != nil else {
            state.composerStatusNote = "Host disconnected — click Send to \(parentName) instead or reconnect"
            state.composerStatusExpiry = state.elapsedTime + 3.5
            state.markDirty()
            return true
        }

        // P1 #3: Reuse original idempotency `clientId` when submitting an unchanged auto-restored or restored draft!
        let clientId: String
        if let restored = state.restoredMentionClientId,
           restored.sessionId == sid,
           restored.rawInput == parsed.rawInput {
            clientId = restored.clientId
        } else {
            clientId = "mention-\(UUID().uuidString)"
        }
        state.restoredMentionClientId = nil
        dispatchInlineMentionSubmission(sessionId: sid, parsed: parsed, clientId: clientId, clearComposer: true)
        return true
    }

    private func dispatchInlineMentionSubmission(
        sessionId sid: String,
        parsed: ParsedLeadingMentions,
        clientId: String,
        clearComposer: Bool
    ) {
        guard let client else { return }

        let nowMs = Date().timeIntervalSince1970 * 1000.0
        let optimisticRecords: [InlineMentionRecordModel] = parsed.targets.enumerated().map { idx, spec in
            InlineMentionRecordModel(
                id: "optimistic-mention-\(clientId)-\(idx)",
                parentSessionId: sid,
                childSessionId: "",
                handle: spec.handle,
                backend: spec.backend,
                profile: nil,
                model: spec.model,
                prompt: parsed.prompt,
                rawInput: parsed.rawInput,
                replyToExcerpt: nil,
                status: "running",
                replyText: nil,
                error: nil,
                forwardedAt: nil,
                createdAt: nowMs + Double(idx),
                updatedAt: nowMs + Double(idx),
                finishedAt: nil,
                dismissedAt: nil
            )
        }
        state.inlineMentionOptimisticByClientId[clientId] = optimisticRecords
        // P2 #8: Remove ONLY this specific `clientId` from failed queue — never clobber unrelated failed drafts!
        state.removeFailedMentionDraft(sessionId: sid, clientId: clientId)
        if clearComposer {
            // Preserve undo stack while clearing via `setText("", recordUndo: true)` so Cmd+Z works even mid-flight!
            state.composerEditor.setText("", selectEnd: true, recordUndo: true)
            state.composerContainsRepoCode = false
            state.composerHeightPt = 44
        }
        state.mentionBypassActive = false
        state.mentionPopupDismissedForQuery = nil
        state.mentionPopupSelectedIndex = 0
        state.mentionPopupScrollY = 0
        state.markDirty()

        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        Task {
            let res = await client.createInlineMention(
                sessionId: sid,
                text: parsed.rawInput,
                profile: nil,
                clientId: clientId,
                expectedHostGen: pinnedHostGen
            )
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller,
                      client.currentHostSwitchGen == pinnedHostGen else { return }
                ctrl.state.inlineMentionOptimisticByClientId.removeValue(forKey: clientId)
                if !res.ok {
                    // Never lose the user's draft or idempotency `clientId` on 409 busy or transport failure,
                    // and scope errors strictly to `sid`!
                    if ctrl.state.activeSessionId == sid
                        && ctrl.state.composerEditor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ctrl.state.composerEditor.setText(parsed.rawInput, selectEnd: true, recordUndo: true)
                        ctrl.state.restoredMentionClientId = RestoredMentionClientId(
                            sessionId: sid,
                            rawInput: parsed.rawInput,
                            clientId: clientId
                        )
                        ctrl.state.composerStatusNote = res.message
                        ctrl.state.composerStatusExpiry = ctrl.state.elapsedTime + 3.8
                    } else {
                        ctrl.state.enqueueFailedMentionDraft(FailedInlineMentionDraft(
                            clientId: clientId,
                            sessionId: sid,
                            rawInput: parsed.rawInput,
                            errorMessage: res.message
                        ))
                    }
                    ctrl.state.markDirty()
                }
            }
        }
    }

    // MARK: - Routines Surface Actions & Live Schedule Parsing

    public func noteRoutineComposerTextEdited() {
        state.routineComposer.errorMessage = nil
        scheduleRoutineSchedulePreviewParse()
        state.markDirty()
    }

    private func scheduleRoutineSchedulePreviewParse() {
        let source = state.routineComposer.effectiveScheduleInputForPreview
        state.routineComposer.scheduleParseSeq &+= 1
        let mySeq = state.routineComposer.scheduleParseSeq
        guard !source.isEmpty else {
            state.routineComposer.parsedSchedulePreview = nil
            state.routineComposer.parsedScheduleSourceText = ""
            state.routineComposer.isParsingSchedule = false
            return
        }
        guard let client else {
            state.routineComposer.isParsingSchedule = false
            return
        }
        let captured = client.snapshotRequestContextWithHostGen()
        let pinnedHostGen = captured.hostGen
        let pinnedOrigin = captured.context.origin
        state.routineComposer.isParsingSchedule = true
        let controllerBox = WeakControllerBox(self)
        Task {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            guard client.currentHostSwitchGen == pinnedHostGen,
                  client.originString == pinnedOrigin else { return }
            let result = await client.parseRoutineSchedule(text: source, expectedHostGen: pinnedHostGen)
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller,
                      client.currentHostSwitchGen == pinnedHostGen,
                      client.originString == pinnedOrigin,
                      ctrl.state.routineComposer.scheduleParseSeq == mySeq else { return }
                ctrl.state.routineComposer.isParsingSchedule = false
                if let result {
                    ctrl.state.routineComposer.parsedSchedulePreview = result
                    ctrl.state.routineComposer.parsedScheduleSourceText = source
                }
                ctrl.state.markDirty()
            }
        }
    }

    private func handleRoutineSurfaceAction(_ action: RoutineSurfaceHitAction) {
        switch action {
        case .toggleComposerOpen:
            guard state.routinesSupported, !state.routineComposer.isSubmitting else { return }
            hostDelegate?.discardIMEIfNeeded()
            if state.routineComposer.isOpen {
                state.routineComposer.reset(
                    defaultCwd: state.resolvedRoutineComposerCwd(),
                    defaultBackend: state.activeSession?.backend ?? "claude"
                )
                state.clearKeyboardFocus()
                state.markDirty()
            } else {
                let defaultCwd = state.resolvedRoutineComposerCwd()
                let defaultBackend = state.activeSession?.backend ?? "claude"
                state.routineComposer.reset(defaultCwd: defaultCwd.isEmpty ? nil : defaultCwd, defaultBackend: defaultBackend)
                state.routineComposer.isOpen = true
                state.routinesScrollSpring.snap(to: 0)
                state.routinesScrollY = 0
                focusSecondaryTextField(.routinePrompt, fromKeyboard: false)
            }

        case .closeComposer:
            guard !state.routineComposer.isSubmitting else { return }
            hostDelegate?.discardIMEIfNeeded()
            state.routineComposer.reset(
                defaultCwd: state.resolvedRoutineComposerCwd(),
                defaultBackend: state.activeSession?.backend ?? "claude"
            )
            state.clearKeyboardFocus()
            state.markDirty()

        case .focusComposerField(let field):
            focusSecondaryTextField(field.secondaryFieldID, fromKeyboard: false)

        case .applySchedulePreset(let preset):
            guard !state.routineComposer.isSubmitting else { return }
            state.routineComposer.scheduleText = preset
            state.routineComposer.errorMessage = nil
            scheduleRoutineSchedulePreviewParse()
            state.markDirty()

        case .cycleComposerRepo:
            guard !state.routineComposer.isSubmitting else { return }
            let options = state.routineRepoOptions()
            guard options.count > 1 else { return }
            let cur = state.resolvedRoutineComposerCwd()
            if let idx = options.firstIndex(where: { $0.path == cur }) {
                let next = options[(idx + 1) % options.count]
                state.routineComposer.selectedCwd = next.path
            } else {
                state.routineComposer.selectedCwd = options.first?.path
            }
            state.markDirty()

        case .selectComposerBackend(let backend):
            guard !state.routineComposer.isSubmitting else { return }
            let lower = backend.lowercased()
            state.routineComposer.selectedBackend = lower
            let profiles = state.availableProfilesForRoutineBackend(lower)
            if let curProf = state.routineComposer.selectedProfile,
               !profiles.contains(where: { $0.name == curProf }) {
                state.routineComposer.selectedProfile = nil
            }
            state.markDirty()

        case .cycleComposerProfile:
            guard !state.routineComposer.isSubmitting else { return }
            let profiles = state.availableProfilesForRoutineBackend(state.routineComposer.selectedBackend)
            guard profiles.count > 1 else { return }
            let cur = state.routineComposer.selectedProfile ?? profiles.first?.name ?? "main"
            if let idx = profiles.firstIndex(where: { $0.name == cur }) {
                let next = profiles[(idx + 1) % profiles.count]
                state.routineComposer.selectedProfile = (next.name == "main") ? nil : next.name
            } else {
                state.routineComposer.selectedProfile = profiles.first?.name
            }
            state.markDirty()

        case .setComposerSessionMode(let mode):
            guard !state.routineComposer.isSubmitting else { return }
            state.routineComposer.sessionMode = (mode == "rolling_session") ? "rolling_session" : "fresh_worktree"
            state.markDirty()

        case .toggleComposerSkipWhenQuotaTight:
            guard !state.routineComposer.isSubmitting else { return }
            state.routineComposer.skipWhenQuotaTight.toggle()
            state.markDirty()

        case .submitComposer:
            submitRoutineComposer()

        case .toggleExpandRoutine(let routineId):
            if state.expandedRoutineId == routineId {
                state.expandedRoutineId = nil
            } else {
                state.expandedRoutineId = routineId
                state.selectedRoutineId = routineId
                if let client {
                    Task { _ = await client.fetchRoutineRuns(routineId: routineId, limit: 20) }
                }
            }
            state.markDirty()

        case .toggleRoutineEnabled(let routineId, let enabled, let expectedRevision):
            guard !state.routineActionInFlightIds.contains(routineId) else { return }
            state.routineMutationSeq &+= 1
            let mySeq = state.routineMutationSeq
            state.lastRoutineMutationSeqById[routineId] = mySeq
            state.routineErrorsById.removeValue(forKey: routineId)
            var ov = state.optimisticRoutineOverridesById[routineId] ?? OptimisticRoutineOverride(baseRevision: expectedRevision, mutationSeq: mySeq)
            ov.enabled = enabled
            ov.baseRevision = expectedRevision
            ov.mutationSeq = mySeq
            state.optimisticRoutineOverridesById[routineId] = ov
            state.markDirty()

            guard let client else { return }
            state.routineActionInFlightIds.insert(routineId)
            let pinnedHostGen = client.currentHostSwitchGen
            let controllerBox = WeakControllerBox(self)
            Task {
                let res = await client.updateRoutine(
                    routineId: routineId,
                    fields: ["enabled": enabled],
                    expectedRevision: expectedRevision,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller,
                          client.currentHostSwitchGen == pinnedHostGen else { return }
                    ctrl.state.routineActionInFlightIds.remove(routineId)
                    if res.ok {
                        if let updated = res.routine {
                            ctrl.state.upsertRoutineIfFresh(updated)
                        }
                        if ctrl.state.lastRoutineMutationSeqById[routineId] == mySeq {
                            ctrl.state.optimisticRoutineOverridesById.removeValue(forKey: routineId)
                        }
                    } else {
                        if ctrl.state.lastRoutineMutationSeqById[routineId] == mySeq {
                            ctrl.state.optimisticRoutineOverridesById.removeValue(forKey: routineId)
                        }
                        ctrl.state.routineErrorsById[routineId] = res.message
                    }
                    ctrl.state.markDirty()
                }
            }

        case .runRoutineNow(let routineId):
            guard !state.routineActionInFlightIds.contains(routineId) else { return }
            state.routineMutationSeq &+= 1
            let mySeq = state.routineMutationSeq
            state.lastRoutineMutationSeqById[routineId] = mySeq
            state.routineErrorsById.removeValue(forKey: routineId)
            let baseRev = state.routines.first(where: { $0.id == routineId })?.revision ?? 0
            var ov = state.optimisticRoutineOverridesById[routineId] ?? OptimisticRoutineOverride(baseRevision: baseRev, mutationSeq: mySeq)
            ov.running = true
            ov.baseRevision = baseRev
            ov.mutationSeq = mySeq
            state.optimisticRoutineOverridesById[routineId] = ov
            state.markDirty()

            guard let client else { return }
            state.routineActionInFlightIds.insert(routineId)
            let pinnedHostGen = client.currentHostSwitchGen
            let controllerBox = WeakControllerBox(self)
            Task {
                let res = await client.runRoutineNow(
                    routineId: routineId,
                    ignoreQuotaPace: false,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller,
                          client.currentHostSwitchGen == pinnedHostGen else { return }
                    ctrl.state.routineActionInFlightIds.remove(routineId)
                    if res.ok {
                        if let updated = res.routine {
                            ctrl.state.upsertRoutineIfFresh(updated)
                        }
                        if let newRun = res.run {
                            var runs = ctrl.state.routineRecentRunsById[routineId] ?? []
                            if !runs.contains(where: { $0.id == newRun.id }) {
                                runs.insert(newRun, at: 0)
                                ctrl.state.routineRecentRunsById[routineId] = runs
                            }
                        }
                        if ctrl.state.lastRoutineMutationSeqById[routineId] == mySeq {
                            ctrl.state.optimisticRoutineOverridesById.removeValue(forKey: routineId)
                        }
                    } else {
                        if ctrl.state.lastRoutineMutationSeqById[routineId] == mySeq {
                            ctrl.state.optimisticRoutineOverridesById.removeValue(forKey: routineId)
                        }
                        ctrl.state.routineErrorsById[routineId] = res.message
                    }
                    ctrl.state.markDirty()
                }
            }

        case .editRoutine(let routineId):
            guard state.routinesSupported,
                  !(state.routineComposer.isSubmitting && state.routineComposer.editingRoutineId == routineId),
                  let routine = state.effectiveRoutines.first(where: { $0.id == routineId }) else { return }
            hostDelegate?.discardIMEIfNeeded()
            state.routineComposer.populateForEditing(routine)
            state.routinesScrollSpring.snap(to: 0)
            state.routinesScrollY = 0
            focusSecondaryTextField(.routinePrompt, fromKeyboard: false)

        case .archiveRoutine(let routineId, let expectedRevision),
             .dismissRoutineDraft(let routineId, let expectedRevision):
            guard !state.routineActionInFlightIds.contains(routineId) else { return }
            state.routineMutationSeq &+= 1
            let mySeq = state.routineMutationSeq
            state.lastRoutineMutationSeqById[routineId] = mySeq
            state.routineErrorsById.removeValue(forKey: routineId)
            state.optimisticRoutineOverridesById[routineId] = OptimisticRoutineOverride(
                archived: true,
                baseRevision: expectedRevision,
                mutationSeq: mySeq
            )
            if state.expandedRoutineId == routineId {
                state.expandedRoutineId = nil
            }
            if state.routineComposer.editingRoutineId == routineId {
                state.routineComposer.reset(
                    defaultCwd: state.resolvedRoutineComposerCwd(),
                    defaultBackend: state.activeSession?.backend ?? "claude"
                )
            }
            state.markDirty()

            guard let client else { return }
            state.routineActionInFlightIds.insert(routineId)
            let pinnedHostGen = client.currentHostSwitchGen
            let controllerBox = WeakControllerBox(self)
            Task {
                let res = await client.archiveRoutine(
                    routineId: routineId,
                    expectedRevision: expectedRevision,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller,
                          client.currentHostSwitchGen == pinnedHostGen else { return }
                    ctrl.state.routineActionInFlightIds.remove(routineId)
                    if res.ok {
                        ctrl.state.routines.removeAll { $0.id == routineId }
                        if ctrl.state.lastRoutineMutationSeqById[routineId] == mySeq {
                            ctrl.state.optimisticRoutineOverridesById.removeValue(forKey: routineId)
                        }
                    } else {
                        if ctrl.state.lastRoutineMutationSeqById[routineId] == mySeq {
                            ctrl.state.optimisticRoutineOverridesById.removeValue(forKey: routineId)
                        }
                        ctrl.state.routineErrorsById[routineId] = res.message
                    }
                    ctrl.state.markDirty()
                }
            }

        case .openRoutineRunSession(let sessionId):
            guard !sessionId.isEmpty else { return }
            handle(action: .selectSession(sessionId))
            if state.isCompactPhoneLayout {
                state.companionSlots = []
                state.activeFullscreenSlotIndex = 0
                state.markDirty()
            } else if state.isFullscreenTarget {
                state.setFullscreen(false)
            }

        case .dismissRoutineError(let routineId):
            if let rid = routineId {
                state.routineErrorsById.removeValue(forKey: rid)
            } else {
                state.routinesError = nil
            }
            state.markDirty()

        case .retryFetchRoutines:
            state.routinesError = nil
            state.routinesLoading = true
            state.markDirty()
            if let client {
                Task { _ = await client.fetchRoutines() }
            }
        }
    }

    private func submitRoutineComposer() {
        guard state.routinesSupported, !state.routineComposer.isSubmitting else { return }
        let fields = state.routineComposer.resolvedSubmissionFields()
        guard !fields.prompt.isEmpty else {
            state.routineComposer.errorMessage = "Enter what this routine should do."
            state.markDirty()
            return
        }
        guard !fields.scheduleText.isEmpty else {
            state.routineComposer.errorMessage = "Enter a schedule (e.g. Weekdays at 9:00 or Every 4h)."
            state.markDirty()
            return
        }
        let cwd = state.resolvedRoutineComposerCwd()
        let backend = state.routineComposer.selectedBackend
        let profile = state.routineComposer.selectedProfile?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionMode = state.routineComposer.sessionMode
        let skipWhenQuotaTight = state.routineComposer.skipWhenQuotaTight
        let checkCommand = state.routineComposer.checkCommandText.trimmingCharacters(in: .whitespacesAndNewlines)
        let editingId = state.routineComposer.editingRoutineId
        let editingRev = state.routineComposer.editingExpectedRevision
        let origProfile = state.routineComposer.originalProfile
        let origCwd = state.routineComposer.originalCwd
        let origBackend = state.routineComposer.originalBackend
        let origSessionMode = state.routineComposer.originalSessionMode
        let myComposerGen = state.routineComposer.composerGen

        guard let client else {
            state.routineComposer.errorMessage = "Not connected to host."
            state.markDirty()
            return
        }

        state.routineComposer.isSubmitting = true
        state.routineComposer.errorMessage = nil
        state.markDirty()

        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        Task {
            let res: RoutineMutationResult
            if let editingId {
                var patch: [String: Any] = [
                    "title": fields.title,
                    "prompt": fields.prompt,
                    "cwd": cwd,
                    "backend": backend,
                    "scheduleText": fields.scheduleText,
                    "sessionMode": sessionMode,
                    "skipWhenQuotaTight": skipWhenQuotaTight
                ]
                // Always serialize explicit JSON `null` when profile or checkCommand is empty/Main on PATCH,
                // so clearing (including after a 409 recovery where another client added one) clears on host!
                if let profile, !profile.isEmpty {
                    patch["profile"] = profile
                } else {
                    patch["profile"] = NSNull()
                }
                if !checkCommand.isEmpty {
                    patch["checkCommand"] = checkCommand
                } else {
                    patch["checkCommand"] = NSNull()
                }
                // Clear stale rollingSessionId whenever execution context (cwd/backend/profile/sessionMode) changes or switches to fresh_worktree
                let normalizedProfile = (profile?.isEmpty == false) ? profile : nil
                let contextChanged = (origCwd != nil && origCwd != cwd)
                    || (origBackend != nil && origBackend != backend)
                    || (origProfile != normalizedProfile)
                    || (origSessionMode != nil && origSessionMode != sessionMode)
                if contextChanged || sessionMode == "fresh_worktree" {
                    patch["rollingSessionId"] = NSNull()
                }
                res = await client.updateRoutine(
                    routineId: editingId,
                    fields: patch,
                    expectedRevision: editingRev,
                    expectedHostGen: pinnedHostGen
                )
            } else {
                res = await client.createRoutine(
                    title: fields.title,
                    prompt: fields.prompt,
                    cwd: cwd,
                    backend: backend,
                    profile: (profile?.isEmpty == false) ? profile : nil,
                    scheduleText: fields.scheduleText,
                    sessionMode: sessionMode,
                    enabled: true,
                    skipWhenQuotaTight: skipWhenQuotaTight,
                    checkCommand: checkCommand.isEmpty ? nil : checkCommand,
                    expectedHostGen: pinnedHostGen
                )
            }
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller,
                      client.currentHostSwitchGen == pinnedHostGen else { return }
                // Guard against an earlier in-flight Save mutating a newer composer session or edit!
                guard ctrl.state.routineComposer.composerGen == myComposerGen else { return }
                ctrl.state.routineComposer.isSubmitting = false
                if res.ok {
                    if let saved = res.routine {
                        ctrl.state.upsertRoutineIfFresh(saved)
                        ctrl.state.selectedRoutineId = saved.id
                    }
                    ctrl.state.routineComposer.reset(
                        defaultCwd: cwd.isEmpty ? nil : cwd,
                        defaultBackend: backend
                    )
                    ctrl.state.clearKeyboardFocus()
                } else {
                    if res.statusCode == 409, let editingId,
                       let refreshed = ctrl.state.routines.first(where: { $0.id == editingId }) {
                        ctrl.state.routineComposer.editingExpectedRevision = refreshed.revision
                        ctrl.state.routineComposer.originalCwd = refreshed.cwd
                        ctrl.state.routineComposer.originalBackend = refreshed.backend
                        ctrl.state.routineComposer.originalProfile = refreshed.profile
                        ctrl.state.routineComposer.originalSessionMode = refreshed.sessionMode
                        ctrl.state.routineComposer.originalCheckCommand = refreshed.checkCommand
                        ctrl.state.routineComposer.errorMessage = "This routine changed on the host — click Save changes again to apply."
                    } else {
                        ctrl.state.routineComposer.errorMessage = res.message
                    }
                }
                ctrl.state.markDirty()
            }
        }
    }

    private func handleWorkSurfaceAction(_ action: WorkSurfaceHitAction) {
        switch action {
        case .setGrouping(let mode):
            if state.workGroupingMode != mode {
                state.workGroupingMode = mode
                state.flowScrollSpring.snap(to: 0)
                state.flowScrollY = 0
                if let snap = state.effectiveFlowSnapshot {
                    let ids = state.navigableWorkIds(in: snap)
                    if let cur = state.selectedWorkId, ids.contains(cur) {
                        // Keep stable workId selected across regrouping
                    } else {
                        state.selectedWorkId = ids.first
                    }
                }
                state.markDirty()
            }

        case .toggleShowDone:
            state.workShowDone.toggle()
            state.workCompletedFetchSeq &+= 1
            let fetchSeq = state.workCompletedFetchSeq
            if state.workShowDone, let client {
                Task {
                    _ = await client.fetchWorkItems(includeDone: true, completedFetchSeq: fetchSeq)
                }
            } else if !state.workShowDone {
                // Evict stale completed cache on collapse so future expands fetch fresh truth.
                state.workItemsWithDone = nil
            }
            if let snap = state.effectiveFlowSnapshot {
                let ids = state.navigableMilestonesWorkIds(in: snap)
                if let cur = state.selectedWorkId, !ids.contains(cur) {
                    state.selectedWorkId = ids.first
                }
            }
            state.markDirty()

        case .toggleCollapseRunning:
            state.collapseRunningWork.toggle()
            if let snap = state.effectiveFlowSnapshot {
                let ids = state.navigableWorkIds(in: snap)
                if let cur = state.selectedWorkId, !ids.contains(cur) {
                    state.selectedWorkId = ids.first
                }
            }
            state.markDirty()

        case .toggleUnlinkedSessions:
            state.workUnlinkedSessionsExpanded.toggle()
            state.markDirty()

        case .toggleQuickCaptureOpen:
            guard !state.workQuickCaptureSubmitting else { return }
            if state.workQuickCaptureOpen {
                state.workQuickCaptureOpen = false
                state.workQuickCaptureFocused = false
                state.workQuickCaptureError = nil
                state.clearKeyboardFocus()
                state.markDirty()
            } else {
                state.workQuickCaptureOpen = true
                state.workQuickCaptureError = nil
                state.flowScrollSpring.snap(to: 0)
                state.flowScrollY = 0
                focusSecondaryTextField(.workQuickCapture, fromKeyboard: false)
            }

        case .closeQuickCapture:
            state.workQuickCaptureOpen = false
            state.workQuickCaptureFocused = false
            state.workQuickCaptureError = nil
            state.clearKeyboardFocus()
            state.markDirty()

        case .setQuickCaptureKind(let kind):
            guard !state.workQuickCaptureSubmitting else { return }
            // Tapping an already-selected chip must NOT invalidate the preserved retry idempotency operationId!
            guard state.workQuickCaptureKind != kind else { return }
            state.workQuickCaptureKind = kind
            if kind == .milestone {
                state.workQuickCaptureStartGoal = false
                state.workQuickCaptureCreateWorktree = false
            }
            state.invalidateQuickCaptureOperation()
            state.markDirty()

        case .focusQuickCapture:
            state.workQuickCaptureOpen = true
            focusSecondaryTextField(.workQuickCapture, fromKeyboard: false)

        case .cycleMilestonesRepoFilter:
            if let snap = state.effectiveFlowSnapshot {
                let repos = state.buildMilestonesProjection(in: snap).distinctRepos
                if repos.count <= 1 {
                    state.workSelectedRepoFilter = nil
                } else if let cur = state.workSelectedRepoFilter,
                          let idx = repos.firstIndex(where: { $0.key == cur }) {
                    let nextIdx = idx + 1
                    state.workSelectedRepoFilter = (nextIdx < repos.count) ? repos[nextIdx].key : nil
                } else {
                    state.workSelectedRepoFilter = repos.first?.key
                }
                state.flowScrollSpring.snap(to: 0)
                state.flowScrollY = 0
                let ids = state.navigableMilestonesWorkIds(in: snap)
                if let cur = state.selectedWorkId, !ids.contains(cur) {
                    state.selectedWorkId = ids.first
                }
            }
            state.markDirty()

        case .toggleActiveMilestoneCollapsed(let milestoneId):
            guard !milestoneId.isEmpty else { return }
            if state.collapsedActiveMilestoneIds.contains(milestoneId) {
                state.collapsedActiveMilestoneIds.remove(milestoneId)
            } else {
                state.collapsedActiveMilestoneIds.insert(milestoneId)
            }
            if let snap = state.effectiveFlowSnapshot {
                let ids = state.navigableMilestonesWorkIds(in: snap)
                if let cur = state.selectedWorkId, !ids.contains(cur) {
                    state.selectedWorkId = ids.first
                }
            }
            state.markDirty()

        case .toggleQuietMilestoneExpanded(let milestoneId):
            guard !milestoneId.isEmpty else { return }
            if state.expandedCompletedMilestoneIds.contains(milestoneId) {
                state.expandedCompletedMilestoneIds.remove(milestoneId)
            } else {
                state.expandedCompletedMilestoneIds.insert(milestoneId)
            }
            if let snap = state.effectiveFlowSnapshot {
                let ids = state.navigableMilestonesWorkIds(in: snap)
                if let cur = state.selectedWorkId, !ids.contains(cur) {
                    state.selectedWorkId = ids.first
                }
            }
            state.markDirty()

        case .toggleNowRunningExpanded:
            state.nowRunningExpanded.toggle()
            state.markDirty()

        case .openNowTriageFlowItem(let flowItemId):
            guard !flowItemId.isEmpty else { return }
            if state.focusTarget == .composer || state.composerFocused {
                setFocus(.none)
            }
            state.workQuickCaptureOpen = false
            state.workQuickCaptureFocused = false
            state.flowCatchUpExpanded = false
            state.activeNowTriageFlowItemId = flowItemId
            state.selectedFlowItemId = flowItemId
            state.flowScrollSpring.snap(to: 0)
            state.flowScrollY = 0
            state.markDirty()

        case .closeNowTriageFlowItem:
            state.activeNowTriageFlowItemId = nil
            state.markDirty()

        case .dismissBriefWhisper(let sig):
            state.dismissedBriefSignature = sig
            state.flowCatchUpExpanded = false
            state.markDirty()

        case .toggleQuickCaptureStartGoal:
            guard !state.workQuickCaptureSubmitting else { return }
            state.workQuickCaptureStartGoal.toggle()
            if !state.workQuickCaptureStartGoal {
                state.workQuickCaptureCreateWorktree = false
            }
            state.invalidateQuickCaptureOperation()
            state.markDirty()

        case .toggleQuickCaptureWorktree:
            guard !state.workQuickCaptureSubmitting else { return }
            state.workQuickCaptureCreateWorktree.toggle()
            if state.workQuickCaptureCreateWorktree {
                state.workQuickCaptureStartGoal = true
            }
            state.invalidateQuickCaptureOperation()
            state.markDirty()

        case .submitQuickCapture:
            submitWorkQuickCapture()

        case .selectWorkItem(let workId):
            if state.focusTarget == .composer || state.composerFocused {
                setFocus(.none)
            }
            state.workQuickCaptureFocused = false
            state.selectedWorkId = workId
            state.selectedFlowItemId = workId
            state.markDirty()

        case .openWorkDetail(let workId):
            openWorkDetail(workId: workId)

        case .closeWorkDetail:
            closeWorkDetail()

        case .peekWorkProof(let workId, let proof):
            if state.focusTarget == .composer || state.composerFocused {
                setFocus(.none)
            }
            state.selectedWorkId = workId
            state.selectedFlowItemId = workId
            pauseFollowIfUserNavigated(reason: "peekWorkProof")
            peekFlowProof(proof)

        case .openWorkBranchDiffs(let sid):
            guard !sid.isEmpty else { return }
            if state.focusTarget == .composer || state.composerFocused {
                setFocus(.none)
            }
            if sid != activeSessionId {
                selectSessionInternal(sid, dismissStandalonePostures: false)
            }
            openProofSlotBesideFlow(.diffs)
            client?.fetchBranchDiff(sessionId: sid)
            state.markDirty()

        case .dismissWorkError(let workId):
            state.workErrorsById.removeValue(forKey: workId)
            state.markDirty()

        case .undoWorkMutation:
            performWorkUndoMutation()

        case .dismissWorkUndoToast:
            state.activeWorkUndoToast = nil
            state.workUndoToastSpring.snap(to: 0.0)
            state.markDirty()

        case .toggleProjectCollapsed(let projectName):
            if projectName == WorkSurfaceHitAction.quickCaptureCycleRepoToken {
                guard !state.workQuickCaptureSubmitting else { return }
                let options = state.quickCaptureRepoOptions(in: state.effectiveFlowSnapshot)
                if options.count > 1 {
                    let currentPath = state.resolvedQuickCaptureRepo(in: state.effectiveFlowSnapshot)?.path
                    if let cur = currentPath, let idx = options.firstIndex(where: { $0.path == cur }) {
                        state.workQuickCaptureRepoPath = options[(idx + 1) % options.count].path
                    } else {
                        state.workQuickCaptureRepoPath = options[0].path
                    }
                    state.invalidateQuickCaptureOperation()
                    state.markDirty()
                } else {
                    // Clear any stale explicit repo if options shrank to <= 1
                    state.workQuickCaptureRepoPath = options.first?.path
                    state.invalidateQuickCaptureOperation()
                    state.markDirty()
                }
                return
            }
            if projectName.hasPrefix(WorkSurfaceHitAction.projectRunningTogglePrefix) {
                let pKey = String(projectName.dropFirst(WorkSurfaceHitAction.projectRunningTogglePrefix.count))
                guard !pKey.isEmpty else { return }
                let nextExpanded = !state.isProjectRunningExpanded(for: pKey)
                state.projectRunningExpandedOverrides[pKey] = nextExpanded
                if let snap = state.effectiveFlowSnapshot {
                    let ids = state.navigableWorkIds(in: snap)
                    if let cur = state.selectedWorkId, !ids.contains(cur) {
                        state.selectedWorkId = ids.first
                    }
                }
                state.markDirty()
                return
            }
            let key = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            let norm = key.isEmpty ? "Workspace" : key
            if state.collapsedWorkProjectNames.contains(norm) {
                state.collapsedWorkProjectNames.remove(norm)
            } else {
                state.collapsedWorkProjectNames.insert(norm)
            }
            if let snap = state.effectiveFlowSnapshot {
                let ids = state.navigableWorkIds(in: snap)
                if let cur = state.selectedWorkId, !ids.contains(cur) {
                    state.selectedWorkId = ids.first
                }
            }
            state.markDirty()

        case .toggleCompletedSubItems(let workId):
            guard !workId.isEmpty else { return }
            if state.expandedCompletedMilestoneIds.contains(workId) {
                state.expandedCompletedMilestoneIds.remove(workId)
            } else {
                state.expandedCompletedMilestoneIds.insert(workId)
            }
            if let snap = state.effectiveFlowSnapshot {
                let ids = state.navigableWorkIds(in: snap)
                if let cur = state.selectedWorkId, !ids.contains(cur) {
                    state.selectedWorkId = ids.first
                }
            }
            state.markDirty()

        case .markWorkDone(let workId, let expectedRevision):
            performWorkStatusPatch(workId: workId, status: "done", expectedRevision: expectedRevision, successNote: "Marked done")

        case .reopenWorkItem(let workId, let expectedRevision):
            performWorkStatusPatch(workId: workId, status: "active", expectedRevision: expectedRevision, successNote: "Reopened")

        case .snoozeWorkItem(let workId, let expectedRevision, let durationMs):
            performWorkSnoozePatch(workId: workId, expectedRevision: expectedRevision, durationMs: durationMs)

        case .unsnoozeWorkItem(let workId, let expectedRevision):
            performWorkSnoozePatch(workId: workId, expectedRevision: expectedRevision, durationMs: nil)

        case .archiveWorkItem(let workId, let expectedRevision):
            performWorkArchive(workId: workId, expectedRevision: expectedRevision)

        case .openGoalLauncherForWork(let workId, let createWorktree):
            guard let snap = state.effectiveFlowSnapshot,
                  let item = state.findWorkItem(id: workId, in: snap) else { return }
            if item.isMilestone {
                state.composerStatusNote = "Milestones cannot run as a Goal — start a Goal on a child task instead"
                state.composerStatusExpiry = state.elapsedTime + 2.6
                state.markDirty()
                return
            }
            if WorkDetailView.hasAuthoritativeBlockingDependencies(for: item, in: state) {
                state.composerStatusNote = "Resolve blocking dependencies before starting a Goal"
                state.composerStatusExpiry = state.elapsedTime + 2.6
                state.markDirty()
                return
            }
            // Only suppress worktree creation when the item actually has an existing claimed `delegateThread`
            // (never when only `sessionId` is present without `delegateThread`, which would spawn an unintended fresh session in checkout!).
            let hasExistingDelegate = (item.delegateThread?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            openGoalLauncherSheet(forWorkItem: item, createWorktree: hasExistingDelegate ? false : createWorktree)

        case .requestLandWorktree(let workId, let sessionId):
            requestFinishPreview(workId: workId, sessionId: sessionId)

        case .confirmLandWorktree(let workId, let sessionId):
            guard !state.workDetailLandingInFlight,
                  !isWorkMutationBlocked(targetId: workId),
                  state.workDetailFinishPreviewWorkId == workId,
                  let boundSid = state.workDetailFinishPreviewSessionId,
                  !boundSid.isEmpty,
                  boundSid == sessionId,
                  let preview = state.workDetailFinishPreview,
                  preview.canFastForward,
                  let baseBranch = preview.baseBranch,
                  let baseOid = preview.baseOid,
                  let sourceOid = preview.sourceOid,
                  let mainRoot = preview.mainRoot else {
                state.workErrorsById[workId] = state.workDetailFinishPreview?.reason ?? "Worktree cannot fast-forward yet."
                state.markDirty()
                return
            }
            guard let client else { return }
            let pinnedHostGen = client.currentHostSwitchGen
            let controllerBox = WeakControllerBox(self)
            state.workErrorsById.removeValue(forKey: workId)
            state.workDetailLandingInFlight = true
            state.markDirty()
            Task {
                let res = await client.finishFastForward(
                    sessionId: boundSid,
                    expectedBaseBranch: baseBranch,
                    expectedBaseOid: baseOid,
                    expectedSourceOid: sourceOid,
                    confirmTarget: mainRoot,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller else { return }
                    ctrl.state.workDetailLandingInFlight = false
                    guard client.currentHostSwitchGen == pinnedHostGen else {
                        ctrl.state.markDirty()
                        return
                    }
                    ctrl.armWorkMutationCooldown(targetId: workId)
                    if res.ok {
                        ctrl.state.workErrorsById.removeValue(forKey: workId)
                        ctrl.state.workDetailFinishConfirmOpen = false
                        ctrl.state.workDetailFinishPreview = nil
                        ctrl.state.workDetailFinishPreviewWorkId = nil
                        ctrl.state.workDetailFinishPreviewSessionId = nil
                        ctrl.state.composerStatusNote = res.message
                        ctrl.state.composerStatusExpiry = ctrl.state.elapsedTime + 3.0
                    } else if res.statusCode == 409 {
                        // Invalidate stale OID preview immediately so stale OIDs cannot be resubmitted, and re-fetch fresh preview!
                        ctrl.state.workDetailFinishPreview = nil
                        ctrl.state.workDetailFinishPreviewSessionId = nil
                        ctrl.state.workErrorsById[workId] = res.message
                        if ctrl.state.activeWorkDetailId == workId {
                            let freshSid = ctrl.state.effectiveFlowSnapshot
                                .flatMap { ctrl.state.findWorkItem(id: workId, in: $0)?.sessionId } ?? boundSid
                            ctrl.requestFinishPreview(workId: workId, sessionId: freshSid, preserveError: true)
                        }
                    } else {
                        ctrl.state.workErrorsById[workId] = res.message
                    }
                    ctrl.state.markDirty()
                }
            }

        case .cancelLandWorktree:
            state.workLandPreviewRequestGen &+= 1
            state.workDetailFinishConfirmOpen = false
            state.workDetailFinishLoading = false
            state.workDetailFinishPreview = nil
            state.workDetailFinishPreviewSessionId = nil
            state.markDirty()

        case .toggleDetailExecutionHistory:
            state.workDetailExecutionExpanded.toggle()
            state.markDirty()

        case .promoteUnlinkedSession(let sessionId, let title):
            guard !sessionId.isEmpty, !isWorkMutationBlocked(targetId: sessionId) else { return }
            guard let client else {
                state.workErrorsById[sessionId] = "Connect to your host to promote session."
                state.markDirty()
                return
            }
            let pinnedHostGen = client.currentHostSwitchGen
            let controllerBox = WeakControllerBox(self)
            state.workErrorsById.removeValue(forKey: sessionId)
            state.workActionInFlightIds.insert(sessionId)
            state.markDirty()
            Task {
                let res = await client.promoteSessionToWork(
                    sessionId: sessionId,
                    title: title,
                    expectedHostGen: pinnedHostGen
                )
                DispatchQueue.main.async {
                    guard let ctrl = controllerBox.controller else { return }
                    ctrl.state.workActionInFlightIds.remove(sessionId)
                    guard client.currentHostSwitchGen == pinnedHostGen else {
                        ctrl.state.markDirty()
                        return
                    }
                    ctrl.armWorkMutationCooldown(targetId: sessionId)
                    if res.ok {
                        ctrl.state.workErrorsById.removeValue(forKey: sessionId)
                        if let newWorkId = res.workItem?.id {
                            ctrl.state.selectedWorkId = newWorkId
                            ctrl.state.selectedFlowItemId = newWorkId
                        }
                        ctrl.state.composerStatusNote = res.message
                        ctrl.state.composerStatusExpiry = ctrl.state.elapsedTime + 2.6
                    } else {
                        ctrl.state.workErrorsById[sessionId] = res.message
                    }
                    ctrl.state.markDirty()
                }
            }
        }
    }

    private static let workMutationCooldownSeconds: Double = 0.65

    private func isWorkMutationBlocked(targetId: String) -> Bool {
        if state.workActionInFlightIds.contains(targetId) { return true }
        if let until = state.workActionCooldownUntilById[targetId], state.elapsedTime < until {
            return true
        }
        return false
    }

    private func armWorkMutationCooldown(targetId: String) {
        state.workActionCooldownUntilById[targetId] = state.elapsedTime + Self.workMutationCooldownSeconds
    }

    private func requestFinishPreview(workId: String, sessionId: String, preserveError: Bool = false) {
        guard !sessionId.isEmpty, !state.workDetailLandingInFlight else { return }
        state.workLandPreviewRequestGen &+= 1
        let reqGen = state.workLandPreviewRequestGen
        if !preserveError {
            state.workErrorsById.removeValue(forKey: workId)
        }
        state.workDetailFinishPreviewWorkId = workId
        state.workDetailFinishPreviewSessionId = sessionId
        state.workDetailFinishConfirmOpen = true
        state.workDetailFinishPreview = nil
        guard let client else {
            state.workDetailFinishLoading = false
            state.workErrorsById[workId] = "Connect to your host to preview branch landing."
            state.markDirty()
            return
        }
        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        state.workDetailFinishLoading = true
        state.markDirty()
        Task {
            let preview = await client.fetchFinishPreview(sessionId: sessionId)
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller else { return }
                guard client.currentHostSwitchGen == pinnedHostGen,
                      ctrl.state.workLandPreviewRequestGen == reqGen else {
                    if ctrl.state.workLandPreviewRequestGen == reqGen {
                        ctrl.state.workDetailFinishLoading = false
                    }
                    return
                }
                ctrl.state.workDetailFinishLoading = false
                if ctrl.state.activeWorkDetailId == workId,
                   ctrl.state.workDetailFinishConfirmOpen,
                   ctrl.state.workDetailFinishPreviewSessionId == sessionId {
                    ctrl.state.workDetailFinishPreview = preview
                    if preview == nil {
                        ctrl.state.workErrorsById[workId] = "Couldn’t inspect worktree branch state."
                    }
                }
                ctrl.state.markDirty()
            }
        }
    }

    public func openWorkDetail(workId: String, recordBackStack: Bool = true) {
        guard !workId.isEmpty else { return }
        if workId == state.activeWorkDetailId { return }
        if let snap = state.effectiveFlowSnapshot {
            guard let targetItem = state.findWorkItem(id: workId, in: snap) else {
                state.activeWorkDetailId = nil
                state.workDetailBackStack.removeAll()
                let validIds = state.navigableWorkIds(in: snap)
                if let cur = state.selectedWorkId, !validIds.contains(cur) {
                    state.selectedWorkId = validIds.first
                }
                state.composerStatusNote = "Work item is no longer available"
                state.composerStatusExpiry = state.elapsedTime + 2.4
                state.markDirty()
                return
            }
            // If jumping to a dependency or sub-item inside a collapsed project or completed milestone,
            // expand its container so closing Detail returns cleanly onto the visible row.
            let canonicalKey = WorkspaceState.canonicalWorkProjectKey(for: targetItem)
            let baseProjName = WorkspaceState.workProjectBaseName(for: targetItem)
            state.collapsedWorkProjectNames.remove(canonicalKey)
            state.collapsedWorkProjectNames.remove(baseProjName)
            if WorkspaceState.isBackgroundRunningWorkItem(targetItem) && state.workGroupingMode == .project {
                state.projectRunningExpandedOverrides[canonicalKey] = true
            }
            if let parentId = targetItem.parentId, !parentId.isEmpty {
                if let parentItem = state.findWorkItem(id: parentId, in: snap) {
                    let parentCanonicalKey = WorkspaceState.canonicalWorkProjectKey(for: parentItem)
                    let parentBaseName = WorkspaceState.workProjectBaseName(for: parentItem)
                    state.collapsedWorkProjectNames.remove(parentCanonicalKey)
                    state.collapsedWorkProjectNames.remove(parentBaseName)
                    if WorkspaceState.subItemRollup(for: parentItem)?.allDone == true {
                        state.expandedCompletedMilestoneIds.insert(parentItem.id)
                    }
                }
            }
        }
        if state.focusTarget == .composer || state.composerFocused {
            setFocus(.none)
        }
        state.flowCatchUpExpanded = false
        state.activeNowTriageFlowItemId = nil
        state.workQuickCaptureOpen = false
        if let prevDetailId = state.activeWorkDetailId {
            if recordBackStack && prevDetailId != workId {
                if state.workDetailBackStack.last != prevDetailId {
                    state.workDetailBackStack.append(prevDetailId)
                    if state.workDetailBackStack.count > 24 {
                        state.workDetailBackStack.removeFirst(state.workDetailBackStack.count - 24)
                    }
                }
            }
        } else {
            state.workDetailSavedScrollY = state.flowScrollY
            state.workDetailBackStack.removeAll()
        }
        state.workLandPreviewRequestGen &+= 1
        state.workQuickCaptureFocused = false
        state.selectedWorkId = workId
        state.selectedFlowItemId = (state.flowDisplayMode == .focus) ? "work:\(workId)" : workId
        state.activeWorkDetailId = workId
        state.workDetailExecutionExpanded = false
        state.workDetailFinishConfirmOpen = false
        state.workDetailFinishPreview = nil
        state.workDetailFinishPreviewWorkId = nil
        state.workDetailFinishPreviewSessionId = nil
        state.workDetailFinishLoading = false
        state.flowScrollSpring.snap(to: 0)
        state.flowScrollY = 0
        state.markDirty()
    }

    public func closeWorkDetail(popToRoot: Bool = false) {
        guard let currentId = state.activeWorkDetailId else { return }
        if !popToRoot && !state.workDetailBackStack.isEmpty {
            let snap = state.effectiveFlowSnapshot
            while let prevId = state.workDetailBackStack.popLast() {
                // Skip self-entries (e.g. A -> B -> A where B vanished) so Back is NEVER a dead click!
                if prevId == currentId { continue }
                if snap == nil || state.findWorkItem(id: prevId, in: snap!) != nil {
                    openWorkDetail(workId: prevId, recordBackStack: false)
                    return
                }
            }
        }
        state.workDetailBackStack.removeAll()
        state.workLandPreviewRequestGen &+= 1
        state.activeWorkDetailId = nil
        state.workDetailFinishConfirmOpen = false
        state.workDetailFinishPreview = nil
        state.workDetailFinishPreviewWorkId = nil
        state.workDetailFinishPreviewSessionId = nil
        state.workDetailFinishLoading = false
        let restoredScroll = max(0, state.workDetailSavedScrollY)
        state.flowScrollSpring.snap(to: restoredScroll)
        state.flowScrollY = restoredScroll
        if let snap = state.effectiveFlowSnapshot {
            if state.flowDisplayMode == .focus {
                let visibleNowIds = state.navigableNowIds(in: snap)
                let workNowKey = "work:\(currentId)"
                if visibleNowIds.contains(workNowKey) {
                    state.selectedFlowItemId = workNowKey
                    state.selectedWorkId = currentId
                } else {
                    state.selectedFlowItemId = visibleNowIds.first
                    if let first = visibleNowIds.first, first.hasPrefix("work:") {
                        state.selectedWorkId = String(first.dropFirst(5))
                    }
                }
            } else {
                let visibleIds = state.navigableMilestonesWorkIds(in: snap)
                if let cur = state.selectedWorkId, !visibleIds.contains(cur) {
                    state.selectedWorkId = visibleIds.first
                    state.selectedFlowItemId = state.selectedWorkId
                } else {
                    state.selectedFlowItemId = state.selectedWorkId
                }
            }
        }
        state.markDirty()
    }

    /// Scrolls the Flow/Work viewport to keep the Quick Capture bar and its option pills visible above
    /// the software keyboard, accounting for any expanded Catch-Up Brief above Quick Capture.
    public func revealQuickCaptureInViewport() {
        guard state.companionSlots.contains(.flow),
              state.activeWorkDetailId == nil,
              state.activeNowTriageFlowItemId == nil,
              state.workQuickCaptureFocused else { return }
        let maxScroll = max(0.0, state.flowMaxScrollY)
        guard let frame = state.workQuickCaptureFrameY else {
            if state.flowScrollY > 24 {
                state.flowScrollY = 0
                state.flowScrollSpring.animate(to: 0)
                state.markDirty()
            }
            return
        }
        let vpH = max(100.0, Double(state.workViewportHeightPt))
        let topPad: Double = 10.0
        let bottomPad: Double = 14.0
        let minY = Double(frame.minY)
        let maxY = Double(frame.maxY)
        let curY = state.flowScrollY

        var targetY = curY
        if maxY - curY > vpH - bottomPad {
            // Quick Capture extends below the visible area (e.g. keyboard lifted or Brief expanded above it):
            // bring its top cleanly into view near the top of the viewport so both input + option pills fit.
            targetY = max(0.0, minY - topPad)
        } else if minY - curY < topPad {
            targetY = max(0.0, minY - topPad)
        }
        if maxScroll > 0 {
            targetY = min(maxScroll, targetY)
        }
        if abs(targetY - curY) > 1.0 {
            state.flowScrollY = targetY
            state.flowScrollSpring.animate(to: targetY)
            state.markDirty()
        }
    }

    /// Explicit touch/edge-swipe navigation unwind for iOS & compact layouts:
    /// unwinds Flow-owned peeked Proof -> Land confirmation -> WorkDetailView -> Work list cleanly,
    /// even when focus moved into `.diffs` / `.surface` / `.fileViewer` / `.orchestration` during inspection.
    @discardableResult
    public func unwindWorkOrProofNavigation() -> Bool {
        guard state.companionSlots.contains(.flow) else { return false }
        switch state.focusTarget {
        case .diffs, .webPreview, .swiftuiPreview, .terminal, .documentReviewNote:
            setFocus(.none)
        default:
            break
        }
        if let peeked = state.flowPeekedSlotKind,
           peeked != .flow,
           state.companionSlots.contains(peeked) {
            let hadWeb = state.hasWebSlotOpen
            let hadAppWindow = (peeked == .appWindow)
            state.companionSlots.removeAll { $0 == peeked }
            state.flowPeekedSlotKind = nil
            if let flowIdx = state.companionSlots.firstIndex(of: .flow) {
                state.activeFullscreenSlotIndex = flowIdx
            } else {
                state.activeFullscreenSlotIndex = 0
            }
            if state.flowDisplayMode == .work && state.activeWorkDetailId == nil {
                if let savedId = state.flowPeekSavedWorkId {
                    state.selectedWorkId = savedId
                    state.selectedFlowItemId = savedId
                }
                if let savedY = state.flowPeekSavedScrollY {
                    let clamped = max(0, min(state.flowMaxScrollY > 0 ? state.flowMaxScrollY : savedY, savedY))
                    state.flowScrollSpring.snap(to: clamped)
                    state.flowScrollY = clamped
                }
            }
            state.flowPeekSavedWorkId = nil
            state.flowPeekSavedScrollY = nil
            if hadAppWindow {
                state.selectedAppWindowID = nil
                state.capturedAppWindow = nil
                state.onStopAppWindowCapture?()
            }
            if hadWeb != state.hasWebSlotOpen {
                state.onWebContentChanged?()
            }
            hostDelegate?.syncOSRLifecycle()
            hostDelegate?.syncTerminalLifecycle()
            state.markDirty()
            return true
        }
        if state.workDetailFinishConfirmOpen {
            state.workLandPreviewRequestGen &+= 1
            state.workDetailFinishConfirmOpen = false
            state.workDetailFinishLoading = false
            state.workDetailFinishPreview = nil
            state.workDetailFinishPreviewSessionId = nil
            state.markDirty()
            return true
        }
        if state.activeWorkDetailId != nil {
            closeWorkDetail()
            return true
        }
        if state.activeNowTriageFlowItemId != nil {
            state.activeNowTriageFlowItemId = nil
            state.markDirty()
            return true
        }
        return false
    }

    /// Re-validates any open Land-to-Branch preview against the freshly applied Flow snapshot,
    /// using the refreshed `workItem.sessionId` so a reassigned item never shows a stale session's preview.
    public func refreshOpenLandPreviewFromCurrentSnapshot() {
        guard state.workDetailFinishConfirmOpen,
              !state.workDetailLandingInFlight,
              let wid = state.activeWorkDetailId,
              state.workDetailFinishPreviewWorkId == wid,
              let snap = state.effectiveFlowSnapshot else { return }
        guard let freshItem = state.findWorkItem(id: wid, in: snap),
              freshItem.hasUnlandedWorktree == true,
              let freshSid = freshItem.sessionId, !freshSid.isEmpty else {
            state.workLandPreviewRequestGen &+= 1
            state.workDetailFinishConfirmOpen = false
            state.workDetailFinishLoading = false
            state.workDetailFinishPreview = nil
            state.workDetailFinishPreviewSessionId = nil
            state.markDirty()
            return
        }
        requestFinishPreview(workId: wid, sessionId: freshSid, preserveError: true)
    }

    /// Refreshes Flow + Work snapshot (which automatically chains `/api/work?includeDone=1` when
    /// `workShowDone` is on) and then re-validates any open Land-to-Branch preview using the
    /// refreshed item's `sessionId` under `hostGen` and `workLandPreviewRequestGen` guards.
    public func refreshFlowAndWorkSnapshot() {
        guard let client else { return }
        let pinnedHostGen = client.currentHostSwitchGen
        let pinnedPreviewGen = state.workLandPreviewRequestGen
        let openLandWorkId: String? = state.workDetailFinishConfirmOpen ? state.workDetailFinishPreviewWorkId : nil
        let controllerBox = WeakControllerBox(self)
        Task {
            let freshSnap = await client.fetchFlowSnapshot()
            if state.flowDisplayMode == .routines {
                _ = await client.fetchRoutines()
            }
            guard freshSnap != nil, let wid = openLandWorkId else { return }
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller,
                      client.currentHostSwitchGen == pinnedHostGen,
                      ctrl.state.activeWorkDetailId == wid,
                      ctrl.state.workDetailFinishConfirmOpen,
                      !ctrl.state.workDetailLandingInFlight else { return }
                // Allow refresh if preview gen is unchanged OR was invalidated by applyFlowSnapshot due to session reassignment
                let sessionInvalidated = (ctrl.state.workDetailFinishPreviewSessionId == nil && ctrl.state.workDetailFinishPreview == nil)
                guard ctrl.state.workLandPreviewRequestGen == pinnedPreviewGen || sessionInvalidated else { return }
                ctrl.refreshOpenLandPreviewFromCurrentSnapshot()
            }
        }
    }

    /// Computes or reuses a stable per-draft idempotency `operationId` for Quick Capture retries.
    public func resolveQuickCaptureOperationId(
        title: String,
        kind: WorkQuickCaptureKind = .task,
        startGoal: Bool,
        createWorktree: Bool,
        cwd: String?
    ) -> String {
        let sig = "\(kind.rawValue)|\(title)|\(startGoal ? 1 : 0)|\(createWorktree ? 1 : 0)|\(cwd ?? "")"
        if state.pendingQuickCaptureSignature == sig,
           let existing = state.pendingQuickCaptureOperationId,
           !existing.isEmpty {
            return existing
        }
        let fresh = SuperspaceClient.makeWorkOperationId(prefix: "native-work-capture")
        state.pendingQuickCaptureSignature = sig
        state.pendingQuickCaptureOperationId = fresh
        return fresh
    }

    private func submitWorkQuickCapture() {
        hostDelegate?.discardIMEIfNeeded()
        guard !state.workQuickCaptureSubmitting else { return }
        let submittedRawText = state.workQuickCaptureText
        let title = submittedRawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            state.workQuickCaptureError = nil
            state.workQuickCaptureFocused = false
            state.workQuickCaptureOpen = false
            state.markDirty()
            return
        }
        if title.utf16.count > WorkspaceState.maxQuickCaptureUTF16Length {
            state.workQuickCaptureError = "Title must be \(WorkspaceState.maxQuickCaptureUTF16Length) characters or fewer (\(title.utf16.count)/\(WorkspaceState.maxQuickCaptureUTF16Length))."
            state.markDirty()
            return
        }
        let kind = state.workQuickCaptureKind
        let startGoal = (kind == .task) ? state.workQuickCaptureStartGoal : false
        let createWorktree = (kind == .task) ? state.workQuickCaptureCreateWorktree : false
        let selectedRepo = state.resolvedQuickCaptureRepo(in: state.effectiveFlowSnapshot)
        let cwd = selectedRepo?.path ?? state.activeSession?.cwd
        let opId = resolveQuickCaptureOperationId(title: title, kind: kind, startGoal: startGoal, createWorktree: createWorktree, cwd: cwd)
        state.workQuickCaptureError = nil

        guard let client else {
            // Local/demo fallback so offline capture stays responsive
            let localItem = FlowWorkItemModel(
                id: "local-work-\(UUID().uuidString.prefix(8).lowercased())",
                kind: kind.rawValue,
                projectKey: cwd,
                projectName: selectedRepo?.label ?? state.activeSession?.projectName ?? "superspace",
                title: title,
                status: startGoal ? "active" : "pending",
                derivedState: startGoal ? "working" : "pending",
                working: startGoal,
                revision: 1,
                createdAt: Date().timeIntervalSince1970 * 1000,
                updatedAt: Date().timeIntervalSince1970 * 1000
            )
            if let snap = state.flowSnapshot {
                let updated = FlowSnapshotModel(
                    generatedAt: snap.generatedAt,
                    focus: snap.focus,
                    decisions: snap.decisions,
                    snoozed: snap.snoozed,
                    streams: snap.streams,
                    outcomes: snap.outcomes,
                    workingCount: snap.workingCount,
                    needsYouCount: snap.needsYouCount,
                    openDecisionCount: snap.openDecisionCount,
                    goalsWaitingCount: snap.goalsWaitingCount,
                    workItems: [localItem] + snap.workItems,
                    unlinkedActiveSessions: snap.unlinkedActiveSessions,
                    runningWorkCount: snap.runningWorkCount + (startGoal ? 1 : 0),
                    digest: snap.digest
                )
                state.applyFlowSnapshot(updated)
            }
            if state.workQuickCaptureText == submittedRawText {
                state.workQuickCaptureText = ""
            }
            state.workQuickCaptureStartGoal = false
            state.workQuickCaptureCreateWorktree = false
            state.workQuickCaptureFocused = false
            state.workQuickCaptureOpen = false
            state.workQuickCaptureKind = .task
            state.invalidateQuickCaptureOperation()
            state.selectedWorkId = localItem.id
            state.composerStatusNote = kind == .milestone ? "Added milestone" : "Added task"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            state.markDirty()
            return
        }

        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        state.workQuickCaptureSubmitting = true
        state.markDirty()
        Task {
            // Pass ONLY `cwd` (`projectKey: nil`) so the host authoritatively canonicalizes subdirectory
            // captures via `resolveProjectKey(cwd)` instead of splitting subdirectory captures from repo root!
            let res = await client.createWorkItem(
                title: title,
                kind: kind.rawValue,
                projectKey: nil,
                cwd: cwd,
                startGoal: startGoal,
                createWorktree: createWorktree,
                operationId: opId,
                expectedHostGen: pinnedHostGen
            )
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller else { return }
                // Guard host switch generation BEFORE touching `workQuickCaptureSubmitting` so an old host's
                // late response can NEVER unlock an in-flight capture on the newly connected host!
                guard client.currentHostSwitchGen == pinnedHostGen else {
                    return
                }
                ctrl.state.workQuickCaptureSubmitting = false
                if res.ok {
                    // Only clear draft if text was not concurrently edited
                    if ctrl.state.workQuickCaptureText == submittedRawText {
                        ctrl.state.workQuickCaptureEditor.reset(text: "")
                    }
                    ctrl.state.workQuickCaptureStartGoal = false
                    ctrl.state.workQuickCaptureCreateWorktree = false
                    ctrl.state.workQuickCaptureFocused = false
                    ctrl.state.workQuickCaptureOpen = false
                    ctrl.state.workQuickCaptureKind = .task
                    ctrl.state.invalidateQuickCaptureOperation()
                    if let wid = res.workItem?.id {
                        ctrl.state.selectedWorkId = wid
                        ctrl.state.selectedFlowItemId = wid
                    }
                    ctrl.state.composerStatusNote = res.message
                    ctrl.state.composerStatusExpiry = ctrl.state.elapsedTime + 2.8
                } else {
                    // Preserve `pendingQuickCaptureOperationId` so retrying reuses the exact same idempotency receipt!
                    ctrl.state.workQuickCaptureError = res.message
                }
                ctrl.state.markDirty()
            }
        }
    }

    private static let workUndoToastDurationSeconds: Double = 5.0

    @discardableResult
    private func applyOptimisticWorkOverride(
        workId: String,
        baseRevision: Int,
        mutate: (inout WorkspaceState.OptimisticWorkOverride) -> Void
    ) -> UInt64 {
        state.optimisticWorkOverrideSeq &+= 1
        let seq = state.optimisticWorkOverrideSeq
        var ov = state.optimisticWorkOverridesById[workId] ?? WorkspaceState.OptimisticWorkOverride(
            baseRevision: baseRevision,
            seq: seq
        )
        ov.seq = seq
        mutate(&ov)
        state.optimisticWorkOverridesById[workId] = ov
        return seq
    }

    private func rollbackOptimisticWorkOverride(workId: String, toastId: UInt64?) {
        // Unconditionally clear ALL optimistic overrides for `workId` and cancel any queued Undo
        // targeting this item/toast so a failed forward mutation can NEVER leave a stale Undo override behind!
        state.optimisticWorkOverridesById.removeValue(forKey: workId)
        if let tid = toastId {
            state.pendingWorkUndosByToastId.removeValue(forKey: tid)
        }
        state.pendingWorkUndosByToastId = state.pendingWorkUndosByToastId.filter { $0.value.workId != workId }
        if let activeToast = state.activeWorkUndoToast, activeToast.id == toastId || activeToast.workId == workId {
            state.activeWorkUndoToast = nil
            state.workUndoToastSpring.snap(to: 0.0)
        }
    }

    @discardableResult
    private func showWorkUndoToast(
        workId: String,
        title: String,
        label: String,
        kind: WorkspaceState.WorkUndoToast.Kind,
        baseRevision: Int,
        forwardInFlight: Bool
    ) -> UInt64 {
        state.workUndoToastSeq &+= 1
        let tid = state.workUndoToastSeq
        let wasHidden = (state.activeWorkUndoToast == nil)
        state.activeWorkUndoToast = WorkspaceState.WorkUndoToast(
            id: tid,
            workId: workId,
            title: title,
            label: label,
            kind: kind,
            baseRevision: baseRevision,
            settledRevision: nil,
            forwardInFlight: forwardInFlight,
            expiresAt: state.elapsedTime + Self.workUndoToastDurationSeconds
        )
        if wasHidden && state.workUndoToastSpring.position < 0.01 {
            state.workUndoToastSpring.snap(to: 0.0)
        }
        state.workUndoToastSpring.animate(to: 1.0)
        state.composerStatusNote = label
        state.composerStatusExpiry = state.elapsedTime + 2.4
        return tid
    }

    /// True when reopening `item` would clear recorded completion provenance (`shippedAt` / `shippedBy`)
    /// that a subsequent `status: "done"` Undo could not faithfully restore.
    private static func hasLossyReopenProvenance(_ item: FlowWorkItemModel?) -> Bool {
        guard let item else { return false }
        if item.shippedAt != nil { return true }
        if let by = item.shippedBy?.trimmingCharacters(in: .whitespacesAndNewlines), !by.isEmpty {
            return true
        }
        return false
    }

    private func performWorkStatusPatch(workId: String, status: String, expectedRevision: Int, successNote: String) {
        guard !isWorkMutationBlocked(targetId: workId) else { return }
        let baselineItem = state.effectiveFlowSnapshot.flatMap { state.findWorkItem(id: workId, in: $0) }
        let prevStatus = baselineItem?.status ?? (status == "done" ? "active" : "done")
        let prevDerived = baselineItem?.derivedState ?? prevStatus
        let itemTitle = baselineItem?.title ?? "Work item"
        let isReopeningWithProvenance = (status != "done" && status != "canceled") && Self.hasLossyReopenProvenance(baselineItem)

        state.workErrorsById.removeValue(forKey: workId)
        let overrideSeq = applyOptimisticWorkOverride(workId: workId, baseRevision: expectedRevision) { ov in
            ov.status = status
            ov.derivedState = status
        }
        let toastId: UInt64?
        if isReopeningWithProvenance {
            // Reopening clears host shippedAt/shippedBy provenance; keep Undo strictly lossless by omitting toast.
            toastId = nil
            state.composerStatusNote = successNote
            state.composerStatusExpiry = state.elapsedTime + 2.4
        } else {
            toastId = showWorkUndoToast(
                workId: workId,
                title: itemTitle,
                label: successNote,
                kind: .status(previousStatus: prevStatus, previousDerivedState: prevDerived, appliedStatus: status),
                baseRevision: expectedRevision,
                forwardInFlight: client != nil
            )
        }
        armWorkMutationCooldown(targetId: workId)

        guard let client else {
            state.markDirty()
            return
        }
        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        state.workActionInFlightIds.insert(workId)
        state.markDirty()
        Task {
            let res = await client.updateWorkItem(
                workId: workId,
                status: status,
                expectedRevision: expectedRevision,
                expectedHostGen: pinnedHostGen
            )
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller else { return }
                ctrl.state.workActionInFlightIds.remove(workId)
                guard client.currentHostSwitchGen == pinnedHostGen else {
                    ctrl.state.markDirty()
                    return
                }
                ctrl.armWorkMutationCooldown(targetId: workId)
                if res.ok {
                    ctrl.state.workErrorsById.removeValue(forKey: workId)
                    let settledRev = res.workItem?.revision ?? (expectedRevision + 1)
                    if let tid = toastId, let queuedUndo = ctrl.state.pendingWorkUndosByToastId.removeValue(forKey: tid) {
                        ctrl.dispatchReverseWorkMutation(toast: queuedUndo, expectedRevision: settledRev)
                    } else {
                        if ctrl.state.optimisticWorkOverridesById[workId]?.seq == overrideSeq {
                            ctrl.state.optimisticWorkOverridesById.removeValue(forKey: workId)
                        }
                        if let tid = toastId, var toast = ctrl.state.activeWorkUndoToast, toast.id == tid {
                            toast.settledRevision = settledRev
                            toast.forwardInFlight = false
                            ctrl.state.activeWorkUndoToast = toast
                        }
                    }
                } else {
                    ctrl.rollbackOptimisticWorkOverride(workId: workId, toastId: toastId)
                    ctrl.state.workErrorsById[workId] = res.message
                    if res.statusCode != 409 {
                        ctrl.refreshFlowAndWorkSnapshot()
                    }
                }
                ctrl.state.markDirty()
            }
        }
    }

    private func performWorkSnoozePatch(workId: String, expectedRevision: Int, durationMs: Int?) {
        guard !isWorkMutationBlocked(targetId: workId) else { return }
        let baselineItem = state.effectiveFlowSnapshot.flatMap { state.findWorkItem(id: workId, in: $0) }
        let rawBaseline = state.effectiveFlowSnapshot.flatMap { state.findRawWorkItem(id: workId, in: $0) }
        let prevSnoozedUntil = baselineItem?.snoozedUntil
        let expectedSnoozeVersion = rawBaseline?.snoozeVersion ?? baselineItem?.snoozeVersion
        let itemTitle = baselineItem?.title ?? "Work item"
        let snoozeUntil: Double = durationMs.map { Date().timeIntervalSince1970 * 1000.0 + Double(max(60_000, $0)) } ?? 0
        let toastLabel = durationMs != nil ? "Snoozed" : "Unsnoozed"

        state.workErrorsById.removeValue(forKey: workId)
        let overrideSeq = applyOptimisticWorkOverride(workId: workId, baseRevision: expectedRevision) { ov in
            ov.snoozeUntilMs = snoozeUntil
        }
        let toastId = showWorkUndoToast(
            workId: workId,
            title: itemTitle,
            label: toastLabel,
            kind: .snooze(previousSnoozedUntil: prevSnoozedUntil, appliedDurationMs: durationMs),
            baseRevision: expectedRevision,
            forwardInFlight: client != nil
        )
        armWorkMutationCooldown(targetId: workId)

        guard let client else {
            state.markDirty()
            return
        }
        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        state.workActionInFlightIds.insert(workId)
        state.markDirty()
        Task {
            let res = await client.updateWorkItem(
                workId: workId,
                snoozeUntil: snoozeUntil,
                expectedSnoozeVersion: expectedSnoozeVersion,
                expectedRevision: expectedRevision,
                expectedHostGen: pinnedHostGen
            )
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller else { return }
                ctrl.state.workActionInFlightIds.remove(workId)
                guard client.currentHostSwitchGen == pinnedHostGen else {
                    ctrl.state.markDirty()
                    return
                }
                ctrl.armWorkMutationCooldown(targetId: workId)
                if res.ok {
                    ctrl.state.workErrorsById.removeValue(forKey: workId)
                    let settledRev = res.workItem?.revision ?? expectedRevision
                    let settledSnoozeVer = res.snoozeVersion
                    if let queuedUndo = ctrl.state.pendingWorkUndosByToastId.removeValue(forKey: toastId) {
                        ctrl.dispatchReverseWorkMutation(
                            toast: queuedUndo,
                            expectedRevision: settledRev,
                            expectedSnoozeVersion: settledSnoozeVer
                        )
                    } else {
                        if ctrl.state.optimisticWorkOverridesById[workId]?.seq == overrideSeq {
                            ctrl.state.optimisticWorkOverridesById.removeValue(forKey: workId)
                        }
                        if var toast = ctrl.state.activeWorkUndoToast, toast.id == toastId {
                            toast.settledRevision = settledRev
                            toast.settledSnoozeVersion = settledSnoozeVer
                            toast.forwardInFlight = false
                            ctrl.state.activeWorkUndoToast = toast
                        }
                    }
                } else {
                    ctrl.rollbackOptimisticWorkOverride(workId: workId, toastId: toastId)
                    ctrl.state.workErrorsById[workId] = res.message
                    if res.statusCode != 409 {
                        ctrl.refreshFlowAndWorkSnapshot()
                    }
                }
                ctrl.state.markDirty()
            }
        }
    }

    private func performWorkArchive(workId: String, expectedRevision: Int) {
        guard !isWorkMutationBlocked(targetId: workId) else { return }
        let baselineItem = state.effectiveFlowSnapshot.flatMap { state.findWorkItem(id: workId, in: $0) }
        let itemTitle = baselineItem?.title ?? "Work item"
        let prevSnoozedUntil = baselineItem?.snoozedUntil

        state.workErrorsById.removeValue(forKey: workId)
        state.workCompletedFetchSeq &+= 1
        state.evictFromCompletedCache(workId: workId)
        let overrideSeq = applyOptimisticWorkOverride(workId: workId, baseRevision: expectedRevision) { ov in
            ov.archived = true
        }
        if state.activeWorkDetailId == workId {
            closeWorkDetail()
        }
        let toastId = showWorkUndoToast(
            workId: workId,
            title: itemTitle,
            label: "Archived",
            kind: .archive(previousSnoozedUntil: prevSnoozedUntil),
            baseRevision: expectedRevision,
            forwardInFlight: client != nil
        )
        armWorkMutationCooldown(targetId: workId)

        guard let client else {
            state.markDirty()
            return
        }
        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        state.workActionInFlightIds.insert(workId)
        state.markDirty()
        Task {
            let res = await client.archiveWorkItem(
                workId: workId,
                expectedRevision: expectedRevision,
                expectedHostGen: pinnedHostGen
            )
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller else { return }
                ctrl.state.workActionInFlightIds.remove(workId)
                guard client.currentHostSwitchGen == pinnedHostGen else {
                    ctrl.state.markDirty()
                    return
                }
                ctrl.armWorkMutationCooldown(targetId: workId)
                if res.ok {
                    ctrl.state.workErrorsById.removeValue(forKey: workId)
                    let settledRev = res.workItem?.revision ?? (expectedRevision + 1)
                    if let queuedUndo = ctrl.state.pendingWorkUndosByToastId.removeValue(forKey: toastId) {
                        ctrl.dispatchReverseWorkMutation(toast: queuedUndo, expectedRevision: settledRev)
                    } else {
                        if ctrl.state.optimisticWorkOverridesById[workId]?.seq == overrideSeq {
                            ctrl.state.optimisticWorkOverridesById.removeValue(forKey: workId)
                        }
                        if var toast = ctrl.state.activeWorkUndoToast, toast.id == toastId {
                            toast.settledRevision = settledRev
                            toast.forwardInFlight = false
                            ctrl.state.activeWorkUndoToast = toast
                        }
                    }
                } else {
                    ctrl.rollbackOptimisticWorkOverride(workId: workId, toastId: toastId)
                    ctrl.state.workErrorsById[workId] = res.message
                    if res.statusCode != 409 {
                        ctrl.refreshFlowAndWorkSnapshot()
                    }
                }
                ctrl.state.markDirty()
            }
        }
    }

    private func performWorkUndoMutation() {
        guard let toast = state.activeWorkUndoToast else { return }
        let workId = toast.workId
        state.activeWorkUndoToast = nil
        state.workUndoToastSpring.snap(to: 0.0)
        state.workErrorsById.removeValue(forKey: workId)
        // Explicit user Undo bypasses cooldown from the forward action it is reversing.
        state.workActionCooldownUntilById.removeValue(forKey: workId)

        // Immediately reflect the reversed state at 0ms
        switch toast.kind {
        case .status(let prevStatus, let prevDerived, _):
            if client == nil {
                state.optimisticWorkOverridesById.removeValue(forKey: workId)
            } else {
                _ = applyOptimisticWorkOverride(workId: workId, baseRevision: toast.settledRevision ?? toast.baseRevision) { ov in
                    ov.status = prevStatus
                    ov.derivedState = prevDerived
                }
            }
        case .snooze(let prevSnoozedUntil, _):
            if client == nil {
                state.optimisticWorkOverridesById.removeValue(forKey: workId)
            } else {
                _ = applyOptimisticWorkOverride(workId: workId, baseRevision: toast.settledRevision ?? toast.baseRevision) { ov in
                    ov.snoozeUntilMs = prevSnoozedUntil ?? 0
                }
            }
        case .archive(let prevSnoozedUntil):
            if let snoozeMs = prevSnoozedUntil, snoozeMs > Date().timeIntervalSince1970 * 1000.0, client != nil {
                _ = applyOptimisticWorkOverride(workId: workId, baseRevision: toast.settledRevision ?? toast.baseRevision) { ov in
                    ov.archived = false
                    ov.snoozeUntilMs = snoozeMs
                }
            } else {
                state.optimisticWorkOverridesById.removeValue(forKey: workId)
            }
        }

        guard client != nil else {
            state.markDirty()
            return
        }

        if toast.forwardInFlight {
            // Queue the reverse server mutation to fire the instant the forward request settles with the real revision.
            state.pendingWorkUndosByToastId[toast.id] = toast
            state.markDirty()
            return
        }

        let liveItem = state.effectiveFlowSnapshot.flatMap { state.findRawWorkItem(id: workId, in: $0) }
        let expectedRev = toast.settledRevision ?? liveItem?.revision ?? (toast.baseRevision + 1)
        let expectedSnoozeVer = toast.settledSnoozeVersion ?? liveItem?.snoozeVersion
        dispatchReverseWorkMutation(toast: toast, expectedRevision: expectedRev, expectedSnoozeVersion: expectedSnoozeVer)
    }

    private func dispatchReverseWorkMutation(
        toast: WorkspaceState.WorkUndoToast,
        expectedRevision: Int,
        expectedSnoozeVersion: Int? = nil
    ) {
        guard let client else { return }
        let workId = toast.workId
        let pinnedHostGen = client.currentHostSwitchGen
        let controllerBox = WeakControllerBox(self)
        let nowMs = Date().timeIntervalSince1970 * 1000.0

        let reverseSeq: UInt64? = {
            switch toast.kind {
            case .status(let prevStatus, let prevDerived, _):
                return applyOptimisticWorkOverride(workId: workId, baseRevision: expectedRevision) { ov in
                    ov.status = prevStatus
                    ov.derivedState = prevDerived
                }
            case .snooze(let prevSnoozedUntil, _):
                return applyOptimisticWorkOverride(workId: workId, baseRevision: expectedRevision) { ov in
                    ov.snoozeUntilMs = prevSnoozedUntil ?? 0
                }
            case .archive(let prevSnoozedUntil):
                if let snoozeMs = prevSnoozedUntil, snoozeMs > nowMs {
                    return applyOptimisticWorkOverride(workId: workId, baseRevision: expectedRevision) { ov in
                        ov.archived = false
                        ov.snoozeUntilMs = snoozeMs
                    }
                }
                state.optimisticWorkOverridesById.removeValue(forKey: workId)
                return nil
            }
        }()

        state.workActionInFlightIds.insert(workId)
        state.markDirty()
        Task {
            let res: WorkActionResult
            switch toast.kind {
            case .status(let prevStatus, _, _):
                res = await client.updateWorkItem(
                    workId: workId,
                    status: prevStatus,
                    expectedRevision: expectedRevision,
                    expectedHostGen: pinnedHostGen
                )
            case .snooze(let prevSnoozedUntil, _):
                res = await client.updateWorkItem(
                    workId: workId,
                    snoozeUntil: prevSnoozedUntil ?? 0,
                    expectedSnoozeVersion: expectedSnoozeVersion,
                    expectedRevision: expectedRevision,
                    expectedHostGen: pinnedHostGen
                )
            case .archive(let prevSnoozedUntil):
                let restoredSnooze: Double? = (prevSnoozedUntil != nil && prevSnoozedUntil! > nowMs) ? prevSnoozedUntil : nil
                res = await client.updateWorkItem(
                    workId: workId,
                    snoozeUntil: restoredSnooze,
                    archived: false,
                    expectedRevision: expectedRevision,
                    expectedHostGen: pinnedHostGen
                )
            }
            DispatchQueue.main.async {
                guard let ctrl = controllerBox.controller else { return }
                ctrl.state.workActionInFlightIds.remove(workId)
                guard client.currentHostSwitchGen == pinnedHostGen else {
                    ctrl.state.markDirty()
                    return
                }
                ctrl.armWorkMutationCooldown(targetId: workId)
                if res.ok {
                    ctrl.state.workErrorsById.removeValue(forKey: workId)
                    if let rSeq = reverseSeq, ctrl.state.optimisticWorkOverridesById[workId]?.seq == rSeq {
                        ctrl.state.optimisticWorkOverridesById.removeValue(forKey: workId)
                    }
                } else {
                    ctrl.rollbackOptimisticWorkOverride(workId: workId, toastId: nil)
                    ctrl.state.workErrorsById[workId] = res.message
                    if res.statusCode != 409 {
                        ctrl.refreshFlowAndWorkSnapshot()
                    }
                }
                ctrl.state.markDirty()
            }
        }
    }

    private func handleSettingsSurfaceAction(_ action: SettingsSurfaceAction) {
        switch action {
        case .selectSettingsCategory(let category):
            state.selectedSettingsCategory = category
            state.settingsSearchQuery = ""
            state.settingsSearchFocused = false
            state.settingsNewProfileFocused = false
            state.settingsScrollSpring.snap(to: 0)
            state.settingsScrollY = 0
            if category == .host {
                client?.fetchQuota()
                client?.fetchStartOptions()
            }
            state.markDirty()

        case .focusSettingsSearch:
            focusSettingsSearch()

        case .clearSettingsSearch:
            state.settingsSearchQuery = ""
            state.settingsScrollSpring.snap(to: 0)
            state.settingsScrollY = 0
            state.markDirty()

        case .setLightMode(let light):
            state.setLightMode(light)
            state.currentPreferences.save(to: preferencesURL)
            if state.hasWebSlotOpen {
                hostDelegate?.syncWebContent()
            }

        case .setPaletteContrast(let contrast):
            state.setPaletteContrast(contrast)
            state.currentPreferences.save(to: preferencesURL)
            state.markDirty()

        case .selectCompanionPreset(let preset):
            state.applyCompanionPreset(preset, triggerFeedback: true)
            state.currentPreferences.save(to: preferencesURL)
            state.composerStatusNote = "Preset · \(preset.label)"
            state.composerStatusExpiry = state.elapsedTime + 2.4
            state.markDirty()

        case .setCompanionEyeColor(let color):
            state.setCompanionEyeColor(color, triggerFeedback: true)
            state.currentPreferences.save(to: preferencesURL)

        case .setCompanionVesselFinish(let finish):
            state.setCompanionVesselFinish(finish)
            state.currentPreferences.save(to: preferencesURL)

        case .setCompanionExpressivity(let expressivity):
            state.companionExpressivity = expressivity
            state.currentPreferences.save(to: preferencesURL)
            state.markDirty()

        case .setCompanionIdleStyle(let style):
            state.companionIdleStyle = style
            state.currentPreferences.save(to: preferencesURL)
            state.markDirty()

        case .setPresentationMode(let mode):
            handle(action: .setPresentationMode(mode))

        case .toggleSpaceSummon:
            handle(action: .toggleSpaceSummon)

        case .toggleAmbientAutoTuck:
            handle(action: .toggleAmbientAutoTuck)

        case .setAmbientOrbMode(let mode):
            handle(action: .setAmbientOrbMode(mode))

        case .toggleFiveFingerSpaceGesture:
            state.fiveFingerSpaceGesture.toggle()
            state.currentPreferences.save(to: preferencesURL)
            state.onGesturePreferencesChanged?()
            state.markDirty()

        case .setBackdropStyle(let style):
            state.backdropConfig.style = style
            state.currentPreferences.save(to: preferencesURL)
            state.markDirty()
            if state.backdropConfig.sourceArtifactId != nil {
                client?.saveBackdropArtifact(config: state.backdropConfig)
            }

        case .setBackdropEnvironment(let env):
            state.backdropConfig.environment = env
            state.backdropConfig.customColors = nil
            state.hasLocalEnvironmentPreference = true
            state.currentPreferences.save(to: preferencesURL)
            client?.setWorkspaceEnvironment(env.rawValue)
            state.markDirty()
            if state.backdropConfig.sourceArtifactId != nil {
                client?.saveBackdropArtifact(config: state.backdropConfig)
            }

        case .customizeBackdropWithAgent:
            client?.saveBackdropArtifact(config: state.backdropConfig)
            hostDelegate?.prefillComposer("Update the Backdrop artifact to ")

        case .resetBackdropDefaults:
            let existingArtifactId = state.backdropConfig.sourceArtifactId
            state.backdropConfig = .default
            state.hasLocalEnvironmentPreference = false
            state.currentPreferences.save(to: preferencesURL)
            client?.setWorkspaceEnvironment("twilight")
            if let existingArtifactId {
                var resetArtConfig = BackdropConfig.default
                resetArtConfig.sourceArtifactId = existingArtifactId
                client?.saveBackdropArtifact(config: resetArtConfig)
            }
            state.markDirty()

        case .setPermissionMode(let mode):
            state.defaultPermissionMode = mode
            if let idx = state.newSessionSheet.modes.firstIndex(where: { $0.id == mode }) {
                state.newSessionSheet.selectedModeIndex = idx
            }
            client?.setDefaultPermissionMode(mode: mode)
            if let sid = activeSessionId, let client {
                // Keep UI honest: wait for host HTTP 2xx ack before updating `activePermissionMode` so rejected changes never stick
                client.setPermissionMode(sessionId: sid, mode: mode)
            } else {
                state.activePermissionMode = mode
                state.composerStatusNote = "Default mode: \(permissionModeLabel(mode))"
                state.composerStatusExpiry = state.elapsedTime + 2.5
            }
            state.markDirty()

        case .setVoiceHoldToTalk(let enabled):
            state.voiceHoldToTalkEnabled = enabled
            state.currentPreferences.save(to: preferencesURL)
            state.onVoicePreferencesChanged?()
            state.markDirty()

        case .setVoiceWakePhrase(let phrase):
            if let trimmed = phrase?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                state.wakeWordEnabled = true
                state.wakePhrase = trimmed
            } else {
                state.wakeWordEnabled = false
            }
            state.currentPreferences.save(to: preferencesURL)
            state.onVoicePreferencesChanged?()
            state.markDirty()

        case .setVoiceAutoSend(let autoSend):
            state.voiceAutoSend = autoSend
            state.currentPreferences.save(to: preferencesURL)
            state.onVoicePreferencesChanged?()
            state.markDirty()

        case .setVoiceReplyMode(let mode):
            state.voiceReplyMode = mode
            if mode == .off {
                state.onStopSpeaking?()
            }
            state.currentPreferences.save(to: preferencesURL)
            state.onVoicePreferencesChanged?()
            state.markDirty()

        case .setVoiceReplyPersona(let persona):
            state.voiceReplyPersona = persona
            state.currentPreferences.save(to: preferencesURL)
            state.onVoicePreferencesChanged?()
            state.markDirty()

        case .auditionVoicePersona(let persona):
            state.voiceReplyPersona = persona
            state.currentPreferences.save(to: preferencesURL)
            state.onVoicePreferencesChanged?()
            state.composerStatusNote = "Auditioning \(persona.displayName)…"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            state.onAuditionVoicePersona?(persona)
            state.markDirty()

        case .openPairing:
            openPairHostSheet()

        case .selectSettingsNewProfileBackend(let backend):
            let clean = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ProfileOptionModel.backendSupportsNamedProfiles(clean) else { return }
            state.settingsNewProfileBackend = clean
            state.markDirty()

        case .focusSettingsNewProfileName:
            focusSecondaryTextField(.settingsNewProfileName)

        case .submitSettingsNewProfile:
            guard !state.settingsNewProfileSubmitting else { return }
            let draft = state.settingsNewProfileEditor.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !draft.isEmpty else { return }
            let targetBackend = state.settingsNewProfileBackend.lowercased()
            guard let apiClient = self.client else {
                state.composerStatusNote = "Creating profiles requires a live host"
                state.composerStatusExpiry = state.elapsedTime + 3.0
                state.markDirty()
                return
            }
            let pinnedHostGen = apiClient.currentHostSwitchGen
            let ws = self.state
            ws.settingsNewProfileSubmitting = true
            ws.markDirty()
            Task {
                let res = await apiClient.createProfile(name: draft, backend: targetBackend, expectedHostGen: pinnedHostGen)
                DispatchQueue.main.async {
                    ws.settingsNewProfileSubmitting = false
                    if res.ok {
                        ws.settingsNewProfileEditor.reset(text: "")
                        ws.settingsNewProfileFocused = false
                    }
                    ws.markDirty()
                }
            }

        case .openSettingsProfileLogin(let name, let backend):
            let apiClient = self.client
            let pinnedHostGen = apiClient?.currentHostSwitchGen
            Task {
                _ = await apiClient?.openProfileLogin(name: name, backend: backend, expectedHostGen: pinnedHostGen)
            }

        case .refreshProfilesAndQuota:
            client?.fetchStartOptions()
            client?.fetchQuota()

        case .openDesktopPermissions:
            hostDelegate?.openDesktopPermissionsCoach()

        case .setAllowDesktopMode(let enabled):
            state.desktopSettingsMutationGen &+= 1
            state.allowDesktopMode = enabled
            state.currentPreferences.save(to: preferencesURL)
            client?.updateDesktopSettings(allowDesktopMode: enabled)
            state.onDesktopSettingsChanged?(enabled)
            state.markDirty()

        case .setMLXPointerEnabled(let enabled):
            state.desktopSettingsMutationGen &+= 1
            state.mlxPointerEnabled = enabled
            state.currentPreferences.save(to: preferencesURL)
            client?.updateDesktopSettings(mlxPointerEnabled: enabled)
            state.onDesktopSettingsChanged?(state.allowDesktopMode)
            state.markDirty()

        case .toggleSlot(let kind):
            handle(action: .toggleSlot(kind))

        case .toggleFullscreen:
            handle(action: .toggleFullscreen)

        case .toggleVoice:
            handle(action: .toggleVoice)

        case .toggleHud:
            executePaletteCommand(.toggleHud)

        case .loadStressTest:
            executePaletteCommand(.loadChatStressTest)

        case .shutdownOSR:
            handle(action: .shutdownOSR)

        case .closeSettingsSlot:
            closeSettingsSlot()

        case .checkForUpdates:
            handle(action: .checkForUpdates)

        case .downloadAvailableUpdate:
            handle(action: .downloadAvailableUpdate)

        case .installReadyUpdate:
            handle(action: .installReadyUpdate)

        case .openUpdateReleaseNotes:
            handle(action: .openUpdateReleaseNotes)

        case .toggleAutoCheckUpdates:
            handle(action: .toggleAutoCheckUpdates)

        case .toggleParkPreferences:
            if AppPreferences.hasParkedPreferences(for: preferencesURL) {
                if let restored = AppPreferences.unpark(at: preferencesURL) {
                    state.applyPreferences(restored, immediate: false)
                    state.preferencesParked = false
                    hostDelegate?.syncPresentationMode(summoning: state.presentationMode == .osPlane)
                    hostDelegate?.syncAutoCheckUpdatesPreference()
                    state.onGesturePreferencesChanged?()
                    state.onVoicePreferencesChanged?()
                    state.markDirty()
                }
            } else {
                if AppPreferences.park(current: state.currentPreferences, at: preferencesURL) {
                    state.applyPreferences(AppPreferences(), immediate: false)
                    state.preferencesParked = true
                    hostDelegate?.syncPresentationMode(summoning: state.presentationMode == .osPlane)
                    hostDelegate?.syncAutoCheckUpdatesPreference()
                    state.onGesturePreferencesChanged?()
                    state.onVoicePreferencesChanged?()
                    state.markDirty()
                }
            }
        }
    }

    // MARK: - Canonical Command Palette Dispatcher (Zero Duplication!)

    public func executePaletteCommand(_ id: PaletteCommandID) {
        if commandPalette.isOpen {
            commandPalette.close()
            state.bumpModalInstanceEpoch()
            state.clearKeyboardFocus()
            if state.focusTarget == .commandPalette {
                state.focusTarget = .none
            }
        }

        switch id {
        case .selectSession(let sid):
            handle(action: .selectSession(sid))
        case .selectArtifact(let aid):
            handle(action: .selectArtifact(aid))
        case .toggleSlot(let kind):
            handle(action: .toggleSlot(kind))
        case .newSession:
            handle(action: .promptNewSession)
        case .openGoalLauncher:
            openGoalLauncherSheet()
        case .toggleFullscreen:
            handle(action: .toggleFullscreen)
        case .toggleTheme:
            handle(action: .toggleTheme)
        case .toggleHud:
            state.showHud.toggle()
            if state.showHud {
                client?.fetchQuota()
            }
            state.markDirty()
        case .openSearch:
            selection.searchOpen = true
            setFocus(.findBar)
            if !selection.searchQuery.isEmpty {
                selection.searchDocument(query: selection.searchQuery, entries: state.entries)
                revealActiveFindMatch()
            }
        case .promptPairing:
            handle(action: .promptPairing)
        case .cyclePermissionMode:
            handle(action: .cyclePermissionMode)
        case .interruptTurn:
            handle(action: .interruptTurn)
        case .archiveActiveSession:
            handle(action: .archiveActiveSession)
        case .refreshDiffs:
            handle(action: .refreshDiffs)
        case .activatePreviewPort(let port):
            handle(action: .activatePreviewPort(port))
        case .openSettings:
            if !state.companionSlots.contains(.settings) {
                openSettingsSlot()
            } else {
                setFocus(.settings)
            }
        case .openSettingsCategory(let category):
            state.selectedSettingsCategory = category
            state.settingsSearchQuery = ""
            state.settingsSearchFocused = false
            if !state.companionSlots.contains(.settings) {
                openSettingsSlot()
            } else {
                if let idx = state.companionSlots.firstIndex(of: .settings) {
                    state.activeFullscreenSlotIndex = idx
                }
                setFocus(.settings)
                state.settingsScrollSpring.snap(to: 0)
                state.settingsScrollY = 0
                state.markDirty()
            }
        case .toggleVoice:
            handle(action: .toggleVoice)
        case .toggleVoiceMode:
            handle(action: state.voiceModeActive ? .exitVoiceMode : .enterVoiceMode)
        case .toggleDesktopPilotMode:
            handle(action: .toggleDesktopPilotMode)
        case .retryOutbox:
            handle(action: .retryOutbox)
        case .toggleOSPlane:
            let next: WindowPresentationMode = (state.presentationMode == .osPlane) ? .window : .osPlane
            handle(action: .setPresentationMode(next))
        case .toggleAppWindowSlot:
            handle(action: .toggleSlot(.appWindow))
        case .captureAppWindow(let windowID):
            handle(action: .selectAppWindow(windowID))
        case .focusAppWindow(let windowID):
            // Dedicated focus-only path: NEVER silently start screen capture or clobber companion slots!
            if windowID > 0 {
                if let focusOnly = state.onFocusAppWindowOnly {
                    focusOnly(windowID)
                } else {
                    handle(action: .focusCapturedApp)
                }
            } else {
                handle(action: .focusCapturedApp)
            }
        case .requestSessionBlindReview(let sid, let backend):
            if state.activeSessionId != sid {
                handle(action: .selectSession(sid))
            }
            if let client, !sid.isEmpty {
                client.requestBlindReview(sessionId: sid, targetBackend: backend)
            } else {
                state.composerStatusNote = "Blind second opinion (\(backend)) requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }
        case .openSessionDiffs(let sid):
            if state.activeSessionId != sid {
                handle(action: .selectSession(sid))
            }
            if !state.companionSlots.contains(.diffs) {
                handle(action: .toggleSlot(.diffs))
            } else {
                if let idx = state.companionSlots.firstIndex(of: .diffs) {
                    state.activeFullscreenSlotIndex = idx
                }
                client?.fetchChanges(sessionId: sid)
                state.markDirty()
            }
        case .openSessionConstellation(let sid):
            if state.activeSessionId != sid {
                handle(action: .selectSession(sid))
            }
            if !state.companionSlots.contains(.orchestration) {
                handle(action: .toggleSlot(.orchestration))
            } else {
                if let idx = state.companionSlots.firstIndex(of: .orchestration) {
                    state.activeFullscreenSlotIndex = idx
                }
                client?.fetchOrchestration(sessionId: sid)
                state.markDirty()
            }
        case .archiveSession(let sid):
            if let client, !sid.isEmpty {
                client.archiveSession(sessionId: sid)
            } else {
                state.sessions.removeAll { $0.id == sid }
                if state.activeSessionId == sid {
                    state.activeSessionId = state.sessions.first?.id
                }
                state.markDirty()
            }
        case .openArtifactFullscreen(let aid):
            handle(action: .selectArtifact(aid))
            if !state.isFullscreenTarget {
                state.setFullscreen(true)
            }
            state.markDirty()
        case .loadChatStressTest:
            let payload = StressTestFixtures.makeHeavyChatThread(turnCount: 200)
            commandPalette.close()
            setFocus(.none)
            selection.clearSelection()

            state.sessions.removeAll { $0.id == payload.session.id }
            state.sessions.insert(payload.session, at: 0)
            state.activeSessionId = payload.session.id
            state.activeSessionCwd = payload.session.cwd
            state.entries = payload.entries
            state.toolOutputsById = payload.toolOutputsById
            state.toolInputsById.removeAll()
            state.toolDiffHunksById.removeAll()
            state.toolErrorsById.removeAll()
            state.toolPatchStatsById.removeAll()
            state.toolAgentIdsById.removeAll()
            state.toolChildSessionIdsById.removeAll()
            state.expandedToolIds.removeAll()
            state.expandedActivityGroupIds.removeAll()
            state.expandedOverflowIds.removeAll()
            state.toolMetadataVersion &+= 1
            selection.clearSelection()
            chatVirtualizer?.resetForSessionChange(sessionId: payload.session.id)
            state.turnCheckpoints.removeAll()
            state.liveFocus = nil
            state.liveThoughtPreview = nil
            state.liveThinking = false
            state.liveTurnStartedAt = nil
            state.livePhaseStartedAt = nil
            state.liveActiveTools.removeAll()
            state.liveQueuedMessages.removeAll()
            state.liveThoughtExpanded = false
            state.checklistExpanded = false
            state.pendingRequests.removeAll()
            state.livePartialText = nil
            state.livePhase = "idle"
            state.livePendingCount = 0
            state.activeToolNames.removeAll()
            state.earlierCursor = nil
            state.loadingEarlier = false
            state.scrollSpring.snap(to: 0)
            state.threadScrollY = 0
            state.showHud = true

            hostDelegate?.insertChatImageData(
                payload.inlineImagePNG,
                sessionId: payload.session.id,
                imageKey: payload.inlineImageKey
            )
            state.composerStatusNote = "Loaded 200-turn stress thread (\(payload.entries.count) entries)"
            state.composerStatusExpiry = state.elapsedTime + 3.5
            state.markDirty()

        case .requestBlindReview(let backend):
            if let client, let sid = activeSessionId, !sid.isEmpty {
                client.requestBlindReview(sessionId: sid, targetBackend: backend)
            } else {
                state.composerStatusNote = "Blind second opinion (\(backend)) requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .requestCrossModelHandoff(let backend):
            if let client, let sid = activeSessionId, !sid.isEmpty {
                client.requestCrossModelHandoff(sessionId: sid, targetBackend: backend)
            } else {
                state.composerStatusNote = "Cross-model handoff (\(backend)) requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .forkActiveSession:
            if let client, let sid = activeSessionId, !sid.isEmpty {
                client.forkSession(sessionId: sid)
            } else {
                state.composerStatusNote = "Fork session requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .undoArtifactChange(let artifactId, let targetRevision, let expectedRevision):
            if let client {
                client.restoreArtifactRevision(
                    artifactId: artifactId,
                    targetRevision: targetRevision,
                    expectedRevision: expectedRevision
                )
            } else {
                state.composerStatusNote = "Artifact undo requires live host"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
            }

        case .openWorkspaceFile(let path):
            handle(action: .openWorkspaceFile(path))

        case .launchCouncil(let sessionId):
            handle(action: .launchCouncil(sessionId: sessionId))

        case .checkForUpdates:
            executePaletteCommand(.openSettingsCategory(.general))
            handle(action: .checkForUpdates)

        case .toggleDesktopInk:
            hostDelegate?.toggleDesktopInk()

        case .grantFrontmostExternalApp:
            hostDelegate?.grantFrontmostExternalApp()

        case .openDesktopPermissionsCoach:
            hostDelegate?.openDesktopPermissionsCoach()

        case .triggerDesktopEmergencyStop:
            handle(action: .revokeDesktopControl)

        case .openFlowWork:
            ensureFlowOpenInWorkMode()
            state.activeWorkDetailId = nil
            state.markDirty()

        case .openFlowRoutines:
            ensureFlowOpenInRoutinesMode()
            if let client {
                Task { _ = await client.fetchRoutines() }
            }
            state.markDirty()

        case .newRoutine:
            ensureFlowOpenInRoutinesMode()
            if state.routinesSupported {
                if !state.routineComposer.isOpen {
                    handleRoutineSurfaceAction(.toggleComposerOpen)
                } else {
                    focusSecondaryTextField(.routinePrompt, fromKeyboard: false)
                }
            }
            if let client {
                Task { _ = await client.fetchRoutines() }
            }
            state.markDirty()

        case .openWorkItem(let wid):
            ensureFlowOpenInWorkMode()
            openWorkDetail(workId: wid)

        case .peekWorkItemProof(let wid):
            if let snap = state.effectiveFlowSnapshot,
               let item = state.findWorkItem(id: wid, in: snap),
               let proof = Self.primaryProofRef(for: item) {
                ensureFlowOpenInWorkMode()
                handle(action: .workSurfaceAction(.peekWorkProof(workId: wid, proof: proof)))
            }

        case .startWorkItemGoalInWorktree(let wid):
            handle(action: .workSurfaceAction(.openGoalLauncherForWork(workId: wid, createWorktree: true)))

        case .toggleWorkItemDone(let wid, let markDone, let rev):
            ensureFlowOpenInWorkMode()
            handle(action: .workSurfaceAction(markDone ? .markWorkDone(workId: wid, expectedRevision: rev) : .reopenWorkItem(workId: wid, expectedRevision: rev)))

        case .toggleWorkItemSnooze(let wid, let snooze, let rev):
            ensureFlowOpenInWorkMode()
            handle(action: .workSurfaceAction(snooze ? .snoozeWorkItem(workId: wid, expectedRevision: rev, durationMs: 900_000) : .unsnoozeWorkItem(workId: wid, expectedRevision: rev)))

        case .archiveWorkItemFromPalette(let wid, let rev):
            ensureFlowOpenInWorkMode()
            handle(action: .workSurfaceAction(.archiveWorkItem(workId: wid, expectedRevision: rev)))
        }
    }

    /// Ensures the `.flow` slot is open, focused as the active fullscreen slot when in Fullscreen Sky,
    /// and switched to `.work` so Work rows and floating Undo toasts are always visible.
    private func ensureFlowOpenInWorkMode() {
        if !state.companionSlots.contains(.flow) {
            handle(action: .toggleSlot(.flow))
        }
        if let idx = state.companionSlots.firstIndex(of: .flow) {
            state.activeFullscreenSlotIndex = idx
        }
        state.flowDisplayMode = .work
        state.activeNowTriageFlowItemId = nil
        state.workQuickCaptureFocused = false
        state.workQuickCaptureOpen = false
        state.routineComposer.focusedField = nil
    }

    private func ensureFlowOpenInRoutinesMode() {
        if !state.companionSlots.contains(.flow) {
            handle(action: .toggleSlot(.flow))
        }
        if let idx = state.companionSlots.firstIndex(of: .flow) {
            state.activeFullscreenSlotIndex = idx
        }
        state.flowDisplayMode = .routines
        state.activeNowTriageFlowItemId = nil
        state.activeWorkDetailId = nil
        state.workQuickCaptureFocused = false
        state.workQuickCaptureOpen = false
    }

    private func openWorkspaceFileImpl(path: String, jumpToLine: Int?) {
        guard !path.isEmpty,
              !path.contains("\n"),
              !path.contains("\r"),
              !path.contains("\0") else { return }
        pauseFollowIfUserNavigated(reason: "openWorkspaceFile")
        state.showOrbQuickMenu = false
        state.bumpModalInstanceEpoch()
        setFocus(.none)
        let hadWeb = state.hasWebSlotOpen
        let hadAppWindow = state.hasAppWindowSlotOpen
        if !state.companionSlots.contains(.fileViewer) {
            if state.companionSlots.count < 2 {
                state.companionSlots.append(.fileViewer)
            } else {
                state.companionSlots[1] = .fileViewer
            }
        }
        if let idx = state.companionSlots.firstIndex(of: .fileViewer) {
            state.activeFullscreenSlotIndex = idx
        }
        let alreadyLoadedSameFile = (state.filePreview?.path == path && state.filePreview?.error == nil)
        state.filePreviewLoadingPath = path
        if !alreadyLoadedSameFile {
            state.filePreview = nil
        }
        if let line = jumpToLine, line >= 1 {
            state.fileViewerHighlightPath = path
            state.fileViewerHighlightLine = line
            let targetY = max(0.0, Double(line - 4) * Double(FileViewerView.lineHeightPt))
            state.fileViewerScrollSpring.snap(to: targetY)
            state.fileViewerScrollY = targetY
        } else {
            state.fileViewerHighlightPath = nil
            state.fileViewerHighlightLine = nil
            state.fileViewerScrollSpring.snap(to: 0)
            state.fileViewerScrollY = 0
        }
        if let client, let sid = activeSessionId, !sid.isEmpty, !sid.hasPrefix("offline-") {
            let captured = client.snapshotRequestContextWithHostGen()
            let gen = client.beginFilePreviewFetch()
            Task {
                _ = await client.fetchFilePreview(
                    sessionId: sid,
                    path: path,
                    generation: gen,
                    jumpToLine: jumpToLine,
                    capturedContext: captured.context,
                    capturedHostGen: captured.hostGen
                )
            }
        }
        if hadWeb != state.hasWebSlotOpen {
            state.onWebContentChanged?()
        }
        if hadAppWindow && !state.hasAppWindowSlotOpen {
            state.onStopAppWindowCapture?()
        }
        hostDelegate?.syncOSRLifecycle()
        hostDelegate?.syncTerminalLifecycle()
        state.markDirty()
    }

    /// Dispatches a strictly safe Ari Voice Pulse navigation/triage command.
    /// HARD SECURITY INVARIANT: Never approves, denies, or resolves runtime approvals or decisions.
    /// Follow-ups bind strictly to `lastAnnouncedPulseItem` (revalidated against current snapshot) so
    /// background updates never silently retarget snooze/peek/open onto the wrong item!
    @discardableResult
    public func handleVoicePulseCommand(_ command: VoicePulseCommand) -> Bool {
        func resolvePulseTarget(in snap: FlowSnapshotModel, includeOutcomes: Bool) -> FlowItemModel? {
            if let announced = state.lastAnnouncedPulseItem {
                if let exact = snap.decisions.first(where: { $0.id == announced.id && $0.revision == announced.revision }) {
                    return exact
                }
                if includeOutcomes,
                   let exactOut = snap.outcomes.first(where: { $0.id == announced.id && $0.revision == announced.revision }) {
                    return exactOut
                }
                // Announced target disappeared/changed — fail safe rather than silently acting on a different item!
                return nil
            }
            if let focused = state.resolvedFocusedFlowItem(in: snap) ?? snap.focus ?? snap.decisions.first {
                return focused
            }
            return includeOutcomes ? snap.outcomes.first : nil
        }

        switch command {
        case .briefMe:
            let snap = state.effectiveFlowSnapshot
            if let snap {
                let announcedItem = snap.focus ?? snap.decisions.first ?? snap.outcomes.first
                state.lastAnnouncedPulseItem = announcedItem.map {
                    (id: $0.id, sessionId: $0.sessionId, revision: $0.revision, proof: $0.proof)
                }
            } else {
                state.lastAnnouncedPulseItem = nil
            }
            pinSpokenWorkBriefOrdinals(from: snap)
            // Share one canonical Work-grounded trusted spoken brief across "Catch me up" and Brief button.
            let brief = Self.composeTrustedSpokenCatchUpBrief(snapshot: snap)
            state.voiceModeLastSpokenText = brief
            state.composerStatusNote = "Speaking brief"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            if let speak = state.onSpeakVoicePulse {
                speak(brief)
            } else {
                state.onTriggerVoicePulse?(brief)
            }
            state.markDirty()
            return true

        case .peekProof:
            if let snap = state.effectiveFlowSnapshot,
               let item = resolvePulseTarget(in: snap, includeOutcomes: true),
               let proof = item.proof {
                handle(action: .peekFlowProof(proof))
                if state.voiceModeActive && state.hasPeekableCompanionSlot {
                    state.voiceModePeekVisible = true
                    state.syncVoiceModePeekSpring()
                }
                state.markDirty()
                return true
            }
            if state.lastAnnouncedPulseItem == nil, state.pendingPeekOffer != nil {
                handle(action: .acceptPendingPeekOffer)
                if state.voiceModeActive && state.hasPeekableCompanionSlot {
                    state.voiceModePeekVisible = true
                    state.syncVoiceModePeekSpring()
                }
                state.markDirty()
                return true
            }
            if state.hasPeekableCompanionSlot {
                if state.voiceModeActive {
                    state.voiceModePeekVisible = true
                    state.syncVoiceModePeekSpring()
                }
                state.markDirty()
                return true
            }
            return false

        case .snoozeCurrent:
            if let snap = state.effectiveFlowSnapshot,
               let item = resolvePulseTarget(in: snap, includeOutcomes: false),
               item.snoozedUntil == nil {
                state.lastAnnouncedPulseItem = nil
                handle(action: .snoozeFlowItem(itemId: item.id, revision: item.revision, durationMs: 900_000))
                return true
            }
            return false

        case .openCurrentThread:
            if let snap = state.effectiveFlowSnapshot,
               let item = resolvePulseTarget(in: snap, includeOutcomes: true),
               !item.sessionId.isEmpty {
                state.lastAnnouncedPulseItem = nil
                handle(action: .selectSession(item.sessionId))
                if state.voiceModeActive {
                    handle(action: .exitVoiceMode)
                }
                state.markDirty()
                return true
            }
            return false
        }
    }

    /// Dispatches a companion orb tap with an optional pointer-originated normalized offset (`[-1, 1]`, `+Y` up).
    /// Preserves tactile 3D poke physics + haptic, and toggles the compact Companion Orb quick-actions popover
    /// when invoked in the main workspace (never in Voice Mode, collapsed Ambient Sky, or behind modal sheets).
    public func handleTapCompanionOrb(atNormalizedOffset offset: CGPoint? = nil) {
        _ = state.pokeCompanionOrb(atNormalizedOffset: offset)
        hostDelegate?.performCompanionHaptic()
        let inCollapsedAmbient = (state.presentationMode == .osPlane && !state.isSummonedTarget)
        if !state.voiceModeActive
            && !inCollapsedAmbient
            && !state.newSessionSheet.isOpen
            && !state.pairHostSheet.isOpen
            && !state.goalLauncherSheet.isOpen
            && !commandPalette.isOpen {
            state.showOrbQuickMenu.toggle()
        }
        state.markDirty()
    }

    // MARK: - Opt-In "Follow Living Proof" Adaptive Choreography & Focus-Ownership Auto-Detach

    /// Immediately pauses opt-in Follow mode whenever the user manually navigates, switches sessions/artifacts,
    /// opens Settings/Flow/Constellation/Diffs/Terminal, or dismisses a companion slot. Superspace never fights the user.
    public func pauseFollowIfUserNavigated(reason: String? = nil) {
        guard state.followProofEnabled else { return }
        _ = reason
        state.followProofEnabled = false
        state.composerStatusNote = "Follow paused"
        state.composerStatusExpiry = state.elapsedTime + 2.2
        state.markDirty()
    }

    /// Surfaces a companion proof slot for Follow Living Proof without triggering manual-navigation auto-detach,
    /// preserving `.flow` beside the proof if `.flow` is open and tearing down stale capture cleanly.
    private func surfaceFollowProofSlot(_ targetSlot: CompanionSlotKind) {
        let hadWeb = state.hasWebSlotOpen
        let hadAppWindow = state.companionSlots.contains(.appWindow)
        if state.companionSlots.contains(.flow) {
            if targetSlot != .flow {
                state.companionSlots = [.flow, targetSlot]
                state.activeFullscreenSlotIndex = 1
            }
        } else if !state.companionSlots.contains(targetSlot) {
            if state.companionSlots.count < 2 {
                state.companionSlots.append(targetSlot)
                state.activeFullscreenSlotIndex = state.companionSlots.count - 1
            } else {
                state.companionSlots[1] = targetSlot
                state.activeFullscreenSlotIndex = 1
            }
        } else if let idx = state.companionSlots.firstIndex(of: targetSlot) {
            state.activeFullscreenSlotIndex = idx
        }
        if hadAppWindow && !state.companionSlots.contains(.appWindow) {
            state.selectedAppWindowID = nil
            state.capturedAppWindow = nil
            state.onStopAppWindowCapture?()
        }
        if targetSlot == .web {
            state.sceneMode = .webOSR
        } else if targetSlot == .surface {
            state.sceneMode = .nativeSurface
        }
        // Clear foreign-viewport keyboard focus whenever automatic Follow swaps content so typed keys never hit swapped targets.
        if state.focusTarget == .webPreview || state.focusTarget == .terminal || state.focusTarget == .swiftuiPreview {
            setFocus(.composer)
        }
        if hadWeb != state.hasWebSlotOpen || targetSlot == .web {
            state.onWebContentChanged?()
        }
        hostDelegate?.syncOSRLifecycle()
        hostDelegate?.syncTerminalLifecycle()
    }

    /// Handles a newly arrived living proof signal (`.swiftuiPreview`, `.macApp`, `.simulator`, `.artifact`, `.diffs`).
    /// - Strictly rejects cross-session mismatched signals before updating any offers, dedupe keys, or slots.
    /// - Uses revision-aware identities and enforces priority so lower-priority refreshes don't displace fresh higher-priority proof.
    /// - When `followProofEnabled == false`: NEVER steals focus or mutates occupied slots; populates `pendingPeekOffer`
    ///   (without downgrading an already-shown higher-priority offer).
    /// - When `followProofEnabled == true`: respects blocking runtime approvals and open modal sheets/Voice Mode,
    ///   otherwise smoothly surfaces the matching companion proof slot, whispers `"Following · <label>"`, and glances the orb.
    /// Returns `true` if Follow actively surfaced the proof slot, `false` otherwise.
    @discardableResult
    public func onProofSignalArrived(
        kind: ProofSignalKind,
        label: String,
        artifactId: String? = nil,
        sessionId: String? = nil,
        revisionKey: String? = nil
    ) -> Bool {
        // Strict cross-session ownership validation (P1-2): reject mismatched signals before mutating anything!
        if let incomingSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !incomingSid.isEmpty,
           let activeSid = state.activeSessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !activeSid.isEmpty,
           incomingSid != activeSid {
            return false
        }

        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayLabel = trimmedLabel.isEmpty ? kind.rawValue : trimmedLabel
        let effectiveSession = sessionId ?? state.activeSessionId ?? ""

        let resolvedArtifact = (artifactId?.isEmpty == false) ? state.resolvedSpaceArtifact(id: artifactId!) : nil
        let resolvedArtifactKind = resolvedArtifact?.kind
        let effectiveRevision: String = {
            if let rev = revisionKey, !rev.isEmpty { return rev }
            if let art = resolvedArtifact { return "rev:\(art.revision)" }
            return displayLabel
        }()
        let stableKey = "\(kind.rawValue)|\(effectiveSession)|\(artifactId ?? "")|\(effectiveRevision)"

        // Deduplicate identical repeated updates so we never churn slots or whispers.
        if state.lastFollowedProofKey == stableKey {
            return false
        }

        // Follow OFF: strictly non-destructive — NEVER steal focus or mutate companionSlots!
        if !state.followProofEnabled {
            if let existing = state.pendingPeekOffer {
                let existingPriority = ProofSignalKind.fromPendingOfferKind(existing.kind).priorityRank
                if existingPriority > kind.priorityRank {
                    return false
                }
            }
            let offerKind: String = (kind == .artifact)
                ? (resolvedArtifactKind ?? kind.pendingOfferKind)
                : kind.pendingOfferKind
            state.pendingPeekOffer = (artifactId: artifactId ?? "", title: displayLabel, kind: offerKind)
            state.lastFollowedProofKey = stableKey
            state.markDirty()
            return false
        }

        // Follow ON safety guard: NEVER hijack focus from a blocking runtime approval or open modal/sheet/Voice Mode!
        let hasBlockingRuntimeApproval = !state.pendingRequests.isEmpty || state.livePendingCount > 0
        let hasOpenModalOrSheet = commandPalette.isOpen
            || state.companionSlots.contains(.settings)
            || state.newSessionSheet.isOpen
            || state.pairHostSheet.isOpen
            || state.goalLauncherSheet.isOpen
            || state.voiceModeActive
            || state.showOrbQuickMenu
        if hasBlockingRuntimeApproval || hasOpenModalOrSheet {
            return false
        }

        // Priority hold: do not let a lower-priority background diffs refresh immediately stomp
        // a freshly surfaced higher-priority proof (SwiftUI Preview / Mac App / Simulator / Artifact) within 10 seconds.
        if kind == .diffs && kind.priorityRank < state.lastFollowedProofPriority,
           (state.elapsedTime - state.lastFollowedProofTime) < 10.0 {
            return false
        }

        state.lastFollowedProofKey = stableKey
        state.lastFollowedProofPriority = kind.priorityRank
        state.lastFollowedProofTime = state.elapsedTime
        if state.pendingPeekOffer != nil {
            state.pendingPeekOffer = nil
        }

        switch kind {
        case .swiftuiPreview:
            if let aid = artifactId, !aid.isEmpty {
                state.selectedSwiftUIArtifactId = aid
                state.swiftuiPreviewMode = .artifact
            } else if state.swiftuiPreviewMode == .macApp || state.swiftuiPreviewMode == .simulator {
                state.swiftuiPreviewMode = .projectPreview
            }
            surfaceFollowProofSlot(.swiftui)

        case .macApp:
            state.swiftuiPreviewMode = .macApp
            surfaceFollowProofSlot(.swiftui)

        case .simulator:
            state.swiftuiPreviewMode = .simulator
            surfaceFollowProofSlot(.swiftui)

        case .artifact:
            if let aid = artifactId, !aid.isEmpty {
                state.selectedArtifactId = aid
                state.artifactScrollSpring.snap(to: 0)
                state.artifactScrollY = 0
                if resolvedArtifactKind == "visual" || resolvedArtifactKind == "preview" {
                    surfaceFollowProofSlot(.web)
                } else if resolvedArtifactKind == "swiftui" {
                    state.selectedSwiftUIArtifactId = aid
                    state.swiftuiPreviewMode = .artifact
                    surfaceFollowProofSlot(.swiftui)
                } else {
                    surfaceFollowProofSlot(.surface)
                }
            } else {
                surfaceFollowProofSlot(.surface)
            }

        case .diffs:
            surfaceFollowProofSlot(.diffs)
        }

        state.composerStatusNote = "Following · \(displayLabel)"
        state.composerStatusExpiry = state.elapsedTime + 2.6
        state.triggerProofReadyGlance()
        state.markDirty()
        return true
    }

    /// Updates `swiftuiBuildPhase` and triggers a finite empathetic orb wince on transition into `.error`,
    /// or a Follow Living Proof arrival signal on transition into `.ready`.
    public func notifySwiftUIBuildPhaseChanged(_ nextPhase: SwiftUIBuildPhase) {
        let prevPhase = state.swiftuiBuildPhase
        state.swiftuiBuildPhase = nextPhase
        if nextPhase == .error && prevPhase != .error {
            state.triggerErrorWince()
        } else if nextPhase == .running && prevPhase != .running
            && (state.followProofEnabled || !state.companionSlots.contains(.swiftui)) {
            switch state.swiftuiPreviewMode {
            case .simulator:
                onProofSignalArrived(
                    kind: .simulator,
                    label: "iOS Simulator",
                    sessionId: state.activeSessionId,
                    revisionKey: "sim:\(state.selectedSimulatorUDID ?? "default"):\(Int(state.elapsedTime * 10))"
                )
            case .projectPreview:
                // Never fall back to an unrelated SwiftUI artifact when a Project #Preview just completed!
                let projItem = state.swiftuiProjectPreviews.first(where: { $0.id == state.selectedSwiftUIProjectPreviewId })
                onProofSignalArrived(
                    kind: .swiftuiPreview,
                    label: projItem?.title ?? "SwiftUI Preview",
                    artifactId: nil,
                    sessionId: state.activeSessionId,
                    revisionKey: "proj:\(state.selectedSwiftUIProjectPreviewId ?? "default"):\(Int(state.elapsedTime * 10))"
                )
            case .artifact:
                let art = state.activeSwiftUIArtifact
                onProofSignalArrived(
                    kind: .swiftuiPreview,
                    label: art?.title ?? "SwiftUI Preview",
                    artifactId: art?.id,
                    sessionId: art?.sessionId ?? state.activeSessionId,
                    revisionKey: art.map { "rev:\($0.revision)" }
                )
            case .macApp:
                let title = state.selectedMacAppTarget?.name ?? "Mac App"
                onProofSignalArrived(
                    kind: .macApp,
                    label: title,
                    sessionId: state.activeSessionId,
                    revisionKey: "macapp:\(state.selectedMacAppTargetId ?? title):\(Int(state.elapsedTime * 10))"
                )
            }
        }
        state.markDirty()
    }

    /// Updates `macAppBuildPhase` and triggers a finite empathetic orb wince on transition into `.error`,
    /// or a Follow Living Proof arrival signal on transition into `.ready`.
    public func notifyMacAppBuildPhaseChanged(_ nextPhase: SwiftUIBuildPhase) {
        let prevPhase = state.macAppBuildPhase
        state.macAppBuildPhase = nextPhase
        if nextPhase == .error && prevPhase != .error {
            state.triggerErrorWince()
        } else if nextPhase == .running && prevPhase != .running
            && (state.followProofEnabled || !state.companionSlots.contains(.swiftui)) {
            let title = state.selectedMacAppTarget?.name ?? "Mac App"
            onProofSignalArrived(kind: .macApp, label: title, sessionId: state.activeSessionId)
        }
        state.markDirty()
    }

    // MARK: - Adaptive Flow Surface Helpers & Keyboard Velocity

    private func closeFlowSlot() {
        let hadWeb = state.hasWebSlotOpen
        state.workQuickCaptureFocused = false
        state.routineComposer.focusedField = nil
        state.activeWorkDetailId = nil
        state.workDetailFinishConfirmOpen = false
        state.companionSlots.removeAll { $0 == .flow }
        if state.companionSlots.isEmpty && (state.expansionSpring.target > 0.5 || state.expansionSpring.position > 0.05) {
            state.setFullscreen(false)
        }
        state.activeFullscreenSlotIndex = max(0, min(state.activeFullscreenSlotIndex, max(0, state.companionSlots.count - 1)))
        if hadWeb != state.hasWebSlotOpen {
            state.onWebContentChanged?()
        }
        hostDelegate?.syncOSRLifecycle()
        hostDelegate?.syncTerminalLifecycle()
        state.markDirty()
    }

    private func selectSessionInternal(_ sid: String, dismissStandalonePostures: Bool) {
        if sid != state.activeSessionId {
            pauseFollowIfUserNavigated(reason: "selectSession")
        }
        if dismissStandalonePostures,
           state.companionSlots.contains(where: { $0.isStandaloneCanvasPosture }) {
            state.companionSlots.removeAll { $0.isStandaloneCanvasPosture }
            if state.companionSlots.isEmpty && (state.expansionSpring.target > 0.5 || state.expansionSpring.position > 0.05) {
                state.expansionSpring.target = 0.0
            }
            state.activeFullscreenSlotIndex = max(0, min(state.activeFullscreenSlotIndex, max(0, state.companionSlots.count - 1)))
        }
        state.showOrbQuickMenu = false
        state.bumpModalInstanceEpoch()
        setFocus(.none)
        selection.clearSelection()
        chatVirtualizer?.resetForSessionChange(sessionId: sid)
        if sid == StressTestFixtures.sessionId {
            executePaletteCommand(.loadChatStressTest)
            return
        }
        if let client {
            client.selectSession(sid)
        } else {
            state.activeSessionId = sid
            if let matched = state.sessions.first(where: { $0.id == sid }), !matched.cwd.isEmpty {
                state.activeSessionCwd = matched.cwd
            }
        }
        hostDelegate?.resetTerminalSession()
        state.swiftuiProjectPreviews = []
        state.selectedSwiftUIProjectPreviewId = nil
        state.swiftuiPendingPackageBuildPreviewId = nil
        if state.swiftuiPreviewMode == .projectPreview {
            hostDelegate?.stopSwiftUIPreview()
        }
        state.onSyncDesktopGrantStatus?()
        state.markDirty()
    }

    /// Opens a proof companion slot beside `.flow` without ever clobbering `.flow`,
    /// tracking Flow-owned proof slots explicitly and tearing down `.appWindow` capture if replaced.
    private func openProofSlotBesideFlow(_ targetSlot: CompanionSlotKind) {
        let hadWeb = state.hasWebSlotOpen
        let hadAppWindow = state.companionSlots.contains(.appWindow)
        if state.companionSlots.contains(.flow) {
            if targetSlot == .flow { return }
            let alreadyHadTarget = state.companionSlots.contains(targetSlot)
            state.companionSlots = [.flow, targetSlot]
            state.activeFullscreenSlotIndex = 1
            if !alreadyHadTarget {
                state.flowPeekedSlotKind = targetSlot
            }
        } else if !state.companionSlots.contains(targetSlot) {
            if state.companionSlots.count < 2 {
                state.companionSlots.append(targetSlot)
                state.activeFullscreenSlotIndex = state.companionSlots.count - 1
            } else {
                state.companionSlots[1] = targetSlot
                state.activeFullscreenSlotIndex = 1
            }
            state.flowPeekedSlotKind = targetSlot
        } else if let idx = state.companionSlots.firstIndex(of: targetSlot) {
            state.activeFullscreenSlotIndex = idx
        }
        if hadAppWindow && !state.companionSlots.contains(.appWindow) {
            state.selectedAppWindowID = nil
            state.capturedAppWindow = nil
            state.onStopAppWindowCapture?()
        }
        if targetSlot == .web {
            state.sceneMode = .webOSR
        } else if targetSlot == .surface {
            state.sceneMode = .nativeSurface
        }
        if hadWeb != state.hasWebSlotOpen || targetSlot == .web {
            state.onWebContentChanged?()
        }
        hostDelegate?.syncOSRLifecycle()
        hostDelegate?.syncTerminalLifecycle()
    }

    private func peekFlowProof(_ proof: FlowProofRefModel) {
        if state.focusTarget == .composer {
            setFocus(.none)
        }
        // Pull Request proofs open externally via validated http(s) URL — never fall through to working-tree diffs!
        if proof.kind == .pullRequest {
            if let raw = proof.url,
               let url = URL(string: raw),
               let scheme = url.scheme?.lowercased(),
               scheme == "https" || scheme == "http" {
                hostDelegate?.openExternalURL(url)
            }
            return
        }
        // On iOS / remote-only shells without local Xcode/CoreSimulator/Chromium engines,
        // never push a broken blank local preview slot — surface a calm remote status note instead.
        if !state.supportsLocalDesktopPreviews {
            let resolvedArtKind = proof.artifactKind ?? proof.artifactId.flatMap { state.resolvedSpaceArtifact(id: $0)?.kind }
            if WorkDetailView.isMacOnlyLiveProof(rawKind: proof.kind.rawValue, artifactKind: resolvedArtKind, proofRef: proof) {
                let label = proof.label.trimmingCharacters(in: .whitespacesAndNewlines)
                state.composerStatusNote = label.isEmpty ? "Live preview is available on Mac" : "\(label) — available on Mac"
                state.composerStatusExpiry = state.elapsedTime + 2.8
                state.markDirty()
                return
            }
        }
        // Save Work list selection & scroll position on initial entry into Space Peek so Esc restores both cleanly.
        if state.companionSlots.contains(.flow),
           state.flowDisplayMode == .work,
           state.activeWorkDetailId == nil,
           state.flowPeekedSlotKind == nil {
            state.flowPeekSavedWorkId = state.selectedWorkId
            state.flowPeekSavedScrollY = state.flowScrollY
        }
        // For cross-session proofs whose backing view binds to the active session, switch cleanly first
        // without dismissing `.flow` so Flow + Peeked Proof stay side-by-side.
        if (proof.kind == .diffs || proof.kind == .branchDiffs || proof.kind == .constellation || proof.kind == .swiftui),
           !proof.sessionId.isEmpty,
           proof.sessionId != activeSessionId {
            selectSessionInternal(proof.sessionId, dismissStandalonePostures: false)
        }
        switch proof.kind {
        case .diffs:
            openProofSlotBesideFlow(.diffs)
            if !proof.sessionId.isEmpty {
                client?.fetchChanges(sessionId: proof.sessionId)
            }
        case .branchDiffs:
            openProofSlotBesideFlow(.diffs)
            if !proof.sessionId.isEmpty {
                client?.fetchBranchDiff(sessionId: proof.sessionId)
            }
        case .pullRequest:
            break
        case .artifact:
            if let aid = proof.artifactId, !aid.isEmpty {
                // Ensure demo artifact is materialized in spaceArtifacts when peeking in demo mode
                if state.demoMode,
                   !state.spaceArtifacts.contains(where: { $0.id == aid }),
                   let demoArt = state.resolvedSpaceArtifact(id: aid) {
                    state.spaceArtifacts.append(demoArt)
                }
                let kind = (proof.artifactKind ?? state.resolvedSpaceArtifact(id: aid)?.kind)?.lowercased()
                if kind == "visual" || kind == "preview" {
                    state.selectedArtifactId = aid
                    state.artifactScrollSpring.snap(to: 0)
                    state.artifactScrollY = 0
                    openProofSlotBesideFlow(.web)
                } else if kind == "swiftui" {
                    state.selectedSwiftUIArtifactId = aid
                    state.swiftuiPreviewMode = .artifact
                    openProofSlotBesideFlow(.swiftui)
                } else if kind == "diff" {
                    if !proof.sessionId.isEmpty {
                        if proof.sessionId != activeSessionId {
                            selectSessionInternal(proof.sessionId, dismissStandalonePostures: false)
                        }
                        openProofSlotBesideFlow(.diffs)
                        client?.fetchChanges(sessionId: proof.sessionId)
                    }
                } else if kind == "surface" || kind == "document" || kind == "decision" {
                    // Verify the exact target artifact exists locally before pushing `.surface` so
                    // `WorkspaceState.selectedArtifact` can NEVER fall back to an unrelated document or decision!
                    guard let localArt = state.spaceArtifacts.first(where: { $0.id == aid }),
                          ["surface", "document", "decision"].contains(localArt.kind.lowercased()) else {
                        let label = proof.label.trimmingCharacters(in: .whitespacesAndNewlines)
                        state.composerStatusNote = label.isEmpty ? "Artifact is not loaded in this space" : "\(label) — not loaded in this space"
                        state.composerStatusExpiry = state.elapsedTime + 2.6
                        state.markDirty()
                        return
                    }
                    state.selectedArtifactId = aid
                    state.artifactScrollSpring.snap(to: 0)
                    state.artifactScrollY = 0
                    openProofSlotBesideFlow(.surface)
                } else {
                    // Never route `.file` or non-native artifacts into `.surface`, which would fall back to an unrelated artifact!
                    let label = proof.label.trimmingCharacters(in: .whitespacesAndNewlines)
                    state.composerStatusNote = label.isEmpty ? "Artifact cannot be previewed inline" : "\(label) — preview unavailable inline"
                    state.composerStatusExpiry = state.elapsedTime + 2.6
                }
            } else {
                state.composerStatusNote = "Artifact reference unavailable"
                state.composerStatusExpiry = state.elapsedTime + 2.4
            }
        case .swiftui:
            if let aid = proof.artifactId, !aid.isEmpty {
                state.selectedSwiftUIArtifactId = aid
                state.swiftuiPreviewMode = .artifact
            } else {
                state.swiftuiPreviewMode = .projectPreview
                if !proof.sessionId.isEmpty {
                    client?.fetchSwiftUIPreviews(sessionId: proof.sessionId)
                }
            }
            openProofSlotBesideFlow(.swiftui)
        case .simulator:
            state.swiftuiPreviewMode = .simulator
            openProofSlotBesideFlow(.swiftui)
            hostDelegate?.refreshLocalSwiftUISimulators()
        case .preview:
            openProofSlotBesideFlow(.web)
            if let port = proof.port, port > 0 {
                handle(action: .activatePreviewPort(port))
            }
        case .constellation:
            openProofSlotBesideFlow(.orchestration)
            if !proof.sessionId.isEmpty {
                client?.fetchOrchestration(sessionId: proof.sessionId)
            }
        case .unknown:
            if let aid = proof.artifactId, !aid.isEmpty {
                state.selectedArtifactId = aid
                openProofSlotBesideFlow(.surface)
            } else if !proof.sessionId.isEmpty, proof.sessionId != activeSessionId {
                selectSessionInternal(proof.sessionId, dismissStandalonePostures: false)
            }
        }
        state.markDirty()
    }

    private func optimisticallySnoozeFlowItem(itemId: String, durationMs: Int) {
        guard let snap = state.effectiveFlowSnapshot else { return }
        guard let idx = snap.decisions.firstIndex(where: { $0.id == itemId }) else { return }
        var nextDecisions = snap.decisions
        let removed = nextDecisions.remove(at: idx)
        let snoozedCopy = FlowItemModel(
            id: removed.id,
            kind: removed.kind,
            sessionId: removed.sessionId,
            sessionTitle: removed.sessionTitle,
            projectName: removed.projectName,
            backend: removed.backend,
            revision: removed.revision,
            title: removed.title,
            summary: removed.summary,
            createdAt: removed.createdAt,
            defaultToNo: removed.defaultToNo,
            requestId: removed.requestId,
            artifactId: removed.artifactId,
            workId: removed.workId,
            goalId: removed.goalId,
            goalRevision: removed.goalRevision,
            goalStatus: removed.goalStatus,
            goalVerified: removed.goalVerified,
            goalCheckPassed: removed.goalCheckPassed,
            goalCheckCommand: removed.goalCheckCommand,
            goalCheckOutput: removed.goalCheckOutput,
            goalAuditVerdict: removed.goalAuditVerdict,
            goalAuditBackend: removed.goalAuditBackend,
            goalProgress: removed.goalProgress,
            goalCanResume: removed.goalCanResume,
            proof: removed.proof,
            snoozedUntil: Date().timeIntervalSince1970 * 1000.0 + Double(durationMs)
        )
        var nextSnoozed = snap.snoozed.filter { $0.id != itemId }
        nextSnoozed.insert(snoozedCopy, at: 0)
        let runtimeNeedsCount = nextDecisions.filter {
            $0.kind == .approval || $0.kind == .plan || $0.kind == .question || $0.kind == .hold
        }.count
        let updated = FlowSnapshotModel(
            generatedAt: snap.generatedAt,
            focus: nextDecisions.first,
            decisions: nextDecisions,
            snoozed: nextSnoozed,
            streams: snap.streams,
            outcomes: snap.outcomes,
            workingCount: snap.workingCount,
            needsYouCount: runtimeNeedsCount,
            openDecisionCount: nextDecisions.filter { $0.kind == .decision }.count,
            goalsWaitingCount: nextDecisions.filter { $0.kind == .goal }.count,
            workItems: snap.workItems,
            unlinkedActiveSessions: snap.unlinkedActiveSessions,
            runningWorkCount: snap.runningWorkCount,
            digest: snap.digest
        )
        state.flowSnapshot = updated
        if state.selectedFlowItemId == itemId || state.selectedFlowItemId == nil {
            state.selectedFlowItemId = nextDecisions.first?.id
        }
        if !snap.decisions.isEmpty && nextDecisions.isEmpty {
            state.triggerDecisionZeroPulse()
        }
    }

    private func optimisticallyUnsnoozeFlowItem(itemId: String) {
        guard let snap = state.effectiveFlowSnapshot else { return }
        guard let idx = snap.snoozed.firstIndex(where: { $0.id == itemId }) else { return }
        var nextSnoozed = snap.snoozed
        let restored = nextSnoozed.remove(at: idx)
        let activeCopy = FlowItemModel(
            id: restored.id,
            kind: restored.kind,
            sessionId: restored.sessionId,
            sessionTitle: restored.sessionTitle,
            projectName: restored.projectName,
            backend: restored.backend,
            revision: restored.revision,
            title: restored.title,
            summary: restored.summary,
            createdAt: restored.createdAt,
            defaultToNo: restored.defaultToNo,
            requestId: restored.requestId,
            artifactId: restored.artifactId,
            workId: restored.workId,
            goalId: restored.goalId,
            goalRevision: restored.goalRevision,
            goalStatus: restored.goalStatus,
            goalVerified: restored.goalVerified,
            goalCheckPassed: restored.goalCheckPassed,
            goalCheckCommand: restored.goalCheckCommand,
            goalCheckOutput: restored.goalCheckOutput,
            goalAuditVerdict: restored.goalAuditVerdict,
            goalAuditBackend: restored.goalAuditBackend,
            goalProgress: restored.goalProgress,
            goalCanResume: restored.goalCanResume,
            proof: restored.proof,
            snoozedUntil: nil
        )
        var nextDecisions = snap.decisions.filter { $0.id != itemId }
        nextDecisions.insert(activeCopy, at: 0)
        let runtimeNeedsCount = nextDecisions.filter {
            $0.kind == .approval || $0.kind == .plan || $0.kind == .question || $0.kind == .hold
        }.count
        let updated = FlowSnapshotModel(
            generatedAt: snap.generatedAt,
            focus: nextDecisions.first,
            decisions: nextDecisions,
            snoozed: nextSnoozed,
            streams: snap.streams,
            outcomes: snap.outcomes,
            workingCount: snap.workingCount,
            needsYouCount: runtimeNeedsCount,
            openDecisionCount: nextDecisions.filter { $0.kind == .decision }.count,
            goalsWaitingCount: nextDecisions.filter { $0.kind == .goal }.count,
            workItems: snap.workItems,
            unlinkedActiveSessions: snap.unlinkedActiveSessions,
            runningWorkCount: snap.runningWorkCount,
            digest: snap.digest
        )
        state.flowSnapshot = updated
        state.selectedFlowItemId = activeCopy.id
    }

    private func optimisticallyResolveDecision(artifactId: String, optionId: String) {
        if let existing = state.resolvedSpaceArtifact(id: artifactId),
           let payload = DecisionPayloadModel.parse(from: existing.content) {
            let resolvedPayload = DecisionPayloadModel(
                question: payload.question,
                reason: payload.reason,
                options: payload.options,
                artifactId: payload.artifactId,
                sessionIds: payload.sessionIds,
                selectedOptionId: optionId,
                customNote: payload.customNote,
                resolvedAt: Date().timeIntervalSince1970 * 1000.0,
                resolvedBy: "human",
                withdrawnAt: nil,
                withdrawnReason: nil,
                withdrawnBy: nil
            )
            if let encoded = try? JSONEncoder().encode(resolvedPayload),
               let jsonStr = String(data: encoded, encoding: .utf8) {
                let updatedArt = SpaceArtifact(
                    id: existing.id,
                    kind: existing.kind,
                    title: existing.title,
                    content: jsonStr,
                    sessionId: existing.sessionId,
                    updatedAt: Date().timeIntervalSince1970 * 1000.0,
                    surfacePayload: nil,
                    interactive: existing.interactive,
                    appearance: existing.appearance,
                    revision: existing.revision + 1,
                    previousRevision: existing.revision,
                    reviewState: "approved"
                )
                if let idx = state.spaceArtifacts.firstIndex(where: { $0.id == artifactId }) {
                    state.spaceArtifacts[idx] = updatedArt
                } else {
                    state.spaceArtifacts.append(updatedArt)
                }
            }
        }
        if let snap = state.effectiveFlowSnapshot {
            let itemId = "dec:\(artifactId)"
            let nextDecisions = snap.decisions.filter { $0.id != itemId && $0.artifactId != artifactId }
            let runtimeNeedsCount = nextDecisions.filter {
                $0.kind == .approval || $0.kind == .plan || $0.kind == .question || $0.kind == .hold
            }.count
            let updated = FlowSnapshotModel(
                generatedAt: snap.generatedAt,
                focus: nextDecisions.first,
                decisions: nextDecisions,
                snoozed: snap.snoozed,
                streams: snap.streams,
                outcomes: snap.outcomes,
                workingCount: snap.workingCount,
                needsYouCount: runtimeNeedsCount,
                openDecisionCount: nextDecisions.filter { $0.kind == .decision }.count,
                goalsWaitingCount: nextDecisions.filter { $0.kind == .goal }.count,
                workItems: snap.workItems,
                unlinkedActiveSessions: snap.unlinkedActiveSessions,
                runningWorkCount: snap.runningWorkCount,
                digest: snap.digest
            )
            state.flowSnapshot = updated
            if state.selectedFlowItemId == itemId {
                state.selectedFlowItemId = nextDecisions.first?.id
            }
            if !snap.decisions.isEmpty && nextDecisions.isEmpty {
                state.triggerDecisionZeroPulse()
            }
        }
    }

    /// Pins the 1-based ordinal -> `workId` mapping for the spoken Catch-Up Brief so follow-up
    /// Ari voice commands (`"open the second one"`) stay bound to the brief just spoken across refreshes.
    private func pinSpokenWorkBriefOrdinals(from snapshot: FlowSnapshotModel?) {
        guard let snap = snapshot else {
            state.lastSpokenWorkBriefOrdinals = [:]
            return
        }
        let items = Self.resolvedWorkBriefItems(in: snap)
        var pinned: [Int: String] = [:]
        for (idx, item) in items.enumerated() {
            let ord = item.ordinal > 0 ? item.ordinal : (idx + 1)
            if !item.workId.isEmpty {
                pinned[ord] = item.workId
            }
        }
        state.lastSpokenWorkBriefOrdinals = pinned
    }

    private static func spokenEnglishNumber(_ n: Int, capitalized: Bool = false) -> String {
        let words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        let word = (n >= 0 && n < words.count) ? words[n] : "\(n)"
        if capitalized, let first = word.first {
            return first.uppercased() + word.dropFirst()
        }
        return word
    }

    /// Composes a calm spoken catch-up brief strictly from trusted host-owned counts & templates,
    /// grounded directly in canonical `work_items` / `digest.workBriefItems` when present.
    /// Never interpolates untrusted agent-authored decision questions, work titles, brief labels, or prose.
    public static func composeTrustedSpokenCatchUpBrief(snapshot: FlowSnapshotModel?) -> String {
        guard let snap = snapshot else {
            return "All clear. Nothing needs your attention right now."
        }

        func joinNatural(_ clauses: [String]) -> String {
            guard !clauses.isEmpty else { return "" }
            func cap(_ s: String) -> String {
                guard let first = s.first else { return s }
                return first.uppercased() + s.dropFirst()
            }
            if clauses.count == 1 { return cap(clauses[0]) }
            if clauses.count == 2 { return "\(cap(clauses[0])), and \(clauses[1])" }
            let middle = clauses.dropFirst().dropLast().joined(separator: ", ")
            return "\(cap(clauses[0])), \(middle), and \(clauses[clauses.count - 1])"
        }

        // Derive canonical Work-grounded counts (preferring host-computed digest counts, with
        // deterministic local derivation from `snapshot.workItems` / `workBriefItems` when older/synthetic).
        let nowMs = snap.generatedAt > 0 ? snap.generatedAt : Date().timeIntervalSince1970 * 1000.0
        var derivedReview = 0
        var derivedVerified = 0
        var derivedNeedsYou = 0
        var derivedStuck = 0
        var derivedRunning = 0
        var blockedWorkIds: Set<String> = []
        var representedWorkIds: Set<String> = []

        if !snap.workItems.isEmpty {
            for w in snap.workItems {
                if w.archivedAt != nil || w.status == "canceled" { continue }
                if let until = w.snoozedUntil, until > nowMs { continue }
                let isNeedsYou = w.status != "done" && (
                    w.derivedState == "needs_you" || w.needsYouCount > 0 || w.goalStatus == "needs_human"
                )
                let isStuck = w.status != "done" && !isNeedsYou && (
                    w.stuck == true ||
                    w.derivedState == "blocked" ||
                    w.status == "blocked" ||
                    w.goalStatus == "exhausted" ||
                    w.goalStatus == "paused" ||
                    w.goalCheckPassed == false ||
                    w.goalAuditVerdict?.lowercased() == "changes_required" ||
                    !(w.blockingDependencies?.isEmpty ?? true)
                )
                let isRunning = w.status != "done" && (w.working || w.subItems.contains(where: { $0.working }))
                let isReview = w.status != "done" && !w.working && (w.derivedState == "review" || w.status == "review")
                // Trust ONLY canonical host `verified == true` (never passing command check while audit is pending).
                let isVerified = (w.verified == true)

                if isNeedsYou {
                    derivedNeedsYou += 1
                    blockedWorkIds.insert(w.id)
                    representedWorkIds.insert(w.id)
                } else if isStuck {
                    derivedStuck += 1
                    blockedWorkIds.insert(w.id)
                    representedWorkIds.insert(w.id)
                } else if isReview {
                    derivedReview += 1
                    representedWorkIds.insert(w.id)
                    if isVerified { derivedVerified += 1 }
                } else if isRunning {
                    derivedRunning += 1
                }
            }
        } else if let briefItems = snap.digest?.workBriefItems, !briefItems.isEmpty {
            for b in briefItems {
                if b.derivedState == "needs_you" {
                    derivedNeedsYou += 1
                    blockedWorkIds.insert(b.workId)
                    representedWorkIds.insert(b.workId)
                } else if b.derivedState == "blocked" || b.status == "blocked" {
                    derivedStuck += 1
                    blockedWorkIds.insert(b.workId)
                    representedWorkIds.insert(b.workId)
                } else if b.derivedState == "working" {
                    derivedRunning += 1
                } else if b.derivedState == "review" || b.status == "review" {
                    derivedReview += 1
                    representedWorkIds.insert(b.workId)
                    if b.verified == true { derivedVerified += 1 }
                }
            }
        }

        let derivedBlocked = derivedNeedsYou + derivedStuck
        let reviewWork = snap.digest?.reviewWorkCount ?? derivedReview
        let verifiedWork = min(reviewWork, snap.digest?.verifiedWorkCount ?? derivedVerified)
        let hasExplicitSplit = (snap.digest?.needsYouWorkCount != nil || snap.digest?.stuckWorkCount != nil)
        let needsYouWork: Int = hasExplicitSplit
            ? max(0, snap.digest?.needsYouWorkCount ?? 0)
            : (snap.digest?.blockedWorkCount != nil ? 0 : derivedNeedsYou)
        let stuckWork: Int = hasExplicitSplit
            ? max(0, snap.digest?.stuckWorkCount ?? 0)
            : (snap.digest?.blockedWorkCount != nil ? 0 : derivedStuck)
        let blockedWork: Int = hasExplicitSplit
            ? max(snap.digest?.blockedWorkCount ?? 0, needsYouWork + stuckWork)
            : (snap.digest?.blockedWorkCount ?? derivedBlocked)
        let hasWorkItemsOrBrief = !snap.workItems.isEmpty || !(snap.digest?.workBriefItems.isEmpty ?? true)
        let runningWork = snap.digest?.runningWorkCount ?? (hasWorkItemsOrBrief ? derivedRunning : snap.runningWorkCount)
        let hasWorkSignal = reviewWork > 0 || blockedWork > 0 || runningWork > 0

        if hasWorkSignal {
            // Exact set-based dedupe over unsnoozed `decisions` and ready `streams` so snoozed/completed items
            // never mask unrelated outstanding approvals, goals, or ready outcomes.
            let unlinkedNeedsYou: Int = {
                if let explicit = snap.digest?.unlinkedNeedsYouCount { return max(0, explicit) }
                if !snap.decisions.isEmpty {
                    return snap.decisions.filter { item in
                        let isRuntime = (item.kind == .approval || item.kind == .plan || item.kind == .question || item.kind == .hold)
                        guard isRuntime else { return false }
                        if let wid = item.workId, blockedWorkIds.contains(wid) { return false }
                        return true
                    }.count
                }
                return blockedWork == 0 ? max(0, snap.needsYouCount) : 0
            }()
            let unlinkedGoals: Int = {
                if let explicit = snap.digest?.unlinkedGoalsWaitingCount { return max(0, explicit) }
                if !snap.decisions.isEmpty {
                    return snap.decisions.filter { item in
                        guard item.kind == .goal else { return false }
                        if let wid = item.workId, representedWorkIds.contains(wid) { return false }
                        return true
                    }.count
                }
                return representedWorkIds.isEmpty ? max(0, snap.goalsWaitingCount) : 0
            }()
            let unlinkedReady: Int = {
                if let explicit = snap.digest?.unlinkedReadyCount { return max(0, explicit) }
                if !snap.streams.isEmpty {
                    return snap.streams.filter { st in
                        guard st.state == .ready else { return false }
                        if let wid = st.workId, representedWorkIds.contains(wid) { return false }
                        return true
                    }.count
                }
                return representedWorkIds.isEmpty ? max(0, snap.digest?.readyCount ?? 0) : 0
            }()

            if reviewWork == 0 && blockedWork == 0 && unlinkedNeedsYou == 0 && snap.openDecisionCount == 0 && unlinkedGoals == 0 && unlinkedReady == 0 {
                if runningWork > 0 {
                    let noun = runningWork == 1 ? "work item is" : "work items are"
                    return "All clear. \(spokenEnglishNumber(runningWork, capitalized: true)) \(noun) running quietly in the background."
                }
                return "All clear. Nothing needs your attention right now."
            }

            var clauses: [String] = []
            if reviewWork > 0 {
                let noun = reviewWork == 1 ? "item is" : "items are"
                if verifiedWork > 0 && verifiedWork == reviewWork {
                    clauses.append("\(spokenEnglishNumber(reviewWork)) \(noun) ready to review with passing checks")
                } else if verifiedWork > 0 {
                    clauses.append("\(spokenEnglishNumber(reviewWork)) \(noun) ready to review, \(spokenEnglishNumber(verifiedWork)) verified")
                } else {
                    clauses.append("\(spokenEnglishNumber(reviewWork)) \(noun) ready to review")
                }
            }
            if needsYouWork > 0 || stuckWork > 0 {
                if needsYouWork > 0 {
                    clauses.append("\(spokenEnglishNumber(needsYouWork)) \(needsYouWork == 1 ? "needs" : "need") your input")
                }
                if stuckWork > 0 {
                    clauses.append("\(spokenEnglishNumber(stuckWork)) \(stuckWork == 1 ? "is" : "are") stuck")
                }
            } else if blockedWork > 0 {
                clauses.append("\(spokenEnglishNumber(blockedWork)) \(blockedWork == 1 ? "is" : "are") blocked waiting on your input")
            }
            if unlinkedNeedsYou > 0 {
                clauses.append("\(spokenEnglishNumber(unlinkedNeedsYou)) \(unlinkedNeedsYou == 1 ? "item needs" : "items need") your input")
            }
            if unlinkedGoals > 0 {
                clauses.append("\(spokenEnglishNumber(unlinkedGoals)) \(unlinkedGoals == 1 ? "goal needs" : "goals need") review")
            }
            if snap.openDecisionCount > 0 {
                clauses.append("\(spokenEnglishNumber(snap.openDecisionCount)) open \(snap.openDecisionCount == 1 ? "decision" : "decisions")")
            }
            if unlinkedReady > 0 {
                clauses.append("\(spokenEnglishNumber(unlinkedReady)) \(unlinkedReady == 1 ? "workstream is" : "workstreams are") ready to review")
            }
            if runningWork > 0 {
                clauses.append("\(spokenEnglishNumber(runningWork)) \(runningWork == 1 ? "is" : "are") running in the background")
            } else if snap.workingCount > 0 {
                clauses.append("\(spokenEnglishNumber(snap.workingCount)) still working")
            }
            return "\(joinNatural(clauses)). Review details on screen when ready."
        }

        // Legacy / unlinked-sessions-only fallback
        let readyCount = snap.digest?.readyCount ?? snap.streams.filter { $0.state == .ready }.count
        let needs = snap.needsYouCount
        let decisions = snap.openDecisionCount
        let working = snap.workingCount
        if needs == 0 && decisions == 0 && readyCount == 0 && snap.goalsWaitingCount == 0 {
            if working > 0 {
                return "All clear. \(working) \(working == 1 ? "agent is" : "agents are") working quietly."
            }
            return "All clear. Nothing needs your attention right now."
        }
        var clauses: [String] = []
        if needs > 0 {
            clauses.append("\(needs) \(needs == 1 ? "item needs" : "items need") your input")
        }
        if snap.goalsWaitingCount > 0 {
            clauses.append("\(snap.goalsWaitingCount) \(snap.goalsWaitingCount == 1 ? "goal needs" : "goals need") review")
        }
        if decisions > 0 {
            clauses.append("\(decisions) open \(decisions == 1 ? "decision" : "decisions")")
        }
        if readyCount > 0 {
            clauses.append("\(readyCount) \(readyCount == 1 ? "workstream is" : "workstreams are") ready to review")
        }
        if working > 0 {
            clauses.append("\(working) still working")
        }
        return "\(clauses.joined(separator: ", ")). Review details on screen when ready."
    }

    // MARK: - Safe Read-Only Interactive Ari Voice Navigation over Work Brief

    /// Returns the ordered top-5 canonical Work Brief items for read-only Ari voice ordinal navigation.
    /// Prefers host-computed `digest.workBriefItems` and falls back deterministically to `snapshot.workItems`.
    public static func resolvedWorkBriefItems(in snapshot: FlowSnapshotModel) -> [FlowWorkBriefItemModel] {
        if let briefItems = snapshot.digest?.workBriefItems, !briefItems.isEmpty {
            return Array(briefItems.prefix(5))
        }
        let nowMs = snapshot.generatedAt > 0 ? snapshot.generatedAt : Date().timeIntervalSince1970 * 1000.0
        let goalMetWindowMs: Double = 24 * 60 * 60 * 1000
        var ranked: [(tier: Int, hasUnlanded: Bool, hasProof: Bool, work: FlowWorkItemModel)] = []
        for w in snapshot.workItems {
            if w.archivedAt != nil || w.status == "canceled" { continue }
            if let until = w.snoozedUntil, until > nowMs { continue }
            let isWaitingGoal = w.status != "done" && (
                w.goalStatus == "needs_human" || w.goalStatus == "exhausted" || w.goalStatus == "paused"
            )
            let isNeedsYou = w.derivedState == "needs_you" || w.needsYouCount > 0
            let isBlocked = w.derivedState == "blocked" || w.status == "blocked" || isWaitingGoal
            let isRunning = w.status != "done" && (w.working || w.subItems.contains(where: { $0.working }))
            let isReview = w.status != "done" && !w.working && (w.derivedState == "review" || w.status == "review")
            // Trust ONLY canonical host `verified == true`.
            let isVerified = (w.verified == true)
            let isRecentShipped = w.status == "done" && (w.shippedAt.map { nowMs - $0 <= goalMetWindowMs } ?? false)
            let hasUnlanded = (w.hasUnlandedWorktree == true)
            let hasProof = !w.proofs.isEmpty || w.proof != nil

            let tier: Int?
            if isNeedsYou { tier = 0 }
            else if isBlocked { tier = 1 }
            else if isReview { tier = isVerified ? 2 : 3 }
            else if isRunning { tier = 4 }
            else if w.status == "active" && w.stale != true { tier = 5 }
            else if isRecentShipped { tier = 6 }
            else { tier = nil }

            if let tier {
                ranked.append((tier: tier, hasUnlanded: hasUnlanded, hasProof: hasProof, work: w))
            }
        }
        ranked.sort { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.tier == 2 || a.tier == 3 {
                if a.hasUnlanded != b.hasUnlanded { return a.hasUnlanded }
                if a.hasProof != b.hasProof { return a.hasProof }
            }
            if a.work.updatedAt != b.work.updatedAt { return a.work.updatedAt > b.work.updatedAt }
            return a.work.id < b.work.id
        }
        return ranked.prefix(5).enumerated().map { idx, entry in
            let w = entry.work
            let proofKind = w.proofs.first?.kind ?? (w.hasUnlandedWorktree == true ? "commits" : nil)
            return FlowWorkBriefItemModel(
                ordinal: idx + 1,
                workId: w.id,
                status: w.status,
                derivedState: w.derivedState,
                label: w.title,
                projectName: w.projectName,
                verified: w.verified,
                proofKind: proofKind,
                hasUnlandedWorktree: w.hasUnlandedWorktree,
                sessionId: w.sessionId
            )
        }
    }

    /// Deterministic, strictly **read-only UI navigation** router for Ari voice follow-ups over the Work Brief.
    ///
    /// HARD SECURITY INVARIANT (`AGENTS.md`):
    /// - ONLY switches view, selects a Work item, opens `WorkDetailView`, or opens Space Proof Peek.
    /// - NEVER approves permissions, launches Goals, lands/merges branches, archives/deletes work,
    ///   snoozes, or mutates any host state via voice — mutating utterances MUST return `nil`.
    /// - Recognized navigation commands with an unavailable/empty target return `.unavailable(message:)`
    ///   so callers consume the utterance calmly without ever falling through to an agent prompt or approval denial.
    @discardableResult
    public func handleAriWorkVoiceNavigation(_ utterance: String) -> AriWorkNavigationOutcome? {
        guard let intent = AriWorkNavigationParser.parse(utterance) else {
            return nil
        }

        func closeFlowPeekedSlotIfOpen() {
            guard let peeked = state.flowPeekedSlotKind, peeked != .flow else {
                state.flowPeekedSlotKind = nil
                return
            }
            let hadWeb = state.hasWebSlotOpen
            let hadAppWindow = (peeked == .appWindow)
            if state.companionSlots.contains(peeked) {
                state.companionSlots.removeAll { $0 == peeked }
            }
            state.flowPeekedSlotKind = nil
            state.flowPeekSavedWorkId = nil
            state.flowPeekSavedScrollY = nil
            if peeked == .diffs && state.focusTarget == .diffs {
                setFocus(.none)
            }
            if hadAppWindow {
                state.selectedAppWindowID = nil
                state.capturedAppWindow = nil
                state.onStopAppWindowCapture?()
            }
            if hadWeb != state.hasWebSlotOpen {
                state.onWebContentChanged?()
            }
            hostDelegate?.syncOSRLifecycle()
            hostDelegate?.syncTerminalLifecycle()
        }

        func ensureFlowOpenInWorkMode() {
            pauseFollowIfUserNavigated(reason: "ariWorkVoiceNav")
            state.showOrbQuickMenu = false
            if state.focusTarget == .composer {
                setFocus(.none)
            }
            let hadAppWindow = state.hasAppWindowSlotOpen
            let hadWeb = state.hasWebSlotOpen
            if !state.companionSlots.contains(.flow) {
                state.toggleCompanionSlot(.flow)
            }
            if let flowIdx = state.companionSlots.firstIndex(of: .flow) {
                state.activeFullscreenSlotIndex = flowIdx
            }
            if !state.companionSlots.contains(.settings) {
                state.settingsSearchFocused = false
                if state.focusTarget == .settings {
                    setFocus(.none)
                }
            }
            if !state.companionSlots.contains(.diffs) && state.focusTarget == .diffs {
                setFocus(.none)
            }
            if !state.companionSlots.contains(.flow) {
                state.workQuickCaptureFocused = false
                state.routineComposer.focusedField = nil
            }
            if let peeked = state.flowPeekedSlotKind, !state.companionSlots.contains(peeked) {
                state.flowPeekedSlotKind = nil
            }
            if hadAppWindow && !state.hasAppWindowSlotOpen {
                state.selectedAppWindowID = nil
                state.capturedAppWindow = nil
                state.onStopAppWindowCapture?()
            }
            if hadWeb != state.hasWebSlotOpen {
                state.onWebContentChanged?()
            }
            hostDelegate?.syncOSRLifecycle()
            hostDelegate?.syncTerminalLifecycle()

            if state.flowDisplayMode != .work {
                state.flowDisplayMode = .work
                state.workQuickCaptureFocused = false
            }
        }

        func revealVoiceModePeekIfActive() {
            if state.voiceModeActive && state.hasPeekableCompanionSlot {
                state.voiceModePeekVisible = true
                state.syncVoiceModePeekSpring()
            }
        }

        switch intent {
        case .openBriefOrdinal(let ordinal):
            guard let snap = state.effectiveFlowSnapshot else {
                return .unavailable(message: "Your brief is empty right now.")
            }
            // Prefer the pinned spoken brief ordinals captured when Ari spoke the brief so background
            // snapshot refreshes never silently retarget "open the second one", falling back to current snapshot.
            let ordinalMap: [Int: String] = {
                if !state.lastSpokenWorkBriefOrdinals.isEmpty {
                    return state.lastSpokenWorkBriefOrdinals
                }
                var derived: [Int: String] = [:]
                for (idx, item) in Self.resolvedWorkBriefItems(in: snap).enumerated() {
                    let ord = item.ordinal > 0 ? item.ordinal : (idx + 1)
                    if !item.workId.isEmpty {
                        derived[ord] = item.workId
                    }
                }
                return derived
            }()
            guard !ordinalMap.isEmpty else {
                return .unavailable(message: "Your brief is empty right now.")
            }
            guard let targetWorkId = ordinalMap[ordinal], !targetWorkId.isEmpty else {
                let count = ordinalMap.count
                let msg = count == 1
                    ? "There is only one item in your brief."
                    : "There are only \(Self.spokenEnglishNumber(count)) items in your brief."
                return .unavailable(message: msg)
            }
            // Strictly verify the target Work item actually exists in current `workItems` (even if empty!).
            guard state.findWorkItem(id: targetWorkId, in: snap) != nil else {
                return .unavailable(message: "That item is no longer in your work list.")
            }
            closeFlowPeekedSlotIfOpen()
            ensureFlowOpenInWorkMode()
            state.workDetailBackStack.removeAll()
            openWorkDetail(workId: targetWorkId, recordBackStack: false)
            if let flowIdx = state.companionSlots.firstIndex(of: .flow) {
                state.activeFullscreenSlotIndex = flowIdx
            }
            revealVoiceModePeekIfActive()
            state.composerStatusNote = "Opened item #\(ordinal)"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            state.markDirty()
            return .openedWorkDetail(workId: targetWorkId, ordinal: ordinal)

        case .openProofOrDiff(let preferDiff):
            // Finding #11 (Pass-2 hardened): Defer ONLY when Voice Pulse actually recognizes this exact
            // utterance (`VoicePulseCommand.parse(utterance) != nil`) AND the user is NOT focused on a
            // Work Detail or Work surface. Phrases Voice Pulse does not recognize (e.g. "open the diff")
            // stay handled here (returning `.unavailable` if no Work item is selected) so they NEVER fall
            // through to agent prompt dispatch or pending approval denial!
            if state.lastAnnouncedPulseItem != nil,
               state.activeWorkDetailId == nil,
               state.flowDisplayMode != .work,
               VoicePulseCommand.parse(utterance) != nil {
                return nil
            }
            guard let snap = state.effectiveFlowSnapshot else {
                return VoicePulseCommand.parse(utterance) != nil
                    ? nil
                    : .unavailable(message: "There is no work item selected to inspect.")
            }
            var targetItem: FlowWorkItemModel?
            if let activeId = state.activeWorkDetailId {
                targetItem = state.findWorkItem(id: activeId, in: snap)
            }
            if targetItem == nil, state.flowDisplayMode == .work, let selectedId = state.selectedWorkId {
                targetItem = state.findWorkItem(id: selectedId, in: snap)
            }
            if targetItem == nil, state.flowDisplayMode == .work || state.activeWorkDetailId != nil {
                if let firstPinnedId = state.lastSpokenWorkBriefOrdinals[1] {
                    targetItem = state.findWorkItem(id: firstPinnedId, in: snap)
                }
                if targetItem == nil, let firstBrief = Self.resolvedWorkBriefItems(in: snap).first {
                    targetItem = state.findWorkItem(id: firstBrief.workId, in: snap)
                }
            }
            guard let item = targetItem else {
                // If an overlapping VoicePulseCommand exists (e.g. "show proof" while viewing Focus),
                // let Voice Pulse handle it; otherwise consume cleanly as `.unavailable`.
                if VoicePulseCommand.parse(utterance) != nil {
                    return nil
                }
                return .unavailable(message: "Select a work item first to open its diff or proof.")
            }

            let resolvedProof: FlowProofRefModel? = {
                if preferDiff {
                    if let dirty = item.proofs.first(where: { $0.kind == "uncommittedChanges" }),
                       let sid = dirty.sessionId ?? item.sessionId, !sid.isEmpty {
                        return FlowProofRefModel(kind: .diffs, label: dirty.label.isEmpty ? "Changes" : dirty.label, sessionId: sid)
                    }
                    if let commits = item.proofs.first(where: { $0.kind == "commits" }),
                       let sid = commits.sessionId ?? item.sessionId, !sid.isEmpty {
                        return FlowProofRefModel(kind: .branchDiffs, label: commits.label.isEmpty ? "Branch diff" : commits.label, sessionId: sid)
                    }
                    if item.hasUnlandedWorktree == true, let sid = item.sessionId, !sid.isEmpty {
                        return FlowProofRefModel(kind: .branchDiffs, label: "Branch diff", sessionId: sid)
                    }
                    if let sid = item.sessionId, !sid.isEmpty {
                        return FlowProofRefModel(kind: .diffs, label: "Changes", sessionId: sid)
                    }
                }
                if let primary = Self.primaryProofRef(for: item) {
                    return primary
                }
                if let sid = item.sessionId, !sid.isEmpty {
                    return FlowProofRefModel(kind: .diffs, label: "Changes", sessionId: sid)
                }
                return nil
            }()
            guard let proof = resolvedProof else {
                return .unavailable(message: "There is no diff or proof available for that item.")
            }
            ensureFlowOpenInWorkMode()
            handle(action: .workSurfaceAction(.peekWorkProof(workId: item.id, proof: proof)))
            revealVoiceModePeekIfActive()
            state.markDirty()
            return .peekedWorkProof(workId: item.id, proofKind: proof.kind)

        case .showWorkSurface:
            closeFlowPeekedSlotIfOpen()
            ensureFlowOpenInWorkMode()
            if state.activeWorkDetailId != nil {
                closeWorkDetail(popToRoot: true)
            }
            if let flowIdx = state.companionSlots.firstIndex(of: .flow) {
                state.activeFullscreenSlotIndex = flowIdx
            }
            if let snap = state.effectiveFlowSnapshot {
                let ids = state.navigableWorkIds(in: snap)
                if let cur = state.selectedWorkId, ids.contains(cur) {
                    state.selectedFlowItemId = cur
                } else {
                    state.selectedWorkId = ids.first
                    state.selectedFlowItemId = ids.first
                }
            }
            revealVoiceModePeekIfActive()
            state.markDirty()
            return .showedWorkSurface

        case .closeWorkDetail:
            guard state.activeWorkDetailId != nil else {
                return .unavailable(message: "No work detail is open right now.")
            }
            closeFlowPeekedSlotIfOpen()
            closeWorkDetail(popToRoot: true)
            if let flowIdx = state.companionSlots.firstIndex(of: .flow) {
                state.activeFullscreenSlotIndex = flowIdx
            }
            state.markDirty()
            return .closedWorkDetail
        }
    }

    /// Keyboard velocity handler for Adaptive Flow Surface (`J`/`↓`, `K`/`↑`, `Space`, `H`, `Return`, `Esc`).
    /// Active ONLY when `.flow` slot is open and neither composer, command palette, find bar,
    /// modal sheet, nor bounded foreign viewport is focused.
    /// Consumes recognized Flow shortcuts while Flow owns keyboard navigation so unavailable actions
    /// never fall through to submit an unrelated composer draft or type characters into the composer.
    @discardableResult
    public func handleFlowKeyCommand(_ command: FlowKeyCommand) -> Bool {
        guard state.companionSlots.contains(.flow) else { return false }
        guard state.focusTarget == .none,
              !state.workQuickCaptureFocused,
              !state.blocksComposerForRoutines,
              !commandPalette.isOpen,
              !state.newSessionSheet.isOpen,
              !state.pairHostSheet.isOpen,
              !state.goalLauncherSheet.isOpen,
              !selection.searchOpen,
              !state.voiceModeActive else {
            return false
        }

        switch command {
        case .openQuickCapture:
            if state.flowDisplayMode == .routines {
                if !state.routineComposer.isOpen {
                    handleRoutineSurfaceAction(.toggleComposerOpen)
                } else {
                    focusSecondaryTextField(.routinePrompt, fromKeyboard: false)
                }
                return true
            }
            guard state.activeWorkDetailId == nil,
                  state.activeNowTriageFlowItemId == nil,
                  !state.workQuickCaptureSubmitting else { return true }
            state.workQuickCaptureOpen = true
            state.workQuickCaptureError = nil
            state.flowScrollSpring.snap(to: 0)
            state.flowScrollY = 0
            focusSecondaryTextField(.workQuickCapture, fromKeyboard: false)
            return true

        case .escape:
            if state.flowDisplayMode == .routines {
                if state.routineComposer.isOpen {
                    handleRoutineSurfaceAction(.closeComposer)
                } else if state.expandedRoutineId != nil {
                    state.expandedRoutineId = nil
                    state.markDirty()
                } else {
                    closeFlowSlot()
                }
                return true
            }
            // Unwind in strict layered order:
            // 1. Open Quick Capture well
            // 2. Flow-owned peeked proof slot (restoring exact Work selection & scroll)
            // 3. Active Land-to-Branch confirmation banner
            // 4. Full-canvas WorkDetailView -> Tasks list (restoring exact selection & scroll)
            // 5. Inline Now triage card -> Now list
            // 6. Expanded Brief card
            // 7. Close Tasks slot
            if state.workQuickCaptureOpen || state.workQuickCaptureFocused {
                state.workQuickCaptureOpen = false
                state.workQuickCaptureFocused = false
                state.workQuickCaptureError = nil
                state.clearKeyboardFocus()
                state.markDirty()
            } else if let peeked = state.flowPeekedSlotKind,
               peeked != .flow,
               state.companionSlots.contains(peeked) {
                let hadWeb = state.hasWebSlotOpen
                let hadAppWindow = (peeked == .appWindow)
                state.companionSlots.removeAll { $0 == peeked }
                state.flowPeekedSlotKind = nil
                state.activeFullscreenSlotIndex = max(0, min(state.activeFullscreenSlotIndex, max(0, state.companionSlots.count - 1)))
                if state.activeWorkDetailId == nil {
                    if let savedId = state.flowPeekSavedWorkId {
                        state.selectedWorkId = savedId
                        state.selectedFlowItemId = savedId
                    }
                    if let savedY = state.flowPeekSavedScrollY {
                        let clamped = max(0, min(state.flowMaxScrollY > 0 ? state.flowMaxScrollY : savedY, savedY))
                        state.flowScrollSpring.snap(to: clamped)
                        state.flowScrollY = clamped
                    }
                }
                state.flowPeekSavedWorkId = nil
                state.flowPeekSavedScrollY = nil
                if hadAppWindow {
                    state.selectedAppWindowID = nil
                    state.capturedAppWindow = nil
                    state.onStopAppWindowCapture?()
                }
                if hadWeb != state.hasWebSlotOpen {
                    state.onWebContentChanged?()
                }
                hostDelegate?.syncOSRLifecycle()
                hostDelegate?.syncTerminalLifecycle()
                state.markDirty()
            } else if state.workDetailFinishConfirmOpen {
                state.workLandPreviewRequestGen &+= 1
                state.workDetailFinishConfirmOpen = false
                state.workDetailFinishLoading = false
                state.workDetailFinishPreview = nil
                state.workDetailFinishPreviewSessionId = nil
                state.markDirty()
            } else if state.activeWorkDetailId != nil {
                closeWorkDetail()
            } else if state.activeNowTriageFlowItemId != nil {
                state.activeNowTriageFlowItemId = nil
                state.markDirty()
            } else if state.flowCatchUpExpanded {
                state.flowCatchUpExpanded = false
                state.markDirty()
            } else {
                state.flowPeekedSlotKind = nil
                state.flowPeekSavedWorkId = nil
                state.flowPeekSavedScrollY = nil
                closeFlowSlot()
            }
            return true

        case .nextItem, .prevItem:
            if state.flowDisplayMode == .routines {
                let ids = state.nonDraftRoutines.map(\.id)
                guard !ids.isEmpty else { return true }
                let delta = (command == .nextItem) ? 1 : -1
                let nextId: String
                if let cur = state.selectedRoutineId, let idx = ids.firstIndex(of: cur) {
                    nextId = ids[(idx + delta + ids.count) % ids.count]
                } else {
                    nextId = ((delta > 0) ? ids.first : ids.last) ?? ids[0]
                }
                state.selectedRoutineId = nextId
                revealRoutineRowIfNeeded(routineId: nextId)
                state.clearKeyboardFocus()
                state.markDirty()
                return true
            }
            guard let snap = state.effectiveFlowSnapshot else { return true }
            if state.activeWorkDetailId != nil || state.activeNowTriageFlowItemId != nil {
                return true
            }
            let ids = state.navigableFlowIds(in: snap)
            guard !ids.isEmpty else { return true }
            let delta = (command == .nextItem) ? 1 : -1
            let isWorkMode = (state.flowDisplayMode == .work && state.shouldRenderWorkSurface(in: snap))
            let curId = isWorkMode ? state.selectedWorkId : state.selectedFlowItemId
            let nextId: String
            if let cur = curId, let idx = ids.firstIndex(of: cur) {
                let nextIdx = (idx + delta + ids.count) % ids.count
                nextId = ids[nextIdx]
            } else {
                nextId = ((delta > 0) ? ids.first : ids.last) ?? ids[0]
            }
            if isWorkMode {
                state.selectedWorkId = nextId
                revealWorkRowIfNeeded(workId: nextId)
            } else {
                if nextId.hasPrefix("work:") {
                    let wid = String(nextId.dropFirst(5))
                    state.selectedWorkId = wid
                    revealWorkRowIfNeeded(workId: state.workRowFramesById[nextId] != nil ? nextId : wid)
                } else {
                    // Scroll ALL `Now` rows (decisions, work items, and expanded unlinked running sessions)!
                    revealWorkRowIfNeeded(workId: nextId)
                }
            }
            // Clear any prior Tab keyboard focus on a milestone pill or running-band toggle so Return/Space
            // act immediately on the newly J/K-selected row instead of re-firing an old toggle!
            state.clearKeyboardFocus()
            state.selectedFlowItemId = nextId
            state.markDirty()
            return true

        case .peekProof:
            if state.flowDisplayMode == .routines {
                if let targetId = state.selectedRoutineId ?? state.nonDraftRoutines.first?.id {
                    handleRoutineSurfaceAction(.toggleExpandRoutine(routineId: targetId))
                }
                return true
            }
            guard let snap = state.effectiveFlowSnapshot else { return true }
            if state.flowDisplayMode == .work && state.shouldRenderWorkSurface(in: snap) {
                let visibleIds = state.navigableMilestonesWorkIds(in: snap)
                let wid: String? = {
                    if let detailId = state.activeWorkDetailId { return detailId }
                    if let sel = state.selectedWorkId {
                        return visibleIds.contains(sel) ? sel : nil
                    }
                    return visibleIds.first
                }()
                if let wid, let item = state.findWorkItem(id: wid, in: snap),
                   let proof = Self.primaryProofRef(for: item) {
                    handle(action: .workSurfaceAction(.peekWorkProof(workId: item.id, proof: proof)))
                }
            } else if state.flowDisplayMode == .overview {
                let sid = state.selectedFlowItemId ?? state.navigableFlowIds(in: snap).first
                if let stream = snap.streams.first(where: { $0.sessionId == sid }),
                   let proof = stream.proof {
                    handle(action: .peekFlowProof(proof))
                }
            } else {
                if let detailId = state.activeWorkDetailId,
                   let item = state.findWorkItem(id: detailId, in: snap),
                   let proof = Self.primaryProofRef(for: item) {
                    handle(action: .workSurfaceAction(.peekWorkProof(workId: item.id, proof: proof)))
                } else if let sel = state.selectedFlowItemId, sel.hasPrefix("work:") {
                    let wid = String(sel.dropFirst(5))
                    if let item = state.findWorkItem(id: wid, in: snap),
                       let proof = Self.primaryProofRef(for: item) {
                        handle(action: .workSurfaceAction(.peekWorkProof(workId: item.id, proof: proof)))
                    }
                } else if let item = state.resolvedFocusedFlowItem(in: snap), let proof = item.proof {
                    handle(action: .peekFlowProof(proof))
                }
            }
            return true

        case .snooze:
            if state.flowDisplayMode == .routines {
                return true
            }
            guard let snap = state.effectiveFlowSnapshot else { return true }
            if state.flowDisplayMode == .work && state.shouldRenderWorkSurface(in: snap) {
                let visibleIds = state.navigableMilestonesWorkIds(in: snap)
                let wid: String? = {
                    if let detailId = state.activeWorkDetailId { return detailId }
                    if let sel = state.selectedWorkId {
                        return visibleIds.contains(sel) ? sel : nil
                    }
                    return visibleIds.first
                }()
                if let wid, let item = state.findWorkItem(id: wid, in: snap),
                   !WorkspaceState.isTerminalWorkItem(item) {
                    handle(action: .workSurfaceAction(.snoozeWorkItem(workId: item.id, expectedRevision: item.revision, durationMs: 900_000)))
                }
            } else if state.flowDisplayMode == .focus {
                if let detailId = state.activeWorkDetailId,
                   let item = state.findWorkItem(id: detailId, in: snap),
                   !WorkspaceState.isTerminalWorkItem(item) {
                    handle(action: .workSurfaceAction(.snoozeWorkItem(workId: item.id, expectedRevision: item.revision, durationMs: 900_000)))
                } else {
                    // Strictly honor explicit `selectedFlowItemId` — NEVER fall back to an unrelated decision
                    // if a concrete task (`work:<id>`) or session (`session:<id>`) turned terminal or cleared selection!
                    guard let targetId = state.selectedFlowItemId else { return true }
                    if targetId.hasPrefix("work:") {
                        let wid = String(targetId.dropFirst(5))
                        if let item = state.findWorkItem(id: wid, in: snap), !WorkspaceState.isTerminalWorkItem(item) {
                            handle(action: .workSurfaceAction(.snoozeWorkItem(workId: item.id, expectedRevision: item.revision, durationMs: 900_000)))
                        }
                    } else if targetId.hasPrefix("session:") {
                        return true
                    } else if let item = snap.decisions.first(where: { $0.id == targetId }),
                              item.snoozedUntil == nil {
                        handle(action: .snoozeFlowItem(itemId: item.id, revision: item.revision, durationMs: 900_000))
                    }
                }
            }
            return true

        case .openThread:
            if state.flowDisplayMode == .routines {
                if let targetId = state.selectedRoutineId ?? state.nonDraftRoutines.first?.id {
                    handleRoutineSurfaceAction(.toggleExpandRoutine(routineId: targetId))
                }
                return true
            }
            guard let snap = state.effectiveFlowSnapshot else { return true }
            if state.flowDisplayMode == .work && state.shouldRenderWorkSurface(in: snap) {
                if state.activeWorkDetailId == nil {
                    let visibleIds = state.navigableMilestonesWorkIds(in: snap)
                    let wid: String? = {
                        if let sel = state.selectedWorkId {
                            return visibleIds.contains(sel) ? sel : nil
                        }
                        return visibleIds.first
                    }()
                    if let wid, !wid.isEmpty {
                        openWorkDetail(workId: wid)
                    }
                }
            } else if state.flowDisplayMode == .overview {
                if let sid = state.selectedFlowItemId ?? state.navigableFlowIds(in: snap).first, !sid.isEmpty {
                    handle(action: .selectSession(sid))
                }
            } else if state.activeWorkDetailId == nil && state.activeNowTriageFlowItemId == nil {
                let ids = state.navigableNowIds(in: snap)
                let targetId = state.selectedFlowItemId.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
                if let targetId {
                    if targetId.hasPrefix("work:") {
                        openWorkDetail(workId: String(targetId.dropFirst(5)))
                    } else if targetId.hasPrefix("session:") {
                        handle(action: .selectSession(String(targetId.dropFirst(8))))
                    } else {
                        handle(action: .workSurfaceAction(.openNowTriageFlowItem(targetId)))
                    }
                }
            } else if let item = state.resolvedFocusedFlowItem(in: snap), !item.sessionId.isEmpty {
                handle(action: .selectSession(item.sessionId))
            }
            return true
        }
    }

    /// Adjusts `flowScrollSpring` & `flowScrollY` when `J`/`K` selects a Work row outside the visible viewport.
    public func revealWorkRowIfNeeded(workId: String) {
        guard let span = state.workRowFramesById[workId], state.workViewportHeightPt > 40 else { return }
        let margin: Double = 16
        let topY = Double(span.minY)
        let bottomY = Double(span.maxY)
        let viewH = Double(state.workViewportHeightPt)
        let curScroll = state.flowScrollY
        var targetScroll = curScroll
        if topY - margin < curScroll {
            targetScroll = max(0, topY - margin)
        } else if bottomY + margin > curScroll + viewH {
            targetScroll = max(0, bottomY + margin - viewH)
        }
        if state.flowMaxScrollY > 0 {
            targetScroll = min(state.flowMaxScrollY, targetScroll)
        }
        if abs(targetScroll - curScroll) > 0.5 {
            state.flowScrollY = targetScroll
            state.flowScrollSpring.target = targetScroll
            state.flowScrollActivityTime = state.elapsedTime
        }
    }

    /// Adjusts `routinesScrollSpring` & `routinesScrollY` when `J`/`K` selects a Routine row outside the visible viewport.
    public func revealRoutineRowIfNeeded(routineId: String) {
        guard let span = state.routineRowFramesById[routineId], state.routinesViewportHeightPt > 40 else { return }
        let margin: Double = 16
        let topY = Double(span.minY)
        let bottomY = Double(span.maxY)
        let viewH = Double(state.routinesViewportHeightPt)
        let curScroll = state.routinesScrollY
        var targetScroll = curScroll
        if topY - margin < curScroll {
            targetScroll = max(0, topY - margin)
        } else if bottomY + margin > curScroll + viewH {
            targetScroll = max(0, bottomY + margin - viewH)
        }
        if state.routinesMaxScrollY > 0 {
            targetScroll = min(state.routinesMaxScrollY, targetScroll)
        }
        if abs(targetScroll - curScroll) > 0.5 {
            state.routinesScrollY = targetScroll
            state.routinesScrollSpring.target = targetScroll
            state.routinesScrollActivityTime = state.elapsedTime
        }
    }

    /// Routes on-demand diff file hunk loads and refreshes to whichever diff endpoint
    /// currently backs `state.sessionChanges` (`.branch` → `/branch`, `.workingTree` → `/changes`).
    public func fetchActiveDiffs(sessionId: String, file: String? = nil) {
        if state.sessionChangesSource == .branch {
            client?.fetchBranchDiff(sessionId: sessionId, file: file)
        } else {
            client?.fetchChanges(sessionId: sessionId, file: file)
        }
    }

    /// Resolves the primary live proof reference for a `FlowWorkItemModel` for 120Hz `Space` Proof Peek.
    /// Priority:
    /// 1. Rich non-diff `item.proof` (`.artifact`, `.swiftui`, `.preview`, `.constellation`, `.branchDiffs`, `.pullRequest`).
    /// 2. Typed `uncommittedChanges` proof (so dirty worktrees with 0 commits ahead show uncommitted edits immediately).
    /// 3. Typed `commits` proof or clean unlanded worktree (`hasUnlandedWorktree == true`) → `.branchDiffs` (`/branch`).
    /// 4. Any remaining typed proof in `item.proofs`, then generic fallback `item.proof`.
    public static func primaryProofRef(for item: FlowWorkItemModel) -> FlowProofRefModel? {
        if let direct = item.proof, direct.kind != .diffs {
            return direct
        }
        if let uncommittedProof = item.proofs.first(where: { $0.kind == "uncommittedChanges" }),
           let mapped = proofRef(from: uncommittedProof, fallbackSessionId: item.sessionId) {
            return mapped
        }
        if let commitProof = item.proofs.first(where: { $0.kind == "commits" }),
           let mapped = proofRef(from: commitProof, fallbackSessionId: item.sessionId) {
            return mapped
        }
        if item.hasUnlandedWorktree == true {
            let sid = (item.proof?.sessionId.isEmpty == false ? item.proof?.sessionId : nil) ?? item.sessionId
            if let sid, !sid.isEmpty {
                return FlowProofRefModel(kind: .branchDiffs, label: "Branch diff", sessionId: sid)
            }
        }
        for p in item.proofs {
            if let mapped = proofRef(from: p, fallbackSessionId: item.sessionId) {
                return mapped
            }
        }
        if let direct = item.proof {
            return direct
        }
        return nil
    }

    /// Converts a typed `FlowWorkProofModel` into a live `FlowProofRefModel` for side-by-side Peek or external PR open.
    /// Commit proofs route to cumulative branch diff (`.branchDiffs`), pull-request proofs validate http(s) URLs
    /// (`.pullRequest`), and unknown proof kinds return `nil` rather than misrouting to working-tree changes.
    public static func proofRef(from proof: FlowWorkProofModel, fallbackSessionId: String?) -> FlowProofRefModel? {
        let sid = (proof.sessionId?.isEmpty == false) ? proof.sessionId! : (fallbackSessionId ?? "")
        switch proof.kind {
        case "uncommittedChanges":
            guard !sid.isEmpty else { return nil }
            return FlowProofRefModel(kind: .diffs, label: proof.label.isEmpty ? "Changes" : proof.label, sessionId: sid)
        case "commits":
            guard !sid.isEmpty else { return nil }
            return FlowProofRefModel(kind: .branchDiffs, label: proof.label.isEmpty ? "Branch commits" : proof.label, sessionId: sid)
        case "pullRequest":
            guard let raw = proof.target?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  let parsed = URL(string: raw),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else {
                return nil
            }
            return FlowProofRefModel(
                kind: .pullRequest,
                label: proof.label.isEmpty ? "Pull request" : proof.label,
                sessionId: sid,
                url: parsed.absoluteString
            )
        case "artifact":
            let kind: FlowProofKind = (proof.artifactKind == "swiftui") ? .swiftui : .artifact
            return FlowProofRefModel(
                kind: kind,
                label: proof.label.isEmpty ? "Artifact" : proof.label,
                sessionId: sid,
                artifactId: proof.artifactId,
                artifactKind: proof.artifactKind
            )
        case "preview":
            return FlowProofRefModel(
                kind: .preview,
                label: proof.label.isEmpty ? "Preview" : proof.label,
                sessionId: sid,
                artifactId: proof.artifactId,
                artifactKind: proof.artifactKind,
                port: proof.port
            )
        case "swiftui":
            return FlowProofRefModel(
                kind: .swiftui,
                label: proof.label.isEmpty ? "SwiftUI preview" : proof.label,
                sessionId: sid,
                artifactId: proof.artifactId,
                artifactKind: proof.artifactKind ?? "swiftui"
            )
        case "simulator":
            return FlowProofRefModel(
                kind: .simulator,
                label: proof.label.isEmpty ? "Simulator" : proof.label,
                sessionId: sid,
                artifactId: proof.artifactId,
                artifactKind: proof.artifactKind
            )
        default:
            return nil
        }
    }

    // MARK: - Multi-File Diff Review Velocity (`]` / `[` / `N` + Content-Hash Reviewed State)

    /// Toggles the content-hash-keyed reviewed marker for `path`.
    /// Returns `true` if the file is now marked reviewed, `false` if unmarked.
    @discardableResult
    public func toggleDiffFileReviewed(path: String) -> Bool {
        guard let changes = state.resolvedSessionChanges(),
              let file = changes.files.first(where: { $0.path == path }) else {
            return false
        }
        guard DiffFileHash.hasVerifiableContent(for: file) else {
            if !file.binary, let sid = activeSessionId {
                fetchActiveDiffs(sessionId: sid, file: file.path)
                state.composerStatusNote = "Loading diff before marking reviewed…"
                state.composerStatusExpiry = state.elapsedTime + 2.2
            } else {
                state.composerStatusNote = "Binary diffs cannot be hash-verified as reviewed"
                state.composerStatusExpiry = state.elapsedTime + 2.4
            }
            state.markDirty()
            return false
        }
        let key = state.diffReviewKey(for: file.path)
        let currentHash = DiffFileHash.contentHash(for: file)
        let nowReviewed: Bool
        if state.reviewedDiffFiles[key] == currentHash {
            state.reviewedDiffFiles.removeValue(forKey: key)
            nowReviewed = false
        } else {
            state.reviewedDiffFiles[key] = currentHash
            nowReviewed = true
        }
        state.markDirty()
        return nowReviewed
    }

    /// Steps smoothly through diff hunks (`+1` next, `-1` prev), automatically crossing into
    /// the next or previous changed file at file boundaries and scrolling `diffScrollY` directly to the hunk.
    @discardableResult
    public func stepDiffHunk(direction: Int) -> Bool {
        guard let changes = state.resolvedSessionChanges(), !changes.files.isEmpty else {
            return false
        }
        let orderedFiles = state.cachedDiffGuidance(for: changes).orderedFiles
        let dir = (direction >= 0) ? 1 : -1
        let selectedPath = state.selectedDiffFilePath ?? orderedFiles.first?.path
        let currentIdx = selectedPath.flatMap { sel in
            orderedFiles.firstIndex(where: { $0.path == sel })
        } ?? 0
        let currentFile = orderedFiles[currentIdx]
        let clampedCurHunk = currentFile.hunks.isEmpty
            ? 0
            : max(0, min(state.activeDiffHunkIndex, currentFile.hunks.count - 1))

        let targetFileIdx: Int
        let targetHunkIdx: Int
        let switchedFile: Bool

        if dir > 0 {
            if !currentFile.hunks.isEmpty && clampedCurHunk + 1 < currentFile.hunks.count {
                targetFileIdx = currentIdx
                targetHunkIdx = clampedCurHunk + 1
                switchedFile = false
            } else {
                targetFileIdx = (currentIdx + 1) % orderedFiles.count
                targetHunkIdx = 0
                switchedFile = (targetFileIdx != currentIdx)
            }
        } else {
            if !currentFile.hunks.isEmpty && clampedCurHunk - 1 >= 0 {
                targetFileIdx = currentIdx
                targetHunkIdx = clampedCurHunk - 1
                switchedFile = false
            } else {
                targetFileIdx = (currentIdx - 1 + orderedFiles.count) % orderedFiles.count
                let prevFile = orderedFiles[targetFileIdx]
                targetHunkIdx = max(0, prevFile.hunks.count - 1)
                switchedFile = (targetFileIdx != currentIdx)
            }
        }

        let targetFile = orderedFiles[targetFileIdx]
        state.selectedDiffFilePath = targetFile.path
        state.activeDiffHunkIndex = targetHunkIdx
        let needsLazyLoad = targetFile.hunks.isEmpty && !targetFile.binary
        state.pendingDiffSelectLastHunkPath = (switchedFile && dir < 0 && needsLazyLoad) ? targetFile.path : nil

        let rawTargetY = Double(DiffsView.hunkContentOffsetY(
            in: targetFile,
            hunkIndex: targetHunkIdx,
            collapseUnchanged: state.diffCollapseUnchanged
        ))
        if switchedFile {
            state.diffScrollSpring.snap(to: rawTargetY)
            state.diffScrollY = rawTargetY
            if let sid = activeSessionId, needsLazyLoad {
                fetchActiveDiffs(sessionId: sid, file: targetFile.path)
            }
        } else {
            let clampedY = state.diffMaxScrollY > 0 ? min(state.diffMaxScrollY, rawTargetY) : rawTargetY
            state.diffScrollSpring.animate(to: clampedY)
            state.diffScrollY = clampedY
        }
        state.diffScrollActivityTime = state.elapsedTime
        state.markDirty()
        return true
    }

    /// Jumps straight to the next file whose content hash is not yet marked reviewed (wrapping around).
    /// Shows a calm `"All changed files reviewed"` status note if none remain.
    @discardableResult
    public func jumpToNextUnreviewedDiffFile() -> Bool {
        guard let changes = state.resolvedSessionChanges(), !changes.files.isEmpty else {
            return false
        }
        let orderedFiles = state.cachedDiffGuidance(for: changes).orderedFiles
        let count = orderedFiles.count
        let currentIdx = state.selectedDiffFilePath.flatMap { sel in
            orderedFiles.firstIndex(where: { $0.path == sel })
        }

        for step in 1...count {
            let idx = currentIdx.map { ($0 + step) % count } ?? ((step - 1) % count)
            let candidate = orderedFiles[idx]
            if !state.isDiffFileReviewed(candidate) {
                state.selectedDiffFilePath = candidate.path
                state.activeDiffHunkIndex = 0
                state.diffScrollSpring.snap(to: 0)
                state.diffScrollY = 0
                state.diffScrollActivityTime = state.elapsedTime
                if let sid = activeSessionId, candidate.hunks.isEmpty && !candidate.binary {
                    fetchActiveDiffs(sessionId: sid, file: candidate.path)
                }
                state.markDirty()
                return true
            }
        }

        state.composerStatusNote = "All changed files reviewed"
        state.composerStatusExpiry = state.elapsedTime + 2.8
        state.markDirty()
        return false
    }

    /// Keyboard velocity handler for Changes / Diffs (`]` next hunk, `[` prev hunk, `n` next unreviewed file).
    /// Active ONLY when `.diffs` is open & focused and NO text editor, search input, or modal sheet is active.
    @discardableResult
    public func handleDiffsKeyCommand(_ command: DiffsKeyCommand) -> Bool {
        guard state.companionSlots.contains(.diffs),
              state.focusTarget == .diffs,
              !commandPalette.isOpen,
              !state.newSessionSheet.isOpen,
              !state.pairHostSheet.isOpen,
              !state.goalLauncherSheet.isOpen,
              !selection.searchOpen,
              !state.settingsSearchFocused,
              !state.appWindowFilterFocused,
              !state.workQuickCaptureFocused,
              !state.voiceModeActive else {
            return false
        }
        switch command {
        case .nextHunk:
            return stepDiffHunk(direction: 1)
        case .prevHunk:
            return stepDiffHunk(direction: -1)
        case .nextUnreviewedFile:
            _ = jumpToNextUnreviewedDiffFile()
            return true
        }
    }

    // MARK: - Ambient Context Staging (Strictly Draft-Only — Never Auto-Sends)

    public static let maxClipboardTextChars: Int = 8_000

    /// Stages text pulled from the macOS clipboard into `state.composerEditor` (strictly capped to `<= 8,000` chars)
    /// and focuses `.composer` — NEVER auto-sends!
    @discardableResult
    public func stageClipboardText(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            state.composerStatusNote = "Clipboard is empty"
            state.composerStatusExpiry = state.elapsedTime + 2.4
            state.markDirty()
            return false
        }
        let wasTruncated = trimmed.count > Self.maxClipboardTextChars
        let staged = wasTruncated ? String(trimmed.prefix(Self.maxClipboardTextChars)) : trimmed
        let existing = state.composerEditor.text
        let nextText: String
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nextText = staged
        } else {
            let sep = existing.hasSuffix("\n") ? "\n" : "\n\n"
            nextText = existing + sep + staged
        }
        state.composerEditor.setText(nextText, selectEnd: true, recordUndo: true)
        state.ambientPointerHovering = true
        state.syncAmbientPillSpring()
        state.composerStatusNote = wasTruncated
            ? "Clipboard staged (truncated to 8,000 chars)"
            : "Clipboard text staged"
        state.composerStatusExpiry = state.elapsedTime + 2.8
        setFocus(.composer)
        state.markDirty()
        return true
    }

    // MARK: - SwiftPM Mac App Read-Only Target Discovery (Never Auto-Builds or Auto-Runs)

    public func refreshMacAppExecutableTargets() {
        let cwd = state.activeSessionCwd ?? state.activeSession?.cwd ?? ""
        let targets = SwiftPMExecutableScanner.scanExecutableTargets(in: cwd)
        state.swiftpmExecutableTargets = targets
        if let cur = state.selectedMacAppTargetId,
           !targets.contains(where: { $0.id == cur }) {
            state.selectedMacAppTargetId = targets.first?.id
        } else if state.selectedMacAppTargetId == nil {
            state.selectedMacAppTargetId = targets.first?.id
        }
    }
}
