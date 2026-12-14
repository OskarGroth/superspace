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
public struct TextEditorState: Equatable, Sendable {
    private struct Snapshot: Equatable, Sendable {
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
    /// Horizontal scroll offset inside a bounded single-line viewport (in points).
    public var scrollX: Float
    /// Vertical scroll offset inside a bounded multi-line viewport (in points).
    public var scrollY: Float
    /// Wall-clock timestamp of last edit/cursor movement (resets caret blink to solid).
    public var lastEditWallTime: TimeInterval

    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var lastCoalescedInsertTime: TimeInterval = 0
    private var lastCoalescedWasWordChar: Bool = false
    private let maxUndoDepth: Int = 128
    /// Pre-composition snapshot so cancelling a combining dead-key accent never deletes committed base text.
    private var preCompositionText: String? = nil
    private var preCompositionRangeUTF16: Range<Int>? = nil
    /// When `true` (e.g., secure pairing credentials), undo/redo history is never recorded or retained.
    public var undoDisabled: Bool = false
    /// Visual caret affinity at soft-wrap boundaries: when `true`, an offset equal to line `i`'s `utf16End`
    /// (which equals line `i+1`'s `utf16Start`) renders and moves vertically on line `i` (trailing edge).
    public var caretTrailingEdgeAffinity: Bool = false

