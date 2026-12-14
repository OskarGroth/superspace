import Foundation
import CoreGraphics
import simd

/// Semantic macOS text editing commands mapped from `NSTextInputClient.doCommand(by:)` and keybindings.
public enum TextEditorCommand: Equatable, Sendable {
    case moveLeft
    case moveRight
    case moveUp
    case moveDown
    case moveLeftAndModifySelection
    case moveRightAndModifySelection
    case moveUpAndModifySelection
    case moveDownAndModifySelection
    case moveWordLeft
    case moveWordRight
    case moveWordLeftAndModifySelection
    case moveWordRightAndModifySelection
    case moveToBeginningOfLine
    case moveToEndOfLine
    case moveToBeginningOfLineAndModifySelection
    case moveToEndOfLineAndModifySelection
    case moveToBeginningOfParagraph
    case moveToEndOfParagraph
    case moveToBeginningOfParagraphAndModifySelection
    case moveToEndOfParagraphAndModifySelection
    case moveToBeginningOfDocument
    case moveToEndOfDocument
    case moveToBeginningOfDocumentAndModifySelection
    case moveToEndOfDocumentAndModifySelection
    case deleteBackward
    case deleteForward
    case deleteWordBackward
    case deleteWordForward
    case deleteToBeginningOfLine
    case deleteToEndOfLine
    case selectAll
    case insertNewline
    case undo
    case redo
}

/// Pure AppKit-free UTF-16/grapheme-safe text editor state supporting macOS `NSTextInputClient` IME,
/// anchor-preserving selection, word boundaries, undo/redo coalescing, and multi-line scroll.
public struct TextEditorState {
    private struct Snapshot: Equatable {
        let text: String
        let selectionUTF16: Range<Int>
        let anchorUTF16: Int
    }

    public private(set) var text: String
    /// Canonical selection range in UTF-16 code units (`0...utf16Length`), always grapheme-aligned.
    public private(set) var selectionUTF16: Range<Int>
    /// Anchor offset in UTF-16 code units so Shift+arrows and pointer drags extend cleanly in either direction.
    public private(set) var selectionAnchorUTF16: Int
    /// Active IME / dead-key composition range inside `text` (UTF-16 code units), or `nil` when not composing.
    public private(set) var markedRangeUTF16: Range<Int>?
    /// Selection range relative to `markedRangeUTF16.lowerBound` during IME preedit.
    public private(set) var markedSelectedRangeUTF16: Range<Int>
    /// Sticky horizontal column (in points relative to viewport left) for multi-line Up/Down movement.
    public var preferredCaretXPt: Float?
    /// Vertical scroll offset inside a bounded multi-line viewport (in points).
    public var scrollY: Float
    /// Wall-clock timestamp of last edit/cursor movement (resets caret blink to solid).
    public var lastEditWallTime: TimeInterval

    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var lastCoalescedInsertTime: TimeInterval = 0
    private var lastCoalescedWasWordChar: Bool = false
    private let maxUndoDepth: Int = 128

    public init(text: String = "") {
        self.text = text
        let len = text.utf16.count
        self.selectionUTF16 = len..<len
        self.selectionAnchorUTF16 = len
        self.markedRangeUTF16 = nil
        self.markedSelectedRangeUTF16 = 0..<0
        self.preferredCaretXPt = nil
        self.scrollY = 0
        self.lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    // MARK: - Derived Properties

    public var isEmpty: Bool { text.isEmpty }
    public var utf16Length: Int { text.utf16.count }
    public var hasMarkedText: Bool { markedRangeUTF16 != nil }
    public var hasSelection: Bool { selectionUTF16.lowerBound < selectionUTF16.upperBound }

    /// Active caret head (the moving end of the selection, equal to `selectionUTF16.lowerBound` when empty).
    public var caretUTF16: Int {
        if selectionUTF16.isEmpty { return selectionUTF16.lowerBound }
        return selectionAnchorUTF16 == selectionUTF16.lowerBound
            ? selectionUTF16.upperBound
            : selectionUTF16.lowerBound
    }

    public var selectedNSRange: NSRange {
        NSRange(location: selectionUTF16.lowerBound, length: selectionUTF16.count)
    }

    public var markedNSRange: NSRange {
        guard let mr = markedRangeUTF16 else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: mr.lowerBound, length: mr.count)
    }

    public var markedTextString: String {
        guard let mr = markedRangeUTF16 else { return "" }
        return substring(forUTF16Range: NSRange(location: mr.lowerBound, length: mr.count)) ?? ""
    }

