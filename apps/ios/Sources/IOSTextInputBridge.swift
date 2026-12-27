import UIKit
import SuperspaceCore

/// Bidirectional bridge between a hidden native `UITextView` responder and `SuperspaceCore.TextEditorState`.
/// Delivers full iOS software keyboard, autocorrect, swipe typing, emoji, paste, and Return-to-submit
/// across the Sky Capsule composer and all Metal modal/search text fields without showing any UIKit chrome.
final class IOSTextInputBridge: NSObject, UITextViewDelegate {
    enum Target: Equatable {
        case none
        case composer
        case secondary(SecondaryTextFieldID)
    }

    let hiddenTextView: UITextView = {
        let tv = UITextView(frame: CGRect(x: -4000, y: -4000, width: 320, height: 44))
        tv.alpha = 0.01
        tv.autocorrectionType = .default
        tv.autocapitalizationType = .sentences
        tv.spellCheckingType = .default
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.returnKeyType = .send
        return tv
    }()

    private weak var state: WorkspaceState?
    private weak var controller: WorkspaceController?
    private(set) var activeTarget: Target = .none
    private var isSyncingFromCore = false

    var onSubmitComposer: (() -> Void)?
    var onSubmitSecondaryField: ((SecondaryTextFieldID) -> Void)?
    var onDidChange: (() -> Void)?

    init(state: WorkspaceState, controller: WorkspaceController) {
        self.state = state
        self.controller = controller
        super.init()
        hiddenTextView.delegate = self
    }

    func attach(to hostView: UIView) {
        if hiddenTextView.superview !== hostView {
            hostView.addSubview(hiddenTextView)
        }
    }

    func focus(target: Target) {
        activeTarget = target
        guard target != .none else {
            blur()
            return
        }
        configureKeyboardTraits(for: target)
        syncFromCoreToTextView()
        if !hiddenTextView.isFirstResponder {
            hiddenTextView.becomeFirstResponder()
        } else {
            hiddenTextView.reloadInputViews()
        }
    }

    /// Commits any in-progress IME marked text (e.g. CJK / kana / accent dead-key) and immediately
    /// flushes `hiddenTextView.text` into the active `TextEditorState` so Send/Submit never loses text.
    func commitMarkedTextIfNeeded() {
        guard activeTarget != .none, hiddenTextView.markedTextRange != nil else { return }
        isSyncingFromCore = true
        hiddenTextView.unmarkText()
        isSyncingFromCore = false
        let updated = hiddenTextView.text ?? ""
        let sel = hiddenTextView.selectedRange
        writeCoreTextAndSelection(updated, selection: sel, markedRange: nil, for: activeTarget)
        onDidChange?()
    }

    func blur() {
        commitMarkedTextIfNeeded()
        let prev = activeTarget
        if hiddenTextView.isFirstResponder {
            hiddenTextView.resignFirstResponder()
        }
        activeTarget = .none
        if prev == .secondary(.workQuickCapture), let state, state.workQuickCaptureFocused {
            state.workQuickCaptureFocused = false
            state.markDirty()
            onDidChange?()
        } else if case .secondary(let fid) = prev,
                  (fid == .routinePrompt || fid == .routineSchedule || fid == .routineCheckCommand),
                  let state,
                  state.routineComposer.focusedField != nil {
            state.routineComposer.focusedField = nil
            state.markDirty()
            onDidChange?()
        }
    }

    func syncFromCoreToTextView(forceDuringMarkedText: Bool = false) {
        guard activeTarget != .none else { return }
        if !forceDuringMarkedText && hiddenTextView.markedTextRange != nil {
            return
        }
        let (coreText, coreSelection) = readCoreTextAndSelection(for: activeTarget)
        isSyncingFromCore = true
        defer { isSyncingFromCore = false }

        if hiddenTextView.text != coreText {
            hiddenTextView.text = coreText
        }
        let maxLen = (coreText as NSString).length
        let clampedLoc = max(0, min(maxLen, coreSelection.location))
        let clampedLen = max(0, min(maxLen - clampedLoc, coreSelection.length))
        let targetRange = NSRange(location: clampedLoc, length: clampedLen)
        if hiddenTextView.selectedRange != targetRange {
            hiddenTextView.selectedRange = targetRange
        }
    }

    func updateThemeAppearance(isLightMode: Bool) {
        let appearance: UIKeyboardAppearance = isLightMode ? .light : .dark
        if hiddenTextView.keyboardAppearance != appearance {
            hiddenTextView.keyboardAppearance = appearance
            if hiddenTextView.isFirstResponder {
                hiddenTextView.reloadInputViews()
            }
        }
    }

