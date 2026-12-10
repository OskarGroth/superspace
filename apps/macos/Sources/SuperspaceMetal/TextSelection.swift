import Foundation
import CoreGraphics

struct SelectableLineKey: Hashable, Equatable {
    let surface: String
    let blockId: String
    let lineOrdinal: Int
}

struct SelectableLine {
    let id: Int
    let surface: String
    let blockId: String
    let lineOrdinal: Int
    let text: String
    let rectPt: CGRect
    let role: FontRole
    let sizePt: CGFloat

    var key: SelectableLineKey {
        SelectableLineKey(surface: surface, blockId: blockId, lineOrdinal: lineOrdinal)
    }
}

struct SelectionAnchor: Equatable {
    var surface: String
    var blockId: String
    var lineOrdinal: Int
    var utf16Offset: Int

    var key: SelectableLineKey {
        SelectableLineKey(surface: surface, blockId: blockId, lineOrdinal: lineOrdinal)
    }
}

struct SearchMatch: Equatable {
    let lineIndex: Int
    let utf16Start: Int
    let utf16Length: Int
    let rectPt: CGRect
}

/// Native cross-block text selection & ⌘F find-in-thread controller for Metal surfaces.
final class NativeTextSelectionController {
    var lines: [SelectableLine] = []
    private var keyToLineIndex: [SelectableLineKey: Int] = [:]
    private var nextOrdinalByBlock: [String: Int] = [:]
    var anchor: SelectionAnchor?
    var focus: SelectionAnchor?
    var isDragging: Bool = false
    var activeSurface: String?

    var searchOpen: Bool = false
    var searchQuery: String = ""
    var searchMatches: [SearchMatch] = []
    var activeSearchMatchIndex: Int = 0

    var hasSelection: Bool {
        guard let a = anchor, let f = focus else { return false }
        return a != f
    }

    var activeSearchMatch: SearchMatch? {
        guard !searchMatches.isEmpty,
              activeSearchMatchIndex >= 0,
              activeSearchMatchIndex < searchMatches.count else {
            return nil
        }
        return searchMatches[activeSearchMatchIndex]
    }

    func beginFrame() {
        lines.removeAll(keepingCapacity: true)
        keyToLineIndex.removeAll(keepingCapacity: true)
        nextOrdinalByBlock.removeAll(keepingCapacity: true)
    }

    @discardableResult
    func registerLine(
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

    func registerLine(_ line: SelectableLine) {
        let index = lines.count
        lines.append(line)
        keyToLineIndex[line.key] = index
    }

    /// Starts a selection at `pt`. Single-click sets caret/clears selection; double-click selects the word under cursor; triple-click selects the full line.
    func beginSelection(at pt: CGPoint, clickCount: Int, atlas: CoreTextAtlas) -> Bool {
        guard let lineIdx = hitTestLine(at: pt) else {
            clearSelection()
            return false
        }

        let line = lines[lineIdx]
        let localX = pt.x - line.rectPt.minX
        let offset = atlas.characterIndex(in: line.text, atXPt: localX, role: line.role, sizePt: line.sizePt)
        activeSurface = line.surface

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
    func updateSelection(at pt: CGPoint, atlas: CoreTextAtlas) {
        guard isDragging, let surface = activeSurface, anchor != nil else { return }
        guard let target = hitTestOrNearestLine(at: pt, inSurface: surface, atlas: atlas) else { return }
        focus = target
    }

    func endSelection() {
        isDragging = false
    }

    func clearSelection() {
        anchor = nil
        focus = nil
        isDragging = false
        activeSurface = nil
    }

    func selectAll(inSurface surface: String) {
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
        anchor = SelectionAnchor(surface: firstLine.surface, blockId: firstLine.blockId, lineOrdinal: firstLine.lineOrdinal, utf16Offset: 0)
        focus = SelectionAnchor(surface: lastLine.surface, blockId: lastLine.blockId, lineOrdinal: lastLine.lineOrdinal, utf16Offset: endLen)
        isDragging = false
    }

    /// Concatenates selected text slices across lines/blocks separated by `\n`.
    func selectedText() -> String {
        guard let (startLine, startOff, endLine, endOff) = resolvedOrderedSelection(), !lines.isEmpty else { return "" }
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
    func selectionRects(forSurface surface: String, atlas: CoreTextAtlas) -> [CGRect] {
        guard let (startLine, startOff, endLine, endOff) = resolvedOrderedSelection(), !lines.isEmpty else { return [] }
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
    func recomputeSearchMatches(atlas: CoreTextAtlas) {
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

    func nextSearchMatch() {
        guard !searchMatches.isEmpty else {
            activeSearchMatchIndex = 0
            return
        }
        activeSearchMatchIndex = (activeSearchMatchIndex + 1) % searchMatches.count
    }

    func prevSearchMatch() {
        guard !searchMatches.isEmpty else {
            activeSearchMatchIndex = 0
            return
        }
        activeSearchMatchIndex = (activeSearchMatchIndex - 1 + searchMatches.count) % searchMatches.count
    }

    // MARK: - Private helpers

    private func resolvedOrderedSelection() -> (startLine: Int, startOff: Int, endLine: Int, endOff: Int)? {
        guard let a = anchor, let f = focus, a != f else { return nil }
        guard let aIdx = keyToLineIndex[a.key], let fIdx = keyToLineIndex[f.key] else { return nil }
        if aIdx < fIdx || (aIdx == fIdx && a.utf16Offset <= f.utf16Offset) {
            return (aIdx, a.utf16Offset, fIdx, f.utf16Offset)
        } else {
            return (fIdx, f.utf16Offset, aIdx, a.utf16Offset)
        }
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
