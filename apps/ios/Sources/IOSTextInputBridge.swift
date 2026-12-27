import UIKit
import SuperspaceCore

/// Direct `UITextInput` delegate bridging `IOSMetalCanvasView` to `SuperspaceCore.TextEditorState`
/// with zero hidden `UITextView` subviews. Delivers full iOS software keyboard, CJK IME marked text,
/// Dictation, on-screen caret geometry, `UIEditMenuInteraction` Cut/Copy/Paste/Select All,
/// credential-safe Pair Host handling, and Return-to-submit across the Sky Capsule composer and all 17 secondary fields.
@MainActor
final class IOSTextInputBridge: NSObject, IOSMetalTextInputDelegate {
    enum Target: Equatable {
        case none
        case composer
        case secondary(SecondaryTextFieldID)
    }

    private struct KeyboardTraitSnapshot: Equatable {
        let keyboardType: UIKeyboardType
        let returnKeyType: UIReturnKeyType
        let autocorrectionType: UITextAutocorrectionType
        let autocapitalizationType: UITextAutocapitalizationType
        let spellCheckingType: UITextSpellCheckingType
        let keyboardAppearance: UIKeyboardAppearance
        let isSecureTextEntry: Bool
    }

    private weak var state: WorkspaceState?
    private weak var controller: WorkspaceController?
    private weak var renderer: MetalRenderer?
    private weak var hostView: IOSMetalCanvasView?

    private(set) var activeTarget: Target = .none
    private var isProgrammaticBlur = false

    // Active UITextInputTraits (reloaded live ONLY when traits actually change)
    private(set) var keyboardType: UIKeyboardType = .default
    private(set) var returnKeyType: UIReturnKeyType = .send
    private(set) var autocorrectionType: UITextAutocorrectionType = .default
    private(set) var autocapitalizationType: UITextAutocapitalizationType = .sentences
    private(set) var spellCheckingType: UITextSpellCheckingType = .default
    private(set) var keyboardAppearance: UIKeyboardAppearance = .dark
    private(set) var isSecureTextEntry: Bool = false

    var onSubmitComposer: (() -> Void)?
    var onSubmitSecondaryField: ((SecondaryTextFieldID) -> Void)?
    var onDidChange: (() -> Void)?

    init(state: WorkspaceState, controller: WorkspaceController) {
        self.state = state
        self.controller = controller
        super.init()
    }

    func attach(to hostView: IOSMetalCanvasView, renderer: MetalRenderer) {
        self.hostView = hostView
        self.renderer = renderer
        hostView.textInputDelegate = self
        hostView.onTextInputChanged = { [weak self] in
            self?.onDidChange?()
        }
    }

    private var currentTraitSnapshot: KeyboardTraitSnapshot {
        KeyboardTraitSnapshot(
            keyboardType: keyboardType,
            returnKeyType: returnKeyType,
            autocorrectionType: autocorrectionType,
            autocapitalizationType: autocapitalizationType,
            spellCheckingType: spellCheckingType,
            keyboardAppearance: keyboardAppearance,
            isSecureTextEntry: isSecureTextEntry
        )
    }

    func focus(target: Target) {
        guard target != .none else {
            blur()
            return
        }
        guard !isTargetSubmitting(target) else { return }

        let targetChanged = (activeTarget != target)
        if targetChanged && activeTarget != .none {
            commitMarkedTextIfNeeded()
        }

        let prevTraits = currentTraitSnapshot
        activeTarget = target
        configureKeyboardTraits(for: target)
        let traitsChanged = (currentTraitSnapshot != prevTraits)
        hostView?.dismissEditMenu()

        guard let hostView else { return }
        if !hostView.isFirstResponder {
            if !hostView.becomeFirstResponder() {
                activeTarget = .none
                return
            }
        } else if traitsChanged {
            hostView.reloadInputViews()
        }
        if targetChanged {
            hostView.notifyInputSystemDidSyncFromCore()
        }
    }

