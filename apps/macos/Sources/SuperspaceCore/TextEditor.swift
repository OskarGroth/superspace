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
    case deleteToEndOfParagraph
    case yank
    case transpose
    case pageUp
    case pageDown
    case scrollToBeginningOfDocument
    case scrollToEndOfDocument
    case selectAll
    case insertNewline
    case undo
    case redo
}

/// Describes an IME composition clause span (e.g. CJK multi-clause conversion where the active clause
/// gets a thick underline and inactive clauses get thin underlines).
public struct MarkedClauseSpan: Equatable, Sendable {
    /// UTF-16 range relative to `markedRangeUTF16.lowerBound`.
    public let relativeUTF16Range: Range<Int>
    public let isActive: Bool

    public init(relativeUTF16Range: Range<Int>, isActive: Bool) {
        self.relativeUTF16Range = relativeUTF16Range
        self.isActive = isActive
    }
}

/// Pure AppKit-free UTF-16/grapheme-safe text editor state supporting macOS `NSTextInputClient` IME,
/// anchor-preserving selection, word boundaries, undo/redo coalescing, and multi-line scroll.
public struct TextEditorState: Equatable, Sendable {
    private struct Snapshot: Equatable, Sendable {
        let text: String
        let selectionUTF16: Range<Int>
        let anchorUTF16: Int
    }