    // MARK: - Keyboard Traits

    private func configureKeyboardTraits(for target: Target) {
        let isLight = state?.lightModeTarget ?? false
        hiddenTextView.keyboardAppearance = isLight ? .light : .dark

        switch target {
        case .none:
            break
        case .composer:
            hiddenTextView.keyboardType = .default
            hiddenTextView.autocorrectionType = .default
            hiddenTextView.autocapitalizationType = .sentences
            hiddenTextView.isSecureTextEntry = false
            hiddenTextView.returnKeyType = .send
        case .secondary(let id):
            switch id {
            case .pairHostURL:
                hiddenTextView.keyboardType = .URL
                hiddenTextView.autocorrectionType = .no
                hiddenTextView.autocapitalizationType = .none
                hiddenTextView.isSecureTextEntry = false
                hiddenTextView.returnKeyType = .next
            case .pairHostCode:
                hiddenTextView.keyboardType = .asciiCapable
                hiddenTextView.autocorrectionType = .no
                hiddenTextView.autocapitalizationType = .none
                hiddenTextView.isSecureTextEntry = false
                hiddenTextView.returnKeyType = .go
            case .goalCheckCommand, .settingsNewProfileName, .routineCheckCommand:
                hiddenTextView.keyboardType = .asciiCapable
                hiddenTextView.autocorrectionType = .no
                hiddenTextView.autocapitalizationType = .none
                hiddenTextView.isSecureTextEntry = false
                hiddenTextView.returnKeyType = .done
            case .commandPaletteQuery, .commandPaletteSubAction, .settingsSearch, .findInThread, .newSessionFolderSearch, .appWindowFilter:
                hiddenTextView.keyboardType = .default
                hiddenTextView.autocorrectionType = .no
                hiddenTextView.autocapitalizationType = .none
                hiddenTextView.isSecureTextEntry = false
                hiddenTextView.returnKeyType = .search
            case .newSessionPrompt, .goalObjective, .documentReviewNote, .workQuickCapture, .routinePrompt, .routineSchedule:
                hiddenTextView.keyboardType = .default
                hiddenTextView.autocorrectionType = .default
                hiddenTextView.autocapitalizationType = .sentences
                hiddenTextView.isSecureTextEntry = false
                hiddenTextView.returnKeyType = .send
            }
        }
    }