    /// Commits any in-progress IME marked text (e.g. CJK / kana / accent dead-key) directly in Core
    /// so Send/Submit never loses provisional composition characters.
    func commitMarkedTextIfNeeded() {
        guard activeTarget != .none, markedRangeUTF16 != nil else { return }
        if isTargetSubmitting(activeTarget) { return }
        hostView?.performProgrammaticTextChange {
            self.unmarkTextInternal()
        }
        onDidChange?()
    }

    /// Cleanly unmarks any in-flight IME composition without deleting provisional text
    /// (matching macOS `WorkspaceTextInputController.discardIMEIfNeeded()`).
    func discardMarkedTextWithoutWriteback() {
        guard let state else { return }
        var didUnmark = false
        if state.composerEditor.hasMarkedText {
            state.composerEditor.unmarkText()
            didUnmark = true
        }
        for fid in SecondaryTextFieldID.allCases where fid != .pairHostCode {
            if isTargetSubmitting(.secondary(fid)) { continue }
            var hadMarked = false
            readActiveEditor(for: .secondary(fid)) { editor in
                hadMarked = editor.hasMarkedText
            }
            if hadMarked {
                withActiveEditor(for: .secondary(fid)) { editor in
                    editor.unmarkText()
                }
                didUnmark = true
            }
        }
        if didUnmark {
            hostView?.notifyInputSystemDidSyncFromCore()
            state.markDirty()
        }
    }

    func blur() {
        commitMarkedTextIfNeeded()
        let prev = activeTarget
        activeTarget = .none
        hostView?.dismissEditMenu()
        if let hostView, hostView.isFirstResponder {
            isProgrammaticBlur = true
            hostView.resignFirstResponder()
            isProgrammaticBlur = false
        }
        clearTransientFocusFlags(for: prev)
    }

    func syncFromCoreToTextView(forceDuringMarkedText: Bool = false) {
        guard activeTarget != .none else { return }
        if !forceDuringMarkedText && markedRangeUTF16 != nil {
            return
        }
        hostView?.notifyInputSystemDidSyncFromCore()
    }

    func updateThemeAppearance(isLightMode: Bool) {
        let appearance: UIKeyboardAppearance = isLightMode ? .light : .dark
        if keyboardAppearance != appearance {
            keyboardAppearance = appearance
            if hostView?.isFirstResponder == true {
                hostView?.reloadInputViews()
            }
        }
    }

    /// Returns the on-screen rect of the currently focused Metal text field, if visible in the active scope.
    func activeFieldRectInViewPt() -> CGRect? {
        guard activeTarget != .none, let scene = renderer?.lastScene else { return nil }
        let scope = scene.accessibilitySnapshot.scope
        switch activeTarget {
        case .none:
            return nil
        case .composer:
            guard scope == .main, !scene.composerRectPt.isEmpty else { return nil }
            return scene.composerRectPt
        case .secondary(let id):
            guard KeyboardFocusNavigator.isSecondaryFieldAllowed(id, in: scope) else { return nil }
            return scene.secondaryTextFields.last(where: { $0.id == id })?.frameRectPt
        }
    }

    // MARK: - IOSMetalTextInputDelegate

    var canAcceptTextInput: Bool {
        activeTarget != .none && !isTargetSubmitting(activeTarget)
    }

    var currentText: String {
        readCoreTextAndSelection(for: activeTarget).0
    }

    var selectedRangeUTF16: NSRange {
        get { readCoreTextAndSelection(for: activeTarget).1 }
        set {
            guard activeTarget != .none, !isTargetSubmitting(activeTarget) else { return }
            writeCoreSelectionOnly(newValue, for: activeTarget)
        }
    }

    var markedRangeUTF16: NSRange? {
        guard activeTarget != .none else { return nil }
        var result: NSRange?
        readActiveEditor(for: activeTarget) { editor in
            let mr = editor.markedNSRange
            if mr.location != NSNotFound && mr.length > 0 {
                result = mr
            }
        }
        return result
    }