    public var selectedText: String {
        guard hasSelection else { return "" }
        return substring(forUTF16Range: selectedNSRange) ?? ""
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    // MARK: - Safe UTF-16 <-> String.Index Helpers

    public func stringIndex(forUTF16 offset: Int, in str: String? = nil) -> String.Index {
        let s = str ?? self.text
        let count = s.utf16.count
        let clamped = max(0, min(count, offset))
        let utf16Idx = s.utf16.index(s.utf16.startIndex, offsetBy: clamped)
        if let exact = utf16Idx.samePosition(in: s) {
            return exact
        }
        // Snap safely to the start of the enclosing extended grapheme cluster
        let range = s.rangeOfComposedCharacterSequence(at: utf16Idx)
        return range.lowerBound
    }

    public func utf16Offset(for index: String.Index, in str: String? = nil) -> Int {
        let s = str ?? self.text
        return s.utf16.distance(from: s.utf16.startIndex, to: index)
    }

    public func snappedUTF16(_ offset: Int, in str: String? = nil) -> Int {
        let s = str ?? self.text
        return utf16Offset(for: stringIndex(forUTF16: offset, in: s), in: s)
    }

    /// Overflow-safe clamping of an `NSRange` into `0...utf16Length`. Returns `nil` for `NSNotFound` or negative ranges.
    public static func clampedUTF16Range(_ range: NSRange, utf16Length: Int) -> Range<Int>? {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0 else { return nil }
        let safeLen = max(0, utf16Length)
        let lo = min(safeLen, range.location)
        let len = min(safeLen - lo, range.length)
        return lo..<(lo + len)
    }

    public func substring(forUTF16Range range: NSRange) -> String? {
        guard let clamped = Self.clampedUTF16Range(range, utf16Length: utf16Length) else { return nil }
        let sIdx = stringIndex(forUTF16: clamped.lowerBound)
        let eIdx = stringIndex(forUTF16: clamped.upperBound)
        guard sIdx <= eIdx else { return "" }
        return String(text[sIdx..<eIdx])
    }

    // MARK: - Direct Setters / Undo Management

    public mutating func setText(_ newText: String, selectEnd: Bool = true, recordUndo: Bool = false) {
        if recordUndo && newText != text {
            pushUndoSnapshot(forceNewGroup: true)
        } else if !recordUndo {
            undoStack.removeAll(keepingCapacity: false)
            redoStack.removeAll(keepingCapacity: false)
        }
        text = newText
        markedRangeUTF16 = nil
        markedSelectedRangeUTF16 = 0..<0
        let pos = selectEnd ? text.utf16.count : 0
        selectionUTF16 = pos..<pos
        selectionAnchorUTF16 = pos
        preferredCaretXPt = nil
        if text.isEmpty { scrollY = 0 }
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public mutating func clear() {
        setText("", selectEnd: true, recordUndo: false)
    }

    /// Replaces text and discards all undo/redo history (used on session/host switches so prior
    /// session drafts or pinned repository code can never be recovered across sessions via Undo).
    public mutating func reset(text newText: String = "") {
        undoStack.removeAll(keepingCapacity: false)
        redoStack.removeAll(keepingCapacity: false)
        lastCoalescedInsertTime = 0
        lastCoalescedWasWordChar = false
        setText(newText, selectEnd: true, recordUndo: false)
    }

    public mutating func setSelection(utf16Range: Range<Int>, anchor: Int? = nil) {
        let lo = snappedUTF16(min(utf16Range.lowerBound, utf16Range.upperBound))
        let hi = snappedUTF16(max(utf16Range.lowerBound, utf16Range.upperBound))
        selectionUTF16 = lo..<hi
        if let a = anchor {
            selectionAnchorUTF16 = (a == hi) ? hi : lo
        } else {
            selectionAnchorUTF16 = lo
        }
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    private mutating func pushUndoSnapshot(forceNewGroup: Bool, isWordCharInsert: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        let canCoalesce = !forceNewGroup
            && isWordCharInsert
            && lastCoalescedWasWordChar
            && !undoStack.isEmpty
            && (now - lastCoalescedInsertTime) < 0.6
        if !canCoalesce {
            let snap = Snapshot(text: text, selectionUTF16: selectionUTF16, anchorUTF16: selectionAnchorUTF16)
            if undoStack.last != snap {
                undoStack.append(snap)
                if undoStack.count > maxUndoDepth {
                    undoStack.removeFirst(undoStack.count - maxUndoDepth)
                }
            }
        }
        redoStack.removeAll(keepingCapacity: false)
        lastCoalescedInsertTime = now
        lastCoalescedWasWordChar = isWordCharInsert && !forceNewGroup
    }

    private func normalizedReplacementRange(_ replacementRangeUTF16: NSRange?) -> Range<Int> {
        if let rr = replacementRangeUTF16, rr.location != NSNotFound {
            let lo = snappedUTF16(rr.location)
            let hi = snappedUTF16(rr.location + max(0, rr.length))
            return lo..<max(lo, hi)
        }
        if let mr = markedRangeUTF16 {
            let lo = snappedUTF16(mr.lowerBound)
            let hi = snappedUTF16(mr.upperBound)
            return lo..<max(lo, hi)
        }
        return selectionUTF16
    }

    // MARK: - NSTextInputClient Core Operations

    public mutating func insertText(_ inserted: String, replacementRangeUTF16: NSRange? = nil) {
        let normalized = inserted.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let replaceRange = normalizedReplacementRange(replacementRangeUTF16)
        let wasMarked = markedRangeUTF16 != nil

        let isSingleWordChar: Bool = {
            guard !wasMarked, replaceRange.isEmpty, normalized.count == 1, let ch = normalized.first else { return false }
            return !ch.isWhitespace && !ch.isNewline
        }()
        pushUndoSnapshot(forceNewGroup: !isSingleWordChar, isWordCharInsert: isSingleWordChar)

        let sIdx = stringIndex(forUTF16: replaceRange.lowerBound)
        let eIdx = stringIndex(forUTF16: replaceRange.upperBound)
        text.replaceSubrange(sIdx..<eIdx, with: normalized)

        let newCaret = replaceRange.lowerBound + normalized.utf16.count
        selectionUTF16 = newCaret..<newCaret
        selectionAnchorUTF16 = newCaret
        markedRangeUTF16 = nil
        markedSelectedRangeUTF16 = 0..<0
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public mutating func setMarkedText(_ marked: String, selectedRangeUTF16: NSRange, replacementRangeUTF16: NSRange? = nil) {
        let replaceRange = normalizedReplacementRange(replacementRangeUTF16)
        if markedRangeUTF16 == nil {
            pushUndoSnapshot(forceNewGroup: true)
        }

        let sIdx = stringIndex(forUTF16: replaceRange.lowerBound)
        let eIdx = stringIndex(forUTF16: replaceRange.upperBound)
        text.replaceSubrange(sIdx..<eIdx, with: marked)

        let markedLen = marked.utf16.count
        if markedLen == 0 {
            markedRangeUTF16 = nil
            markedSelectedRangeUTF16 = 0..<0
            let pos = snappedUTF16(replaceRange.lowerBound)
            selectionUTF16 = pos..<pos
            selectionAnchorUTF16 = pos
        } else {
            let mStart = replaceRange.lowerBound
            let mEnd = mStart + markedLen
            markedRangeUTF16 = mStart..<mEnd
            let relLoc = selectedRangeUTF16.location == NSNotFound ? markedLen : max(0, min(markedLen, selectedRangeUTF16.location))
            let relLen = max(0, min(markedLen - relLoc, selectedRangeUTF16.length))
            markedSelectedRangeUTF16 = relLoc..<(relLoc + relLen)
            let selLo = snappedUTF16(mStart + relLoc)
            let selHi = snappedUTF16(mStart + relLoc + relLen)
            selectionUTF16 = selLo..<max(selLo, selHi)
            selectionAnchorUTF16 = selLo
        }
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public mutating func unmarkText() {
        guard let mr = markedRangeUTF16 else { return }
        markedRangeUTF16 = nil
        markedSelectedRangeUTF16 = 0..<0
        let end = snappedUTF16(mr.upperBound)
        selectionUTF16 = end..<end
        selectionAnchorUTF16 = end
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    // MARK: - Clipboard Helpers

    public mutating func cutSelectedText() -> String? {
        guard hasSelection else { return nil }
        let out = selectedText
        deleteRange(selectionUTF16)
        return out
    }

    public mutating func paste(_ string: String) {
        guard !string.isEmpty else { return }
        insertText(string, replacementRangeUTF16: nil)
    }

    // MARK: - Word / Paragraph / Grapheme Navigation Helpers

    private func prevGraphemeUTF16(from offset: Int) -> Int {
        let idx = stringIndex(forUTF16: offset)
        guard idx > text.startIndex else { return 0 }
        let prev = text.index(before: idx)
        return utf16Offset(for: prev)
    }

    private func nextGraphemeUTF16(from offset: Int) -> Int {
        let idx = stringIndex(forUTF16: offset)
        guard idx < text.endIndex else { return utf16Length }
        let next = text.index(after: idx)
        return utf16Offset(for: next)
    }

    private func prevWordBoundaryUTF16(from offset: Int) -> Int {
        let curIdx = stringIndex(forUTF16: offset)
        guard curIdx > text.startIndex else { return 0 }
        var found: String.Index = text.startIndex
        text.enumerateSubstrings(in: text.startIndex..<curIdx, options: [.byWords, .reverse, .substringNotRequired]) { _, subRange, _, stop in
            found = subRange.lowerBound
            stop = true
        }
        // If there is a newline strictly between `found` and `curIdx` (excluding immediately at curIdx), stop at the newline boundary cleanly
        return utf16Offset(for: found)
    }

    private func nextWordBoundaryUTF16(from offset: Int) -> Int {
        let curIdx = stringIndex(forUTF16: offset)
        guard curIdx < text.endIndex else { return utf16Length }
        var found: String.Index = text.endIndex
        text.enumerateSubstrings(in: curIdx..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, subRange, _, stop in
            found = subRange.upperBound
            stop = true
        }
        return utf16Offset(for: found)
    }

    private func paragraphRangeUTF16(at offset: Int) -> Range<Int> {
        let idx = stringIndex(forUTF16: offset)
        var start = idx
        while start > text.startIndex {
            let prev = text.index(before: start)
            if text[prev] == "\n" { break }
            start = prev
        }
        var end = idx
        while end < text.endIndex {
            if text[end] == "\n" { break }
            end = text.index(after: end)
        }
        return utf16Offset(for: start)..<utf16Offset(for: end)
    }

    private func wordRangeUTF16(at offset: Int) -> Range<Int> {
        guard !text.isEmpty else { return 0..<0 }
        let idx = stringIndex(forUTF16: offset)
        var result: Range<Int>? = nil
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, subRange, _, stop in
            if subRange.lowerBound <= idx && idx <= subRange.upperBound {
                result = self.utf16Offset(for: subRange.lowerBound)..<self.utf16Offset(for: subRange.upperBound)
                stop = true
            }
        }
        if let r = result { return r }
        // Fallback: select contiguous non-newline whitespace or single grapheme
        if idx < text.endIndex {
            let next = text.index(after: idx)
            return utf16Offset(for: idx)..<utf16Offset(for: next)
        }
        let prev = prevGraphemeUTF16(from: offset)
        return prev..<offset
    }

    private mutating func moveCaret(to target: Int, modifySelection: Bool) {
        let clamped = snappedUTF16(target)
        if modifySelection {
            let anchor = selectionAnchorUTF16
            if clamped < anchor {
                selectionUTF16 = clamped..<anchor
            } else {
                selectionUTF16 = anchor..<clamped
            }
        } else {
            selectionUTF16 = clamped..<clamped
            selectionAnchorUTF16 = clamped
        }
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    private mutating func deleteRange(_ range: Range<Int>) {
        let lo = snappedUTF16(min(range.lowerBound, range.upperBound))
        let hi = snappedUTF16(max(range.lowerBound, range.upperBound))
        guard lo < hi else { return }
        pushUndoSnapshot(forceNewGroup: true)
        let sIdx = stringIndex(forUTF16: lo)
        let eIdx = stringIndex(forUTF16: hi)
        text.removeSubrange(sIdx..<eIdx)
        selectionUTF16 = lo..<lo
        selectionAnchorUTF16 = lo
        markedRangeUTF16 = nil
        markedSelectedRangeUTF16 = 0..<0
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    // MARK: - Pointer Selection Helpers

    public mutating func selectWord(atUTF16 offset: Int) {
        let r = wordRangeUTF16(at: offset)
        selectionUTF16 = r
        selectionAnchorUTF16 = r.lowerBound
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public mutating func selectParagraph(atUTF16 offset: Int) {
        let r = paragraphRangeUTF16(at: offset)
        selectionUTF16 = r
        selectionAnchorUTF16 = r.lowerBound
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public mutating func handlePointerDown(
        at pointPt: CGPoint,
        in viewportRectPt: CGRect,
        clickCount: Int,
        shiftHeld: Bool,
        layout: TextEditorLayout,
        atlas: CoreTextAtlas
    ) {
        unmarkText()
        let off = layout.utf16Offset(at: pointPt, in: viewportRectPt, scrollY: scrollY, atlas: atlas)
        if clickCount >= 3 {
            selectParagraph(atUTF16: off)
        } else if clickCount == 2 {
            selectWord(atUTF16: off)
        } else {
            moveCaret(to: off, modifySelection: shiftHeld)
            preferredCaretXPt = nil
        }
    }

    public mutating func handlePointerDrag(
        to pointPt: CGPoint,
        in viewportRectPt: CGRect,
        layout: TextEditorLayout,
        atlas: CoreTextAtlas
    ) {
        let off = layout.utf16Offset(at: pointPt, in: viewportRectPt, scrollY: scrollY, atlas: atlas)
        moveCaret(to: off, modifySelection: true)
        preferredCaretXPt = nil
    }

    // MARK: - Command Dispatch

    public mutating func apply(_ command: TextEditorCommand, layout: TextEditorLayout? = nil, atlas: CoreTextAtlas? = nil) {
        // Any explicit non-IME command cancels/commits active marked range cleanly
        if hasMarkedText {
            unmarkText()
        }

        switch command {
        case .moveLeft:
            preferredCaretXPt = nil
            if hasSelection {
                moveCaret(to: selectionUTF16.lowerBound, modifySelection: false)
            } else {
                moveCaret(to: prevGraphemeUTF16(from: caretUTF16), modifySelection: false)
            }

        case .moveRight:
            preferredCaretXPt = nil
            if hasSelection {
                moveCaret(to: selectionUTF16.upperBound, modifySelection: false)
            } else {
                moveCaret(to: nextGraphemeUTF16(from: caretUTF16), modifySelection: false)
            }

        case .moveLeftAndModifySelection:
            preferredCaretXPt = nil
            moveCaret(to: prevGraphemeUTF16(from: caretUTF16), modifySelection: true)

        case .moveRightAndModifySelection:
            preferredCaretXPt = nil
            moveCaret(to: nextGraphemeUTF16(from: caretUTF16), modifySelection: true)

        case .moveUp, .moveUpAndModifySelection:
            let modify = (command == .moveUpAndModifySelection)
            if let layout, let atlas {
                let targetHead = (!modify && hasSelection) ? selectionUTF16.lowerBound : caretUTF16
                let res = layout.utf16OffsetMovingVertically(from: targetHead, deltaLines: -1, preferredXPt: preferredCaretXPt, atlas: atlas)
                preferredCaretXPt = res.xPt
                moveCaret(to: res.offset, modifySelection: modify)
            } else {
                moveCaret(to: 0, modifySelection: modify)
            }

        case .moveDown, .moveDownAndModifySelection:
            let modify = (command == .moveDownAndModifySelection)
            if let layout, let atlas {
                let targetHead = (!modify && hasSelection) ? selectionUTF16.upperBound : caretUTF16
                let res = layout.utf16OffsetMovingVertically(from: targetHead, deltaLines: 1, preferredXPt: preferredCaretXPt, atlas: atlas)
                preferredCaretXPt = res.xPt
                moveCaret(to: res.offset, modifySelection: modify)
            } else {
                moveCaret(to: utf16Length, modifySelection: modify)
            }

        case .moveWordLeft:
            preferredCaretXPt = nil
            moveCaret(to: prevWordBoundaryUTF16(from: caretUTF16), modifySelection: false)

        case .moveWordRight:
            preferredCaretXPt = nil
            moveCaret(to: nextWordBoundaryUTF16(from: caretUTF16), modifySelection: false)

        case .moveWordLeftAndModifySelection:
            preferredCaretXPt = nil
            moveCaret(to: prevWordBoundaryUTF16(from: caretUTF16), modifySelection: true)

        case .moveWordRightAndModifySelection:
            preferredCaretXPt = nil
            moveCaret(to: nextWordBoundaryUTF16(from: caretUTF16), modifySelection: true)

        case .moveToBeginningOfLine, .moveToBeginningOfLineAndModifySelection:
            preferredCaretXPt = nil
            let modify = (command == .moveToBeginningOfLineAndModifySelection)
            if let layout {
                let line = layout.lineContaining(utf16Offset: caretUTF16)
                moveCaret(to: line.utf16Start, modifySelection: modify)
            } else {
                moveCaret(to: paragraphRangeUTF16(at: caretUTF16).lowerBound, modifySelection: modify)
            }

        case .moveToEndOfLine, .moveToEndOfLineAndModifySelection:
            preferredCaretXPt = nil
            let modify = (command == .moveToEndOfLineAndModifySelection)
            if let layout {
                let line = layout.lineContaining(utf16Offset: caretUTF16)
                moveCaret(to: line.utf16End, modifySelection: modify)
            } else {
                moveCaret(to: paragraphRangeUTF16(at: caretUTF16).upperBound, modifySelection: modify)
            }

        case .moveToBeginningOfParagraph:
            preferredCaretXPt = nil
            moveCaret(to: paragraphRangeUTF16(at: caretUTF16).lowerBound, modifySelection: false)

        case .moveToEndOfParagraph:
            preferredCaretXPt = nil
            moveCaret(to: paragraphRangeUTF16(at: caretUTF16).upperBound, modifySelection: false)

        case .moveToBeginningOfParagraphAndModifySelection:
            preferredCaretXPt = nil
            moveCaret(to: paragraphRangeUTF16(at: caretUTF16).lowerBound, modifySelection: true)

        case .moveToEndOfParagraphAndModifySelection:
            preferredCaretXPt = nil
            moveCaret(to: paragraphRangeUTF16(at: caretUTF16).upperBound, modifySelection: true)

        case .moveToBeginningOfDocument:
            preferredCaretXPt = nil
            moveCaret(to: 0, modifySelection: false)

        case .moveToEndOfDocument:
            preferredCaretXPt = nil
            moveCaret(to: utf16Length, modifySelection: false)

        case .moveToBeginningOfDocumentAndModifySelection:
            preferredCaretXPt = nil
            moveCaret(to: 0, modifySelection: true)

        case .moveToEndOfDocumentAndModifySelection:
            preferredCaretXPt = nil
            moveCaret(to: utf16Length, modifySelection: true)

        case .deleteBackward:
            if hasSelection {
                deleteRange(selectionUTF16)
            } else {
                let prev = prevGraphemeUTF16(from: caretUTF16)
                deleteRange(prev..<caretUTF16)
            }

        case .deleteForward:
            if hasSelection {
                deleteRange(selectionUTF16)
            } else {
                let next = nextGraphemeUTF16(from: caretUTF16)
                deleteRange(caretUTF16..<next)
            }

        case .deleteWordBackward:
            if hasSelection {
                deleteRange(selectionUTF16)
            } else {
                let prev = prevWordBoundaryUTF16(from: caretUTF16)
                deleteRange(prev..<caretUTF16)
            }

        case .deleteWordForward:
            if hasSelection {
                deleteRange(selectionUTF16)
            } else {
                let next = nextWordBoundaryUTF16(from: caretUTF16)
                deleteRange(caretUTF16..<next)
            }

        case .deleteToBeginningOfLine:
            if hasSelection {
                deleteRange(selectionUTF16)
            } else {
                let start = layout?.lineContaining(utf16Offset: caretUTF16).utf16Start ?? paragraphRangeUTF16(at: caretUTF16).lowerBound
                deleteRange(start..<caretUTF16)
            }

        case .deleteToEndOfLine:
            if hasSelection {
                deleteRange(selectionUTF16)
            } else {
                let end = layout?.lineContaining(utf16Offset: caretUTF16).utf16End ?? paragraphRangeUTF16(at: caretUTF16).upperBound
                deleteRange(caretUTF16..<end)
            }

        case .selectAll:
            preferredCaretXPt = nil
            selectionUTF16 = 0..<utf16Length
            selectionAnchorUTF16 = 0
            lastEditWallTime = CFAbsoluteTimeGetCurrent()

        case .insertNewline:
            insertText("\n")

        case .undo:
            guard let prev = undoStack.popLast() else { return }
            let cur = Snapshot(text: text, selectionUTF16: selectionUTF16, anchorUTF16: selectionAnchorUTF16)
            redoStack.append(cur)
            text = prev.text
            selectionUTF16 = prev.selectionUTF16
            selectionAnchorUTF16 = prev.anchorUTF16
            markedRangeUTF16 = nil
            markedSelectedRangeUTF16 = 0..<0
            preferredCaretXPt = nil
            lastCoalescedWasWordChar = false
            lastEditWallTime = CFAbsoluteTimeGetCurrent()

        case .redo:
            guard let next = redoStack.popLast() else { return }
            let cur = Snapshot(text: text, selectionUTF16: selectionUTF16, anchorUTF16: selectionAnchorUTF16)
            undoStack.append(cur)
            text = next.text
            selectionUTF16 = next.selectionUTF16
            selectionAnchorUTF16 = next.anchorUTF16
            markedRangeUTF16 = nil
            markedSelectedRangeUTF16 = 0..<0
            preferredCaretXPt = nil
            lastCoalescedWasWordChar = false
            lastEditWallTime = CFAbsoluteTimeGetCurrent()
        }
    }
}

// MARK: - Multi-Line Soft-Wrapping Layout & Exact Hit-Testing

public struct TextEditorLayout {
    public struct VisualLine {
        public let text: String
        public let utf16Start: Int
        public let utf16End: Int
        public let hasTrailingNewline: Bool
        public let yPt: Float
        public let widthPt: Float
    }

    public let sourceText: String
    public let lines: [VisualLine]
    public let role: FontRole
    public let fontSizePt: CGFloat
    public let lineHeightPt: Float
    public let maxWidthPt: Float
    public let totalHeightPt: Float

    public static func compute(
        text: String,
        atlas: CoreTextAtlas,
        role: FontRole = .regular,
        fontSizePt: CGFloat = 13.5,
        lineHeightPt: Float = 18.5,
        maxWidthPt: Float
    ) -> TextEditorLayout {
        let clampedW = max(32.0, maxWidthPt)
        var visualLines: [VisualLine] = []
        var y: Float = 0

        if text.isEmpty {
            visualLines.append(VisualLine(text: "", utf16Start: 0, utf16End: 0, hasTrailingNewline: false, yPt: 0, widthPt: 0))
            return TextEditorLayout(
                sourceText: text,
                lines: visualLines,
                role: role,
                fontSizePt: fontSizePt,
                lineHeightPt: lineHeightPt,
                maxWidthPt: clampedW,
                totalHeightPt: lineHeightPt
            )
        }

        // Split hard paragraphs on `\n` while tracking exact UTF-16 offsets
        var paraStartIdx = text.startIndex
        var paraStartUTF16 = 0

        func emitParagraph(startIdx: String.Index, endIdx: String.Index, startUTF16: Int, hasNewline: Bool) {
            let paraStr = String(text[startIdx..<endIdx])
            if paraStr.isEmpty {
                visualLines.append(VisualLine(
                    text: "",
                    utf16Start: startUTF16,
                    utf16End: startUTF16,
                    hasTrailingNewline: hasNewline,
                    yPt: y,
                    widthPt: 0
                ))
                y += lineHeightPt
                return
            }

            let fullW = Float(atlas.measureWidth(text: paraStr, role: role, sizePt: fontSizePt))
            if fullW <= clampedW {
                let endUTF16 = startUTF16 + paraStr.utf16.count
                visualLines.append(VisualLine(
                    text: paraStr,
                    utf16Start: startUTF16,
                    utf16End: endUTF16,
                    hasTrailingNewline: hasNewline,
                    yPt: y,
                    widthPt: fullW
                ))
                y += lineHeightPt
                return
            }

            // Soft-wrap long paragraph cleanly at word boundaries (or mid-word if a single token exceeds width)
            var lineStartIdx = paraStr.startIndex
            var lineStartUTF16 = startUTF16
            var lastBreakIdx: String.Index? = nil
            var curIdx = paraStr.startIndex

            while curIdx < paraStr.endIndex {
                let nextIdx = paraStr.index(after: curIdx)
                let candidate = String(paraStr[lineStartIdx..<nextIdx])
                let candW = Float(atlas.measureWidth(text: candidate, role: role, sizePt: fontSizePt))

                if candW > clampedW && curIdx > lineStartIdx {
                    let cutIdx: String.Index
                    if let brk = lastBreakIdx, brk > lineStartIdx {
                        cutIdx = brk
                    } else {
                        cutIdx = curIdx
                    }
                    let slice = String(paraStr[lineStartIdx..<cutIdx])
                    let sliceEndUTF16 = lineStartUTF16 + slice.utf16.count
                    let sliceW = Float(atlas.measureWidth(text: slice, role: role, sizePt: fontSizePt))
                    visualLines.append(VisualLine(
                        text: slice,
                        utf16Start: lineStartUTF16,
                        utf16End: sliceEndUTF16,
                        hasTrailingNewline: false,
                        yPt: y,
                        widthPt: sliceW
                    ))
                    y += lineHeightPt
                    lineStartIdx = cutIdx
                    lineStartUTF16 = sliceEndUTF16
                    lastBreakIdx = nil
                    curIdx = cutIdx
                    continue
                }

                if paraStr[curIdx].isWhitespace {
                    lastBreakIdx = nextIdx
                }
                curIdx = nextIdx
            }

            // Emit final remainder of paragraph
            let rem = String(paraStr[lineStartIdx..<paraStr.endIndex])
            let remEndUTF16 = lineStartUTF16 + rem.utf16.count
            let remW = Float(atlas.measureWidth(text: rem, role: role, sizePt: fontSizePt))
            visualLines.append(VisualLine(
                text: rem,
                utf16Start: lineStartUTF16,
                utf16End: remEndUTF16,
                hasTrailingNewline: hasNewline,
                yPt: y,
                widthPt: remW
            ))
            y += lineHeightPt
        }

        var idx = text.startIndex
        var utf16Cursor = 0
        while idx < text.endIndex {
            let ch = text[idx]
            let chUTF16 = ch.utf16.count
            if ch == "\n" {
                emitParagraph(startIdx: paraStartIdx, endIdx: idx, startUTF16: paraStartUTF16, hasNewline: true)
                idx = text.index(after: idx)
                utf16Cursor += chUTF16
                paraStartIdx = idx
                paraStartUTF16 = utf16Cursor
                continue
            }
            idx = text.index(after: idx)
            utf16Cursor += chUTF16
        }
        // Always emit trailing paragraph (preserves empty line right after trailing `\n`)
        emitParagraph(startIdx: paraStartIdx, endIdx: text.endIndex, startUTF16: paraStartUTF16, hasNewline: false)

        return TextEditorLayout(
            sourceText: text,
            lines: visualLines,
            role: role,
            fontSizePt: fontSizePt,
            lineHeightPt: lineHeightPt,
            maxWidthPt: clampedW,
            totalHeightPt: max(lineHeightPt, y)
        )
    }

    public func lineIndexContaining(utf16Offset offset: Int) -> Int {
        guard !lines.isEmpty else { return 0 }
        for (i, line) in lines.enumerated() {
            if offset < line.utf16End {
                return i
            }
            if offset == line.utf16End {
                // If this line ends with a hard newline OR is the last line, `offset` belongs here;
                // if it's a soft-wrapped line boundary, prefer placing caret at end of this line unless next line starts strictly after.
                if line.hasTrailingNewline || i == lines.count - 1 {
                    return i
                }
                return i
            }
        }
        return lines.count - 1
    }

    public func lineContaining(utf16Offset offset: Int) -> VisualLine {
        lines[lineIndexContaining(utf16Offset: offset)]
    }

    public func xOffset(forUTF16 offset: Int, in line: VisualLine, atlas: CoreTextAtlas) -> Float {
        let relUTF16 = max(0, min(line.text.utf16.count, offset - line.utf16Start))
        guard relUTF16 > 0 else { return 0 }
        let uIdx = line.text.utf16.index(line.text.utf16.startIndex, offsetBy: relUTF16)
        let sIdx = uIdx.samePosition(in: line.text) ?? line.text.rangeOfComposedCharacterSequence(at: uIdx).lowerBound
        let prefix = String(line.text[line.text.startIndex..<sIdx])
        return Float(atlas.measureWidth(text: prefix, role: role, sizePt: fontSizePt))
    }

    public func caretRectPt(
        forUTF16 offset: Int,
        in viewportRectPt: CGRect,
        scrollY: Float,
        atlas: CoreTextAtlas
    ) -> CGRect {
        let line = lineContaining(utf16Offset: offset)
        let xOff = xOffset(forUTF16: offset, in: line, atlas: atlas)
        let caretX = Float(viewportRectPt.minX) + xOff
        let caretY = Float(viewportRectPt.minY) + line.yPt - scrollY + 1.0
        let caretH = max(13.0, lineHeightPt - 2.5)
        return CGRect(x: CGFloat(caretX), y: CGFloat(caretY), width: 1.6, height: CGFloat(caretH))
    }

    public func selectionRectsPt(
        for rangeUTF16: Range<Int>,
        in viewportRectPt: CGRect,
        scrollY: Float,
        atlas: CoreTextAtlas
    ) -> [CGRect] {
        guard rangeUTF16.lowerBound < rangeUTF16.upperBound else { return [] }
        var rects: [CGRect] = []
        let vpX = Float(viewportRectPt.minX)
        let vpY = Float(viewportRectPt.minY)

        for line in lines {
            let lineEndInclNewline = line.utf16End + (line.hasTrailingNewline ? 1 : 0)
            let lo = max(rangeUTF16.lowerBound, line.utf16Start)
            let hi = min(rangeUTF16.upperBound, lineEndInclNewline)
            if lo < hi {
                let x0 = xOffset(forUTF16: lo, in: line, atlas: atlas)
                let x1Base = xOffset(forUTF16: min(hi, line.utf16End), in: line, atlas: atlas)
                let extraNewlineW: Float = (hi > line.utf16End) ? 6.0 : 0.0
                let w = max(4.0, (x1Base - x0) + extraNewlineW)
                let ry = vpY + line.yPt - scrollY
                rects.append(CGRect(x: CGFloat(vpX + x0), y: CGFloat(ry), width: CGFloat(w), height: CGFloat(lineHeightPt - 1.0)))
            }
        }
        return rects
    }

    public func utf16Offset(
        at pointPt: CGPoint,
        in viewportRectPt: CGRect,
        scrollY: Float,
        atlas: CoreTextAtlas
    ) -> Int {
        guard !lines.isEmpty else { return 0 }
        let localY = Float(pointPt.y - viewportRectPt.minY) + scrollY
        let rawLineIdx = Int(floor(localY / max(1.0, lineHeightPt)))
        let lineIdx = max(0, min(lines.count - 1, rawLineIdx))
        let line = lines[lineIdx]
        let localX = Float(pointPt.x - viewportRectPt.minX)
        return utf16Offset(atXPt: localX, in: line, atlas: atlas)
    }

    private func utf16Offset(atXPt targetX: Float, in line: VisualLine, atlas: CoreTextAtlas) -> Int {
        if targetX <= 0 || line.text.isEmpty { return line.utf16Start }
        if targetX >= line.widthPt { return line.utf16End }

        var prevX: Float = 0
        var prevUTF16 = line.utf16Start
        var idx = line.text.startIndex
        while idx < line.text.endIndex {
            let nextIdx = line.text.index(after: idx)
            let prefix = String(line.text[line.text.startIndex..<nextIdx])
            let curX = Float(atlas.measureWidth(text: prefix, role: role, sizePt: fontSizePt))
            let curUTF16 = line.utf16Start + prefix.utf16.count
            if targetX < (prevX + curX) * 0.5 {
                return prevUTF16
            }
            prevX = curX
            prevUTF16 = curUTF16
            idx = nextIdx
        }
        return line.utf16End
    }

    public func utf16OffsetMovingVertically(
        from offset: Int,
        deltaLines: Int,
        preferredXPt: Float?,
        atlas: CoreTextAtlas
    ) -> (offset: Int, xPt: Float) {
        guard !lines.isEmpty else { return (0, 0) }
        let curIdx = lineIndexContaining(utf16Offset: offset)
        let curLine = lines[curIdx]
        let xPt = preferredXPt ?? xOffset(forUTF16: offset, in: curLine, atlas: atlas)
        let nextIdx = curIdx + deltaLines
        if nextIdx < 0 {
            return (0, 0)
        }
        if nextIdx >= lines.count {
            return (lines.last?.utf16End ?? 0, xPt)
        }
        let targetLine = lines[nextIdx]
        return (utf16Offset(atXPt: xPt, in: targetLine, atlas: atlas), xPt)
    }

    public func clampedScrollY(
        currentScrollY: Float,
        caretUTF16: Int,
        viewportHeightPt: Float,
        atlas: CoreTextAtlas
    ) -> Float {
        let maxScroll = max(0, totalHeightPt - viewportHeightPt)
        var s = max(0, min(maxScroll, currentScrollY))
        let line = lineContaining(utf16Offset: caretUTF16)
        let caretTop = line.yPt
        let caretBottom = line.yPt + lineHeightPt
        if caretTop < s {
            s = caretTop
        } else if caretBottom > s + viewportHeightPt {
            s = caretBottom - viewportHeightPt
        }
        return max(0, min(maxScroll, s))
    }

    /// Returns the 0-based visual line index containing UTF-16 offset `offset` (or `NSNotFound` if out of bounds).
    /// Non-final visual lines own half-open ranges `[start, end)` so soft-wrap starts round-trip cleanly;
    /// the final line includes the end-of-document insertion offset.
    public func accessibilityLineIndex(forUTF16 offset: Int, totalUTF16Length: Int) -> Int {
        let safeLen = max(0, totalUTF16Length)
        guard offset >= 0, offset <= safeLen else { return NSNotFound }
        guard !lines.isEmpty else { return 0 }
        for (i, line) in lines.enumerated() {
            let lineEndInclNewline = line.utf16End + (line.hasTrailingNewline ? 1 : 0)
            if i + 1 < lines.count {
                if offset < lineEndInclNewline {
                    return i
                }
            } else {
                return i
            }
        }
        return lines.count - 1
    }

    /// Returns the UTF-16 range (including trailing newline when present) for visual line `lineIndex`,
    /// or `NSRange(location: NSNotFound, length: 0)` if `lineIndex` is out of bounds.
    public func utf16Range(forLine lineIndex: Int) -> NSRange {
        guard lineIndex >= 0, lineIndex < lines.count else {
            return NSRange(location: NSNotFound, length: 0)
        }
        let line = lines[lineIndex]
        let end = line.utf16End + (line.hasTrailingNewline ? 1 : 0)
        return NSRange(location: line.utf16Start, length: max(0, end - line.utf16Start))
    }

    /// Computes the view-space rect (in points, top-left origin) and exact clamped first-line UTF-16 range
    /// for `NSTextInputClient.firstRect(forCharacterRange:actualRange:)`.
    public func firstLineRectAndRangePt(
        forUTF16Range range: NSRange,
        in viewportRectPt: CGRect,
        scrollY: Float,
        totalUTF16Length: Int,
        atlas: CoreTextAtlas
    ) -> (rectPt: CGRect, actualRange: NSRange) {
        let safeLen = max(0, totalUTF16Length)
        let clampedRange = TextEditorState.clampedUTF16Range(range, utf16Length: safeLen) ?? (safeLen..<safeLen)
        let lo = clampedRange.lowerBound
        let hi = clampedRange.upperBound
        let rectH = max(13.0, lineHeightPt - 2.5)
        let vpMinY = Float(viewportRectPt.minY)
        let vpMaxY = max(vpMinY, Float(viewportRectPt.maxY) - rectH)

        guard !lines.isEmpty else {
            let r = CGRect(x: viewportRectPt.minX, y: CGFloat(vpMinY + 1.0), width: 1.6, height: CGFloat(rectH))
            return (r, NSRange(location: lo, length: 0))
        }

        if lo == hi {
            let caret = caretRectPt(forUTF16: lo, in: viewportRectPt, scrollY: scrollY, atlas: atlas)
            let clampedY = max(vpMinY, min(vpMaxY, Float(caret.minY)))
            let clamped = CGRect(x: caret.minX, y: CGFloat(clampedY), width: caret.width, height: caret.height)
            return (clamped, NSRange(location: lo, length: 0))
        }

        var lineIdx = lineIndexContaining(utf16Offset: lo)
        if lineIdx + 1 < lines.count {
            let cur = lines[lineIdx]
            if lo >= cur.utf16End && !cur.hasTrailingNewline {
                lineIdx += 1
            }
        }
        let line = lines[lineIdx]
        let lineEndInclNewline = line.utf16End + (line.hasTrailingNewline ? 1 : 0)
        let segHi = max(lo, min(hi, lineEndInclNewline))
        let x0 = xOffset(forUTF16: lo, in: line, atlas: atlas)
        let x1 = xOffset(forUTF16: min(segHi, line.utf16End), in: line, atlas: atlas)
        let w = max(1.6, x1 - x0)
        let rawY = vpMinY + line.yPt - scrollY + 1.0
        let clampedY = max(vpMinY, min(vpMaxY, rawY))
        let rect = CGRect(
            x: CGFloat(Float(viewportRectPt.minX) + x0),
            y: CGFloat(clampedY),
            width: CGFloat(w),
            height: CGFloat(rectH)
        )
        return (rect, NSRange(location: lo, length: max(0, segHi - lo)))
    }
}

// MARK: - Single-Line IME Composition Helper (Secondary Search, Filter & Modal Inputs)

/// Pure AppKit-free UTF-16/grapheme-safe IME composition tracker for single-line String-backed fields
/// (Command Palette, Settings search, Find-in-Thread, App Window filter, New Session & Pair Host URL).
/// Preserves the pre-composition snapshot so cancelling a combining accent never deletes committed base text,
/// and automatically invalidates composition if the backing string is mutated out-of-band.
public struct SingleLineIMEState: Equatable, Sendable {
    /// Active IME / dead-key preedit range inside the backing string (UTF-16 code units), or `nil` when idle.
    public private(set) var markedRangeUTF16: Range<Int>? = nil
    /// Selection range relative to `markedRangeUTF16.lowerBound` while composing.
    public private(set) var markedSelectedRangeUTF16: Range<Int> = 0..<0
    /// Snapshot of the committed text before the current IME composition began.
    private var preCompositionText: String? = nil
    /// Exact UTF-16 range inside `preCompositionText` replaced by the active composition.
    private var preCompositionRangeUTF16: Range<Int>? = nil
    /// Exact string last produced by this composition state, used to detect out-of-band edits/clears.
    private var expectedTextSnapshot: String? = nil

    public init() {}

    public var hasMarkedText: Bool {
        markedRangeUTF16 != nil
    }

    /// True iff composition is active AND matches the current backing `text` (returns `false` after external edits/clears).
    public func hasMarkedText(in text: String) -> Bool {
        guard markedRangeUTF16 != nil else { return false }
        if let expected = expectedTextSnapshot, expected != text {
            return false
        }
        return true
    }

    public mutating func clear() {
        markedRangeUTF16 = nil
        markedSelectedRangeUTF16 = 0..<0
        preCompositionText = nil
        preCompositionRangeUTF16 = nil
        expectedTextSnapshot = nil
    }

    private mutating func invalidateIfStale(for text: String) {
        if let expected = expectedTextSnapshot, expected != text {
            clear()
        }
    }

    private static func stringIndex(forUTF16 offset: Int, in text: String) -> String.Index {
        let len = text.utf16.count
        let clamped = max(0, min(len, offset))
        let utf16Idx = text.utf16.index(text.utf16.startIndex, offsetBy: clamped)
        if let exact = utf16Idx.samePosition(in: text) {
            return exact
        }
        return text.rangeOfComposedCharacterSequence(at: utf16Idx).lowerBound
    }

    private static func snappedUTF16(_ offset: Int, in text: String) -> Int {
        let idx = stringIndex(forUTF16: offset, in: text)
        return text.utf16.distance(from: text.utf16.startIndex, to: idx)
    }

    private static func sanitizeSingleLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func replaceUTF16Range(_ range: Range<Int>, in source: String, with replacement: String) -> (text: String, insertedStartUTF16: Int) {
        let sIdx = stringIndex(forUTF16: range.lowerBound, in: source)
        let eIdx = stringIndex(forUTF16: range.upperBound, in: source)
        let startOff = source.utf16.distance(from: source.utf16.startIndex, to: sIdx)
        var out = source
        out.replaceSubrange(sIdx..<eIdx, with: replacement)
        return (out, startOff)
    }

    private func validMarkedRange(in text: String) -> Range<Int>? {
        guard let mr = markedRangeUTF16 else { return nil }
        if let expected = expectedTextSnapshot, expected != text { return nil }
        let len = text.utf16.count
        let lo = max(0, min(len, mr.lowerBound))
        let hi = max(lo, min(len, mr.upperBound))
        guard lo < hi else { return nil }
        return lo..<hi
    }

    public func markedNSRange(in text: String) -> NSRange {
        guard let mr = validMarkedRange(in: text) else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: mr.lowerBound, length: mr.count)
    }

    public func selectedNSRange(in text: String) -> NSRange {
        if let mr = validMarkedRange(in: text) {
            let mLen = mr.count
            let relLo = max(0, min(mLen, markedSelectedRangeUTF16.lowerBound))
            let relHi = max(relLo, min(mLen, markedSelectedRangeUTF16.upperBound))
            return NSRange(location: mr.lowerBound + relLo, length: max(0, relHi - relLo))
        }
        return NSRange(location: text.utf16.count, length: 0)
    }

    public func substring(forProposedRange range: NSRange, in text: String) -> (clamped: NSRange, string: String)? {
        guard let clamped = TextEditorState.clampedUTF16Range(range, utf16Length: text.utf16.count) else { return nil }
        let sIdx = Self.stringIndex(forUTF16: clamped.lowerBound, in: text)
        let eIdx = Self.stringIndex(forUTF16: clamped.upperBound, in: text)
        let clampedLo = text.utf16.distance(from: text.utf16.startIndex, to: sIdx)
        let clampedHi = text.utf16.distance(from: text.utf16.startIndex, to: eIdx)
        guard sIdx <= eIdx else {
            return (NSRange(location: clampedLo, length: 0), "")
        }
        return (NSRange(location: clampedLo, length: max(0, clampedHi - clampedLo)), String(text[sIdx..<eIdx]))
    }

    public mutating func setMarkedText(
        _ marked: String,
        selectedRangeUTF16: NSRange,
        replacementRangeUTF16: NSRange? = nil,
        in text: inout String,
        maxLength: Int? = nil
    ) {
        invalidateIfStale(for: text)
        let sanitized = Self.sanitizeSingleLine(marked)

        let baseText: String
        let baseRange: Range<Int>
        if let rr = replacementRangeUTF16, let clamped = TextEditorState.clampedUTF16Range(rr, utf16Length: text.utf16.count) {
            baseText = text
            let lo = Self.snappedUTF16(clamped.lowerBound, in: text)
            let hi = Self.snappedUTF16(clamped.upperBound, in: text)
            baseRange = lo..<max(lo, hi)
            preCompositionText = baseText
            preCompositionRangeUTF16 = baseRange
        } else if let snap = preCompositionText, let snapRange = preCompositionRangeUTF16 {
            baseText = snap
            baseRange = snapRange
        } else {
            let end = text.utf16.count
            baseText = text
            baseRange = end..<end
            preCompositionText = baseText
            preCompositionRangeUTF16 = baseRange
        }

        let replaced = Self.replaceUTF16Range(baseRange, in: baseText, with: sanitized)
        var nextText = replaced.text
        if let maxLength, nextText.count > maxLength {
            nextText = String(nextText.prefix(maxLength))
        }
        text = nextText

        let newLen = nextText.utf16.count
        let mStart = max(0, min(newLen, replaced.insertedStartUTF16))
        let mEnd = max(mStart, min(newLen, mStart + sanitized.utf16.count))
        if mEnd <= mStart {
            clear()
        } else {
            markedRangeUTF16 = mStart..<mEnd
            let mLen = mEnd - mStart
            let relLoc = (selectedRangeUTF16.location == NSNotFound) ? mLen : max(0, min(mLen, selectedRangeUTF16.location))
            let relLen = max(0, min(mLen - relLoc, selectedRangeUTF16.length))
            markedSelectedRangeUTF16 = relLoc..<(relLoc + relLen)
            expectedTextSnapshot = nextText
        }
    }

    public mutating func insertText(
        _ inserted: String,
        replacementRangeUTF16: NSRange? = nil,
        in text: inout String,
        maxLength: Int? = nil
    ) {
        invalidateIfStale(for: text)
        let sanitized = Self.sanitizeSingleLine(inserted)

        let baseText: String
        let baseRange: Range<Int>
        if let rr = replacementRangeUTF16, let clamped = TextEditorState.clampedUTF16Range(rr, utf16Length: text.utf16.count) {
            baseText = text
            let lo = Self.snappedUTF16(clamped.lowerBound, in: text)
            let hi = Self.snappedUTF16(clamped.upperBound, in: text)
            baseRange = lo..<max(lo, hi)
        } else if let snap = preCompositionText, let snapRange = preCompositionRangeUTF16 {
            baseText = snap
            baseRange = snapRange
        } else {
            let end = text.utf16.count
            baseText = text
            baseRange = end..<end
        }

        var nextText = Self.replaceUTF16Range(baseRange, in: baseText, with: sanitized).text
        if let maxLength, nextText.count > maxLength {
            nextText = String(nextText.prefix(maxLength))
        }
        text = nextText
        clear()
    }

    public mutating func unmarkText() {
        clear()
    }
}

// MARK: - Pure-Metal Text Editor Renderer

public enum TextEditorRenderer {
    public struct RenderResult {
        public let caretRectPt: CGRect
        public let clampedScrollY: Float
        public let layout: TextEditorLayout
    }

    @discardableResult
    public static func render(
        ctx: RenderContext,
        editor: TextEditorState,
        viewportRectPt: CGRect,
        placeholder: String,
        placeholderColor: SIMD4<Float>,
        placeholderOpacity: Float = 0.78,
        focused: Bool,
        caretBlinkVisible: Bool,
        role: FontRole = .regular,
        fontSizePt: CGFloat = 13.5,
        lineHeightPt: Float = 18.5
    ) -> RenderResult {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        let vpX = Float(viewportRectPt.minX)
        let vpY = Float(viewportRectPt.minY)
        let vpW = max(32, Float(viewportRectPt.width))
        let vpH = max(lineHeightPt, Float(viewportRectPt.height))

        let layout = TextEditorLayout.compute(
            text: editor.text,
            atlas: atlas,
            role: role,
            fontSizePt: fontSizePt,
            lineHeightPt: lineHeightPt,
            maxWidthPt: vpW
        )

        let scrollY = layout.clampedScrollY(
            currentScrollY: editor.scrollY,
            caretUTF16: editor.caretUTF16,
            viewportHeightPt: vpH,
            atlas: atlas
        )

        let clipPx = SIMD4<Float>(
            (vpX - 2) * scale,
            (vpY - 2) * scale,
            (vpW + 4) * scale,
            (vpH + 4) * scale
        )

        if editor.isEmpty {
            ctx.drawLine(
                placeholder,
                x: vpX,
                y: vpY + 1.0,
                role: role,
                sizePt: fontSizePt,
                color: placeholderColor,
                opacity: placeholderOpacity,
                clipPx: clipPx
            )
        } else {
            // 1. Soft translucent monochrome selection quads (zero opaque AppKit gray!)
            if editor.hasSelection {
                let selFill = mixColor(
                    SIMD4<Float>(1.0, 1.0, 1.0, 0.22),
                    SIMD4<Float>(0.10, 0.16, 0.28, 0.17),
                    pal.light
                )
                for sr in layout.selectionRectsPt(for: editor.selectionUTF16, in: viewportRectPt, scrollY: scrollY, atlas: atlas) {
                    if Float(sr.maxY) < vpY - 2 || Float(sr.minY) > vpY + vpH + 2 { continue }
                    ctx.addSolidRect(
                        x: Float(sr.minX),
                        y: Float(sr.minY),
                        w: Float(sr.width),
                        h: Float(sr.height),
                        radius: 3.5,
                        fill: selFill,
                        border: .zero,
                        borderWidth: 0,
                        opacity: 1.0,
                        clipPx: clipPx
                    )
                }
            }

            // 2. Crisp CoreText glyphs directly inside Metal's single compositor
            for line in layout.lines {
                let ly = vpY + line.yPt - scrollY
                if ly + lineHeightPt < vpY - 2 || ly > vpY + vpH + 2 { continue }
                if !line.text.isEmpty {
                    ctx.drawLine(
                        line.text,
                        x: vpX,
                        y: ly + 1.0,
                        role: role,
                        sizePt: fontSizePt,
                        color: pal.skyTextPrimary,
                        opacity: 0.98,
                        clipPx: clipPx
                    )
                }
            }

            // 3. Subtle IME / dead-key preedit underline
            if let mr = editor.markedRangeUTF16, mr.lowerBound < mr.upperBound {
                let underlineCol = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.55),
                    SIMD4<Float>(0.08, 0.12, 0.22, 0.52),
                    pal.light
                )
                for mrRect in layout.selectionRectsPt(for: mr, in: viewportRectPt, scrollY: scrollY, atlas: atlas) {
                    if Float(mrRect.maxY) < vpY - 2 || Float(mrRect.minY) > vpY + vpH + 2 { continue }
                    ctx.addSolidRect(
                        x: Float(mrRect.minX),
                        y: Float(mrRect.maxY) - 1.5,
                        w: Float(mrRect.width),
                        h: 1.2,
                        radius: 0.6,
                        fill: underlineCol,
                        border: .zero,
                        borderWidth: 0,
                        opacity: 1.0,
                        clipPx: clipPx
                    )
                }
            }
        }

        let caretRectPt = layout.caretRectPt(
            forUTF16: editor.caretUTF16,
            in: viewportRectPt,
            scrollY: scrollY,
            atlas: atlas
        )

        // 4. Crisp rounded monochrome caret when focused (hidden while dragging a multi-char selection)
        if focused && !editor.hasSelection && caretBlinkVisible {
            ctx.addSolidRect(
                x: Float(caretRectPt.minX),
                y: Float(caretRectPt.minY),
                w: Float(caretRectPt.width),
                h: Float(caretRectPt.height),
                radius: 0.8,
                fill: pal.skyTextPrimary,
                border: .zero,
                borderWidth: 0,
                opacity: 0.95,
                clipPx: clipPx
            )
        }

        return RenderResult(caretRectPt: caretRectPt, clampedScrollY: scrollY, layout: layout)
    }
}