    // MARK: - UITextViewDelegate

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard !isSyncingFromCore, activeTarget != .none else { return true }
        if activeTarget == .secondary(.workQuickCapture), state?.workQuickCaptureSubmitting == true {
            return false
        }
        if case .secondary(let fid) = activeTarget,
           (fid == .routinePrompt || fid == .routineSchedule || fid == .routineCheckCommand),
           state?.routineComposer.isSubmitting == true {
            return false
        }
        // Never treat Return as submit while an IME composition (e.g. CJK / kana / accent dead-key) is active!
        if text == "\n" && textView.markedTextRange == nil {
            switch activeTarget {
            case .none:
                break
            case .composer:
                onSubmitComposer?()
                return false
            case .secondary(let id):
                onSubmitSecondaryField?(id)
                return false
            }
        }
        return true
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        guard !isSyncingFromCore else { return }
        let prev = activeTarget
        activeTarget = .none
        if prev == .secondary(.workQuickCapture), let state, state.workQuickCaptureFocused {
            state.workQuickCaptureFocused = false
            state.markDirty()
            onDidChange?()
        } else if case .secondary(let fid) = prev,
                  (fid == .routinePrompt || fid == .routineSchedule || fid == .routineCheckCommand),
                  let state,
                  state.routineComposer.focusedField != nil {
            state.routineComposer.focusedField = nil
            state.markDirty()
            onDidChange?()
        }
    }

    private func markedNSRange(in textView: UITextView) -> NSRange? {
        guard let mr = textView.markedTextRange else { return nil }
        let loc = textView.offset(from: textView.beginningOfDocument, to: mr.start)
        let len = textView.offset(from: mr.start, to: mr.end)
        guard loc >= 0, len > 0 else { return nil }
        return NSRange(location: loc, length: len)
    }

    func textViewDidChange(_ textView: UITextView) {
        guard !isSyncingFromCore, activeTarget != .none else { return }
        let updated = textView.text ?? ""
        let sel = textView.selectedRange
        let marked = markedNSRange(in: textView)
        writeCoreTextAndSelection(updated, selection: sel, markedRange: marked, for: activeTarget)
        onDidChange?()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        guard !isSyncingFromCore, activeTarget != .none else { return }
        if let marked = markedNSRange(in: textView) {
            let updated = textView.text ?? ""
            let sel = textView.selectedRange
            writeCoreTextAndSelection(updated, selection: sel, markedRange: marked, for: activeTarget)
            onDidChange?()
            return
        }
        let sel = textView.selectedRange
        writeCoreSelectionOnly(sel, for: activeTarget)
        onDidChange?()
    }

    // MARK: - Core State Accessors

    private func readCoreTextAndSelection(for target: Target) -> (String, NSRange) {
        guard let state, let controller else { return ("", NSRange(location: 0, length: 0)) }
        switch target {
        case .none:
            return ("", NSRange(location: 0, length: 0))
        case .composer:
            return (state.composerEditor.text, state.composerEditor.selectedNSRange)
        case .secondary(let id):
            switch id {
            case .commandPaletteQuery:
                return (controller.commandPalette.queryEditor.text, controller.commandPalette.queryEditor.selectedNSRange)
            case .commandPaletteSubAction:
                return (controller.commandPalette.subActionQueryEditor.text, controller.commandPalette.subActionQueryEditor.selectedNSRange)
            case .settingsSearch:
                return (state.settingsSearchEditor.text, state.settingsSearchEditor.selectedNSRange)
            case .settingsNewProfileName:
                return (state.settingsNewProfileEditor.text, state.settingsNewProfileEditor.selectedNSRange)
            case .findInThread:
                return (controller.selection.searchEditor.text, controller.selection.searchEditor.selectedNSRange)
            case .appWindowFilter:
                return (state.appWindowFilterEditor.text, state.appWindowFilterEditor.selectedNSRange)
            case .documentReviewNote:
                return (state.documentReviewNoteEditor.text, state.documentReviewNoteEditor.selectedNSRange)
            case .newSessionFolderSearch:
                return (state.newSessionSheet.folderSearchEditor.text, state.newSessionSheet.folderSearchEditor.selectedNSRange)
            case .newSessionPrompt:
                return (state.newSessionSheet.promptEditor.text, state.newSessionSheet.promptEditor.selectedNSRange)
            case .pairHostURL:
                return (state.pairHostSheet.hostURLEditor.text, state.pairHostSheet.hostURLEditor.selectedNSRange)
            case .pairHostCode:
                return (state.pairHostSheet.codeEditor.text, state.pairHostSheet.codeEditor.selectedNSRange)
            case .goalObjective:
                return (state.goalLauncherSheet.objectiveEditor.text, state.goalLauncherSheet.objectiveEditor.selectedNSRange)
            case .goalCheckCommand:
                return (state.goalLauncherSheet.checkCommandEditor.text, state.goalLauncherSheet.checkCommandEditor.selectedNSRange)
            case .workQuickCapture:
                return (state.workQuickCaptureEditor.text, state.workQuickCaptureEditor.selectedNSRange)
            case .routinePrompt:
                return (state.routineComposer.promptEditor.text, state.routineComposer.promptEditor.selectedNSRange)
            case .routineSchedule:
                return (state.routineComposer.scheduleEditor.text, state.routineComposer.scheduleEditor.selectedNSRange)
            case .routineCheckCommand:
                return (state.routineComposer.checkCommandEditor.text, state.routineComposer.checkCommandEditor.selectedNSRange)
            }
        }
    }

    private func writeCoreTextAndSelection(_ text: String, selection: NSRange, markedRange: NSRange?, for target: Target) {
        guard let state, let controller else { return }

        switch target {
        case .none:
            return
        case .composer:
            state.composerEditor.syncFromPlatformTextWithMarkedRange(
                text,
                selectedRangeUTF16: selection,
                markedRangeUTF16: markedRange,
                recordUndo: markedRange == nil
            )
        case .secondary(let id):
            switch id {
            case .commandPaletteQuery:
                controller.commandPalette.updateQuery(text, state: state)
            case .commandPaletteSubAction:
                controller.commandPalette.updateSubActionQuery(text)
            case .settingsSearch:
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(text, stripNewlines: false, selectionUTF16: selection, markedRangeUTF16: markedRange)
                state.settingsSearchEditor.syncFromPlatformTextWithMarkedRange(s.text, selectedRangeUTF16: s.selectionUTF16, markedRangeUTF16: s.markedRangeUTF16, recordUndo: s.markedRangeUTF16 == nil)
                if markedRange == nil && s.text != text { syncFromCoreToTextView() }
            case .settingsNewProfileName:
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(text, stripNewlines: true, selectionUTF16: selection, markedRangeUTF16: markedRange)
                state.settingsNewProfileEditor.syncFromPlatformTextWithMarkedRange(s.text, selectedRangeUTF16: s.selectionUTF16, markedRangeUTF16: s.markedRangeUTF16, recordUndo: s.markedRangeUTF16 == nil)
                if markedRange == nil && s.text != text { syncFromCoreToTextView() }
            case .findInThread:
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(text, stripNewlines: false, selectionUTF16: selection, markedRangeUTF16: markedRange)
                controller.selection.searchEditor.syncFromPlatformTextWithMarkedRange(s.text, selectedRangeUTF16: s.selectionUTF16, markedRangeUTF16: s.markedRangeUTF16, recordUndo: s.markedRangeUTF16 == nil)
                if markedRange == nil && s.text != text { syncFromCoreToTextView() }
            case .appWindowFilter:
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(text, stripNewlines: false, selectionUTF16: selection, markedRangeUTF16: markedRange)
                state.appWindowFilterEditor.syncFromPlatformTextWithMarkedRange(s.text, selectedRangeUTF16: s.selectionUTF16, markedRangeUTF16: s.markedRangeUTF16, recordUndo: s.markedRangeUTF16 == nil)
                if markedRange == nil && s.text != text { syncFromCoreToTextView() }
            case .documentReviewNote:
                state.documentReviewNoteEditor.syncFromPlatformTextWithMarkedRange(text, selectedRangeUTF16: selection, markedRangeUTF16: markedRange, recordUndo: markedRange == nil)
            case .newSessionFolderSearch:
                state.newSessionSheet.updateFolderSearch(text)
            case .newSessionPrompt:
                state.newSessionSheet.promptEditor.syncFromPlatformTextWithMarkedRange(text, selectedRangeUTF16: selection, markedRangeUTF16: markedRange, recordUndo: markedRange == nil)
                state.newSessionSheet.errorMessage = nil
            case .pairHostURL:
                guard markedRange == nil else { return }
                state.pairHostSheet.applyHostURLValue(text)
                if state.pairHostSheet.hostURLEditor.text != text {
                    syncFromCoreToTextView()
                }
            case .pairHostCode:
                guard markedRange == nil else { return }
                state.pairHostSheet.codeDigits = text
                if state.pairHostSheet.codeEditor.text != text {
                    syncFromCoreToTextView()
                }
            case .goalObjective:
                state.goalLauncherSheet.objectiveEditor.syncFromPlatformTextWithMarkedRange(text, selectedRangeUTF16: selection, markedRangeUTF16: markedRange, recordUndo: markedRange == nil)
                state.goalLauncherSheet.errorMessage = nil
            case .goalCheckCommand:
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(text, stripNewlines: false, selectionUTF16: selection, markedRangeUTF16: markedRange)
                state.goalLauncherSheet.checkCommandEditor.syncFromPlatformTextWithMarkedRange(s.text, selectedRangeUTF16: s.selectionUTF16, markedRangeUTF16: s.markedRangeUTF16, recordUndo: s.markedRangeUTF16 == nil)
                state.goalLauncherSheet.errorMessage = nil
                if markedRange == nil && s.text != text { syncFromCoreToTextView() }
            case .workQuickCapture:
                guard !state.workQuickCaptureSubmitting else {
                    syncFromCoreToTextView(forceDuringMarkedText: true)
                    return
                }
                let prev = state.workQuickCaptureEditor.text
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(
                    text,
                    stripNewlines: true,
                    selectionUTF16: selection,
                    markedRangeUTF16: markedRange
                )
                state.workQuickCaptureEditor.syncFromPlatformTextWithMarkedRange(
                    s.text,
                    selectedRangeUTF16: s.selectionUTF16,
                    markedRangeUTF16: s.markedRangeUTF16,
                    recordUndo: s.markedRangeUTF16 == nil
                )
                if markedRange == nil && s.text != text {
                    syncFromCoreToTextView()
                }
                if state.workQuickCaptureEditor.text != prev {
                    state.invalidateQuickCaptureOperation()
                }
            case .routinePrompt:
                guard !state.routineComposer.isSubmitting else {
                    syncFromCoreToTextView(forceDuringMarkedText: true)
                    return
                }
                let prev = state.routineComposer.promptEditor.text
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(text, stripNewlines: true, selectionUTF16: selection, markedRangeUTF16: markedRange)
                state.routineComposer.promptEditor.syncFromPlatformTextWithMarkedRange(s.text, selectedRangeUTF16: s.selectionUTF16, markedRangeUTF16: s.markedRangeUTF16, recordUndo: s.markedRangeUTF16 == nil)
                if markedRange == nil && s.text != text { syncFromCoreToTextView() }
                if state.routineComposer.promptEditor.text != prev {
                    controller.noteRoutineComposerTextEdited()
                }
            case .routineSchedule:
                guard !state.routineComposer.isSubmitting else {
                    syncFromCoreToTextView(forceDuringMarkedText: true)
                    return
                }
                let prev = state.routineComposer.scheduleEditor.text
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(text, stripNewlines: true, selectionUTF16: selection, markedRangeUTF16: markedRange)
                state.routineComposer.scheduleEditor.syncFromPlatformTextWithMarkedRange(s.text, selectedRangeUTF16: s.selectionUTF16, markedRangeUTF16: s.markedRangeUTF16, recordUndo: s.markedRangeUTF16 == nil)
                if markedRange == nil && s.text != text { syncFromCoreToTextView() }
                if state.routineComposer.scheduleEditor.text != prev {
                    controller.noteRoutineComposerTextEdited()
                }
            case .routineCheckCommand:
                guard !state.routineComposer.isSubmitting else {
                    syncFromCoreToTextView(forceDuringMarkedText: true)
                    return
                }
                let s = TextEditorState.sanitizeSingleLinePreservingRanges(text, stripNewlines: true, selectionUTF16: selection, markedRangeUTF16: markedRange)
                state.routineComposer.checkCommandEditor.syncFromPlatformTextWithMarkedRange(s.text, selectedRangeUTF16: s.selectionUTF16, markedRangeUTF16: s.markedRangeUTF16, recordUndo: s.markedRangeUTF16 == nil)
                if markedRange == nil && s.text != text { syncFromCoreToTextView() }
                state.routineComposer.errorMessage = nil
            }
        }
        state.caretBlinkVisible = true
        state.markDirty()
    }

    private func writeCoreSelectionOnly(_ selection: NSRange, for target: Target) {
        guard let state, let controller else { return }
        let lo = max(0, selection.location)
        let hi = max(lo, lo + max(0, selection.length))

        switch target {
        case .none:
            return
        case .composer:
            state.composerEditor.setSelection(utf16Range: lo..<hi)
        case .secondary(let id):
            switch id {
            case .commandPaletteQuery:
                controller.commandPalette.queryEditor.setSelection(utf16Range: lo..<hi)
            case .commandPaletteSubAction:
                controller.commandPalette.subActionQueryEditor.setSelection(utf16Range: lo..<hi)
            case .settingsSearch:
                state.settingsSearchEditor.setSelection(utf16Range: lo..<hi)
            case .settingsNewProfileName:
                state.settingsNewProfileEditor.setSelection(utf16Range: lo..<hi)
            case .findInThread:
                controller.selection.searchEditor.setSelection(utf16Range: lo..<hi)
            case .appWindowFilter:
                state.appWindowFilterEditor.setSelection(utf16Range: lo..<hi)
            case .documentReviewNote:
                state.documentReviewNoteEditor.setSelection(utf16Range: lo..<hi)
            case .newSessionFolderSearch:
                state.newSessionSheet.folderSearchEditor.setSelection(utf16Range: lo..<hi)
            case .newSessionPrompt:
                state.newSessionSheet.promptEditor.setSelection(utf16Range: lo..<hi)
            case .pairHostURL:
                state.pairHostSheet.hostURLEditor.setSelection(utf16Range: lo..<hi)
            case .pairHostCode:
                state.pairHostSheet.codeEditor.setSelection(utf16Range: lo..<hi)
            case .goalObjective:
                state.goalLauncherSheet.objectiveEditor.setSelection(utf16Range: lo..<hi)
            case .goalCheckCommand:
                state.goalLauncherSheet.checkCommandEditor.setSelection(utf16Range: lo..<hi)
            case .workQuickCapture:
                guard !state.workQuickCaptureSubmitting else { return }
                state.workQuickCaptureEditor.setSelection(utf16Range: lo..<hi)
            case .routinePrompt:
                guard !state.routineComposer.isSubmitting else { return }
                state.routineComposer.promptEditor.setSelection(utf16Range: lo..<hi)
            case .routineSchedule:
                guard !state.routineComposer.isSubmitting else { return }
                state.routineComposer.scheduleEditor.setSelection(utf16Range: lo..<hi)
            case .routineCheckCommand:
                guard !state.routineComposer.isSubmitting else { return }
                state.routineComposer.checkCommandEditor.setSelection(utf16Range: lo..<hi)
            }
        }
        state.markDirty()
    }
}