    func insertTextFromInputSystem(_ text: String) {
        guard activeTarget != .none, !isTargetSubmitting(activeTarget), let state else { return }

        // Return handling:
        // - While IME marked text is active, commit composition cleanly and consume Return (NEVER replace composition with "\n"!).
        // - When no marked text is active, submit the active composer or secondary field.
        if text == "\n" {
            if markedRangeUTF16 != nil {
                unmarkTextInternal()
                return
            }
            switch activeTarget {
            case .none:
                break
            case .composer:
                onSubmitComposer?()
                return
            case .secondary(let id):
                onSubmitSecondaryField?(id)
                return
            }
        }

        // Credential-safe Pair Host routing (matches macOS `PairHostSheetState` invariants)
        if activeTarget == .secondary(.pairHostURL) {
            state.pairHostSheet.focusedField = .hostURL
            state.pairHostSheet.insertHostURLText(text)
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }
        if activeTarget == .secondary(.pairHostCode) {
            state.pairHostSheet.focusedField = .code
            state.pairHostSheet.handleInput(text)
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }

        mutateActiveTarget { editor in
            editor.insertText(text)
        }
    }

    func deleteBackwardFromInputSystem() {
        guard activeTarget != .none, !isTargetSubmitting(activeTarget), let state else { return }

        if activeTarget == .secondary(.pairHostURL) {
            state.pairHostSheet.focusedField = .hostURL
            state.pairHostSheet.applyCommand(.deleteBackward)
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }
        if activeTarget == .secondary(.pairHostCode) {
            state.pairHostSheet.focusedField = .code
            state.pairHostSheet.handleBackspace()
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }

        mutateActiveTarget { editor in
            editor.apply(.deleteBackward)
        }
    }

    func setMarkedTextFromInputSystem(_ markedText: String?, selectedRange: NSRange) {
        guard activeTarget != .none, !isTargetSubmitting(activeTarget), let state else { return }

        // Never place provisional IME marked text into secure pairing code editor
        if activeTarget == .secondary(.pairHostCode) {
            return
        }
        if activeTarget == .secondary(.pairHostURL) {
            state.pairHostSheet.focusedField = .hostURL
            state.pairHostSheet.setHostURLMarkedText(markedText ?? "", selectedRangeUTF16: selectedRange)
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }

        let text = markedText ?? ""
        mutateActiveTarget(isMarkedUpdate: true) { editor in
            editor.setMarkedText(text, selectedRangeUTF16: selectedRange)
        }
    }

    func unmarkTextFromInputSystem() {
        guard activeTarget != .none, !isTargetSubmitting(activeTarget) else { return }
        unmarkTextInternal()
    }

    private func unmarkTextInternal() {
        guard activeTarget != .none, let state else { return }
        if activeTarget == .secondary(.pairHostCode) {
            return
        }
        if activeTarget == .secondary(.pairHostURL) {
            state.pairHostSheet.hostURLEditor.unmarkText()
            let raw = state.pairHostSheet.hostURLEditor.text
            if PairHostSheetState.containsEmbeddedCredential(raw) {
                state.pairHostSheet.applyHostURLValue(raw)
            }
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }
        mutateActiveTarget(isMarkedUpdate: false) { editor in
            editor.unmarkText()
        }
    }

    func replaceUTF16RangeFromInputSystem(_ range: NSRange, withText text: String) {
        guard activeTarget != .none, !isTargetSubmitting(activeTarget), let state else { return }

        if activeTarget == .secondary(.pairHostURL) {
            state.pairHostSheet.focusedField = .hostURL
            state.pairHostSheet.insertHostURLText(text, replacementRangeUTF16: range)
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }
        if activeTarget == .secondary(.pairHostCode) {
            state.pairHostSheet.focusedField = .code
            if text.isEmpty {
                state.pairHostSheet.handleBackspace()
            } else {
                state.pairHostSheet.handleInput(text)
            }
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }

        mutateActiveTarget { editor in
            editor.insertText(text, replacementRangeUTF16: range)
        }
    }

