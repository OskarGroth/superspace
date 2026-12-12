import Foundation
import CoreGraphics

public struct SelectableLineKey: Hashable, Equatable {
    public let surface: String
    public let blockId: String
    public let lineOrdinal: Int

    public init(surface: String, blockId: String, lineOrdinal: Int) {
        self.surface = surface
        self.blockId = blockId
        self.lineOrdinal = lineOrdinal
    }
}

public struct SelectableLine {
    public let id: Int
    public let surface: String
    public let blockId: String
    public let lineOrdinal: Int
    public let text: String
    public let rectPt: CGRect
    public let role: FontRole
    public let sizePt: CGFloat

    public init(id: Int, surface: String, blockId: String, lineOrdinal: Int, text: String, rectPt: CGRect, role: FontRole, sizePt: CGFloat) {
        self.id = id
        self.surface = surface
        self.blockId = blockId
        self.lineOrdinal = lineOrdinal
        self.text = text
        self.rectPt = rectPt
        self.role = role
        self.sizePt = sizePt
    }

    public var key: SelectableLineKey {
        SelectableLineKey(surface: surface, blockId: blockId, lineOrdinal: lineOrdinal)
    }
}

public struct SelectionAnchor: Equatable {
    public var surface: String
    public var blockId: String
    public var lineOrdinal: Int
    public var utf16Offset: Int

    public init(surface: String, blockId: String, lineOrdinal: Int, utf16Offset: Int) {
        self.surface = surface
        self.blockId = blockId
        self.lineOrdinal = lineOrdinal
        self.utf16Offset = utf16Offset
    }

    public var key: SelectableLineKey {
        SelectableLineKey(surface: surface, blockId: blockId, lineOrdinal: lineOrdinal)
    }
}

public struct SearchMatch: Equatable {
    public let lineIndex: Int
    public let utf16Start: Int
    public let utf16Length: Int
    public let rectPt: CGRect

    public init(lineIndex: Int, utf16Start: Int, utf16Length: Int, rectPt: CGRect) {
        self.lineIndex = lineIndex
        self.utf16Start = utf16Start
        self.utf16Length = utf16Length
        self.rectPt = rectPt
    }
}

/// Full-document search match across an entire untruncated thread (including off-screen entries
/// and lines beyond visual preview caps). `range` is always a valid index range into `snippet`.
public struct DocumentSearchMatch: Equatable, Sendable {
    public let entryId: String
    public let blockIndex: Int
    public let snippet: String
    public let range: Range<String.Index>
    public let withinBlockFraction: Float

    public init(
        entryId: String,
        blockIndex: Int,
        snippet: String,
        range: Range<String.Index>,
        withinBlockFraction: Float = 0
    ) {
        self.entryId = entryId
        self.blockIndex = blockIndex
        self.snippet = snippet
        self.range = range
        self.withinBlockFraction = max(0, min(1, withinBlockFraction))
    }
}

/// Native cross-block text selection & ⌘F find-in-thread controller for Metal surfaces.
public final class NativeTextSelectionController {
    public var lines: [SelectableLine] = []
    private var keyToLineIndex: [SelectableLineKey: Int] = [:]
    private var nextOrdinalByBlock: [String: Int] = [:]
    public weak var chatVirtualizer: ChatVirtualizer?
    public var anchor: SelectionAnchor?
    public var focus: SelectionAnchor?
    public var isDragging: Bool = false
    public var activeSurface: String?
    public private(set) var selectionSessionId: String?
    public private(set) var selectionLayoutEpoch: UInt64 = 0

    public var searchOpen: Bool = false
    public var searchQuery: String = ""
    public var searchMatches: [SearchMatch] = []
    public var activeSearchMatchIndex: Int = 0
    public var documentSearchMatches: [DocumentSearchMatch] = []
    public var activeDocumentSearchMatchIndex: Int = 0

    public init() {}

    public var hasSelection: Bool {
        guard let a = anchor, let f = focus else { return false }
        return a != f
    }