    public private(set) var text: String {
        didSet {
            if text != oldValue {
                manualScrollY = false
            }
        }
    }
    /// Canonical selection range in UTF-16 code units (`0...utf16Length`), always grapheme-aligned.
    public private(set) var selectionUTF16: Range<Int> {
        didSet {
            if selectionUTF16 != oldValue {
                manualScrollY = false
            }
        }
    }
    /// Anchor offset in UTF-16 code units so Shift+arrows and pointer drags extend cleanly in either direction.
    public private(set) var selectionAnchorUTF16: Int
    /// Active IME / dead-key composition range inside `text` (UTF-16 code units), or `nil` when not composing.
    public private(set) var markedRangeUTF16: Range<Int>?
    /// Selection range relative to `markedRangeUTF16.lowerBound` during IME preedit.
    public private(set) var markedSelectedRangeUTF16: Range<Int>
    /// Optional clause spans extracted from `NSAttributedString` during multi-clause CJK composition.
    public private(set) var markedClauses: [MarkedClauseSpan] = []
    /// Sticky horizontal column (in points relative to viewport left) for multi-line Up/Down movement.
    public var preferredCaretXPt: Float?
    /// Horizontal scroll offset inside a bounded single-line viewport (in points).
    public var scrollX: Float
    /// Vertical scroll offset inside a bounded multi-line viewport (in points).
    public var scrollY: Float
    /// True after explicit pointer wheel scrolling so passive renders preserve `scrollY` instead of snapping back to the caret.
    /// Automatically resets to `false` on any text edit, selection/caret change, or navigation command.
    public var manualScrollY: Bool = false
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
    private var pushedUndoForCurrentComposition: Bool = false
    /// Emacs/Cocoa kill-ring buffer for `⌃K` (`deleteToEndOfParagraph:`) + `⌃Y` (`yank:`). Never populated when `undoDisabled`.
    private var killBuffer: String = ""
    private enum PointerDragGranularity: Equatable, Sendable {
        case character
        case word
        case paragraph
    }
    private var pointerDragGranularity: PointerDragGranularity = .character
    private var pointerDragAnchorRangeUTF16: Range<Int> = 0..<0
    /// When `true` (e.g., secure pairing credentials or transient screening probes), undo/redo history is never recorded or retained.
    public var undoDisabled: Bool = false
    /// When `true`, Emacs kill-ring capture (`⌃K`) and yank (`⌃Y`) are disabled (strictly for secure fields like `pairHostCode`).
    /// Kept independent of `undoDisabled` so screening probes with `undoDisabled = true` still execute `.yank`.
    public var killRingDisabled: Bool = false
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
        substringWithActualRange(forUTF16Range: range)?.string
    }

    /// Computes a grapheme-safe substring and its EXACT UTF-16 `actualRange` so
    /// `actualRange.length == (string as NSString).length` ALWAYS holds (even across surrogate pairs and combining marks).
    public func substringWithActualRange(forUTF16Range range: NSRange) -> (actualRange: NSRange, string: String)? {
        guard let clamped = Self.clampedUTF16Range(range, utf16Length: utf16Length) else { return nil }
        let sIdx = stringIndex(forUTF16: clamped.lowerBound)
        let eIdx: String.Index
        if clamped.upperBound <= clamped.lowerBound {
            eIdx = sIdx
        } else {
            let uEnd = text.utf16.index(text.utf16.startIndex, offsetBy: clamped.upperBound)
            if let exact = uEnd.samePosition(in: text) {
                eIdx = exact
            } else {
                // Snap end UP to the end of the enclosing grapheme cluster so a non-empty proposed range
                // inside an emoji or combining mark returns the complete cluster with exact actualRange.
                eIdx = text.rangeOfComposedCharacterSequence(at: uEnd).upperBound
            }
        }
        guard sIdx <= eIdx else {
            let loc = utf16Offset(for: sIdx)
            return (NSRange(location: loc, length: 0), "")
        }
        let str = String(text[sIdx..<eIdx])
        let actualLoc = utf16Offset(for: sIdx)
        let actualLen = utf16Offset(for: eIdx) - actualLoc
        return (NSRange(location: actualLoc, length: actualLen), str)
    }

    // MARK: - Direct Setters / Undo Management

    public mutating func setText(_ newText: String, selectEnd: Bool = true, recordUndo: Bool = false) {
        if recordUndo && newText != text {
            pushUndoSnapshot(forceNewGroup: true)
        } else if !recordUndo {
            undoStack.removeAll(keepingCapacity: false)
            redoStack.removeAll(keepingCapacity: false)
            killBuffer = ""
        }
        text = newText
        markedRangeUTF16 = nil
        markedSelectedRangeUTF16 = 0..<0
        markedClauses = []
        preCompositionText = nil
        preCompositionRangeUTF16 = nil
        pushedUndoForCurrentComposition = false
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
        pushedUndoForCurrentComposition = false
        markedClauses = []
        killBuffer = ""
        pointerDragGranularity = .character
        pointerDragAnchorRangeUTF16 = 0..<0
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

        // If committing/cancelling an active IME composition (e.g. insertText("")) restored the exact
        // pre-composition text with no net change, pop the redundant pre-composition undo snapshot.
        if wasMarked, pushedUndoForCurrentComposition, let last = undoStack.last, last.text == text {
            undoStack.removeLast()
        }

        let newCaret = snappedUTF16(startOff + normalized.utf16.count)
        selectionUTF16 = newCaret..<newCaret
        selectionAnchorUTF16 = newCaret
        markedRangeUTF16 = nil
        markedSelectedRangeUTF16 = 0..<0
        markedClauses = []
        preCompositionText = nil
        preCompositionRangeUTF16 = nil
        pushedUndoForCurrentComposition = false
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    public mutating func setMarkedText(
        _ marked: String,
        selectedRangeUTF16: NSRange,
        replacementRangeUTF16: NSRange? = nil,
        clauses: [MarkedClauseSpan] = []
    ) {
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
            baseText = text
            let lo = snappedUTF16(clamped.lowerBound)
            let hi = snappedUTF16(clamped.upperBound)
            replaceRange = lo..<max(lo, hi)
            if markedRangeUTF16 == nil && (!marked.isEmpty || !replaceRange.isEmpty) {
                pushUndoSnapshot(forceNewGroup: true)
                pushedUndoForCurrentComposition = true
            }
            preCompositionText = baseText
            preCompositionRangeUTF16 = replaceRange
        } else {
            baseText = text
            replaceRange = selectionUTF16
            if markedRangeUTF16 == nil && (!marked.isEmpty || !replaceRange.isEmpty) {
                pushUndoSnapshot(forceNewGroup: true)
                pushedUndoForCurrentComposition = true
            }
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
            markedClauses = []
            // If cancelling composition restored the exact pre-composition text, pop the redundant
            // pre-composition undo snapshot so Undo never performs a phantom no-op step.
            if pushedUndoForCurrentComposition, let last = undoStack.last, last.text == text {
                undoStack.removeLast()
            }
            pushedUndoForCurrentComposition = false
            preCompositionText = nil
            preCompositionRangeUTF16 = nil
            let pos = snappedUTF16(startOff)
            selectionUTF16 = pos..<pos
            selectionAnchorUTF16 = pos
        } else {
            let mStart = startOff
            let mEnd = mStart + markedLen
            markedRangeUTF16 = mStart..<mEnd
            markedClauses = clauses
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
        markedClauses = []
        preCompositionText = nil
        preCompositionRangeUTF16 = nil
        pushedUndoForCurrentComposition = false
        let end = snappedUTF16(mr.upperBound)
        selectionUTF16 = end..<end
        selectionAnchorUTF16 = end
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
    }

    /// Explicitly cancels active IME composition, restoring the exact pre-composition text and selection
    /// without committing provisional marked characters (popping any redundant pre-composition undo snapshot).
    public mutating func cancelMarkedText() {
        guard markedRangeUTF16 != nil else { return }
        setMarkedText("", selectedRangeUTF16: NSRange(location: 0, length: 0), replacementRangeUTF16: nil)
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
        // If there is a newline strictly between `found` and `curIdx` (so `afterNL < curIdx`),
        // stop at the start of the current line instead of jumping across blank lines/paragraphs.
        if let nlIdx = text[found..<curIdx].lastIndex(of: "\n") {
            let afterNL = text.index(after: nlIdx)
            if afterNL < curIdx {
                return utf16Offset(for: afterNL)
            }
        }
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
        markedClauses = []
        pushedUndoForCurrentComposition = false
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
            pointerDragGranularity = .paragraph
            pointerDragAnchorRangeUTF16 = selectionUTF16
        } else if clickCount == 2 {
            selectWord(atUTF16: hit.offset)
            pointerDragGranularity = .word
            pointerDragAnchorRangeUTF16 = selectionUTF16
        } else {
            pointerDragGranularity = .character
            moveCaret(to: hit.offset, modifySelection: shiftHeld, trailingAffinity: hit.trailingAffinity)
            pointerDragAnchorRangeUTF16 = selectionAnchorUTF16..<selectionAnchorUTF16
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
        switch pointerDragGranularity {
        case .character:
            moveCaret(to: hit.offset, modifySelection: true, trailingAffinity: hit.trailingAffinity)
        case .word:
            let cur = wordRangeUTF16(at: hit.offset)
            let anchor = pointerDragAnchorRangeUTF16
            let lo = min(anchor.lowerBound, cur.lowerBound)
            let hi = max(anchor.upperBound, cur.upperBound)
            selectionUTF16 = lo..<hi
            selectionAnchorUTF16 = (cur.lowerBound < anchor.lowerBound) ? hi : lo
            caretTrailingEdgeAffinity = false
            lastEditWallTime = CFAbsoluteTimeGetCurrent()
        case .paragraph:
            let cur = paragraphRangeUTF16(at: hit.offset)
            let anchor = pointerDragAnchorRangeUTF16
            let lo = min(anchor.lowerBound, cur.lowerBound)
            let hi = max(anchor.upperBound, cur.upperBound)
            selectionUTF16 = lo..<hi
            selectionAnchorUTF16 = (cur.lowerBound < anchor.lowerBound) ? hi : lo
            caretTrailingEdgeAffinity = false
            lastEditWallTime = CFAbsoluteTimeGetCurrent()
        }
        preferredCaretXPt = nil
    }

    // MARK: - Command Dispatch

    public mutating func apply(_ command: TextEditorCommand, layout: TextEditorLayout? = nil, atlas: CoreTextAtlas? = nil) {
        if command != .scrollToBeginningOfDocument && command != .scrollToEndOfDocument {
            manualScrollY = false
        }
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
            let curPara = paragraphRangeUTF16(at: caretUTF16)
            if caretUTF16 == curPara.lowerBound && caretUTF16 > 0 {
                let prev = prevGraphemeUTF16(from: caretUTF16)
                moveCaret(to: paragraphRangeUTF16(at: prev).lowerBound, modifySelection: false)
            } else {
                moveCaret(to: curPara.lowerBound, modifySelection: false)
            }

        case .moveToEndOfParagraph:
            preferredCaretXPt = nil
            let curPara = paragraphRangeUTF16(at: caretUTF16)
            if caretUTF16 == curPara.upperBound && caretUTF16 < utf16Length {
                let next = nextGraphemeUTF16(from: caretUTF16)
                moveCaret(to: paragraphRangeUTF16(at: next).upperBound, modifySelection: false)
            } else {
                moveCaret(to: curPara.upperBound, modifySelection: false)
            }

        case .moveToBeginningOfParagraphAndModifySelection:
            preferredCaretXPt = nil
            let curPara = paragraphRangeUTF16(at: caretUTF16)
            if caretUTF16 == curPara.lowerBound && caretUTF16 > 0 {
                let prev = prevGraphemeUTF16(from: caretUTF16)
                moveCaret(to: paragraphRangeUTF16(at: prev).lowerBound, modifySelection: true)
            } else {
                moveCaret(to: curPara.lowerBound, modifySelection: true)
            }

        case .moveToEndOfParagraphAndModifySelection:
            preferredCaretXPt = nil
            let curPara = paragraphRangeUTF16(at: caretUTF16)
            if caretUTF16 == curPara.upperBound && caretUTF16 < utf16Length {
                let next = nextGraphemeUTF16(from: caretUTF16)
                moveCaret(to: paragraphRangeUTF16(at: next).upperBound, modifySelection: true)
            } else {
                moveCaret(to: curPara.upperBound, modifySelection: true)
            }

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

        case .deleteToEndOfParagraph:
            if hasSelection {
                if !killRingDisabled { killBuffer = selectedText }
                deleteRange(selectionUTF16)
            } else {
                let paraEnd = paragraphRangeUTF16(at: caretUTF16).upperBound
                var end = max(caretUTF16, min(utf16Length, paraEnd))
                if end == caretUTF16 && caretUTF16 < utf16Length {
                    end = nextGraphemeUTF16(from: caretUTF16)
                }
                if end > caretUTF16 {
                    if !killRingDisabled {
                        killBuffer = substring(forUTF16Range: NSRange(location: caretUTF16, length: end - caretUTF16)) ?? ""
                    }
                    deleteRange(caretUTF16..<end)
                }
            }

        case .yank:
            guard !killRingDisabled, !killBuffer.isEmpty else { return }
            insertText(killBuffer, replacementRangeUTF16: nil)

        case .transpose:
            guard !hasSelection, text.count >= 2 else { return }
            let curIdx = stringIndex(forUTF16: caretUTF16)
            let leftIdx: String.Index
            let rightIdx: String.Index
            if curIdx == text.startIndex {
                return
            } else if curIdx == text.endIndex || text[curIdx] == "\n" {
                let prev1 = text.index(before: curIdx)
                guard prev1 > text.startIndex else { return }
                let prev2 = text.index(before: prev1)
                if text[prev2] == "\n" || text[prev1] == "\n" { return }
                leftIdx = prev2
                rightIdx = prev1
            } else {
                let prev1 = text.index(before: curIdx)
                if text[prev1] == "\n" { return }
                leftIdx = prev1
                rightIdx = curIdx
            }
            let afterRight = text.index(after: rightIdx)
            let c1 = String(text[leftIdx..<rightIdx])
            let c2 = String(text[rightIdx..<afterRight])
            pushUndoSnapshot(forceNewGroup: true)
            let leftUTF16 = utf16Offset(for: leftIdx)
            text.replaceSubrange(leftIdx..<afterRight, with: c2 + c1)
            let newCaret = snappedUTF16(leftUTF16 + (c2 + c1).utf16.count)
            selectionUTF16 = newCaret..<newCaret
            selectionAnchorUTF16 = newCaret
            preferredCaretXPt = nil
            lastEditWallTime = CFAbsoluteTimeGetCurrent()

        case .pageUp:
            if let layout, let atlas {
                let step = max(3, min(16, layout.lines.count))
                let res = layout.utf16OffsetMovingVertically(
                    from: caretUTF16,
                    deltaLines: -step,
                    preferredXPt: preferredCaretXPt,
                    trailingAffinity: caretTrailingEdgeAffinity,
                    atlas: atlas
                )
                preferredCaretXPt = res.xPt
                moveCaret(to: res.offset, modifySelection: false, trailingAffinity: res.trailingAffinity)
            } else {
                moveCaret(to: 0, modifySelection: false)
            }

        case .pageDown:
            if let layout, let atlas {
                let step = max(3, min(16, layout.lines.count))
                let res = layout.utf16OffsetMovingVertically(
                    from: caretUTF16,
                    deltaLines: step,
                    preferredXPt: preferredCaretXPt,
                    trailingAffinity: caretTrailingEdgeAffinity,
                    atlas: atlas
                )
                preferredCaretXPt = res.xPt
                moveCaret(to: res.offset, modifySelection: false, trailingAffinity: res.trailingAffinity)
            } else {
                moveCaret(to: utf16Length, modifySelection: false)
            }

        case .scrollToBeginningOfDocument:
            scrollY = 0
            scrollX = 0

        case .scrollToEndOfDocument:
            if let layout {
                scrollY = max(0, layout.totalHeightPt)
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
            markedClauses = []
            preCompositionText = nil
            preCompositionRangeUTF16 = nil
            pushedUndoForCurrentComposition = false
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
            markedClauses = []
            preCompositionText = nil
            preCompositionRangeUTF16 = nil
            pushedUndoForCurrentComposition = false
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

    /// Sanitizes newlines (`\r\n`, `\r`, `\n`) for single-line text fields while remapping UTF-16
    /// selection and optional IME marked ranges by the exact UTF-16 delta removed/replaced before each boundary.
    public static func sanitizeSingleLinePreservingRanges(
        _ string: String,
        stripNewlines: Bool = false,
        selectionUTF16: NSRange,
        markedRangeUTF16: NSRange? = nil
    ) -> (text: String, selectionUTF16: NSRange, markedRangeUTF16: NSRange?) {
        let units = Array(string.utf16)
        let totalIn = units.count
        let selStart = max(0, min(totalIn, selectionUTF16.location == NSNotFound ? totalIn : selectionUTF16.location))
        let selEnd = max(selStart, min(totalIn, selStart + max(0, selectionUTF16.length)))
        let markStart: Int? = markedRangeUTF16.flatMap { mr in
            guard mr.location != NSNotFound, mr.length > 0 else { return nil }
            return max(0, min(totalIn, mr.location))
        }
        let markEnd: Int? = {
            guard let ms = markStart, let mr = markedRangeUTF16 else { return nil }
            return max(ms, min(totalIn, ms + max(0, mr.length)))
        }()

        var outUnits: [UInt16] = []
        outUnits.reserveCapacity(totalIn)

        var newSelStart = 0
        var newSelEnd = 0
        var hasSelStart = false
        var hasSelEnd = false
        var newMarkStart = 0
        var newMarkEnd = 0
        var hasMarkStart = false
        var hasMarkEnd = false

        func recordBoundaries(atIn inPos: Int, outPos: Int) {
            if !hasSelStart && inPos >= selStart { newSelStart = outPos; hasSelStart = true }
            if !hasSelEnd && inPos >= selEnd { newSelEnd = outPos; hasSelEnd = true }
            if let ms = markStart, !hasMarkStart && inPos >= ms { newMarkStart = outPos; hasMarkStart = true }
            if let me = markEnd, !hasMarkEnd && inPos >= me { newMarkEnd = outPos; hasMarkEnd = true }
        }

        var i = 0
        while i < totalIn {
            recordBoundaries(atIn: i, outPos: outUnits.count)
            let u = units[i]
            if u == 0x000D { // '\r'
                let step = (i + 1 < totalIn && units[i + 1] == 0x000A) ? 2 : 1
                if !stripNewlines {
                    outUnits.append(0x0020) // ' '
                }
                i += step
            } else if u == 0x000A { // '\n'
                if !stripNewlines {
                    outUnits.append(0x0020) // ' '
                }
                i += 1
            } else {
                outUnits.append(u)
                i += 1
            }
        }
        recordBoundaries(atIn: totalIn, outPos: outUnits.count)

        let sanitized = String(utf16CodeUnits: outUnits, count: outUnits.count)
        let outSel = NSRange(location: newSelStart, length: max(0, newSelEnd - newSelStart))
        let outMark: NSRange? = (markStart != nil && newMarkEnd > newMarkStart)
            ? NSRange(location: newMarkStart, length: newMarkEnd - newMarkStart)
            : nil
        return (sanitized, outSel, outMark)
    }

    /// Synchronizes full platform text, UTF-16 selection, and active IME marked range (e.g. from iOS
    /// `UITextView`) so live CJK / dead-key / dictation compositions render visibly in Metal.
    public mutating func syncFromPlatformTextWithMarkedRange(
        _ nextText: String,
        selectedRangeUTF16: NSRange,
        markedRangeUTF16 nextMarked: NSRange?,
        recordUndo: Bool = false
    ) {
        if recordUndo && nextMarked == nil && nextText != text {
            pushUndoSnapshot(forceNewGroup: false)
        }
        text = nextText
        let len = text.utf16.count
        let rawLo = selectedRangeUTF16.location == NSNotFound ? len : max(0, min(len, selectedRangeUTF16.location))
        let rawHi = max(rawLo, min(len, rawLo + max(0, selectedRangeUTF16.length)))
        let lo = snappedUTF16(rawLo)
        let hi = snappedUTF16(rawHi)
        selectionUTF16 = lo..<max(lo, hi)
        selectionAnchorUTF16 = lo

        if let mr = nextMarked, mr.location != NSNotFound, mr.length > 0 {
            let mLo = snappedUTF16(max(0, min(len, mr.location)))
            let mHi = snappedUTF16(max(mLo, min(len, mr.location + mr.length)))
            if mHi > mLo {
                markedRangeUTF16 = mLo..<mHi
                let relLo = max(0, min(mHi - mLo, lo - mLo))
                let relHi = max(relLo, min(mHi - mLo, max(lo, hi) - mLo))
                markedSelectedRangeUTF16 = relLo..<relHi
                markedClauses = []
            } else {
                markedRangeUTF16 = nil
                markedSelectedRangeUTF16 = 0..<0
                markedClauses = []
            }
        } else {
            markedRangeUTF16 = nil
            markedSelectedRangeUTF16 = 0..<0
            markedClauses = []
            preCompositionText = nil
            preCompositionRangeUTF16 = nil
            pushedUndoForCurrentComposition = false
        }
        preferredCaretXPt = nil
        lastEditWallTime = CFAbsoluteTimeGetCurrent()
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
        maxLength: Int? = nil,
        clauses: [MarkedClauseSpan] = []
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
        setMarkedText(sanitized, selectedRangeUTF16: selectedRangeUTF16, replacementRangeUTF16: replacementRangeUTF16, clauses: clauses)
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
    public mutating func applySingleLine(_ command: TextEditorCommand, maxLength: Int? = nil) {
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
        case .yank:
            guard !killRingDisabled, !killBuffer.isEmpty else { return }
            insertSingleLineText(killBuffer, replacementRangeUTF16: nil, maxLength: maxLength)
        default:
            apply(command)
            if let maxLength, text.count > maxLength {
                clampToMaxCharacters(maxLength)
            }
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
            pointerDragGranularity = .paragraph
            pointerDragAnchorRangeUTF16 = selectionUTF16
        } else if clickCount == 2 {
            selectWord(atUTF16: off)
            pointerDragGranularity = .word
            pointerDragAnchorRangeUTF16 = selectionUTF16
        } else {
            pointerDragGranularity = .character
            moveCaret(to: off, modifySelection: shiftHeld)
            pointerDragAnchorRangeUTF16 = selectionAnchorUTF16..<selectionAnchorUTF16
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
        switch pointerDragGranularity {
        case .character:
            moveCaret(to: off, modifySelection: true)
        case .word:
            let cur = wordRangeUTF16(at: off)
            let anchor = pointerDragAnchorRangeUTF16
            let lo = min(anchor.lowerBound, cur.lowerBound)
            let hi = max(anchor.upperBound, cur.upperBound)
            selectionUTF16 = lo..<hi
            selectionAnchorUTF16 = (cur.lowerBound < anchor.lowerBound) ? hi : lo
            lastEditWallTime = CFAbsoluteTimeGetCurrent()
        case .paragraph:
            selectionUTF16 = 0..<utf16Length
            selectionAnchorUTF16 = 0
            lastEditWallTime = CFAbsoluteTimeGetCurrent()
        }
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
        let visLo = min(rawX0, rawX1)
        let visHi = max(rawX0, rawX1)
        let scroll = CGFloat(scrollX)
        let maxW = max(2.0, textRectPt.width)
        let x0 = max(0, min(maxW - 1.6, visLo - scroll))
        let x1 = max(x0, min(maxW, visHi - scroll))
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
    case settingsNewProfileName
    case findInThread
    case appWindowFilter
    case documentReviewNote
    case newSessionFolderSearch
    case newSessionPrompt
    case pairHostURL
    case pairHostCode
    case goalObjective
    case goalCheckCommand
    case workQuickCapture
    case routinePrompt
    case routineSchedule
    case routineCheckCommand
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
    public let layout: TextEditorLayout?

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
        scrollY: Float = 0,
        layout: TextEditorLayout? = nil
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
        self.layout = layout
    }
}

// MARK: - Multi-Line Soft-Wrapping Layout & Exact Hit-Testing

public struct TextEditorLayout: Equatable, Sendable {
    public struct VisualLine: Equatable, Sendable {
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

            // O(N) CoreText CTTypesetter soft-wrap with zero prefix lineCache pollution
            let wrapped = atlas.wrapEditorParagraph(
                paraStr,
                role: role,
                sizePt: fontSizePt,
                maxWidthPt: CGFloat(clampedW)
            )
            var lineStartUTF16 = startUTF16
            for (i, seg) in wrapped.enumerated() {
                let segEndUTF16 = lineStartUTF16 + seg.utf16Length
                let isLastInPara = (i == wrapped.count - 1)
                visualLines.append(VisualLine(
                    text: seg.text,
                    utf16Start: lineStartUTF16,
                    utf16End: segEndUTF16,
                    hasTrailingNewline: isLastInPara && hasNewline,
                    yPt: y,
                    widthPt: seg.widthPt
                ))
                y += lineHeightPt
                lineStartUTF16 = segEndUTF16
            }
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
        let lineUTF16Len = line.text.utf16.count
        guard lineUTF16Len > 0 else { return 0 }
        let relUTF16 = max(0, min(lineUTF16Len, offset - line.utf16Start))
        let uIdx = line.text.utf16.index(line.text.utf16.startIndex, offsetBy: relUTF16)
        let sIdx = uIdx.samePosition(in: line.text) ?? line.text.rangeOfComposedCharacterSequence(at: uIdx).lowerBound
        let snappedRel = line.text.utf16.distance(from: line.text.utf16.startIndex, to: sIdx)
        return Float(atlas.xOffset(in: line.text, atUTF16Index: snappedRel, role: role, sizePt: fontSizePt))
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
                let hiClamped = min(hi, line.utf16End)
                let x0 = xOffset(forUTF16: lo, in: line, atlas: atlas)
                let x1Base = xOffset(forUTF16: hiClamped, in: line, atlas: atlas)
                let leftX: Float
                let rightX: Float
                if lo == line.utf16Start && hiClamped == line.utf16End && line.widthPt > 0 {
                    leftX = 0
                    rightX = line.widthPt
                } else {
                    leftX = min(x0, x1Base)
                    rightX = max(x0, x1Base)
                }
                let extraNewlineW: Float = (hi > line.utf16End) ? 6.0 : 0.0
                let w = max(4.0, (rightX - leftX) + extraNewlineW)
                let ry = vpY + line.yPt - scrollY
                rects.append(CGRect(x: CGFloat(vpX + leftX), y: CGFloat(ry), width: CGFloat(w), height: CGFloat(lineHeightPt - 1.0)))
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
        guard pointPt.x.isFinite && pointPt.y.isFinite
                && viewportRectPt.minX.isFinite && viewportRectPt.minY.isFinite
                && scrollY.isFinite else {
            return (lines[0].utf16Start, false)
        }
        let localY = Double(pointPt.y - viewportRectPt.minY) + Double(scrollY)
        let lineH = Double(max(1.0, lineHeightPt))
        let maxIdx = Double(lines.count - 1)
        let clampedDouble = min(maxIdx, max(0.0, floor(localY / lineH)))
        let lineIdx = Int(clampedDouble)
        let line = lines[lineIdx]
        let localX = Float(pointPt.x - viewportRectPt.minX)
        let off = utf16Offset(atXPt: localX, in: line, atlas: atlas)
        let isSoftWrapEnd = (off == line.utf16End) && !line.hasTrailingNewline && lineIdx < lines.count - 1
        return (off, isSoftWrapEnd)
    }

    private func utf16Offset(atXPt targetX: Float, in line: VisualLine, atlas: CoreTextAtlas) -> Int {
        guard !line.text.isEmpty, targetX.isFinite else { return line.utf16Start }
        let rawRel = atlas.characterIndex(in: line.text, atXPt: CGFloat(targetX), role: role, sizePt: fontSizePt)
        let clampedRel = max(0, min(line.text.utf16.count, rawRel))
        let uIdx = line.text.utf16.index(line.text.utf16.startIndex, offsetBy: clampedRel)
        let sIdx = uIdx.samePosition(in: line.text) ?? line.text.rangeOfComposedCharacterSequence(at: uIdx).lowerBound
        let snappedRel = line.text.utf16.distance(from: line.text.utf16.startIndex, to: sIdx)
        return line.utf16Start + snappedRel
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
        let rawX0 = xOffset(forUTF16: lo, in: line, atlas: atlas)
        let rawX1 = xOffset(forUTF16: min(segHi, line.utf16End), in: line, atlas: atlas)
        let x0 = min(rawX0, rawX1)
        let x1 = max(rawX0, rawX1)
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

        let scrollY: Float
        if editor.manualScrollY {
            let maxScroll = max(0, layout.totalHeightPt - vpH)
            scrollY = max(0, min(maxScroll, editor.scrollY))
        } else {
            scrollY = layout.clampedScrollY(
                currentScrollY: editor.scrollY,
                caretUTF16: editor.caretUTF16,
                viewportHeightPt: vpH,
                atlas: atlas,
                preferPreviousLineAtBoundary: editor.caretTrailingEdgeAffinity
            )
        }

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

            // 3. Subtle IME / dead-key preedit underline (with multi-clause active/inactive distinction)
            if let mr = editor.markedRangeUTF16, mr.lowerBound < mr.upperBound {
                let activeCol = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.90),
                    SIMD4<Float>(0.08, 0.12, 0.22, 0.86),
                    pal.light
                )
                let inactiveCol = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.45),
                    SIMD4<Float>(0.08, 0.12, 0.22, 0.42),
                    pal.light
                )
                let spans: [(range: Range<Int>, isActive: Bool)] = {
                    if !editor.markedClauses.isEmpty {
                        return editor.markedClauses.compactMap { clause in
                            let lo = max(mr.lowerBound, min(mr.upperBound, mr.lowerBound + clause.relativeUTF16Range.lowerBound))
                            let hi = max(lo, min(mr.upperBound, mr.lowerBound + clause.relativeUTF16Range.upperBound))
                            guard lo < hi else { return nil }
                            return (lo..<hi, clause.isActive)
                        }
                    }
                    return [(mr, false)]
                }()
                for span in spans {
                    let thickH: Float = span.isActive ? 2.0 : 1.1
                    let col = span.isActive ? activeCol : inactiveCol
                    for mrRect in layout.selectionRectsPt(for: span.range, in: viewportRectPt, scrollY: scrollY, atlas: atlas) {
                        if Float(mrRect.maxY) < vpY - 2 || Float(mrRect.minY) > vpY + vpH + 2 { continue }
                        ctx.addSolidRect(
                            x: Float(mrRect.minX),
                            y: Float(mrRect.maxY) - (span.isActive ? 2.0 : 1.4),
                            w: Float(mrRect.width),
                            h: thickH,
                            radius: thickH * 0.5,
                            fill: col,
                            border: .zero,
                            borderWidth: 0,
                            opacity: 1.0,
                            clipPx: clipPx
                        )
                    }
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
                let rawX0 = Float(atlas.xOffset(in: editor.text, atUTF16Index: editor.selectionUTF16.lowerBound, role: role, sizePt: fontSizePt)) - scrollX
                let rawX1 = Float(atlas.xOffset(in: editor.text, atUTF16Index: editor.selectionUTF16.upperBound, role: role, sizePt: fontSizePt)) - scrollX
                let clampedX0 = max(0, min(vpW, min(rawX0, rawX1)))
                let clampedX1 = max(clampedX0, min(vpW, max(rawX0, rawX1)))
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

            // 3. IME marked-text underline (with multi-clause active/inactive distinction)
            if let mr = editor.markedRangeUTF16, mr.lowerBound < mr.upperBound {
                let activeCol = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.90),
                    SIMD4<Float>(0.08, 0.12, 0.22, 0.86),
                    pal.light
                )
                let inactiveCol = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.48),
                    SIMD4<Float>(0.08, 0.12, 0.22, 0.44),
                    pal.light
                )
                let spans: [(range: Range<Int>, isActive: Bool)] = {
                    if !editor.markedClauses.isEmpty {
                        return editor.markedClauses.compactMap { clause in
                            let lo = max(mr.lowerBound, min(mr.upperBound, mr.lowerBound + clause.relativeUTF16Range.lowerBound))
                            let hi = max(lo, min(mr.upperBound, mr.lowerBound + clause.relativeUTF16Range.upperBound))
                            guard lo < hi else { return nil }
                            return (lo..<hi, clause.isActive)
                        }
                    }
                    return [(mr, false)]
                }()
                for span in spans {
                    let rawMx0 = Float(atlas.xOffset(in: editor.text, atUTF16Index: span.range.lowerBound, role: role, sizePt: fontSizePt)) - scrollX
                    let rawMx1 = Float(atlas.xOffset(in: editor.text, atUTF16Index: span.range.upperBound, role: role, sizePt: fontSizePt)) - scrollX
                    let c0 = max(0, min(vpW, min(rawMx0, rawMx1)))
                    let c1 = max(c0, min(vpW, max(rawMx0, rawMx1)))
                    if c1 > c0 + 0.5 {
                        let thickH: Float = span.isActive ? 2.0 : 1.1
                        ctx.addSolidRect(
                            x: vpX + c0,
                            y: caretY + caretH - (span.isActive ? 1.5 : 1.0),
                            w: c1 - c0,
                            h: thickH,
                            radius: thickH * 0.5,
                            fill: span.isActive ? activeCol : inactiveCol,
                            border: .zero,
                            borderWidth: 0,
                            opacity: 1.0,
                            clipPx: clipPx
                        )
                    }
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