    func caretRectInViewPt(forUTF16Offset offset: Int) -> CGRect {
        guard let scene = renderer?.lastScene, let atlas = renderer?.atlas else {
            return CGRect(x: 16, y: 16, width: 2, height: 18)
        }
        switch activeTarget {
        case .none:
            return .zero
        case .composer:
            // `scene.composerRectPt` is already `composerOut.inputRectPt` (exact text editor viewport).
            if let layout = scene.composerLayout, !scene.composerRectPt.isEmpty {
                return layout.caretRectPt(
                    forUTF16: offset,
                    in: scene.composerRectPt,
                    scrollY: scene.composerClampedScrollY,
                    atlas: atlas
                )
            }
            return scene.composerCaretRectPt.isEmpty ? scene.composerRectPt : scene.composerCaretRectPt
        case .secondary(let id):
            guard let field = scene.secondaryTextFields.last(where: { $0.id == id }) else {
                return CGRect(x: 16, y: 16, width: 2, height: 18)
            }
            if let layout = field.layout, !field.textRectPt.isEmpty {
                return layout.caretRectPt(
                    forUTF16: offset,
                    in: field.textRectPt,
                    scrollY: field.scrollY,
                    atlas: atlas
                )
            }
            return field.caretRectPt.isEmpty ? field.textRectPt : field.caretRectPt
        }
    }

    func selectionRectsInViewPt(forUTF16Range range: NSRange) -> [CGRect] {
        guard range.length > 0, let scene = renderer?.lastScene, let atlas = renderer?.atlas else {
            return []
        }
        let lo = max(0, range.location)
        let hi = lo + range.length
        switch activeTarget {
        case .none:
            return []
        case .composer:
            guard let layout = scene.composerLayout, !scene.composerRectPt.isEmpty else { return [] }
            return layout.selectionRectsPt(
                for: lo..<hi,
                in: scene.composerRectPt,
                scrollY: scene.composerClampedScrollY,
                atlas: atlas
            )
        case .secondary(let id):
            guard let field = scene.secondaryTextFields.last(where: { $0.id == id }),
                  let layout = field.layout,
                  !field.textRectPt.isEmpty else {
                return []
            }
            return layout.selectionRectsPt(
                for: lo..<hi,
                in: field.textRectPt,
                scrollY: field.scrollY,
                atlas: atlas
            )
        }
    }

    func closestUTF16Offset(toViewPt pointPt: CGPoint) -> Int {
        guard let scene = renderer?.lastScene, let atlas = renderer?.atlas else {
            return (currentText as NSString).length
        }
        switch activeTarget {
        case .none:
            return 0
        case .composer:
            if let layout = scene.composerLayout, !scene.composerRectPt.isEmpty {
                return layout.utf16Offset(
                    at: pointPt,
                    in: scene.composerRectPt,
                    scrollY: scene.composerClampedScrollY,
                    atlas: atlas
                )
            }
            return (currentText as NSString).length
        case .secondary(let id):
            // Never pass plaintext secure pairing credentials to `CoreTextAtlas` glyph measurement!
            if id == .pairHostCode {
                return (currentText as NSString).length
            }
            guard let field = scene.secondaryTextFields.last(where: { $0.id == id }) else {
                return (currentText as NSString).length
            }
            if let layout = field.layout, !field.textRectPt.isEmpty {
                return layout.utf16Offset(at: pointPt, in: field.textRectPt, scrollY: field.scrollY, atlas: atlas)
            }
            let text = currentText
            guard !text.isEmpty else { return 0 }
            let localX = pointPt.x - field.textRectPt.minX + CGFloat(field.scrollX)
            return atlas.characterIndex(in: text, atXPt: localX, role: field.role, sizePt: field.fontSizePt)
        }
    }

    func displayValueForVoiceOver(fieldID: SecondaryTextFieldID) -> String? {
        if fieldID == .pairHostCode {
            return "Secure text field"
        }
        return readCoreTextAndSelection(for: .secondary(fieldID)).0
    }

    func isSecondaryFieldSubmitting(_ fieldID: SecondaryTextFieldID) -> Bool {
        isTargetSubmitting(.secondary(fieldID))
    }

    func handleCopyFromInputSystem() -> String? {
        guard activeTarget != .none, !isSecureTextEntry else { return nil }
        var copied: String?
        readActiveEditor(for: activeTarget) { editor in
            if editor.hasSelection {
                copied = editor.selectedText
            }
        }
        return copied
    }