    public var activeSearchMatch: SearchMatch? {
        guard !searchMatches.isEmpty,
              activeSearchMatchIndex >= 0,
              activeSearchMatchIndex < searchMatches.count else {
            return nil
        }
        return searchMatches[activeSearchMatchIndex]
    }

    public var activeDocumentSearchMatch: DocumentSearchMatch? {
        guard !documentSearchMatches.isEmpty,
              activeDocumentSearchMatchIndex >= 0,
              activeDocumentSearchMatchIndex < documentSearchMatches.count else {
            return nil
        }
        return documentSearchMatches[activeDocumentSearchMatchIndex]
    }

    public func beginFrame() {
        lines.removeAll(keepingCapacity: true)
        keyToLineIndex.removeAll(keepingCapacity: true)
        nextOrdinalByBlock.removeAll(keepingCapacity: true)
    }

    @discardableResult
    public func registerLine(
        surface: String,
        blockId: String,
        lineOrdinal: Int? = nil,
        text: String,
        rectPt: CGRect,
        role: FontRole,
        sizePt: CGFloat
    ) -> Int {
        let index = lines.count
        let resolvedOrdinal: Int
        if let explicit = lineOrdinal {
            resolvedOrdinal = explicit
        } else {
            let blockKey = "\(surface)\u{1F}\(blockId)"
            let next = nextOrdinalByBlock[blockKey] ?? 0
            nextOrdinalByBlock[blockKey] = next + 1
            resolvedOrdinal = next
        }
        let line = SelectableLine(
            id: index,
            surface: surface,
            blockId: blockId,
            lineOrdinal: resolvedOrdinal,
            text: text,
            rectPt: rectPt,
            role: role,
            sizePt: sizePt
        )
        lines.append(line)
        keyToLineIndex[line.key] = index
        return index
    }

    public func registerLine(_ line: SelectableLine) {
        let index = lines.count
        lines.append(line)
        keyToLineIndex[line.key] = index
    }

