import AppKit
import Foundation
import SuperspaceCore

/// Pure-Metal `NSTextInputClient`, secondary text field controller, multi-clause CJK IME handler,
/// and standard macOS Edit menu + `NSMenuItemValidation` conformance extracted from `AppWindow.swift`.
extension MetalWorkspaceView: NSMenuItemValidation {

    // MARK: - Secondary Text Field Focus, Snapshot & Cached Layout Helpers

    /// Returns the currently focused secondary text field allowed in the active navigation scope
    /// (nil when Composer, Terminal, Orb Quick Menu, Voice Mode, or a non-text keyboard-focused control owns focus).
    func activeFocusedSecondaryFieldID() -> SecondaryTextFieldID? {
        if case .control = state.keyboardFocusTarget {
            return nil
        }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if scope == .orbQuickMenu || scope == .voiceMode {
            return nil
        }
        let candidate: SecondaryTextFieldID? = {
            if activeDocumentReviewNoteTarget() != nil {
                return .documentReviewNote
            }
            if state.newSessionSheet.isOpen {
                if state.newSessionSheet.folderBrowserOpen {
                    return state.newSessionSheet.browsingLocalDisk ? nil : .newSessionFolderSearch
                }
                return .newSessionPrompt
            }
            if state.pairHostSheet.isOpen {
                return (state.pairHostSheet.focusedField == .hostURL) ? .pairHostURL : .pairHostCode
            }
            if state.goalLauncherSheet.isOpen {
                return (state.goalLauncherSheet.focusedField == .checkCommand) ? .goalCheckCommand : .goalObjective
            }
            if renderer.commandPalette.isOpen {
                return renderer.commandPalette.isInActionPanel ? .commandPaletteSubAction : .commandPaletteQuery
            }
            if state.companionSlots.contains(.settings) && state.settingsSearchFocused {
                return .settingsSearch
            }
            if state.companionSlots.contains(.settings) && state.settingsNewProfileFocused {
                return .settingsNewProfileName
            }
            if state.companionSlots.contains(.flow) && state.activeWorkDetailId == nil && state.activeNowTriageFlowItemId == nil && state.workQuickCaptureFocused && !state.workQuickCaptureSubmitting {
                return .workQuickCapture
            }
            if state.isRoutinesTabActive && state.routineComposer.isOpen && !state.routineComposer.isSubmitting,
               let rField = state.routineComposer.focusedField {
                return rField.secondaryFieldID
            }
            if state.companionSlots.contains(.appWindow) && state.selectedAppWindowID == nil && state.appWindowFilterFocused {
                return .appWindowFilter
            }
            if renderer.selection.searchOpen && (state.focusTarget == .findBar || !state.composerFocused) {
                return .findInThread
            }
            return nil
        }()
        guard let fid = candidate,
              KeyboardFocusNavigator.isSecondaryFieldAllowed(
                fid,
                in: scope,
                commandPaletteInActionPanel: renderer.commandPalette.isInActionPanel
              ) else {
            return nil
        }
        return fid
    }

    func secondaryEditorSnapshot(for id: SecondaryTextFieldID) -> TextEditorState {
        switch id {
        case .commandPaletteQuery: return renderer.commandPalette.queryEditor
        case .commandPaletteSubAction: return renderer.commandPalette.subActionQueryEditor
        case .settingsSearch: return state.settingsSearchEditor
        case .settingsNewProfileName: return state.settingsNewProfileEditor
        case .findInThread: return renderer.selection.searchEditor
        case .appWindowFilter: return state.appWindowFilterEditor
        case .documentReviewNote: return state.documentReviewNoteEditor
        case .newSessionFolderSearch: return state.newSessionSheet.folderSearchEditor
        case .newSessionPrompt: return state.newSessionSheet.promptEditor
        case .pairHostURL: return state.pairHostSheet.hostURLEditor
        case .pairHostCode: return state.pairHostSheet.codeEditor
        case .goalObjective: return state.goalLauncherSheet.objectiveEditor
        case .goalCheckCommand: return state.goalLauncherSheet.checkCommandEditor
        case .workQuickCapture: return state.workQuickCaptureEditor
        case .routinePrompt: return state.routineComposer.promptEditor
        case .routineSchedule: return state.routineComposer.scheduleEditor
        case .routineCheckCommand: return state.routineComposer.checkCommandEditor
        }
    }

    func secondaryMaxLength(for id: SecondaryTextFieldID) -> Int? {
        switch id {
        case .settingsSearch, .settingsNewProfileName, .appWindowFilter: return 80
        case .pairHostCode: return PairHostSheetState.maxCodeLength
        default: return nil
        }
    }

    func isSecondaryFieldMultiline(_ id: SecondaryTextFieldID) -> Bool {
        id == .documentReviewNote || id == .newSessionPrompt || id == .goalObjective
    }

    /// Reuses the cached `TextEditorLayout` on `RenderedSecondaryTextField` whenever text & width match,
    /// avoiding redundant recomputation across AX, IME, pointer drags, and `doCommand`.
    func resolvedSecondaryLayout(for field: RenderedSecondaryTextField, text: String) -> TextEditorLayout {
        let maxW = Float(max(32, field.textRectPt.width))
        if let cached = field.layout,
           cached.sourceText == text,
           abs(cached.maxWidthPt - maxW) < 0.5 {
            return cached
        }
        return TextEditorLayout.compute(
            text: text,
            atlas: renderer.atlas,
            role: field.role,
            fontSizePt: field.fontSizePt,
            lineHeightPt: field.lineHeightPt,
            maxWidthPt: maxW
        )
    }