    func handleCutFromInputSystem() -> String? {
        guard activeTarget != .none, !isSecureTextEntry, !isTargetSubmitting(activeTarget), let state else { return nil }
        if activeTarget == .secondary(.pairHostURL) {
            let cut = state.pairHostSheet.cutHostURLSelectedText()
            state.caretBlinkVisible = true
            state.markDirty()
            return cut
        }
        var copied: String?
        mutateActiveTarget { editor in
            guard editor.hasSelection else { return }
            copied = editor.selectedText
            editor.insertText("")
        }
        return copied
    }

    func handlePasteFromInputSystem(_ text: String) {
        guard activeTarget != .none, !isTargetSubmitting(activeTarget), !text.isEmpty, let state else { return }
        if activeTarget == .secondary(.pairHostURL) {
            state.pairHostSheet.focusedField = .hostURL
            state.pairHostSheet.insertHostURLText(text)
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }
        if activeTarget == .secondary(.pairHostCode) {
            state.pairHostSheet.focusedField = .code
            state.pairHostSheet.handleInput(text)
            state.caretBlinkVisible = true
            state.markDirty()
            return
        }
        mutateActiveTarget { editor in
            editor.insertText(text)
        }
    }

    func handleSelectAllFromInputSystem() {
        guard activeTarget != .none, !isTargetSubmitting(activeTarget) else { return }
        withActiveEditor(for: activeTarget) { editor in
            editor.apply(.selectAll)
        }
        state?.markDirty()
    }

    func handleResignedFirstResponder() {
        guard !isProgrammaticBlur else { return }
        if activeTarget != .none && markedRangeUTF16 != nil && !isTargetSubmitting(activeTarget) {
            unmarkTextInternal()
        }
        let prev = activeTarget
        activeTarget = .none
        clearTransientFocusFlags(for: prev)
    }

    // MARK: - Keyboard Traits

    private func configureKeyboardTraits(for target: Target) {
        let isLight = state?.lightModeTarget ?? false
        keyboardAppearance = isLight ? .light : .dark
        spellCheckingType = .default

        switch target {
        case .none:
            break
        case .composer:
            keyboardType = .default
            autocorrectionType = .default
            autocapitalizationType = .sentences
            isSecureTextEntry = false
            returnKeyType = .send
        case .secondary(let id):
            switch id {
            case .pairHostURL:
                keyboardType = .URL
                autocorrectionType = .no
                autocapitalizationType = .none
                spellCheckingType = .no
                isSecureTextEntry = false
                returnKeyType = .next
            case .pairHostCode:
                keyboardType = .asciiCapable
                autocorrectionType = .no
                autocapitalizationType = .none
                spellCheckingType = .no
                isSecureTextEntry = true
                returnKeyType = .go
            case .goalCheckCommand, .settingsNewProfileName, .routineCheckCommand:
                keyboardType = .asciiCapable
                autocorrectionType = .no
                autocapitalizationType = .none
                spellCheckingType = .no
                isSecureTextEntry = false
                returnKeyType = .done
            case .commandPaletteQuery, .commandPaletteSubAction, .settingsSearch, .findInThread, .newSessionFolderSearch, .appWindowFilter:
                keyboardType = .default
                autocorrectionType = .no
                autocapitalizationType = .none
                spellCheckingType = .no
                isSecureTextEntry = false
                returnKeyType = .search
            case .newSessionPrompt, .goalObjective, .documentReviewNote, .workQuickCapture, .routinePrompt, .routineSchedule:
                keyboardType = .default
                autocorrectionType = .default
                autocapitalizationType = .sentences
                isSecureTextEntry = false
                returnKeyType = .send
            }
        }
    }

    // MARK: - Submitting Guards & Core Editor Dispatch

    func isTargetSubmitting(_ target: Target) -> Bool {
        guard let state else { return false }
        switch target {
        case .none, .composer:
            return false
        case .secondary(let id):
            switch id {
            case .workQuickCapture:
                return state.workQuickCaptureSubmitting
            case .routinePrompt, .routineSchedule, .routineCheckCommand:
                return state.routineComposer.isSubmitting
            case .newSessionPrompt, .newSessionFolderSearch:
                return state.newSessionSheet.isSubmitting
            case .pairHostURL, .pairHostCode:
                return state.pairHostSheet.isSubmitting
            case .goalObjective, .goalCheckCommand:
                return state.goalLauncherSheet.isSubmitting
            case .settingsNewProfileName:
                return state.settingsNewProfileSubmitting
            case .documentReviewNote:
                return state.documentReviewSubmittingKey != nil
            case .commandPaletteQuery, .commandPaletteSubAction, .settingsSearch, .findInThread, .appWindowFilter:
                return false
            }
        }
    }