    public init(text: String = "") {
        self.text = text
        let len = text.utf16.count
        self.selectionUTF16 = len..<len
        self.selectionAnchorUTF16 = len
        self.markedRangeUTF16 = nil
        self.markedSelectedRangeUTF16 = 0..<0
        self.preferredCaretXPt = nil
        self.scrollX = 0
        self.scrollY = 0
        self.lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public static func == (lhs: TextEditorState, rhs: TextEditorState) -> Bool {
        lhs.text == rhs.text
            && lhs.selectionUTF16 == rhs.selectionUTF16
            && lhs.selectionAnchorUTF16 == rhs.selectionAnchorUTF16
            && lhs.markedRangeUTF16 == rhs.markedRangeUTF16
            && lhs.markedSelectedRangeUTF16 == rhs.markedSelectedRangeUTF16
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
        preCompositionText = nil
        preCompositionRangeUTF16 = nil
        let pos = selectEnd ? text.utf16.count : 0
        selectionUTF16 = pos..<pos
        selectionAnchorUTF16 = pos
        preferredCaretXPt = nil
        if text.isEmpty {
            scrollX = 0
            scrollY = 0
        }
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public mutating func clear() {
        setText("", selectEnd: true, recordUndo: false)
    }

    /// Discards undo and redo history without altering current text or selection.
    public mutating func clearUndoHistory() {
        undoStack.removeAll(keepingCapacity: false)
        redoStack.removeAll(keepingCapacity: false)
        lastCoalescedInsertTime = 0
        lastCoalescedWasWordChar = false
    }

    /// Replaces text and discards all undo/redo history (used on session/host switches so prior
    /// session drafts or pinned repository code can never be recovered across sessions via Undo).
    public mutating func reset(text newText: String = "") {
        undoStack.removeAll(keepingCapacity: false)
        redoStack.removeAll(keepingCapacity: false)
        lastCoalescedInsertTime = 0
        lastCoalescedWasWordChar = false
        preCompositionText = nil
        preCompositionRangeUTF16 = nil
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
        caretTrailingEdgeAffinity = false
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    private mutating func pushUndoSnapshot(forceNewGroup: Bool, isWordCharInsert: Bool = false) {
        if undoDisabled {
            undoStack.removeAll(keepingCapacity: false)
            redoStack.removeAll(keepingCapacity: false)
            return
        }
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
        if let rr = replacementRangeUTF16, let clamped = Self.clampedUTF16Range(rr, utf16Length: utf16Length) {
            let lo = snappedUTF16(clamped.lowerBound)
            let hi = snappedUTF16(clamped.upperBound)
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
        let wasMarked = markedRangeUTF16 != nil

        let baseText: String
        let replaceRange: Range<Int>
        let explicitCoversMarked: Bool = {
            guard wasMarked, let rr = replacementRangeUTF16, let mr = markedRangeUTF16,
                  let clamped = Self.clampedUTF16Range(rr, utf16Length: utf16Length) else {
                return false
            }
            return clamped == mr
        }()
        if (replacementRangeUTF16 == nil || explicitCoversMarked),
           wasMarked,
           let snapText = preCompositionText,
           let snapRange = preCompositionRangeUTF16 {
            baseText = snapText
            let snapLen = snapText.utf16.count
            let lo = snappedUTF16(max(0, min(snapLen, snapRange.lowerBound)), in: snapText)
            let hi = snappedUTF16(max(lo, min(snapLen, snapRange.upperBound)), in: snapText)
            replaceRange = lo..<hi
        } else if let rr = replacementRangeUTF16, let clamped = Self.clampedUTF16Range(rr, utf16Length: utf16Length) {
            baseText = text
            let lo = snappedUTF16(clamped.lowerBound)
            let hi = snappedUTF16(clamped.upperBound)
            replaceRange = lo..<max(lo, hi)
        } else {
            baseText = text
            replaceRange = normalizedReplacementRange(nil)
        }

        let isSingleWordChar: Bool = {
            guard !wasMarked, replaceRange.isEmpty, normalized.count == 1, let ch = normalized.first else { return false }
            return !ch.isWhitespace && !ch.isNewline
        }()
        if !wasMarked {
            pushUndoSnapshot(forceNewGroup: !isSingleWordChar, isWordCharInsert: isSingleWordChar)
        }

        var nextText = baseText
        let sIdx = stringIndex(forUTF16: replaceRange.lowerBound, in: baseText)
        let eIdx = stringIndex(forUTF16: replaceRange.upperBound, in: baseText)
        let startOff = utf16Offset(for: sIdx, in: baseText)
        nextText.replaceSubrange(sIdx..<eIdx, with: normalized)
        text = nextText

        let newCaret = snappedUTF16(startOff + normalized.utf16.count)
        selectionUTF16 = newCaret..<newCaret
        selectionAnchorUTF16 = newCaret
        markedRangeUTF16 = nil
        markedSelectedRangeUTF16 = 0..<0
        preCompositionText = nil
        preCompositionRangeUTF16 = nil
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public mutating func setMarkedText(_ marked: String, selectedRangeUTF16: NSRange, replacementRangeUTF16: NSRange? = nil) {
        let baseText: String
        let replaceRange: Range<Int>
        let explicitCoversMarked: Bool = {
            guard let rr = replacementRangeUTF16, let mr = markedRangeUTF16,
                  let clamped = Self.clampedUTF16Range(rr, utf16Length: utf16Length) else {
                return false
            }
            return clamped == mr
        }()
        if (replacementRangeUTF16 == nil || explicitCoversMarked),
           markedRangeUTF16 != nil,
           let snapText = preCompositionText,
           let snapRange = preCompositionRangeUTF16 {
            baseText = snapText
            let snapLen = snapText.utf16.count
            let lo = snappedUTF16(max(0, min(snapLen, snapRange.lowerBound)), in: snapText)
            let hi = snappedUTF16(max(lo, min(snapLen, snapRange.upperBound)), in: snapText)
            replaceRange = lo..<hi
        } else if let rr = replacementRangeUTF16, let clamped = Self.clampedUTF16Range(rr, utf16Length: utf16Length) {
            if markedRangeUTF16 == nil {
                pushUndoSnapshot(forceNewGroup: true)
            }
            baseText = text
            let lo = snappedUTF16(clamped.lowerBound)
            let hi = snappedUTF16(clamped.upperBound)
            replaceRange = lo..<max(lo, hi)
            preCompositionText = baseText
            preCompositionRangeUTF16 = replaceRange
        } else {
            if markedRangeUTF16 == nil {
                pushUndoSnapshot(forceNewGroup: true)
            }
            baseText = text
            replaceRange = selectionUTF16
            preCompositionText = baseText
            preCompositionRangeUTF16 = replaceRange
        }

        var nextText = baseText
        let sIdx = stringIndex(forUTF16: replaceRange.lowerBound, in: baseText)
        let eIdx = stringIndex(forUTF16: replaceRange.upperBound, in: baseText)
        let startOff = utf16Offset(for: sIdx, in: baseText)
        nextText.replaceSubrange(sIdx..<eIdx, with: marked)
        text = nextText

        let markedLen = marked.utf16.count
        if markedLen == 0 {
            markedRangeUTF16 = nil
            markedSelectedRangeUTF16 = 0..<0
            preCompositionText = nil
            preCompositionRangeUTF16 = nil
            let pos = snappedUTF16(startOff)
            selectionUTF16 = pos..<pos
            selectionAnchorUTF16 = pos
        } else {
            let mStart = startOff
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
        preCompositionText = nil
        preCompositionRangeUTF16 = nil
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

    private mutating func moveCaret(to target: Int, modifySelection: Bool, trailingAffinity: Bool = false) {
        let clamped = snappedUTF16(target)
        caretTrailingEdgeAffinity = trailingAffinity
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
        // Re-snap to grapheme boundary AFTER deletion in case adjacent scalars merged into a new grapheme (e.g. regional indicators 🇸 + 🇪 -> 🇸🇪)
        let safeCaret = snappedUTF16(lo)
        selectionUTF16 = safeCaret..<safeCaret
        selectionAnchorUTF16 = safeCaret
        caretTrailingEdgeAffinity = false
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
        let hit = layout.utf16OffsetWithAffinity(at: pointPt, in: viewportRectPt, scrollY: scrollY, atlas: atlas)
        if clickCount >= 3 {
            selectParagraph(atUTF16: hit.offset)
        } else if clickCount == 2 {
            selectWord(atUTF16: hit.offset)
        } else {
            moveCaret(to: hit.offset, modifySelection: shiftHeld, trailingAffinity: hit.trailingAffinity)
            preferredCaretXPt = nil
        }
    }

    public mutating func handlePointerDrag(
        to pointPt: CGPoint,
        in viewportRectPt: CGRect,
        layout: TextEditorLayout,
        atlas: CoreTextAtlas
    ) {
        let hit = layout.utf16OffsetWithAffinity(at: pointPt, in: viewportRectPt, scrollY: scrollY, atlas: atlas)
        moveCaret(to: hit.offset, modifySelection: true, trailingAffinity: hit.trailingAffinity)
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
                let res = layout.utf16OffsetMovingVertically(
                    from: targetHead,
                    deltaLines: -1,
                    preferredXPt: preferredCaretXPt,
                    trailingAffinity: caretTrailingEdgeAffinity,
                    atlas: atlas
                )
                preferredCaretXPt = res.xPt
                moveCaret(to: res.offset, modifySelection: modify, trailingAffinity: res.trailingAffinity)
            } else {
                moveCaret(to: 0, modifySelection: modify)
            }

        case .moveDown, .moveDownAndModifySelection:
            let modify = (command == .moveDownAndModifySelection)
            if let layout, let atlas {
                let targetHead = (!modify && hasSelection) ? selectionUTF16.upperBound : caretUTF16
                let res = layout.utf16OffsetMovingVertically(
                    from: targetHead,
                    deltaLines: 1,
                    preferredXPt: preferredCaretXPt,
                    trailingAffinity: caretTrailingEdgeAffinity,
                    atlas: atlas
                )
                preferredCaretXPt = res.xPt
                moveCaret(to: res.offset, modifySelection: modify, trailingAffinity: res.trailingAffinity)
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
                let line = layout.lineContaining(utf16Offset: caretUTF16, preferPreviousLineAtBoundary: caretTrailingEdgeAffinity)
                moveCaret(to: line.utf16Start, modifySelection: modify, trailingAffinity: false)
            } else {
                moveCaret(to: paragraphRangeUTF16(at: caretUTF16).lowerBound, modifySelection: modify, trailingAffinity: false)
            }

        case .moveToEndOfLine, .moveToEndOfLineAndModifySelection:
            preferredCaretXPt = nil
            let modify = (command == .moveToEndOfLineAndModifySelection)
            if let layout {
                let lineIdx = layout.lineIndexContaining(utf16Offset: caretUTF16, preferPreviousLineAtBoundary: caretTrailingEdgeAffinity)
                let line = layout.lines[lineIdx]
                let isSoftWrapBoundary = !line.hasTrailingNewline && lineIdx < layout.lines.count - 1
                moveCaret(to: line.utf16End, modifySelection: modify, trailingAffinity: isSoftWrapBoundary)
            } else {
                moveCaret(to: paragraphRangeUTF16(at: caretUTF16).upperBound, modifySelection: modify, trailingAffinity: false)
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
                let rawStart = layout?.lineContaining(
                    utf16Offset: caretUTF16,
                    preferPreviousLineAtBoundary: caretTrailingEdgeAffinity
                ).utf16Start ?? paragraphRangeUTF16(at: caretUTF16).lowerBound
                let start = max(0, min(caretUTF16, rawStart))
                deleteRange(start..<caretUTF16)
            }

        case .deleteToEndOfLine:
            if hasSelection {
                deleteRange(selectionUTF16)
            } else {
                let rawEnd = layout?.lineContaining(
                    utf16Offset: caretUTF16,
                    preferPreviousLineAtBoundary: caretTrailingEdgeAffinity
                ).utf16End ?? paragraphRangeUTF16(at: caretUTF16).upperBound
                let end = max(caretUTF16, min(utf16Length, rawEnd))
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
            guard !undoDisabled, let prev = undoStack.popLast() else { return }
            let cur = Snapshot(text: text, selectionUTF16: selectionUTF16, anchorUTF16: selectionAnchorUTF16)
            redoStack.append(cur)
            text = prev.text
            selectionUTF16 = prev.selectionUTF16
            selectionAnchorUTF16 = prev.anchorUTF16
            markedRangeUTF16 = nil
            markedSelectedRangeUTF16 = 0..<0
            preCompositionText = nil
            preCompositionRangeUTF16 = nil
            preferredCaretXPt = nil
            lastCoalescedWasWordChar = false
            lastEditWallTime = CFAbsoluteTimeGetCurrent()

        case .redo:
            guard !undoDisabled, let next = redoStack.popLast() else { return }
            let cur = Snapshot(text: text, selectionUTF16: selectionUTF16, anchorUTF16: selectionAnchorUTF16)
            undoStack.append(cur)
            text = next.text
            selectionUTF16 = next.selectionUTF16
            selectionAnchorUTF16 = next.anchorUTF16
            markedRangeUTF16 = nil
            markedSelectedRangeUTF16 = 0..<0
            preCompositionText = nil
            preCompositionRangeUTF16 = nil
            preferredCaretXPt = nil
            lastCoalescedWasWordChar = false
            lastEditWallTime = CFAbsoluteTimeGetCurrent()
        }
    }

    // MARK: - Single-Line Editing, Pointer Hit-Testing & Horizontal Scroll

    public static func sanitizeSingleLine(_ string: String, stripNewlines: Bool = false) -> String {
        let rep = stripNewlines ? "" : " "
        return string
            .replacingOccurrences(of: "\r\n", with: rep)
            .replacingOccurrences(of: "\r", with: rep)
            .replacingOccurrences(of: "\n", with: rep)
    }

    /// Inserts single-line text at the current selection or replacement range, sanitizing newlines
    /// and enforcing an optional character `maxLength` while keeping caret/selection grapheme-safe.
    public mutating func insertSingleLineText(
        _ inserted: String,
        replacementRangeUTF16: NSRange? = nil,
        maxLength: Int? = nil,
        stripNewlines: Bool = false
    ) {
        var sanitized = Self.sanitizeSingleLine(inserted, stripNewlines: stripNewlines)
        if let maxLength {
            let replaceRange = normalizedReplacementRange(replacementRangeUTF16)
            let sIdx = stringIndex(forUTF16: replaceRange.lowerBound)
            let eIdx = stringIndex(forUTF16: replaceRange.upperBound)
            let keptChars = text[text.startIndex..<sIdx].count + text[eIdx..<text.endIndex].count
            let allowed = max(0, maxLength - keptChars)
            if sanitized.count > allowed {
                sanitized = String(sanitized.prefix(allowed))
            }
            if sanitized.isEmpty && replaceRange.isEmpty && !hasMarkedText {
                return
            }
        }
        insertText(sanitized, replacementRangeUTF16: replacementRangeUTF16)
        if let maxLength, text.count > maxLength {
            clampToMaxCharacters(maxLength)
        }
    }

    /// Updates IME preedit marked text for a single-line field (sanitizing newlines and optional `maxLength`).
    public mutating func setSingleLineMarkedText(
        _ marked: String,
        selectedRangeUTF16: NSRange,
        replacementRangeUTF16: NSRange? = nil,
        maxLength: Int? = nil
    ) {
        var sanitized = Self.sanitizeSingleLine(marked)
        if let maxLength {
            let replaceRange = normalizedReplacementRange(replacementRangeUTF16)
            let sIdx = stringIndex(forUTF16: replaceRange.lowerBound)
            let eIdx = stringIndex(forUTF16: replaceRange.upperBound)
            let keptChars = text[text.startIndex..<sIdx].count + text[eIdx..<text.endIndex].count
            let allowed = max(0, maxLength - keptChars)
            if sanitized.count > allowed {
                sanitized = String(sanitized.prefix(allowed))
            }
        }
        setMarkedText(sanitized, selectedRangeUTF16: selectedRangeUTF16, replacementRangeUTF16: replacementRangeUTF16)
        if let maxLength, text.count > maxLength {
            clampToMaxCharacters(maxLength)
        }
    }

    private mutating func clampToMaxCharacters(_ maxLength: Int) {
        guard maxLength >= 0, text.count > maxLength else { return }
        text = String(text.prefix(maxLength))
        let len = text.utf16.count
        let lo = snappedUTF16(min(len, selectionUTF16.lowerBound))
        let hi = snappedUTF16(min(len, selectionUTF16.upperBound))
        selectionUTF16 = lo..<max(lo, hi)
        selectionAnchorUTF16 = snappedUTF16(min(len, selectionAnchorUTF16))
        if let mr = markedRangeUTF16 {
            let mLo = snappedUTF16(min(len, mr.lowerBound))
            let mHi = snappedUTF16(min(len, mr.upperBound))
            markedRangeUTF16 = (mLo < mHi) ? (mLo..<mHi) : nil
        }
    }

    /// Applies a `TextEditorCommand` with single-line semantics (no newlines; Up/Down jump to start/end of line).
    public mutating func applySingleLine(_ command: TextEditorCommand) {
        switch command {
        case .insertNewline:
            return
        case .moveUp:
            apply(.moveToBeginningOfLine)
        case .moveDown:
            apply(.moveToEndOfLine)
        case .moveUpAndModifySelection:
            apply(.moveToBeginningOfLineAndModifySelection)
        case .moveDownAndModifySelection:
            apply(.moveToEndOfLineAndModifySelection)
        default:
            apply(command)
        }
    }

    /// Computes horizontal scroll offset (in points) that keeps the active caret visible inside `viewportWidthPt`.
    public func singleLineClampedScrollX(
        viewportWidthPt: Float,
        role: FontRole,
        fontSizePt: CGFloat,
        atlas: CoreTextAtlas
    ) -> Float {
        let vpW = max(16.0, viewportWidthPt)
        guard !text.isEmpty else { return 0 }
        let fullW = Float(atlas.measureWidth(text: text, role: role, sizePt: fontSizePt))
        let maxScroll = max(0, fullW - (vpW - 4.0))
        if maxScroll <= 0.5 { return 0 }
        let caretX = Float(atlas.xOffset(in: text, atUTF16Index: caretUTF16, role: role, sizePt: fontSizePt))
        var s = max(0, min(maxScroll, scrollX))
        if caretX - s < 2.0 {
            s = max(0, caretX - 2.0)
        } else if caretX - s > vpW - 4.0 {
            s = caretX - (vpW - 4.0)
        }
        return max(0, min(maxScroll, s))
    }

    public mutating func handleSingleLinePointerDown(
        at pointPt: CGPoint,
        in textRectPt: CGRect,
        scrollX: Float,
        role: FontRole,
        fontSizePt: CGFloat,
        clickCount: Int,
        shiftHeld: Bool,
        atlas: CoreTextAtlas
    ) {
        unmarkText()
        let localX = (pointPt.x - textRectPt.minX) + CGFloat(scrollX)
        let rawOff = atlas.characterIndex(in: text, atXPt: localX, role: role, sizePt: fontSizePt)
        let off = snappedUTF16(rawOff)
        if clickCount >= 3 {
            apply(.selectAll)
        } else if clickCount == 2 {
            selectWord(atUTF16: off)
        } else {
            moveCaret(to: off, modifySelection: shiftHeld)
            preferredCaretXPt = nil
        }
    }

    public mutating func handleSingleLinePointerDrag(
        to pointPt: CGPoint,
        in textRectPt: CGRect,
        scrollX: Float,
        role: FontRole,
        fontSizePt: CGFloat,
        atlas: CoreTextAtlas
    ) {
        let localX = (pointPt.x - textRectPt.minX) + CGFloat(scrollX)
        let rawOff = atlas.characterIndex(in: text, atXPt: localX, role: role, sizePt: fontSizePt)
        let off = snappedUTF16(rawOff)
        moveCaret(to: off, modifySelection: true)
        preferredCaretXPt = nil
    }

    /// Computes exact view-space rect (in points, top-left origin) for `NSTextInputClient.firstRect(forCharacterRange:)`
    /// and `AXBoundsForRange` on a horizontally scrolled single-line text field.
    public static func singleLineFirstRectPt(
        text: String,
        forUTF16Range range: NSRange,
        in textRectPt: CGRect,
        scrollX: Float,
        role: FontRole,
        fontSizePt: CGFloat,
        atlas: CoreTextAtlas
    ) -> (rectPt: CGRect, actualRange: NSRange) {
        let utf16Len = text.utf16.count
        let clamped = TextEditorState.clampedUTF16Range(range, utf16Length: utf16Len) ?? (utf16Len..<utf16Len)
        let rawX0 = atlas.xOffset(in: text, atUTF16Index: clamped.lowerBound, role: role, sizePt: fontSizePt)
        let rawX1 = atlas.xOffset(in: text, atUTF16Index: clamped.upperBound, role: role, sizePt: fontSizePt)
        let scroll = CGFloat(scrollX)
        let maxW = max(2.0, textRectPt.width)
        let x0 = max(0, min(maxW - 1.6, rawX0 - scroll))
        let x1 = max(x0, min(maxW, rawX1 - scroll))
        let w = max(1.6, x1 - x0)
        let rect = CGRect(
            x: textRectPt.minX + x0,
            y: textRectPt.minY,
            width: w,
            height: max(14, textRectPt.height)
        )
        return (rect, NSRange(location: clamped.lowerBound, length: clamped.count))
    }
}

// MARK: - Secondary Text Field Identity & Rendered Geometry Registry

/// Stable identifier for every secondary text input in Superspace (excluding the main multi-line Composer).
public enum SecondaryTextFieldID: String, Hashable, CaseIterable, Sendable {
    case commandPaletteQuery
    case commandPaletteSubAction
    case settingsSearch
    case findInThread
    case appWindowFilter
    case documentReviewNote
    case newSessionFolderSearch
    case newSessionPrompt
    case pairHostURL
    case pairHostCode
}

public enum SecondaryTextFieldKind: String, Equatable, Sendable {
    case standard
    case search
    case secure
}

/// Exact rendered geometry & typography snapshot for a visible secondary text field, shared cleanly by
/// pointer hit-testing/drag-selection, `NSTextInputClient` IME candidate anchoring, keyboard focus rings,
/// and the `NSAccessibility` (`AXTextField` / `AXSecureTextField`) bridge.
public struct RenderedSecondaryTextField: Equatable, Sendable {
    public let id: SecondaryTextFieldID
    public let kind: SecondaryTextFieldKind
    public let title: String
    public let placeholder: String
    public let frameRectPt: CGRect
    public let textRectPt: CGRect
    public let caretRectPt: CGRect
    public let role: FontRole
    public let fontSizePt: CGFloat
    public let lineHeightPt: Float
    public let isMultiline: Bool
    public let scrollX: Float
    public let scrollY: Float

    public init(
        id: SecondaryTextFieldID,
        kind: SecondaryTextFieldKind,
        title: String,
        placeholder: String,
        frameRectPt: CGRect,
        textRectPt: CGRect,
        caretRectPt: CGRect,
        role: FontRole,
        fontSizePt: CGFloat,
        lineHeightPt: Float = 18.0,
        isMultiline: Bool = false,
        scrollX: Float = 0,
        scrollY: Float = 0
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.placeholder = placeholder
        self.frameRectPt = frameRectPt
        self.textRectPt = textRectPt
        self.caretRectPt = caretRectPt
        self.role = role
        self.fontSizePt = fontSizePt
        self.lineHeightPt = lineHeightPt
        self.isMultiline = isMultiline
        self.scrollX = scrollX
        self.scrollY = scrollY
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

    public func lineIndexContaining(utf16Offset offset: Int, preferPreviousLineAtBoundary: Bool = false) -> Int {
        guard !lines.isEmpty else { return 0 }
        for (i, line) in lines.enumerated() {
            if offset < line.utf16End {
                return i
            }
            if offset == line.utf16End {
                // Hard-newline lines and the final line own their end offset;
                // soft-wrapped non-final lines use half-open `[start, end)` ownership by default
                // unless visual trailing-edge affinity explicitly anchors the caret at line `i`'s end (End / click past EOL / vertical move).
                if line.hasTrailingNewline || i == lines.count - 1 || preferPreviousLineAtBoundary {
                    return i
                }
                continue
            }
        }
        return lines.count - 1
    }

    public func lineContaining(utf16Offset offset: Int, preferPreviousLineAtBoundary: Bool = false) -> VisualLine {
        lines[lineIndexContaining(utf16Offset: offset, preferPreviousLineAtBoundary: preferPreviousLineAtBoundary)]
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
        atlas: CoreTextAtlas,
        preferPreviousLineAtBoundary: Bool = false
    ) -> CGRect {
        let line = lineContaining(utf16Offset: offset, preferPreviousLineAtBoundary: preferPreviousLineAtBoundary)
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
        utf16OffsetWithAffinity(at: pointPt, in: viewportRectPt, scrollY: scrollY, atlas: atlas).offset
    }

    public func utf16OffsetWithAffinity(
        at pointPt: CGPoint,
        in viewportRectPt: CGRect,
        scrollY: Float,
        atlas: CoreTextAtlas
    ) -> (offset: Int, trailingAffinity: Bool) {
        guard !lines.isEmpty else { return (0, false) }
        let localY = Float(pointPt.y - viewportRectPt.minY) + scrollY
        let rawLineIdx = Int(floor(localY / max(1.0, lineHeightPt)))
        let lineIdx = max(0, min(lines.count - 1, rawLineIdx))
        let line = lines[lineIdx]
        let localX = Float(pointPt.x - viewportRectPt.minX)
        let off = utf16Offset(atXPt: localX, in: line, atlas: atlas)
        let isSoftWrapEnd = (off == line.utf16End) && !line.hasTrailingNewline && lineIdx < lines.count - 1
        return (off, isSoftWrapEnd)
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
        trailingAffinity: Bool = false,
        atlas: CoreTextAtlas
    ) -> (offset: Int, xPt: Float, trailingAffinity: Bool) {
        guard !lines.isEmpty else { return (0, 0, false) }
        let curIdx = lineIndexContaining(utf16Offset: offset, preferPreviousLineAtBoundary: trailingAffinity)
        let curLine = lines[curIdx]
        let xPt = preferredXPt ?? xOffset(forUTF16: offset, in: curLine, atlas: atlas)
        let nextIdx = curIdx + deltaLines
        if nextIdx < 0 {
            return (0, 0, false)
        }
        if nextIdx >= lines.count {
            return (lines.last?.utf16End ?? 0, xPt, false)
        }
        let targetLine = lines[nextIdx]
        let targetOff = utf16Offset(atXPt: xPt, in: targetLine, atlas: atlas)
        let targetTrailing = (targetOff == targetLine.utf16End) && !targetLine.hasTrailingNewline && nextIdx < lines.count - 1
        return (targetOff, xPt, targetTrailing)
    }

    public func clampedScrollY(
        currentScrollY: Float,
        caretUTF16: Int,
        viewportHeightPt: Float,
        atlas: CoreTextAtlas,
        preferPreviousLineAtBoundary: Bool = false
    ) -> Float {
        let maxScroll = max(0, totalHeightPt - viewportHeightPt)
        var s = max(0, min(maxScroll, currentScrollY))
        let line = lineContaining(utf16Offset: caretUTF16, preferPreviousLineAtBoundary: preferPreviousLineAtBoundary)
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
        atlas: CoreTextAtlas,
        preferPreviousLineAtBoundary: Bool = false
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
            let caret = caretRectPt(
                forUTF16: lo,
                in: viewportRectPt,
                scrollY: scrollY,
                atlas: atlas,
                preferPreviousLineAtBoundary: preferPreviousLineAtBoundary
            )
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

    public struct SingleLineRenderResult {
        public let caretRectPt: CGRect
        public let clampedScrollX: Float
    }

    /// Intersects two pixel clip rects; returns `nil` when both clips are active and disjoint
    /// (preventing zero-width/zero-height clip rects from being interpreted as unclipped by Metal shaders).
    private static func intersectClipPx(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float>? {
        if b.z <= 0 || b.w <= 0 { return a }
        if a.z <= 0 || a.w <= 0 { return b }
        let x0 = max(a.x, b.x)
        let y0 = max(a.y, b.y)
        let x1 = min(a.x + a.z, b.x + b.z)
        let y1 = min(a.y + a.w, b.y + b.w)
        let w = x1 - x0
        let h = y1 - y0
        guard w > 0.5 && h > 0.5 else { return nil }
        return SIMD4<Float>(x0, y0, w, h)
    }

    @discardableResult
    public static func render(
        ctx: RenderContext,
        editor: TextEditorState,
        viewportRectPt: CGRect,
        placeholder: String,
        placeholderColor: SIMD4<Float>,
        placeholderOpacity: Float = 0.78,
        textColor: SIMD4<Float>? = nil,
        textOpacity: Float = 0.98,
        focused: Bool,
        caretBlinkVisible: Bool,
        role: FontRole = .regular,
        fontSizePt: CGFloat = 13.5,
        lineHeightPt: Float = 18.5,
        outerClipPx: SIMD4<Float> = .zero,
        precomputedLayout: TextEditorLayout? = nil
    ) -> RenderResult {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let resolvedTextColor = textColor ?? pal.skyTextPrimary

        let vpX = Float(viewportRectPt.minX)
        let vpY = Float(viewportRectPt.minY)
        let vpW = max(32, Float(viewportRectPt.width))
        let vpH = max(lineHeightPt, Float(viewportRectPt.height))

        let layout = precomputedLayout ?? TextEditorLayout.compute(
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
            atlas: atlas,
            preferPreviousLineAtBoundary: editor.caretTrailingEdgeAffinity
        )

        let rawClipPx = SIMD4<Float>(
            (vpX - 2) * scale,
            (vpY - 2) * scale,
            (vpW + 4) * scale,
            (vpH + 4) * scale
        )
        guard let clipPx = intersectClipPx(rawClipPx, outerClipPx) else {
            return RenderResult(caretRectPt: .zero, clampedScrollY: scrollY, layout: layout)
        }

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
                        color: resolvedTextColor,
                        opacity: textOpacity,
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
            atlas: atlas,
            preferPreviousLineAtBoundary: editor.caretTrailingEdgeAffinity
        )

        // 4. Crisp rounded monochrome caret when focused (hidden while dragging a multi-char selection)
        if focused && !editor.hasSelection && caretBlinkVisible {
            ctx.addSolidRect(
                x: Float(caretRectPt.minX),
                y: Float(caretRectPt.minY),
                w: Float(caretRectPt.width),
                h: Float(caretRectPt.height),
                radius: 0.8,
                fill: resolvedTextColor,
                border: .zero,
                borderWidth: 0,
                opacity: min(0.95, textOpacity),
                clipPx: clipPx
            )
        }

        return RenderResult(caretRectPt: caretRectPt, clampedScrollY: scrollY, layout: layout)
    }

    /// Renders a real single-line `TextEditorState` with horizontal scroll tracking, translucent
    /// monochrome selection quad, IME marked-text underline, and crisp blinking caret.
    @discardableResult
    public static func renderSingleLine(
        ctx: RenderContext,
        editor: TextEditorState,
        textRectPt: CGRect,
        placeholder: String,
        placeholderColor: SIMD4<Float>,
        placeholderOpacity: Float = 0.72,
        textColor: SIMD4<Float>? = nil,
        textOpacity: Float = 0.96,
        focused: Bool,
        caretBlinkVisible: Bool,
        role: FontRole = .regular,
        fontSizePt: CGFloat = 12.2,
        outerClipPx: SIMD4<Float> = .zero
    ) -> SingleLineRenderResult {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let resolvedTextColor = textColor ?? pal.skyTextPrimary

        let vpX = Float(textRectPt.minX)
        let vpY = Float(textRectPt.minY)
        let vpW = max(16, Float(textRectPt.width))
        let vpH = max(14, Float(textRectPt.height))

        let scrollX = editor.singleLineClampedScrollX(
            viewportWidthPt: vpW,
            role: role,
            fontSizePt: fontSizePt,
            atlas: atlas
        )

        let rawClipPx = SIMD4<Float>(
            (vpX - 2) * scale,
            (vpY - 2) * scale,
            (vpW + 4) * scale,
            (vpH + 4) * scale
        )
        guard let clipPx = intersectClipPx(rawClipPx, outerClipPx) else {
            return SingleLineRenderResult(caretRectPt: .zero, clampedScrollX: scrollX)
        }
        let glyphH = Float(fontSizePt) * 1.18
        let textY = vpY + (vpH - glyphH) * 0.5
        let caretH = max(13.0, min(vpH - 2.0, glyphH + 1.5))
        let caretY = vpY + (vpH - caretH) * 0.5

        if editor.isEmpty {
            let fittedPlaceholder = atlas.truncateSingleLine(
                text: placeholder,
                role: role,
                sizePt: fontSizePt,
                maxWidthPt: CGFloat(max(12, vpW - 2))
            )
            ctx.drawLine(
                fittedPlaceholder,
                x: vpX + (focused ? 2.0 : 0.0),
                y: textY,
                role: role,
                sizePt: fontSizePt,
                color: placeholderColor,
                opacity: placeholderOpacity,
                clipPx: clipPx
            )
        } else {
            // 1. Selection highlight
            if editor.hasSelection {
                let selFill = mixColor(
                    SIMD4<Float>(1.0, 1.0, 1.0, 0.22),
                    SIMD4<Float>(0.10, 0.16, 0.28, 0.17),
                    pal.light
                )
                let x0 = Float(atlas.xOffset(in: editor.text, atUTF16Index: editor.selectionUTF16.lowerBound, role: role, sizePt: fontSizePt)) - scrollX
                let x1 = Float(atlas.xOffset(in: editor.text, atUTF16Index: editor.selectionUTF16.upperBound, role: role, sizePt: fontSizePt)) - scrollX
                let clampedX0 = max(0, min(vpW, x0))
                let clampedX1 = max(clampedX0, min(vpW, x1))
                let selW = max(3.0, clampedX1 - clampedX0)
                ctx.addSolidRect(
                    x: vpX + clampedX0,
                    y: caretY - 0.5,
                    w: selW,
                    h: caretH + 1.0,
                    radius: 3.5,
                    fill: selFill,
                    border: .zero,
                    borderWidth: 0,
                    opacity: 1.0,
                    clipPx: clipPx
                )
            }

            // 2. Full text shifted smoothly by `-scrollX` (clipped cleanly to viewport)
            ctx.drawLine(
                editor.text,
                x: vpX - scrollX,
                y: textY,
                role: role,
                sizePt: fontSizePt,
                color: resolvedTextColor,
                opacity: textOpacity,
                clipPx: clipPx
            )

            // 3. IME marked-text underline
            if let mr = editor.markedRangeUTF16, mr.lowerBound < mr.upperBound {
                let underlineCol = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.58),
                    SIMD4<Float>(0.08, 0.12, 0.22, 0.54),
                    pal.light
                )
                let mx0 = Float(atlas.xOffset(in: editor.text, atUTF16Index: mr.lowerBound, role: role, sizePt: fontSizePt)) - scrollX
                let mx1 = Float(atlas.xOffset(in: editor.text, atUTF16Index: mr.upperBound, role: role, sizePt: fontSizePt)) - scrollX
                let c0 = max(0, min(vpW, mx0))
                let c1 = max(c0, min(vpW, mx1))
                if c1 > c0 + 0.5 {
                    ctx.addSolidRect(
                        x: vpX + c0,
                        y: caretY + caretH - 1.0,
                        w: c1 - c0,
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

        let rawCaretX = editor.isEmpty
            ? Float(0)
            : Float(atlas.xOffset(in: editor.text, atUTF16Index: editor.caretUTF16, role: role, sizePt: fontSizePt)) - scrollX
        let caretX = vpX + max(0, min(vpW - 1.6, rawCaretX))
        let caretRectPt = CGRect(x: CGFloat(caretX), y: CGFloat(caretY), width: 1.5, height: CGFloat(caretH))

        if focused && !editor.hasSelection && caretBlinkVisible {
            ctx.addSolidRect(
                x: caretX,
                y: caretY,
                w: 1.5,
                h: caretH,
                radius: 0.75,
                fill: resolvedTextColor,
                border: .zero,
                borderWidth: 0,
                opacity: min(0.95, textOpacity),
                clipPx: clipPx
            )
        }

        return SingleLineRenderResult(caretRectPt: caretRectPt, clampedScrollX: scrollX)
    }
}