    func mutateSecondaryEditor(for id: SecondaryTextFieldID, _ body: (inout TextEditorState) -> Void) {
        switch id {
        case .commandPaletteQuery:
            let prev = renderer.commandPalette.queryEditor.text
            body(&renderer.commandPalette.queryEditor)
            if renderer.commandPalette.queryEditor.text != prev {
                controller.syncCommandPaletteQueryFromEditor()
            }
        case .commandPaletteSubAction:
            let prev = renderer.commandPalette.subActionQueryEditor.text
            body(&renderer.commandPalette.subActionQueryEditor)
            if renderer.commandPalette.subActionQueryEditor.text != prev {
                renderer.commandPalette.refreshSubActionResults()
            }
        case .settingsSearch:
            let prev = state.settingsSearchEditor.text
            body(&state.settingsSearchEditor)
            if state.settingsSearchEditor.text != prev {
                state.settingsScrollSpring.snap(to: 0)
                state.settingsScrollY = 0
            }
        case .settingsNewProfileName:
            guard !state.settingsNewProfileSubmitting else { return }
            body(&state.settingsNewProfileEditor)
        case .findInThread:
            let prev = renderer.selection.searchEditor.text
            body(&renderer.selection.searchEditor)
            if renderer.selection.searchEditor.text != prev {
                controller.refreshFindMatches()
            }
        case .appWindowFilter:
            let prev = state.appWindowFilterEditor.text
            body(&state.appWindowFilterEditor)
            if state.appWindowFilterEditor.text != prev {
                state.appWindowScrollY = 0
            }
        case .documentReviewNote:
            body(&state.documentReviewNoteEditor)
        case .newSessionFolderSearch:
            guard !state.newSessionSheet.isSubmitting else { return }
            let prev = state.newSessionSheet.folderSearchEditor.text
            body(&state.newSessionSheet.folderSearchEditor)
            if state.newSessionSheet.folderSearchEditor.text != prev {
                state.newSessionSheet.noteFolderSearchEdited()
            }
        case .newSessionPrompt:
            guard !state.newSessionSheet.isSubmitting else { return }
            let prev = state.newSessionSheet.promptEditor.text
            body(&state.newSessionSheet.promptEditor)
            if state.newSessionSheet.promptEditor.text != prev {
                state.newSessionSheet.errorMessage = nil
            }
        case .pairHostURL:
            guard !state.pairHostSheet.isSubmitting else { return }
            let prev = state.pairHostSheet.hostURLEditor.text
            body(&state.pairHostSheet.hostURLEditor)
            if state.pairHostSheet.hostURLEditor.text != prev && state.pairHostSheet.isError {
                state.pairHostSheet.isError = false
                state.pairHostSheet.statusMessage = nil
            }
        case .pairHostCode:
            guard !state.pairHostSheet.isSubmitting else { return }
            let prev = state.pairHostSheet.codeEditor.text
            body(&state.pairHostSheet.codeEditor)
            if state.pairHostSheet.codeEditor.text != prev && state.pairHostSheet.isError {
                state.pairHostSheet.isError = false
                state.pairHostSheet.statusMessage = nil
            }
        case .goalObjective:
            guard !state.goalLauncherSheet.isSubmitting else { return }
            let prev = state.goalLauncherSheet.objectiveEditor.text
            body(&state.goalLauncherSheet.objectiveEditor)
            if state.goalLauncherSheet.objectiveEditor.text != prev {
                state.goalLauncherSheet.errorMessage = nil
            }
        case .goalCheckCommand:
            guard !state.goalLauncherSheet.isSubmitting else { return }
            let prev = state.goalLauncherSheet.checkCommandEditor.text
            body(&state.goalLauncherSheet.checkCommandEditor)
            if state.goalLauncherSheet.checkCommandEditor.text != prev {
                state.goalLauncherSheet.errorMessage = nil
            }
        case .workQuickCapture:
            guard !state.workQuickCaptureSubmitting else { return }
            let prev = state.workQuickCaptureEditor.text
            body(&state.workQuickCaptureEditor)
            if state.workQuickCaptureEditor.text != prev {
                state.invalidateQuickCaptureOperation()
            }
        case .routinePrompt:
            guard !state.routineComposer.isSubmitting else { return }
            let prev = state.routineComposer.promptEditor.text
            body(&state.routineComposer.promptEditor)
            if state.routineComposer.promptEditor.text != prev {
                controller.noteRoutineComposerTextEdited()
            }
        case .routineSchedule:
            guard !state.routineComposer.isSubmitting else { return }
            let prev = state.routineComposer.scheduleEditor.text
            body(&state.routineComposer.scheduleEditor)
            if state.routineComposer.scheduleEditor.text != prev {
                controller.noteRoutineComposerTextEdited()
            }
        case .routineCheckCommand:
            guard !state.routineComposer.isSubmitting else { return }
            let prev = state.routineComposer.checkCommandEditor.text
            body(&state.routineComposer.checkCommandEditor)
            if state.routineComposer.checkCommandEditor.text != prev {
                state.routineComposer.errorMessage = nil
            }
        }
        resetCaretBlinkTimer()
        state.markDirty()
    }

    /// Click-to-caret, double-click-drag word-select, and triple-click-drag paragraph-select for EVERY secondary text field.
    func handleSecondaryTextFieldClickIfHit(
        at pt: CGPoint,
        event: NSEvent,
        regionAction: HitAction?
    ) -> Bool {
        if let action = regionAction, !KeyboardFocusNavigator.isTextFieldFocusAction(action) {
            return false
        }
        guard let scene = renderer.lastScene else { return false }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard let field = scene.secondaryTextFields.reversed().first(where: {
            KeyboardFocusNavigator.isSecondaryFieldAllowed(
                $0.id,
                in: scope,
                commandPaletteInActionPanel: renderer.commandPalette.isInActionPanel
            ) && $0.frameRectPt.contains(pt)
        }) else {
            return false
        }

        discardIMEIfNeeded()
        controller.focusSecondaryTextField(field.id, fromKeyboard: false)
        let shiftHeld = event.modifierFlags.contains(.shift)
        let clickCount = max(1, event.clickCount)

        if field.id == .pairHostCode {
            state.pairHostSheet.handleCodePointerDown(at: pt, in: field.textRectPt, clickCount: clickCount, shiftHeld: shiftHeld)
        } else if field.isMultiline {
            let snap = secondaryEditorSnapshot(for: field.id)
            let layout = resolvedSecondaryLayout(for: field, text: snap.text)
            mutateSecondaryEditor(for: field.id) { editor in
                editor.handlePointerDown(
                    at: pt,
                    in: field.textRectPt,
                    clickCount: clickCount,
                    shiftHeld: shiftHeld,
                    layout: layout,
                    atlas: renderer.atlas
                )
            }
        } else {
            mutateSecondaryEditor(for: field.id) { editor in
                editor.handleSingleLinePointerDown(
                    at: pt,
                    in: field.textRectPt,
                    scrollX: field.scrollX,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    clickCount: clickCount,
                    shiftHeld: shiftHeld,
                    atlas: renderer.atlas
                )
            }
        }

        // Support single-click-drag (char), double-click-drag (word), and triple-click-drag (paragraph)!
        secondaryFieldSelectionDragging = field.id
        resetCaretBlinkTimer()
        state.markDirty()
        return true
    }