    private func clearTransientFocusFlags(for prev: Target) {
        guard let state else { return }
        if prev == .secondary(.workQuickCapture), state.workQuickCaptureFocused {
            state.workQuickCaptureFocused = false
            state.markDirty()
            onDidChange?()
        } else if case .secondary(let fid) = prev,
                  (fid == .routinePrompt || fid == .routineSchedule || fid == .routineCheckCommand),
                  state.routineComposer.focusedField != nil {
            state.routineComposer.focusedField = nil
            state.markDirty()
            onDidChange?()
        }
    }

    private func mutateActiveTarget(isMarkedUpdate: Bool = false, _ mutate: (inout TextEditorState) -> Void) {
        guard let state, let controller else { return }

        let target = activeTarget
        let prevQuickCapture = state.workQuickCaptureEditor.text
        let prevRoutinePrompt = state.routineComposer.promptEditor.text
        let prevRoutineSchedule = state.routineComposer.scheduleEditor.text

        withActiveEditor(for: target) { editor in
            mutate(&editor)
        }

        if case .secondary(let id) = target {
            switch id {
            case .commandPaletteQuery:
                let current = controller.commandPalette.queryEditor.text
                controller.commandPalette.updateQuery(current, state: state)
            case .commandPaletteSubAction:
                let current = controller.commandPalette.subActionQueryEditor.text
                controller.commandPalette.updateSubActionQuery(current)
            case .settingsSearch:
                sanitizeSingleLineEditor(&state.settingsSearchEditor, stripNewlines: false)
            case .settingsNewProfileName:
                sanitizeSingleLineEditor(&state.settingsNewProfileEditor, stripNewlines: true)
            case .findInThread:
                sanitizeSingleLineEditor(&controller.selection.searchEditor, stripNewlines: false)
            case .appWindowFilter:
                sanitizeSingleLineEditor(&state.appWindowFilterEditor, stripNewlines: false)
            case .documentReviewNote:
                break
            case .newSessionFolderSearch:
                let current = state.newSessionSheet.folderSearchEditor.text
                state.newSessionSheet.updateFolderSearch(current)
            case .newSessionPrompt:
                state.newSessionSheet.errorMessage = nil
            case .pairHostURL, .pairHostCode:
                break // Handled directly via credential-safe `PairHostSheetState` methods
            case .goalObjective:
                state.goalLauncherSheet.errorMessage = nil
            case .goalCheckCommand:
                sanitizeSingleLineEditor(&state.goalLauncherSheet.checkCommandEditor, stripNewlines: false)
                state.goalLauncherSheet.errorMessage = nil
            case .workQuickCapture:
                sanitizeSingleLineEditor(&state.workQuickCaptureEditor, stripNewlines: true)
                if state.workQuickCaptureEditor.text != prevQuickCapture {
                    state.invalidateQuickCaptureOperation()
                }
            case .routinePrompt:
                if state.routineComposer.promptEditor.text != prevRoutinePrompt {
                    controller.noteRoutineComposerTextEdited()
                }
            case .routineSchedule:
                sanitizeSingleLineEditor(&state.routineComposer.scheduleEditor, stripNewlines: true)
                if state.routineComposer.scheduleEditor.text != prevRoutineSchedule {
                    controller.noteRoutineComposerTextEdited()
                }
            case .routineCheckCommand:
                state.routineComposer.errorMessage = nil
            }
        }

        state.caretBlinkVisible = true
        state.markDirty()
    }

    private func sanitizeSingleLineEditor(_ editor: inout TextEditorState, stripNewlines: Bool) {
        let mr: NSRange? = editor.hasMarkedText ? editor.markedNSRange : nil
        let s = TextEditorState.sanitizeSingleLinePreservingRanges(
            editor.text,
            stripNewlines: stripNewlines,
            selectionUTF16: editor.selectedNSRange,
            markedRangeUTF16: mr
        )
        if s.text != editor.text {
            editor.syncFromPlatformTextWithMarkedRange(
                s.text,
                selectedRangeUTF16: s.selectionUTF16,
                markedRangeUTF16: s.markedRangeUTF16,
                recordUndo: s.markedRangeUTF16 == nil
            )
        }
    }