    /// Starts a selection at `pt`. Single-click sets caret/clears selection; double-click selects the word under cursor; triple-click selects the full line.
    public func beginSelection(at pt: CGPoint, clickCount: Int, atlas: CoreTextAtlas) -> Bool {
        guard let lineIdx = hitTestLine(at: pt) else {
            clearSelection()
            return false
        }

        let line = lines[lineIdx]
        let localX = pt.x - line.rectPt.minX
        let offset = atlas.characterIndex(in: line.text, atXPt: localX, role: line.role, sizePt: line.sizePt)
        activeSurface = line.surface
        if line.surface == "chat", let virt = chatVirtualizer {
            selectionSessionId = virt.currentSessionId
            selectionLayoutEpoch = virt.layoutEpoch
        } else {
            selectionSessionId = nil
            selectionLayoutEpoch = 0
        }

        if clickCount >= 3 {
            let utf16Len = (line.text as NSString).length
            anchor = SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: 0)
            focus = SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: utf16Len)
            isDragging = false
        } else if clickCount == 2 {
            let word = Self.wordRange(in: line.text, aroundUTF16: offset)
            anchor = SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: word.start)
            focus = SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: word.end)
            isDragging = false
        } else {
            let caret = SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: offset)
            anchor = caret
            focus = caret
            isDragging = true
        }
        return true
    }

    /// Smoothly updates drag selection across lines & blocks within the active surface.
    public func updateSelection(at pt: CGPoint, atlas: CoreTextAtlas) {
        guard isDragging, let surface = activeSurface, anchor != nil else { return }
        guard let target = hitTestOrNearestLine(at: pt, inSurface: surface, atlas: atlas) else { return }
        focus = target
    }

    public func endSelection() {
        isDragging = false
    }

    public func clearSelection() {
        anchor = nil
        focus = nil
        isDragging = false
        activeSurface = nil
        selectionSessionId = nil
        selectionLayoutEpoch = 0
    }

    /// Returns the selectable line directly under (or within small vertical forgiveness of) `pt`.
    public func line(at pt: CGPoint) -> SelectableLine? {
        guard let idx = hitTestLine(at: pt), idx < lines.count else { return nil }
        return lines[idx]
    }

    public func selectAll(
        inSurface surface: String,
        activeSessionId: String? = nil,
        isChatVisible: Bool = true
    ) {
        if surface == "chat" {
            guard isChatVisible else {
                clearSelection()
                return
            }
            if let virt = chatVirtualizer {
                if let expectedSid = activeSessionId, virt.currentSessionId != expectedSid {
                    clearSelection()
                    return
                }
                if let bounds = virt.fullThreadSelectionBounds() {
                    activeSurface = surface
                    selectionSessionId = virt.currentSessionId
                    selectionLayoutEpoch = virt.layoutEpoch
                    anchor = bounds.start
                    focus = bounds.end
                    isDragging = false
                    return
                }
            }
        }
        var firstIdx: Int?
        var lastIdx: Int?
        for (idx, line) in lines.enumerated() where line.surface == surface {
            if firstIdx == nil { firstIdx = idx }
            lastIdx = idx
        }
        guard let startIdx = firstIdx, let endIdx = lastIdx else {
            clearSelection()
            return
        }
        let firstLine = lines[startIdx]
        let lastLine = lines[endIdx]
        let endLen = (lastLine.text as NSString).length
        activeSurface = surface
        selectionSessionId = (surface == "chat") ? chatVirtualizer?.currentSessionId : nil
        selectionLayoutEpoch = (surface == "chat") ? (chatVirtualizer?.layoutEpoch ?? 0) : 0
        anchor = SelectionAnchor(surface: firstLine.surface, blockId: firstLine.blockId, lineOrdinal: firstLine.lineOrdinal, utf16Offset: 0)
        focus = SelectionAnchor(surface: lastLine.surface, blockId: lastLine.blockId, lineOrdinal: lastLine.lineOrdinal, utf16Offset: endLen)
        isDragging = false
    }

    private func isChatSelectionValid(_ virtualizer: ChatVirtualizer) -> Bool {
        if let boundSid = selectionSessionId, boundSid != virtualizer.currentSessionId {
            return false
        }
        if selectionLayoutEpoch != 0 && selectionLayoutEpoch != virtualizer.layoutEpoch {
            return false
        }
        return true
    }

    /// Concatenates selected text slices across lines/blocks separated by `\n`.
    /// When selecting in `"chat"` and either endpoint has scrolled off-screen, resolves the full
    /// spanned range directly against `chatVirtualizer` (returning `""` if invalidated by session
    /// switch, reflow, collapse, or live-tail commit).
    public func selectedText() -> String {
        guard let a = anchor, let f = focus, a != f else { return "" }
        if a.surface == "chat", let virtualizer = chatVirtualizer {
            guard isChatSelectionValid(virtualizer) else { return "" }
            if keyToLineIndex[a.key] == nil || keyToLineIndex[f.key] == nil {
                guard virtualizer.anchorExists(a), virtualizer.anchorExists(f) else { return "" }
                return virtualizer.extractSelectedText(from: a, to: f)
            }
        }
        guard let (startLine, startOff, endLine, endOff) = resolvedOrderedSelection(forSurface: a.surface), !lines.isEmpty else { return "" }
        guard startLine <= endLine else { return "" }

        var parts: [String] = []
        parts.reserveCapacity(endLine - startLine + 1)

        for i in startLine...endLine {
            let line = lines[i]
            if let surface = activeSurface, line.surface != surface { continue }
            let nsText = line.text as NSString
            let len = nsText.length
            let lo = (i == startLine) ? max(0, min(len, startOff)) : 0
            let hi = (i == endLine) ? max(0, min(len, endOff)) : len
            if hi >= lo {
                parts.append(nsText.substring(with: NSRange(location: lo, length: hi - lo)))
            }
        }
        return parts.joined(separator: "\n")
    }

    /// Returns exact highlight rects in points for Metal to draw behind selected text.
    /// Optional `previewDragPointPt` computes a pure read-only focus preview without mutating `focus`.
    public func selectionRects(
        forSurface surface: String,
        atlas: CoreTextAtlas,
        previewDragPointPt: CGPoint? = nil
    ) -> [CGRect] {
        let effectiveFocus: SelectionAnchor?
        if let dragPt = previewDragPointPt, isDragging, activeSurface == surface {
            effectiveFocus = hitTestOrNearestLine(at: dragPt, inSurface: surface, atlas: atlas) ?? focus
        } else {
            effectiveFocus = focus
        }
        guard let (startLine, startOff, endLine, endOff) = resolvedOrderedSelection(forSurface: surface, focusOverride: effectiveFocus), !lines.isEmpty else { return [] }
        if let active = activeSurface, active != surface { return [] }
        guard startLine <= endLine else { return [] }

        var rects: [CGRect] = []
        rects.reserveCapacity(endLine - startLine + 1)

        for i in startLine...endLine {
            let line = lines[i]
            guard line.surface == surface else { continue }
            let len = (line.text as NSString).length
            let lo = (i == startLine) ? max(0, min(len, startOff)) : 0
            let hi = (i == endLine) ? max(0, min(len, endOff)) : len

            if hi > lo {
                let x0 = atlas.xOffset(in: line.text, atUTF16Index: lo, role: line.role, sizePt: line.sizePt)
                let x1 = atlas.xOffset(in: line.text, atUTF16Index: hi, role: line.role, sizePt: line.sizePt)
                rects.append(CGRect(
                    x: line.rectPt.minX + x0,
                    y: line.rectPt.minY,
                    width: max(1, x1 - x0),
                    height: line.rectPt.height
                ))
            } else if i > startLine && i < endLine && len == 0 {
                // Visual indicator for empty blank lines spanned inside a multi-line selection
                rects.append(CGRect(
                    x: line.rectPt.minX,
                    y: line.rectPt.minY,
                    width: 6,
                    height: line.rectPt.height
                ))
            }
        }
        return rects
    }

    /// Runs case-insensitive search across all registered lines in `"chat"` and `"diff"` and computes exact highlight rects.
    public func recomputeSearchMatches(atlas: CoreTextAtlas) {
        searchMatches.removeAll(keepingCapacity: true)
        guard !searchQuery.isEmpty else {
            activeSearchMatchIndex = 0
            return
        }

        for (idx, line) in lines.enumerated() {
            guard line.surface == "chat" || line.surface == "diff" else { continue }
            let nsText = line.text as NSString
            let textLen = nsText.length
            guard textLen > 0 else { continue }

            var searchRange = NSRange(location: 0, length: textLen)
            while searchRange.location < textLen {
                let found = nsText.range(of: searchQuery, options: [.caseInsensitive], range: searchRange)
                if found.location == NSNotFound || found.length == 0 { break }

                let x0 = atlas.xOffset(in: line.text, atUTF16Index: found.location, role: line.role, sizePt: line.sizePt)
                let x1 = atlas.xOffset(in: line.text, atUTF16Index: found.location + found.length, role: line.role, sizePt: line.sizePt)
                let matchRect = CGRect(
                    x: line.rectPt.minX + x0,
                    y: line.rectPt.minY,
                    width: max(1, x1 - x0),
                    height: line.rectPt.height
                )
                searchMatches.append(SearchMatch(
                    lineIndex: idx,
                    utf16Start: found.location,
                    utf16Length: found.length,
                    rectPt: matchRect
                ))

                let nextLoc = found.location + found.length
                if nextLoc >= textLen { break }
                searchRange = NSRange(location: nextLoc, length: textLen - nextLoc)
            }
        }

        if searchMatches.isEmpty {
            activeSearchMatchIndex = 0
        } else if activeSearchMatchIndex < 0 || activeSearchMatchIndex >= searchMatches.count {
            activeSearchMatchIndex = 0
        }
    }

    public func nextSearchMatch() {
        guard !searchMatches.isEmpty else {
            activeSearchMatchIndex = 0
            return
        }
        activeSearchMatchIndex = (activeSearchMatchIndex + 1) % searchMatches.count
    }

    public func prevSearchMatch() {
        guard !searchMatches.isEmpty else {
            activeSearchMatchIndex = 0
            return
        }
        activeSearchMatchIndex = (activeSearchMatchIndex - 1 + searchMatches.count) % searchMatches.count
    }

    /// Searches the entire untruncated thread (`entries`) case-insensitively across all entries and
    /// parsed blocks (including off-screen messages and full code blocks beyond visible viewport lines).
    @discardableResult
    public func searchDocument(query: String, entries: [ChatEntry]) -> [DocumentSearchMatch] {
        guard !query.isEmpty else {
            documentSearchMatches.removeAll(keepingCapacity: true)
            activeDocumentSearchMatchIndex = 0
            return []
        }

        var matches: [DocumentSearchMatch] = []
        let contextChars = 48

        for entry in entries {
            let blocks = Self.searchableBlocks(for: entry)
            for block in blocks {
                let blockText = block.text
                guard !blockText.isEmpty else { continue }
                let totalLines: Int = block.isCodeBlock
                    ? max(1, blockText.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 })
                    : 1
                let totalUtf8Length = max(1, blockText.utf8.count)
                var lineCursor = blockText.startIndex
                var matchedLineIndex = 0
                var searchStart = blockText.startIndex
                let end = blockText.endIndex

                while searchStart < end,
                      let found = blockText.range(of: query, options: [.caseInsensitive], range: searchStart..<end) {
                    if found.isEmpty { break }

                    let withinFraction: Float
                    if block.isCodeBlock {
                        for byte in blockText[lineCursor..<found.lowerBound].utf8 where byte == UInt8(ascii: "\n") {
                            matchedLineIndex += 1
                        }
                        lineCursor = found.lowerBound
                        withinFraction = Float(matchedLineIndex) / Float(totalLines)
                    } else {
                        let matchUtf8Offset = blockText.utf8.distance(from: blockText.startIndex, to: found.lowerBound)
                        withinFraction = Float(matchUtf8Offset) / Float(totalUtf8Length)
                    }

                    let (snippet, snippetRange) = Self.makeSnippet(
                        in: blockText,
                        matchRange: found,
                        contextChars: contextChars
                    )
                    matches.append(DocumentSearchMatch(
                        entryId: entry.id,
                        blockIndex: block.blockIndex,
                        snippet: snippet,
                        range: snippetRange,
                        withinBlockFraction: withinFraction
                    ))
                    searchStart = found.upperBound
                }
            }
        }

        documentSearchMatches = matches
        if matches.isEmpty || activeDocumentSearchMatchIndex < 0 || activeDocumentSearchMatchIndex >= matches.count {
            activeDocumentSearchMatchIndex = 0
        }
        return matches
    }

    public func nextDocumentSearchMatch() {
        guard !documentSearchMatches.isEmpty else {
            activeDocumentSearchMatchIndex = 0
            return
        }
        activeDocumentSearchMatchIndex = (activeDocumentSearchMatchIndex + 1) % documentSearchMatches.count
    }

    public func prevDocumentSearchMatch() {
        guard !documentSearchMatches.isEmpty else {
            activeDocumentSearchMatchIndex = 0
            return
        }
        activeDocumentSearchMatchIndex = (activeDocumentSearchMatchIndex - 1 + documentSearchMatches.count) % documentSearchMatches.count
    }

    private struct SearchableBlock {
        let blockIndex: Int
        let text: String
        let isCodeBlock: Bool
    }

    private static func searchableBlocks(for entry: ChatEntry) -> [SearchableBlock] {
        guard !entry.text.isEmpty else { return [] }
        switch entry.kind {
        case "user", "tool", "notice", "thinking":
            return [SearchableBlock(blockIndex: 0, text: entry.text, isCodeBlock: false)]
        default:
            let richBlocks = MarkdownParser.parseRich(entry.text)
            if richBlocks.isEmpty {
                return [SearchableBlock(blockIndex: 0, text: entry.text, isCodeBlock: false)]
            }
            var out: [SearchableBlock] = []
            out.reserveCapacity(richBlocks.count)
            for (idx, block) in richBlocks.enumerated() {
                switch block {
                case .heading(_, _, let plainText):
                    out.append(SearchableBlock(blockIndex: idx, text: plainText, isCodeBlock: false))
                case .paragraph(_, let plainText):
                    out.append(SearchableBlock(blockIndex: idx, text: plainText, isCodeBlock: false))
                case .bullet(_, _, let plainText):
                    out.append(SearchableBlock(blockIndex: idx, text: plainText, isCodeBlock: false))
                case .taskItem(_, _, _, let plainText):
                    out.append(SearchableBlock(blockIndex: idx, text: plainText, isCodeBlock: false))
                case .blockquote(_, let plainText):
                    out.append(SearchableBlock(blockIndex: idx, text: plainText, isCodeBlock: false))
                case .horizontalRule:
                    break
                case .table(let headers, _, let rows):
                    let headerLine = headers.map { MarkdownParser.plainText(from: $0) }.joined(separator: " | ")
                    let bodyLines = rows.map { r in r.map { MarkdownParser.plainText(from: $0) }.joined(separator: " | ") }
                    let combined = ([headerLine] + bodyLines).joined(separator: "\n")
                    out.append(SearchableBlock(blockIndex: idx, text: combined, isCodeBlock: false))
                case .codeBlock(_, let codeLines):
                    out.append(SearchableBlock(blockIndex: idx, text: codeLines.joined(separator: "\n"), isCodeBlock: true))
                case .thinking(_, let thinkLines):
                    out.append(SearchableBlock(blockIndex: idx, text: thinkLines.joined(separator: "\n"), isCodeBlock: false))
                }
            }
            return out
        }
    }

    private static func makeSnippet(
        in text: String,
        matchRange: Range<String.Index>,
        contextChars: Int
    ) -> (snippet: String, range: Range<String.Index>) {
        let snippetStart = text.index(matchRange.lowerBound, offsetBy: -contextChars, limitedBy: text.startIndex) ?? text.startIndex
        let snippetEnd = text.index(matchRange.upperBound, offsetBy: contextChars, limitedBy: text.endIndex) ?? text.endIndex

        let before = String(text[snippetStart..<matchRange.lowerBound])
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let matched = String(text[matchRange])
        let after = String(text[matchRange.upperBound..<snippetEnd])
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")

        var snippet = ""
        snippet.reserveCapacity(before.count + matched.count + after.count + 2)
        if snippetStart > text.startIndex {
            snippet.append("…")
        }
        snippet.append(before)
        let matchUTF8Start = snippet.utf8.count
        snippet.append(matched)
        let matchUTF8End = snippet.utf8.count
        snippet.append(after)
        if snippetEnd < text.endIndex {
            snippet.append("…")
        }

        let lower = snippet.utf8.index(snippet.startIndex, offsetBy: matchUTF8Start)
        let upper = snippet.utf8.index(snippet.startIndex, offsetBy: matchUTF8End)
        return (snippet, lower..<upper)
    }

    // MARK: - Private helpers

    private func resolvedOrderedSelection(
        forSurface surface: String,
        focusOverride: SelectionAnchor? = nil
    ) -> (startLine: Int, startOff: Int, endLine: Int, endOff: Int)? {
        guard let a = anchor, let f = (focusOverride ?? focus), a != f else { return nil }
        guard a.surface == surface, f.surface == surface else { return nil }
        if surface == "chat", let virtualizer = chatVirtualizer {
            guard isChatSelectionValid(virtualizer) else { return nil }
        }
        if let aIdx = keyToLineIndex[a.key], let fIdx = keyToLineIndex[f.key] {
            if aIdx < fIdx || (aIdx == fIdx && a.utf16Offset <= f.utf16Offset) {
                return (aIdx, a.utf16Offset, fIdx, f.utf16Offset)
            } else {
                return (fIdx, f.utf16Offset, aIdx, a.utf16Offset)
            }
        }

        // Cross-viewport resolution for `"chat"`: clamp an off-screen start/end anchor against
        // the currently visible chat lines in O(1) via `chatVirtualizer.compareAnchors`.
        guard surface == "chat", let virtualizer = chatVirtualizer else { return nil }
        if keyToLineIndex[a.key] == nil && !virtualizer.anchorExists(a) { return nil }
        if keyToLineIndex[f.key] == nil && !virtualizer.anchorExists(f) { return nil }
        var firstVisibleIdx: Int?
        var lastVisibleIdx: Int?
        for (idx, line) in lines.enumerated() where line.surface == surface {
            if firstVisibleIdx == nil { firstVisibleIdx = idx }
            lastVisibleIdx = idx
        }
        guard let firstIdx = firstVisibleIdx, let lastIdx = lastVisibleIdx else { return nil }

        guard let order = virtualizer.compareAnchors(a, f) else { return nil }
        let lo = (order == .orderedDescending) ? f : a
        let hi = (order == .orderedDescending) ? a : f

        let firstLine = lines[firstIdx]
        let lastLine = lines[lastIdx]
        let firstVisAnchor = SelectionAnchor(surface: surface, blockId: firstLine.blockId, lineOrdinal: firstLine.lineOrdinal, utf16Offset: 0)
        let lastVisLen = (lastLine.text as NSString).length
        let lastVisAnchor = SelectionAnchor(surface: surface, blockId: lastLine.blockId, lineOrdinal: lastLine.lineOrdinal, utf16Offset: lastVisLen)

        if let cmpHiFirst = virtualizer.compareAnchors(hi, firstVisAnchor), cmpHiFirst == .orderedAscending {
            return nil
        }
        if let cmpLoLast = virtualizer.compareAnchors(lo, lastVisAnchor), cmpLoLast == .orderedDescending {
            return nil
        }

        let resolvedStartLine: Int
        let resolvedStartOff: Int
        if let loIdx = keyToLineIndex[lo.key] {
            resolvedStartLine = loIdx
            resolvedStartOff = lo.utf16Offset
        } else {
            resolvedStartLine = firstIdx
            resolvedStartOff = 0
        }

        let resolvedEndLine: Int
        let resolvedEndOff: Int
        if let hiIdx = keyToLineIndex[hi.key] {
            resolvedEndLine = hiIdx
            resolvedEndOff = hi.utf16Offset
        } else {
            resolvedEndLine = lastIdx
            resolvedEndOff = lastVisLen
        }

        guard resolvedStartLine <= resolvedEndLine else { return nil }
        return (resolvedStartLine, resolvedStartOff, resolvedEndLine, resolvedEndOff)
    }

    private func hitTestLine(at pt: CGPoint) -> Int? {
        // 1. Exact rect hit
        for (idx, line) in lines.enumerated() {
            if line.rectPt.contains(pt) {
                return idx
            }
        }
        // 2. Small vertical/horizontal forgiveness for inter-line leading gaps
        var bestIdx: Int?
        var bestDist: CGFloat = .greatestFiniteMagnitude
        for (idx, line) in lines.enumerated() {
            let expanded = line.rectPt.insetBy(dx: -6, dy: -3)
            if expanded.contains(pt) {
                let dy = abs(pt.y - line.rectPt.midY)
                if dy < bestDist {
                    bestDist = dy
                    bestIdx = idx
                }
            }
        }
        return bestIdx
    }

    private func hitTestOrNearestLine(at pt: CGPoint, inSurface surface: String, atlas: CoreTextAtlas) -> SelectionAnchor? {
        var firstIdx: Int?
        var lastIdx: Int?
        var bestIdx: Int?
        var bestYDist: CGFloat = .greatestFiniteMagnitude
        var bestXDist: CGFloat = .greatestFiniteMagnitude

        for (idx, line) in lines.enumerated() where line.surface == surface {
            if firstIdx == nil { firstIdx = idx }
            lastIdx = idx

            if line.rectPt.contains(pt) {
                let offset = atlas.characterIndex(
                    in: line.text,
                    atXPt: pt.x - line.rectPt.minX,
                    role: line.role,
                    sizePt: line.sizePt
                )
                return SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: offset)
            }

            let yDist: CGFloat
            if pt.y < line.rectPt.minY {
                yDist = line.rectPt.minY - pt.y
            } else if pt.y > line.rectPt.maxY {
                yDist = pt.y - line.rectPt.maxY
            } else {
                yDist = 0
            }

            let xDist: CGFloat
            if pt.x < line.rectPt.minX {
                xDist = line.rectPt.minX - pt.x
            } else if pt.x > line.rectPt.maxX {
                xDist = pt.x - line.rectPt.maxX
            } else {
                xDist = 0
            }

            if yDist < bestYDist || (abs(yDist - bestYDist) < 0.5 && xDist < bestXDist) {
                bestYDist = yDist
                bestXDist = xDist
                bestIdx = idx
            }
        }

        guard let first = firstIdx, let last = lastIdx, let chosen = bestIdx else { return nil }

        // Dragging completely above the first line or below the last line snaps cleanly to surface start/end
        if pt.y < lines[first].rectPt.minY && chosen == first {
            let line = lines[first]
            return SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: 0)
        }
        if pt.y > lines[last].rectPt.maxY && chosen == last {
            let line = lines[last]
            let endLen = (line.text as NSString).length
            return SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: endLen)
        }

        let line = lines[chosen]
        let utf16Len = (line.text as NSString).length
        let offset: Int
        if pt.x <= line.rectPt.minX {
            offset = 0
        } else if pt.x >= line.rectPt.maxX {
            offset = utf16Len
        } else {
            offset = atlas.characterIndex(
                in: line.text,
                atXPt: pt.x - line.rectPt.minX,
                role: line.role,
                sizePt: line.sizePt
            )
        }
        return SelectionAnchor(surface: line.surface, blockId: line.blockId, lineOrdinal: line.lineOrdinal, utf16Offset: offset)
    }

    private enum CharClass {
        case word
        case whitespace
        case punctuation
    }

    private static func charClass(of utf16Unit: unichar) -> CharClass {
        if let scalar = UnicodeScalar(utf16Unit) {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return .whitespace
            }
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" {
                return .word
            }
            return .punctuation
        }
        // UTF-16 surrogate code units (emoji / non-BMP)
        return .word
    }

    private static func wordRange(in text: String, aroundUTF16 offset: Int) -> (start: Int, end: Int) {
        let ns = text as NSString
        let len = ns.length
        guard len > 0 else { return (0, 0) }
        let clamped = max(0, min(len - 1, offset))
        let targetClass = charClass(of: ns.character(at: clamped))

        var start = clamped
        while start > 0 && charClass(of: ns.character(at: start - 1)) == targetClass {
            start -= 1
        }
        var end = clamped + 1
        while end < len && charClass(of: ns.character(at: end)) == targetClass {
            end += 1
        }

        // Keep composed character sequences (including surrogate pairs) intact
        if start < len {
            let r = ns.rangeOfComposedCharacterSequence(at: start)
            start = r.location
        }
        if end > 0 && end <= len {
            let r = ns.rangeOfComposedCharacterSequence(at: end - 1)
            end = max(end, r.location + r.length)
        }
        return (start, min(len, end))
    }
}