    func handleSecondaryFieldPointerDrag(field: RenderedSecondaryTextField, to pt: CGPoint) {
        if field.id == .pairHostCode {
            state.pairHostSheet.handleCodePointerDrag(to: pt, in: field.textRectPt)
            return
        }
        if field.isMultiline {
            let snap = secondaryEditorSnapshot(for: field.id)
            let layout = resolvedSecondaryLayout(for: field, text: snap.text)
            mutateSecondaryEditor(for: field.id) { editor in
                editor.handlePointerDrag(to: pt, in: field.textRectPt, layout: layout, atlas: renderer.atlas)
            }
        } else {
            mutateSecondaryEditor(for: field.id) { editor in
                editor.handleSingleLinePointerDrag(
                    to: pt,
                    in: field.textRectPt,
                    scrollX: field.scrollX,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    atlas: renderer.atlas
                )
            }
        }
    }

    /// Direct, IME-bypassing keyboard handler for the secure `pairHostCode` field.
    /// Supports full cursor movement, word/line jumps, selection, Backspace/Forward Delete, and numeric typing
    /// while NEVER routing plaintext credentials through `NSTextInputClient` preedit or `CoreTextAtlas`.
    func handleSecurePairCodeKeyDown(_ event: NSEvent, flags: NSEvent.ModifierFlags, chars: String) {
        let shift = flags.contains(.shift)
        let option = flags.contains(.option)
        let command = flags.contains(.command)
        let control = flags.contains(.control)

        if control && !command && !option {
            switch chars.lowercased() {
            case "a":
                state.pairHostSheet.applyCommand(shift ? .moveToBeginningOfLineAndModifySelection : .moveToBeginningOfLine)
            case "e":
                state.pairHostSheet.applyCommand(shift ? .moveToEndOfLineAndModifySelection : .moveToEndOfLine)
            case "b":
                state.pairHostSheet.applyCommand(shift ? .moveLeftAndModifySelection : .moveLeft)
            case "f":
                state.pairHostSheet.applyCommand(shift ? .moveRightAndModifySelection : .moveRight)
            case "h":
                state.pairHostSheet.applyCommand(.deleteBackward)
            case "d":
                state.pairHostSheet.applyCommand(.deleteForward)
            case "k":
                state.pairHostSheet.applyCommand(.deleteToEndOfLine)
            default:
                break
            }
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        switch event.keyCode {
        case 123: // Left Arrow
            if command {
                state.pairHostSheet.applyCommand(shift ? .moveToBeginningOfLineAndModifySelection : .moveToBeginningOfLine)
            } else if option {
                state.pairHostSheet.applyCommand(shift ? .moveWordLeftAndModifySelection : .moveWordLeft)
            } else {
                state.pairHostSheet.applyCommand(shift ? .moveLeftAndModifySelection : .moveLeft)
            }
        case 124: // Right Arrow
            if command {
                state.pairHostSheet.applyCommand(shift ? .moveToEndOfLineAndModifySelection : .moveToEndOfLine)
            } else if option {
                state.pairHostSheet.applyCommand(shift ? .moveWordRightAndModifySelection : .moveWordRight)
            } else {
                state.pairHostSheet.applyCommand(shift ? .moveRightAndModifySelection : .moveRight)
            }
        case 115: // Home
            state.pairHostSheet.applyCommand(shift ? .moveToBeginningOfLineAndModifySelection : .moveToBeginningOfLine)
        case 119: // End
            state.pairHostSheet.applyCommand(shift ? .moveToEndOfLineAndModifySelection : .moveToEndOfLine)
        case 51: // Backspace
            if command {
                state.pairHostSheet.applyCommand(.deleteToBeginningOfLine)
            } else if option {
                state.pairHostSheet.applyCommand(.deleteWordBackward)
            } else {
                state.pairHostSheet.applyCommand(.deleteBackward)
            }
        case 117: // Forward Delete (`fn+Delete`)
            if option {
                state.pairHostSheet.applyCommand(.deleteWordForward)
            } else {
                state.pairHostSheet.applyCommand(.deleteForward)
            }
        default:
            if !command && !control,
               let typed = event.characters, !typed.isEmpty,
               typed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && ($0.value < 0xF700 || $0.value > 0xF8FF) }) {
                state.pairHostSheet.handleInput(typed)
            }
        }
        resetCaretBlinkTimer()
        state.markDirty()
    }

    // MARK: - Centralized IME Discard & Synchronization

    /// Cleanly flushes any in-flight IME composition on both AppKit's `NSTextInputContext` and the active
    /// `TextEditorState` before programmatic focus switches, pointer clicks away, or form submission.
    func discardIMEIfNeeded() {
        var didDiscard = false
        if state.composerEditor.hasMarkedText {
            state.composerEditor.unmarkText()
            didDiscard = true
        }
        for fid in SecondaryTextFieldID.allCases where fid != .pairHostCode {
            if secondaryEditorSnapshot(for: fid).hasMarkedText {
                mutateSecondaryEditor(for: fid) { $0.unmarkText() }
                didDiscard = true
            }
        }
        if didDiscard {
            inputContext?.discardMarkedText()
            state.markDirty()
        }
    }

    func activeIMETarget() -> ActiveIMETarget {
        if let fid = activeFocusedSecondaryFieldID() {
            return .secondary(fid)
        }
        if case .control = state.keyboardFocusTarget {
            return .none
        }
        let activeScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if activeScope != .main || hasBlockingModalOpen || state.showOrbQuickMenu {
            return .none
        }
        // Defense-in-depth: never route IME/typing into the active chat composer while Quick Capture or Routine Composer owns focus!
        if state.blocksComposerForWorkQuickCapture || state.blocksComposerForRoutines {
            return .none
        }
        return .composer
    }

    func syncIMETarget(_ target: ActiveIMETarget) {
        if lastIMETarget != target {
            if let prev = lastIMETarget {
                switch prev {
                case .none:
                    break
                case .composer:
                    if state.composerEditor.hasMarkedText {
                        state.composerEditor.unmarkText()
                        inputContext?.discardMarkedText()
                    }
                case .secondary(let prevId) where prevId != .pairHostCode:
                    if secondaryEditorSnapshot(for: prevId).hasMarkedText {
                        mutateSecondaryEditor(for: prevId) { $0.unmarkText() }
                        inputContext?.discardMarkedText()
                    }
                case .secondary:
                    break
                }
            }
            lastIMETarget = target
        }
    }

    /// Returns a guaranteed up-to-date `TextEditorLayout` for the main composer, validating BOTH exact
    /// source text and layout width so equal-length replacements never return stale geometry.
    func resolvedComposerLayout() -> TextEditorLayout {
        let maxW = Float(max(32, renderer.lastScene?.composerRectPt.width ?? 320))
        if let layout = renderer.lastScene?.composerLayout,
           layout.sourceText == state.composerEditor.text,
           abs(layout.maxWidthPt - maxW) < 0.5 {
            return layout
        }
        return TextEditorLayout.compute(
            text: state.composerEditor.text,
            atlas: renderer.atlas,
            role: .regular,
            fontSizePt: 13.5,
            lineHeightPt: 18.5,
            maxWidthPt: maxW
        )
    }

    /// Extracts multi-clause active/inactive spans from an AppKit IME `NSAttributedString`
    /// using `.underlineStyle` (thick = active conversion clause) and `.markedClauseSegment`.
    static func extractMarkedClauses(from string: Any, selectedRange: NSRange) -> [MarkedClauseSpan] {
        guard let attr = string as? NSAttributedString, attr.length > 0 else { return [] }
        let totalUTF16 = attr.length
        let fullRange = NSRange(location: 0, length: totalUTF16)
        var spans: [MarkedClauseSpan] = []
        var sawThick = false

        attr.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            guard range.length > 0, range.location >= 0, range.location <= totalUTF16 else { return }
            let safeEnd = min(totalUTF16, range.location + min(range.length, totalUTF16 - range.location))
            guard safeEnd > range.location else { return }
            let underlineVal = (attrs[.underlineStyle] as? NSNumber)?.intValue ?? 0
            let isThick = (underlineVal & NSUnderlineStyle.thick.rawValue) != 0
                || (underlineVal & NSUnderlineStyle.double.rawValue) != 0
            if isThick { sawThick = true }
            let hasClauseAttr = attrs[.markedClauseSegment] != nil || underlineVal != 0
            if hasClauseAttr {
                spans.append(MarkedClauseSpan(
                    relativeUTF16Range: range.location..<safeEnd,
                    isActive: isThick
                ))
            }
        }

        if spans.count > 1 && !sawThick && selectedRange.location != NSNotFound && selectedRange.location >= 0 {
            let selStart = min(selectedRange.location, totalUTF16)
            let remaining = max(0, totalUTF16 - selStart)
            let clampedLen = min(max(1, selectedRange.length), remaining)
            let selEnd = selStart + clampedLen
            spans = spans.map { span in
                let overlaps = span.relativeUTF16Range.lowerBound < selEnd && span.relativeUTF16Range.upperBound > selStart
                return MarkedClauseSpan(relativeUTF16Range: span.relativeUTF16Range, isActive: overlaps)
            }
        }
        return spans
    }

    // MARK: - NSMenuItemValidation (Native macOS Edit Menu State)

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        let focusedSecondary = activeFocusedSecondaryFieldID()

        if action == #selector(MetalWorkspaceView.undo(_:)) {
            if let fid = focusedSecondary {
                guard fid != .pairHostCode else { return false }
                return secondaryEditorSnapshot(for: fid).canUndo
            }
            return scope == .main && state.composerFocused && state.composerEditor.canUndo
        }
        if action == #selector(MetalWorkspaceView.redo(_:)) {
            if let fid = focusedSecondary {
                guard fid != .pairHostCode else { return false }
                return secondaryEditorSnapshot(for: fid).canRedo
            }
            return scope == .main && state.composerFocused && state.composerEditor.canRedo
        }
        if action == #selector(NSText.cut(_:)) {
            if let fid = focusedSecondary {
                // SECURITY: Never enable Cut on pairHostCode!
                guard fid != .pairHostCode else { return false }
                return secondaryEditorSnapshot(for: fid).hasSelection
            }
            return scope == .main && state.composerFocused && state.composerEditor.hasSelection
        }
        if action == #selector(NSText.copy(_:)) {
            if let fid = focusedSecondary {
                // SECURITY: Never enable Copy on pairHostCode!
                guard fid != .pairHostCode else { return false }
                return !secondaryEditorSnapshot(for: fid).isEmpty
            }
            if scope != .main { return false }
            if state.composerFocused && state.composerEditor.hasSelection { return true }
            if renderer.selection.hasSelection { return true }
            if state.terminalFocused { return true }
            return !state.composerText.isEmpty || !(state.entries.last?.text.isEmpty ?? true)
        }
        if action == #selector(NSText.paste(_:)) {
            let hasPasteText = !(pasteboardForEditing.string(forType: .string)?.isEmpty ?? true)
            if focusedSecondary != nil {
                return hasPasteText
            }
            guard scope == .main && !state.voiceModeActive else {
                return false
            }
            if hasPasteText { return true }
            return pasteboardForEditing.canReadObject(forClasses: [NSImage.self, NSURL.self], options: nil)
        }
        if action == #selector(NSText.selectAll(_:)) {
            if let fid = focusedSecondary {
                return !secondaryEditorSnapshot(for: fid).isEmpty
            }
            if scope != .main { return false }
            if state.composerFocused { return !state.composerEditor.isEmpty }
            return !state.terminalFocused && !renderer.selection.searchOpen
        }
        return true
    }

    // MARK: - Standard macOS Edit Menu Actions (Zero NSTextView!)

    @objc func copy(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            // SECURITY INVARIANT: Never copy pairing credentials/codes to the clipboard!
            guard fid != .pairHostCode else { return }
            let ed = secondaryEditorSnapshot(for: fid)
            let toCopy = ed.hasSelection ? ed.selectedText : ed.text
            if !toCopy.isEmpty {
                copyToClipboard(toCopy)
            }
            return
        }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if scope != .main {
            return
        }
        // Foreign viewport isolation: never copy unrelated chat/composer text when SwiftUI Preview or Web OSR owns focus.
        if state.keyboardFocusTarget == nil
            && ((state.swiftuiSlotFocused && state.companionSlots.contains(.swiftui))
                || (state.webSlotFocused && state.hasWebSlotOpen)) {
            return
        }
        let toCopy: String
        if state.composerFocused && state.composerEditor.hasSelection {
            toCopy = state.composerEditor.selectedText
        } else if renderer.selection.hasSelection {
            toCopy = renderer.selection.selectedText()
        } else if state.terminalFocused {
            let snap = terminalPTY.snapshot()
            let startR = max(0, snap.lines.count - snap.rows)
            toCopy = terminalPTY.plainText(startRow: startR, endRow: max(startR, snap.lines.count - 1))
        } else {
            toCopy = state.composerText.isEmpty ? (state.entries.last?.text ?? "") : state.composerText
        }
        if !toCopy.isEmpty {
            copyToClipboard(toCopy)
        }
    }

    @objc func cut(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            // SECURITY INVARIANT: Never cut pairing credentials/codes to the clipboard!
            guard fid != .pairHostCode else { return }
            if fid == .pairHostURL {
                if let cut = state.pairHostSheet.cutHostURLSelectedText(), !cut.isEmpty {
                    copyToClipboard(cut)
                }
                resetCaretBlinkTimer()
                state.markDirty()
                return
            }
            var cutOut: String? = nil
            mutateSecondaryEditor(for: fid) { ed in
                cutOut = ed.cutSelectedText()
            }
            if let cut = cutOut, !cut.isEmpty {
                copyToClipboard(cut)
            }
            return
        }
        let cutScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard cutScope == .main, state.composerFocused else { return }
        if let cut = state.composerEditor.cutSelectedText(), !cut.isEmpty {
            copyToClipboard(cut)
            resetCaretBlinkTimer()
            state.markDirty()
        }
    }

    @objc func paste(_ sender: Any?) {
        let pasteStr = pasteboardForEditing.string(forType: .string) ?? ""
        if let fid = activeFocusedSecondaryFieldID() {
            guard !pasteStr.isEmpty else { return }
            discardIMEIfNeeded()
            switch fid {
            case .pairHostURL:
                state.pairHostSheet.insertHostURLText(pasteStr, replacementRangeUTF16: nil)
                resetCaretBlinkTimer()
                state.markDirty()
            case .pairHostCode:
                state.pairHostSheet.handleInput(pasteStr)
                resetCaretBlinkTimer()
                state.markDirty()
            case .documentReviewNote, .newSessionPrompt, .goalObjective, .routinePrompt, .routineCheckCommand:
                mutateSecondaryEditor(for: fid) { $0.paste(pasteStr) }
            default:
                let maxLen = secondaryMaxLength(for: fid)
                mutateSecondaryEditor(for: fid) { $0.insertSingleLineText(pasteStr, maxLength: maxLen) }
            }
            return
        }
        // PRIVACY INVARIANT (P1): Never let Cmd+V paste leak into the active chat composer
        // while Tasks Quick Capture or Routine Composer owns focus or is mid-submission!
        if state.blocksComposerForWorkQuickCapture || state.blocksComposerForRoutines {
            return
        }
        // SECURITY INVARIANT (P0): NEVER fall through to Composer paste when a blocking modal, popover,
        // document-review form, Settings, or Voice Mode owns input (even if a modal button holds keyboard focus!).
        let activeScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard activeScope == .main && !state.voiceModeActive else {
            return
        }
        if state.keyboardFocusTarget == nil && state.terminalFocused {
            if !pasteStr.isEmpty {
                if client.isTailnetHost {
                    if let data = pasteStr.data(using: .utf8) {
                        remoteTerminal?.sendInput(data)
                    }
                } else {
                    terminalPTY.write(pasteStr)
                }
                state.terminalScrollLines = 0
            }
            return
        }
        if state.keyboardFocusTarget == nil && state.webSlotFocused && osrBridge.isRunning {
            if !pasteStr.isEmpty {
                osrBridge.sendPaste(pasteStr)
            }
            return
        }
        // Foreign viewport isolation: never leak Cmd+V paste into Composer while SwiftUI Preview owns focus.
        if state.keyboardFocusTarget == nil && state.swiftuiSlotFocused && state.companionSlots.contains(.swiftui) {
            return
        }
        if tryPasteAttachmentsFromGeneralPasteboard() {
            return
        }
        if !pasteStr.isEmpty {
            discardIMEIfNeeded()
            controller.setFocus(.composer)
            state.composerEditor.paste(pasteStr)
            resetCaretBlinkTimer()
            state.markDirty()
        }
    }

    @objc override func selectAll(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            if fid == .pairHostCode || fid == .pairHostURL {
                state.pairHostSheet.applyCommand(.selectAll)
                resetCaretBlinkTimer()
                state.markDirty()
            } else {
                mutateSecondaryEditor(for: fid) { $0.apply(.selectAll) }
            }
            return
        }
        let selectAllScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if selectAllScope != .main {
            return
        }
        if state.composerFocused {
            state.composerEditor.apply(.selectAll, layout: renderer.lastScene?.composerLayout, atlas: renderer.atlas)
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }
        if !state.terminalFocused && !renderer.selection.searchOpen {
            let isChatVisible = state.isChatVisible
            let surface = renderer.selection.activeSurface ?? (isChatVisible ? "chat" : "diff")
            renderer.selection.selectAll(
                inSurface: surface,
                activeSessionId: state.activeSessionId,
                isChatVisible: isChatVisible
            )
            state.markDirty()
        }
    }

    @objc func undo(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            if fid == .pairHostCode || fid == .pairHostURL {
                state.pairHostSheet.applyCommand(.undo)
                resetCaretBlinkTimer()
                state.markDirty()
            } else {
                mutateSecondaryEditor(for: fid) { $0.apply(.undo) }
            }
            return
        }
        let undoScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard undoScope == .main, state.composerFocused else { return }
        state.composerEditor.apply(.undo, layout: renderer.lastScene?.composerLayout, atlas: renderer.atlas)
        resetCaretBlinkTimer()
        state.markDirty()
    }

    @objc func redo(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            if fid == .pairHostCode || fid == .pairHostURL {
                state.pairHostSheet.applyCommand(.redo)
                resetCaretBlinkTimer()
                state.markDirty()
            } else {
                mutateSecondaryEditor(for: fid) { $0.apply(.redo) }
            }
            return
        }
        let redoScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard redoScope == .main, state.composerFocused else { return }
        state.composerEditor.apply(.redo, layout: renderer.lastScene?.composerLayout, atlas: renderer.atlas)
        resetCaretBlinkTimer()
        state.markDirty()
    }

    // MARK: - NSTextInputClient (Native macOS IME, Dead Keys, Multi-Clause CJK & Cocoa Editing)

    func insertText(_ string: Any, replacementRange: NSRange) {
        let plain: String
        if let s = string as? String {
            plain = s
        } else if let attr = string as? NSAttributedString {
            plain = attr.string
        } else {
            return
        }
        let target = activeIMETarget()
        syncIMETarget(target)
        let rr: NSRange? = (replacementRange.location == NSNotFound) ? nil : replacementRange

        switch target {
        case .none:
            return
        case .composer:
            guard !plain.isEmpty || state.composerEditor.hasMarkedText || (rr.map { $0.length > 0 } ?? false) else { return }
            if !state.composerFocused {
                controller.setFocus(.composer)
            }
            state.composerEditor.insertText(plain, replacementRangeUTF16: rr)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(.pairHostCode):
            guard !plain.isEmpty, !state.pairHostSheet.isSubmitting else { return }
            state.pairHostSheet.handleInput(plain)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(.pairHostURL):
            guard !state.pairHostSheet.isSubmitting else { return }
            guard !plain.isEmpty || state.pairHostSheet.hostURLEditor.hasMarkedText || (rr.map { $0.length > 0 } ?? false) else { return }
            state.pairHostSheet.insertHostURLText(plain, replacementRangeUTF16: rr)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(let fid):
            let snap = secondaryEditorSnapshot(for: fid)
            guard !plain.isEmpty || snap.hasMarkedText || (rr.map { $0.length > 0 } ?? false) else { return }
            if isSecondaryFieldMultiline(fid) {
                mutateSecondaryEditor(for: fid) {
                    $0.insertText(plain, replacementRangeUTF16: rr)
                }
            } else {
                let maxLen = secondaryMaxLength(for: fid)
                mutateSecondaryEditor(for: fid) {
                    $0.insertSingleLineText(plain, replacementRangeUTF16: rr, maxLength: maxLen)
                }
            }
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let plain: String
        if let s = string as? String {
            plain = s
        } else if let attr = string as? NSAttributedString {
            plain = attr.string
        } else {
            plain = ""
        }
        let clauses = Self.extractMarkedClauses(from: string, selectedRange: selectedRange)
        let target = activeIMETarget()
        syncIMETarget(target)
        let rr: NSRange? = (replacementRange.location == NSNotFound) ? nil : replacementRange

        switch target {
        case .none:
            return
        case .composer:
            if !state.composerFocused {
                controller.setFocus(.composer)
            }
            state.composerEditor.setMarkedText(plain, selectedRangeUTF16: selectedRange, replacementRangeUTF16: rr, clauses: clauses)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(.pairHostCode):
            // SECURITY INVARIANT: Never write IME preedit/marked text into secure pairing credentials!
            break

        case .secondary(.pairHostURL):
            // SECURITY INVARIANT: Route Host URL preedit through credential extractor so `#pair-code=` / `#pair=` never sit in plaintext preedit!
            state.pairHostSheet.setHostURLMarkedText(plain, selectedRangeUTF16: selectedRange, replacementRangeUTF16: rr, clauses: clauses)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(let fid):
            if isSecondaryFieldMultiline(fid) {
                mutateSecondaryEditor(for: fid) {
                    $0.setMarkedText(plain, selectedRangeUTF16: selectedRange, replacementRangeUTF16: rr, clauses: clauses)
                }
            } else {
                let maxLen = secondaryMaxLength(for: fid)
                mutateSecondaryEditor(for: fid) {
                    $0.setSingleLineMarkedText(plain, selectedRangeUTF16: selectedRange, replacementRangeUTF16: rr, maxLength: maxLen, clauses: clauses)
                }
            }
        }
    }

    func unmarkText() {
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            return
        case .composer:
            state.composerEditor.unmarkText()
            resetCaretBlinkTimer()
            state.markDirty()
        case .secondary(.pairHostCode):
            break
        case .secondary(let fid):
            mutateSecondaryEditor(for: fid) { $0.unmarkText() }
        }
    }

    func selectedRange() -> NSRange {
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            // Never return NSNotFound from selectedRange(): third-party CJK IMEs (Sogou, WeType, Rime,
            // and occasionally Apple Pinyin) drop candidate windows across focus transitions when NSNotFound is returned.
            return NSRange(location: 0, length: 0)
        case .composer:
            return state.composerEditor.selectedNSRange
        case .secondary(.pairHostCode):
            return NSRange(location: 0, length: 0)
        case .secondary(let fid):
            return secondaryEditorSnapshot(for: fid).selectedNSRange
        }
    }

    func markedRange() -> NSRange {
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            return NSRange(location: NSNotFound, length: 0)
        case .composer:
            return state.composerEditor.markedNSRange
        case .secondary(.pairHostCode):
            return NSRange(location: NSNotFound, length: 0)
        case .secondary(let fid):
            return secondaryEditorSnapshot(for: fid).markedNSRange
        }
    }

    func hasMarkedText() -> Bool {
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            return false
        case .composer:
            return state.composerEditor.hasMarkedText
        case .secondary(.pairHostCode):
            return false
        case .secondary(let fid):
            return secondaryEditorSnapshot(for: fid).hasMarkedText
        }
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location != NSNotFound else { return nil }
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        case .composer:
            guard let res = state.composerEditor.substringWithActualRange(forUTF16Range: range) else { return nil }
            actualRange?.pointee = res.actualRange
            return NSAttributedString(string: res.string)
        case .secondary(.pairHostCode):
            // SECURITY INVARIANT: Never expose pairing tokens/keys to surrounding-text queries.
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        case .secondary(let fid):
            let ed = secondaryEditorSnapshot(for: fid)
            guard let res = ed.substringWithActualRange(forUTF16Range: range) else { return nil }
            actualRange?.pointee = res.actualRange
            return NSAttributedString(string: res.string)
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .markedClauseSegment]
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let win = window, let scene = renderer.lastScene else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return .zero
        }
        let target = activeIMETarget()
        syncIMETarget(target)

        switch target {
        case .none:
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return .zero
        case .composer:
            guard !scene.composerRectPt.isEmpty else {
                actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
                return .zero
            }
            let layout = resolvedComposerLayout()
            let res = layout.firstLineRectAndRangePt(
                forUTF16Range: range,
                in: scene.composerRectPt,
                scrollY: state.composerEditor.scrollY,
                totalUTF16Length: state.composerEditor.utf16Length,
                atlas: renderer.atlas,
                preferPreviousLineAtBoundary: state.composerEditor.caretTrailingEdgeAffinity
            )
            actualRange?.pointee = res.actualRange
            let inWindow = convert(res.rectPt, to: nil)
            return win.convertToScreen(inWindow)

        case .secondary(.pairHostCode):
            guard let field = scene.secondaryTextField(.pairHostCode), !field.frameRectPt.isEmpty else {
                actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
                return .zero
            }
            actualRange?.pointee = NSRange(location: 0, length: 0)
            let rectPt = field.caretRectPt.isEmpty ? field.frameRectPt : field.caretRectPt
            let inWindow = convert(rectPt, to: nil)
            return win.convertToScreen(inWindow)

        case .secondary(let fid):
            guard let field = scene.secondaryTextField(fid), !field.textRectPt.isEmpty else {
                actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
                return .zero
            }
            let ed = secondaryEditorSnapshot(for: fid)
            if field.isMultiline {
                let layout = resolvedSecondaryLayout(for: field, text: ed.text)
                let res = layout.firstLineRectAndRangePt(
                    forUTF16Range: range,
                    in: field.textRectPt,
                    scrollY: field.scrollY,
                    totalUTF16Length: ed.utf16Length,
                    atlas: renderer.atlas,
                    preferPreviousLineAtBoundary: ed.caretTrailingEdgeAffinity
                )
                actualRange?.pointee = res.actualRange
                let inWindow = convert(res.rectPt, to: nil)
                return win.convertToScreen(inWindow)
            } else {
                let scrollX = ed.singleLineClampedScrollX(
                    viewportWidthPt: Float(field.textRectPt.width),
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    atlas: renderer.atlas
                )
                let res = TextEditorState.singleLineFirstRectPt(
                    text: ed.text,
                    forUTF16Range: range,
                    in: field.textRectPt,
                    scrollX: scrollX,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    atlas: renderer.atlas
                )
                actualRange?.pointee = res.actualRange
                let inWindow = convert(res.rectPt, to: nil)
                return win.convertToScreen(inWindow)
            }
        }
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let win = window, let scene = renderer.lastScene else { return NSNotFound }
        let inWindow = win.convertPoint(fromScreen: point)
        let inView = convert(inWindow, from: nil)
        let target = activeIMETarget()
        syncIMETarget(target)

        switch target {
        case .none:
            return NSNotFound
        case .composer:
            guard !scene.composerRectPt.isEmpty, scene.composerRectPt.insetBy(dx: -4, dy: -4).contains(inView) else {
                return NSNotFound
            }
            let layout = resolvedComposerLayout()
            return layout.utf16Offset(
                at: inView,
                in: scene.composerRectPt,
                scrollY: state.composerEditor.scrollY,
                atlas: renderer.atlas
            )
        case .secondary(.pairHostCode):
            return NSNotFound
        case .secondary(let fid):
            guard let field = scene.secondaryTextField(fid),
                  field.frameRectPt.insetBy(dx: -6, dy: -6).contains(inView) else {
                return NSNotFound
            }
            let ed = secondaryEditorSnapshot(for: fid)
            if field.isMultiline {
                let layout = resolvedSecondaryLayout(for: field, text: ed.text)
                return layout.utf16Offset(at: inView, in: field.textRectPt, scrollY: field.scrollY, atlas: renderer.atlas)
            } else {
                let localX = (inView.x - field.textRectPt.minX) + CGFloat(field.scrollX)
                let raw = renderer.atlas.characterIndex(in: ed.text, atXPt: localX, role: field.role, sizePt: field.fontSizePt)
                return ed.snappedUTF16(raw)
            }
        }
    }

    override func doCommand(by selector: Selector) {
        let target = activeIMETarget()
        syncIMETarget(target)

        let cmd: TextEditorCommand?
        switch selector {
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveBackward(_:)):
            cmd = .moveLeft
        case #selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveForward(_:)):
            cmd = .moveRight
        case #selector(NSResponder.moveUp(_:)):
            cmd = .moveUp
        case #selector(NSResponder.moveDown(_:)):
            cmd = .moveDown
        case #selector(NSResponder.moveLeftAndModifySelection(_:)), #selector(NSResponder.moveBackwardAndModifySelection(_:)):
            cmd = .moveLeftAndModifySelection
        case #selector(NSResponder.moveRightAndModifySelection(_:)), #selector(NSResponder.moveForwardAndModifySelection(_:)):
            cmd = .moveRightAndModifySelection
        case #selector(NSResponder.moveUpAndModifySelection(_:)):
            cmd = .moveUpAndModifySelection
        case #selector(NSResponder.moveDownAndModifySelection(_:)):
            cmd = .moveDownAndModifySelection
        case #selector(NSResponder.moveWordLeft(_:)), #selector(NSResponder.moveWordBackward(_:)):
            cmd = .moveWordLeft
        case #selector(NSResponder.moveWordRight(_:)), #selector(NSResponder.moveWordForward(_:)):
            cmd = .moveWordRight
        case #selector(NSResponder.moveWordLeftAndModifySelection(_:)), #selector(NSResponder.moveWordBackwardAndModifySelection(_:)):
            cmd = .moveWordLeftAndModifySelection
        case #selector(NSResponder.moveWordRightAndModifySelection(_:)), #selector(NSResponder.moveWordForwardAndModifySelection(_:)):
            cmd = .moveWordRightAndModifySelection
        case #selector(NSResponder.moveToBeginningOfLine(_:)), #selector(NSResponder.moveToLeftEndOfLine(_:)):
            cmd = .moveToBeginningOfLine
        case #selector(NSResponder.moveToEndOfLine(_:)), #selector(NSResponder.moveToRightEndOfLine(_:)):
            cmd = .moveToEndOfLine
        case #selector(NSResponder.moveToBeginningOfLineAndModifySelection(_:)), #selector(NSResponder.moveToLeftEndOfLineAndModifySelection(_:)):
            cmd = .moveToBeginningOfLineAndModifySelection
        case #selector(NSResponder.moveToEndOfLineAndModifySelection(_:)), #selector(NSResponder.moveToRightEndOfLineAndModifySelection(_:)):
            cmd = .moveToEndOfLineAndModifySelection
        case #selector(NSResponder.moveToBeginningOfParagraph(_:)), #selector(NSResponder.moveParagraphBackwardAndModifySelection(_:)):
            cmd = (selector == #selector(NSResponder.moveParagraphBackwardAndModifySelection(_:)))
                ? .moveToBeginningOfParagraphAndModifySelection
                : .moveToBeginningOfParagraph
        case #selector(NSResponder.moveToEndOfParagraph(_:)), #selector(NSResponder.moveParagraphForwardAndModifySelection(_:)):
            cmd = (selector == #selector(NSResponder.moveParagraphForwardAndModifySelection(_:)))
                ? .moveToEndOfParagraphAndModifySelection
                : .moveToEndOfParagraph
        case #selector(NSResponder.moveToBeginningOfParagraphAndModifySelection(_:)):
            cmd = .moveToBeginningOfParagraphAndModifySelection
        case #selector(NSResponder.moveToEndOfParagraphAndModifySelection(_:)):
            cmd = .moveToEndOfParagraphAndModifySelection
        case #selector(NSResponder.moveToBeginningOfDocument(_:)):
            cmd = .moveToBeginningOfDocument
        case #selector(NSResponder.moveToEndOfDocument(_:)):
            cmd = .moveToEndOfDocument
        case #selector(NSResponder.moveToBeginningOfDocumentAndModifySelection(_:)):
            cmd = .moveToBeginningOfDocumentAndModifySelection
        case #selector(NSResponder.moveToEndOfDocumentAndModifySelection(_:)):
            cmd = .moveToEndOfDocumentAndModifySelection
        case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteBackwardByDecomposingPreviousCharacter(_:)):
            cmd = .deleteBackward
        case #selector(NSResponder.deleteForward(_:)):
            cmd = .deleteForward
        case #selector(NSResponder.deleteWordBackward(_:)):
            cmd = .deleteWordBackward
        case #selector(NSResponder.deleteWordForward(_:)):
            cmd = .deleteWordForward
        case #selector(NSResponder.deleteToBeginningOfLine(_:)), #selector(NSResponder.deleteToBeginningOfParagraph(_:)):
            cmd = .deleteToBeginningOfLine
        case #selector(NSResponder.deleteToEndOfLine(_:)):
            cmd = .deleteToEndOfLine
        case #selector(NSResponder.deleteToEndOfParagraph(_:)):
            cmd = .deleteToEndOfParagraph
        case #selector(NSResponder.yank(_:)):
            cmd = .yank
        case #selector(NSResponder.transpose(_:)):
            cmd = .transpose
        case #selector(NSResponder.pageUp(_:)):
            cmd = .pageUp
        case #selector(NSResponder.pageDown(_:)):
            cmd = .pageDown
        case #selector(NSResponder.scrollToBeginningOfDocument(_:)):
            cmd = .scrollToBeginningOfDocument
        case #selector(NSResponder.scrollToEndOfDocument(_:)):
            cmd = .scrollToEndOfDocument
        case #selector(NSResponder.selectAll(_:)):
            cmd = .selectAll
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            cmd = .insertNewline
        case #selector(NSResponder.cancelOperation(_:)):
            if case .composer = target {
                if state.composerEditor.hasMarkedText {
                    state.composerEditor.cancelMarkedText()
                    resetCaretBlinkTimer()
                    state.markDirty()
                } else {
                    handleEscapeAction()
                }
            } else if case .secondary(let fid) = target, fid != .pairHostCode {
                mutateSecondaryEditor(for: fid) { $0.cancelMarkedText() }
            }
            return
        default:
            cmd = nil
        }

        guard let cmd else { return }

        switch target {
        case .none:
            return
        case .composer:
            let layout = resolvedComposerLayout()
            state.composerEditor.apply(cmd, layout: layout, atlas: renderer.atlas)
            resetCaretBlinkTimer()
            state.markDirty()
        case .secondary(.pairHostCode), .secondary(.pairHostURL):
            state.pairHostSheet.applyCommand(cmd)
            resetCaretBlinkTimer()
            state.markDirty()
        case .secondary(let fid):
            if isSecondaryFieldMultiline(fid), let field = renderer.lastScene?.secondaryTextField(fid) {
                let snap = secondaryEditorSnapshot(for: fid)
                let layout = resolvedSecondaryLayout(for: field, text: snap.text)
                mutateSecondaryEditor(for: fid) { $0.apply(cmd, layout: layout, atlas: renderer.atlas) }
            } else if isSecondaryFieldMultiline(fid) {
                mutateSecondaryEditor(for: fid) { $0.apply(cmd) }
            } else {
                let maxLen = secondaryMaxLength(for: fid)
                mutateSecondaryEditor(for: fid) { $0.applySingleLine(cmd, maxLength: maxLen) }
            }
        }
    }
}