    private func readActiveEditor(for target: Target, _ body: (TextEditorState) -> Void) {
        guard let state, let controller else { return }
        switch target {
        case .none:
            return
        case .composer:
            body(state.composerEditor)
        case .secondary(let id):
            switch id {
            case .commandPaletteQuery: body(controller.commandPalette.queryEditor)
            case .commandPaletteSubAction: body(controller.commandPalette.subActionQueryEditor)
            case .settingsSearch: body(state.settingsSearchEditor)
            case .settingsNewProfileName: body(state.settingsNewProfileEditor)
            case .findInThread: body(controller.selection.searchEditor)
            case .appWindowFilter: body(state.appWindowFilterEditor)
            case .documentReviewNote: body(state.documentReviewNoteEditor)
            case .newSessionFolderSearch: body(state.newSessionSheet.folderSearchEditor)
            case .newSessionPrompt: body(state.newSessionSheet.promptEditor)
            case .pairHostURL: body(state.pairHostSheet.hostURLEditor)
            case .pairHostCode: body(state.pairHostSheet.codeEditor)
            case .goalObjective: body(state.goalLauncherSheet.objectiveEditor)
            case .goalCheckCommand: body(state.goalLauncherSheet.checkCommandEditor)
            case .workQuickCapture: body(state.workQuickCaptureEditor)
            case .routinePrompt: body(state.routineComposer.promptEditor)
            case .routineSchedule: body(state.routineComposer.scheduleEditor)
            case .routineCheckCommand: body(state.routineComposer.checkCommandEditor)
            }
        }
    }

    private func withActiveEditor(for target: Target, _ body: (inout TextEditorState) -> Void) {
        guard let state, let controller else { return }
        switch target {
        case .none:
            return
        case .composer:
            body(&state.composerEditor)
        case .secondary(let id):
            switch id {
            case .commandPaletteQuery: body(&controller.commandPalette.queryEditor)
            case .commandPaletteSubAction: body(&controller.commandPalette.subActionQueryEditor)
            case .settingsSearch: body(&state.settingsSearchEditor)
            case .settingsNewProfileName: body(&state.settingsNewProfileEditor)
            case .findInThread: body(&controller.selection.searchEditor)
            case .appWindowFilter: body(&state.appWindowFilterEditor)
            case .documentReviewNote: body(&state.documentReviewNoteEditor)
            case .newSessionFolderSearch: body(&state.newSessionSheet.folderSearchEditor)
            case .newSessionPrompt: body(&state.newSessionSheet.promptEditor)
            case .pairHostURL: body(&state.pairHostSheet.hostURLEditor)
            case .pairHostCode: body(&state.pairHostSheet.codeEditor)
            case .goalObjective: body(&state.goalLauncherSheet.objectiveEditor)
            case .goalCheckCommand: body(&state.goalLauncherSheet.checkCommandEditor)
            case .workQuickCapture: body(&state.workQuickCaptureEditor)
            case .routinePrompt: body(&state.routineComposer.promptEditor)
            case .routineSchedule: body(&state.routineComposer.scheduleEditor)
            case .routineCheckCommand: body(&state.routineComposer.checkCommandEditor)
            }
        }
    }

    private func readCoreTextAndSelection(for target: Target) -> (String, NSRange) {
        var result = ("", NSRange(location: 0, length: 0))
        readActiveEditor(for: target) { editor in
            result = (editor.text, editor.selectedNSRange)
        }
        return result
    }

    private func writeCoreSelectionOnly(_ selection: NSRange, for target: Target) {
        guard !isTargetSubmitting(target) else { return }
        let lo = max(0, selection.location)
        let hi = max(lo, lo + max(0, selection.length))
        withActiveEditor(for: target) { editor in
            editor.setSelection(utf16Range: lo..<hi)
        }
        state?.markDirty()
    }
}
