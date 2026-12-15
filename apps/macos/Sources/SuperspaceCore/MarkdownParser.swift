import Foundation

/// Structured Markdown blocks parsed natively for CoreText + Metal rendering.
public enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(text: String, isBoldLead: Bool)
    case bullet(text: String, marker: String)
    case codeBlock(language: String, lines: [String])
}

/// Inline span semantic kind for rich Markdown rendering.
public enum InlineRunKind: Equatable, Hashable, Sendable {
    case plain
    case bold
    case italic
    case code
    case link(url: String)
}

/// A contiguous inline text span with its semantic style.
public struct InlineRun: Equatable, Hashable, Sendable {
    public let text: String
    public let kind: InlineRunKind

    public init(text: String, kind: InlineRunKind) {
        self.text = text
        self.kind = kind
    }
}

/// Column alignment for GFM pipe tables.
public enum TableColumnAlignment: Equatable, Hashable, Sendable {
    case left
    case center
    case right
}

/// Rich Markdown block preserving structured inline runs (`bold`, `italic`, `code`, `link`)
/// alongside plain-text fallbacks for selection and measurement.
public enum RichMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, runs: [InlineRun], plainText: String)
    case paragraph(runs: [InlineRun], plainText: String)
    case bullet(marker: String, runs: [InlineRun], plainText: String)
    case taskItem(checked: Bool, indentLevel: Int, runs: [InlineRun], plainText: String)
    case blockquote(runs: [InlineRun], plainText: String)
    case horizontalRule
    case table(headers: [[InlineRun]], alignments: [TableColumnAlignment], rows: [[[InlineRun]]])
    case codeBlock(language: String, lines: [String])
    case thinking(summary: String, lines: [String])
}

public enum MarkdownParser {
    /// Parses assistant replies and `document` artifacts into clean semantic blocks
    /// (headings, bullets, fenced code blocks, paragraphs) with zero HTML/WebView overhead.
    public static func parse(_ source: String) -> [MarkdownBlock] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var i = 0
        var paraBuf: [String] = []

        func flushPara() {
            if paraBuf.isEmpty { return }
            let joined = paraBuf.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            paraBuf.removeAll(keepingCapacity: true)
            if !joined.isEmpty {
                let isBoldLead = joined.hasPrefix("**") && joined.contains("**")
                blocks.append(.paragraph(text: cleanInlineMarkdown(joined), isBoldLead: isBoldLead))
            }
        }

        while i < rawLines.count {
            let line = rawLines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block
            if trimmed.hasPrefix("```") {
                flushPara()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < rawLines.count {
                    let cl = rawLines[i]
                    if cl.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(cl)
                    i += 1
                }
                if lang.hasPrefix("superspace-ui") {
                    blocks.append(.paragraph(text: "[Live Superspace UI Artifact — switch to Web (5) to view]", isBoldLead: true))
                } else {
                    blocks.append(.codeBlock(language: lang.isEmpty ? "code" : lang, lines: Array(codeLines.prefix(24))))
                }
                continue
            }

            // Empty line breaks paragraph
            if trimmed.isEmpty {
                flushPara()
                i += 1
                continue
            }

            // Headings (# / ## / ###)
            if trimmed.hasPrefix("### ") {
                flushPara()
                blocks.append(.heading(level: 3, text: cleanInlineMarkdown(String(trimmed.dropFirst(4)))))
                i += 1
                continue
            } else if trimmed.hasPrefix("## ") {
                flushPara()
                blocks.append(.heading(level: 2, text: cleanInlineMarkdown(String(trimmed.dropFirst(3)))))
                i += 1
                continue
            } else if trimmed.hasPrefix("# ") {
                flushPara()
                blocks.append(.heading(level: 1, text: cleanInlineMarkdown(String(trimmed.dropFirst(2)))))
                i += 1
                continue
            }

            // Task list checkbox items (`- [ ] `, `- [x] `) for legacy MarkdownBlock consumers
            if let task = parseTaskListItem(line: line, trimmed: trimmed) {
                flushPara()
                let marker = String(repeating: "  ", count: task.depth) + (task.checked ? "✓" : "○")
                blocks.append(.bullet(text: cleanInlineMarkdown(task.body), marker: marker))
                i += 1
                continue
            }

            // Bullet list items (- , * , • ) with nested indentation support (2+ leading spaces per level)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushPara()
                let depth = bulletIndentLevel(of: line)
                let glyph = unorderedBulletGlyph(forDepth: depth)
                let marker = String(repeating: "  ", count: depth) + glyph
                blocks.append(.bullet(text: cleanInlineMarkdown(String(trimmed.dropFirst(2))), marker: marker))
                i += 1
                continue
            }

            // Ordered list items ("1. ", "2. ", ...) with nested indentation support
            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed.distance(from: trimmed.startIndex, to: dotIdx) <= 3 {
                let prefix = trimmed[..<dotIdx]
                let afterDot = trimmed.index(after: dotIdx)
                if prefix.allSatisfy(\.isNumber), afterDot < trimmed.endIndex, trimmed[afterDot] == " " {
                    flushPara()
                    let depth = bulletIndentLevel(of: line)
                    let marker = String(repeating: "  ", count: depth) + "\(prefix)."
                    let bodyStart = trimmed.index(after: afterDot)
                    blocks.append(.bullet(text: cleanInlineMarkdown(String(trimmed[bodyStart...])), marker: marker))
                    i += 1
                    continue
                }
            }

            paraBuf.append(trimmed)
            i += 1
        }
        flushPara()
        return blocks
    }

    /// Result of scanning a streaming Markdown string for a safe top-level block split point.
    public enum StableStreamingSplitResult: Equatable {
        /// Safe top-level blank-line UTF-8 byte offset (`>= fromUTF8Offset`), proven outside any
        /// open code fence, `<thinking>`/`<think>` block, GFM table, or blockquote.
        case split(utf8Offset: Int)
        /// Input requires an unsplit `parseRich` pass (for example, contains `\r` / CRLF).
        case fallbackFullParse
    }

    /// Scans `source` starting at a previously verified top-level UTF-8 byte offset (`fromUTF8Offset`)
    /// using the exact block-consumption rules of `parseRich` (fences, `<thinking>`/`<think>`, GFM pipe
    /// tables, blockquotes, horizontal rules, and Foundation `.whitespaces` trimming) and returns the
    /// latest blank-line split offset where `parseRich(prefix) + parseRich(suffix) == parseRich(source)`.
    public static func findStableStreamingSplitUTF8Offset(
        _ source: String,
        fromUTF8Offset startOffset: Int = 0
    ) -> StableStreamingSplitResult {
        let utf8 = source.utf8
        guard startOffset >= 0, startOffset <= utf8.count else {
            return .fallbackFullParse
        }
        guard startOffset < utf8.count else {
            return .split(utf8Offset: startOffset)
        }

        // Collect line spans in the suffix; bail out to full parse if any CR (`\r`) appears
        // so `parseRich`'s `\r\n -> \n` normalization can never diverge from byte slicing.
        struct LineSpan {
            let start: String.Index
            let end: String.Index
            let hasNewline: Bool
            let nextUTF8Offset: Int
        }

        let startIdx = utf8.index(utf8.startIndex, offsetBy: startOffset)
        var lines: [LineSpan] = []
        lines.reserveCapacity(32)

        var curIdx = startIdx
        var curOffset = startOffset
        let endIdx = utf8.endIndex
        while curIdx < endIdx {
            let lineStart = curIdx
            var scanIdx = curIdx
            var scanOffset = curOffset
            var foundNewline = false
            while scanIdx < endIdx {
                let b = utf8[scanIdx]
                if b == 0x0D {
                    return .fallbackFullParse
                }
                if b == 0x0A {
                    foundNewline = true
                    break
                }
                scanIdx = utf8.index(after: scanIdx)
                scanOffset += 1
            }
            let lineEnd = scanIdx
            let nextOffset: Int
            let nextIdx: String.Index
            if foundNewline {
                nextIdx = utf8.index(after: lineEnd)
                nextOffset = scanOffset + 1
            } else {
                nextIdx = endIdx
                nextOffset = scanOffset
            }
            lines.append(LineSpan(
                start: lineStart,
                end: lineEnd,
                hasNewline: foundNewline,
                nextUTF8Offset: nextOffset
            ))
            curIdx = nextIdx
            curOffset = nextOffset
        }

        @inline(__always)
        func trimHorizontalWS(_ sub: Substring) -> Substring {
            var s = sub.startIndex
            var e = sub.endIndex
            let u = source.utf8
            while s < e {
                let b = u[s]
                if b == 0x20 || b == 0x09 {
                    s = u.index(after: s)
                } else {
                    break
                }
            }
            while e > s {
                let prev = u.index(before: e)
                let b = u[prev]
                if b == 0x20 || b == 0x09 {
                    e = prev
                } else {
                    break
                }
            }
            let asciiTrimmed = source[s..<e]
            if asciiTrimmed.isEmpty { return asciiTrimmed }
            let firstB = u[s]
            let lastB = u[u.index(before: e)]
            if firstB >= 0x80 || lastB >= 0x80 {
                // Match Foundation `CharacterSet.whitespaces` identically for NBSP and Unicode spaces.
                return Substring(String(asciiTrimmed).trimmingCharacters(in: .whitespaces))
            }
            return asciiTrimmed
        }

        @inline(__always)
        func thinkingOpenTag(in trimmed: Substring) -> String? {
            if trimmed.hasPrefix("<thinking>") { return "<thinking>" }
            if trimmed.hasPrefix("<think>") { return "<think>" }
            return nil
        }

        var seenNonEmpty = (startOffset > 0)
        var lastSafeSplitOffset = startOffset
        var i = 0
        while i < lines.count {
            let span = lines[i]
            let lineSub = source[span.start..<span.end]
            let trimmed = trimHorizontalWS(lineSub)

            // 1. Fenced code block (exact `parseRich` priority & close condition)
            if trimmed.hasPrefix("```") {
                seenNonEmpty = true
                i += 1
                while i < lines.count {
                    let cl = source[lines[i].start..<lines[i].end]
                    if trimHorizontalWS(cl).hasPrefix("```") {
                        i += 1
                        break
                    }
                    i += 1
                }
                continue
            }

            // 2. Thinking block (`<thinking>...</thinking>` or `<think>...</think>`)
            if let openTag = thinkingOpenTag(in: trimmed) {
                seenNonEmpty = true
                let closeTag = (openTag == "<thinking>") ? "</thinking>" : "</think>"
                let afterOpen = trimmed.dropFirst(openTag.count)
                if afterOpen.range(of: closeTag) != nil {
                    i += 1
                } else {
                    i += 1
                    while i < lines.count {
                        let tl = source[lines[i].start..<lines[i].end]
                        if tl.range(of: closeTag) != nil {
                            i += 1
                            break
                        }
                        i += 1
                    }
                }
                continue
            }

            // 3. Empty line at top level breaks any paragraph and resets parser state completely
            if trimmed.isEmpty {
                if seenNonEmpty && span.hasNewline {
                    lastSafeSplitOffset = span.nextUTF8Offset
                }
                i += 1
                continue
            }

            // 4. Horizontal rule (`---`, `***`, `___`)
            if isHorizontalRule(String(trimmed)) {
                seenNonEmpty = true
                i += 1
                continue
            }

            // 5. GFM pipe table (consumes up to 32 rows, including rows starting with ``` that contain `|`)
            if trimmed.contains("|"),
               i + 1 < lines.count,
               parseTableDelimiterRow(String(source[lines[i + 1].start..<lines[i + 1].end])) != nil,
               !splitTableRow(String(trimmed)).isEmpty {
                seenNonEmpty = true
                i += 2
                var rowCount = 0
                while i < lines.count && rowCount < 32 {
                    let rowTrimmed = trimHorizontalWS(source[lines[i].start..<lines[i].end])
                    if rowTrimmed.isEmpty || !rowTrimmed.contains("|") { break }
                    if splitTableRow(String(rowTrimmed)).isEmpty { break }
                    rowCount += 1
                    i += 1
                }
                continue
            }

            // 6. Blockquote (`> ...`)
            if trimmed.hasPrefix("> ") || trimmed == ">" {
                seenNonEmpty = true
                i += 1
                while i < lines.count {
                    let qt = trimHorizontalWS(source[lines[i].start..<lines[i].end])
                    if qt.hasPrefix("> ") || qt == ">" {
                        i += 1
                    } else {
                        break
                    }
                }
                continue
            }

            // 7. Headings, task items, bullets, ordered lists, or paragraph lines
            seenNonEmpty = true
            i += 1
        }

        return .split(utf8Offset: lastSafeSplitOffset)
    }

    /// Parses Markdown into rich semantic blocks preserving structured inline runs
    /// (`bold`, `italic`, `code`, `link`) and `<thinking>` / `<think>` blocks.
    public static func parseRich(_ source: String) -> [RichMarkdownBlock] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [RichMarkdownBlock] = []
        var i = 0
        var paraBuf: [String] = []

        func flushPara() {
            if paraBuf.isEmpty { return }
            let joined = paraBuf.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            paraBuf.removeAll(keepingCapacity: true)
            if !joined.isEmpty {
                let runs = parseInlineRuns(joined)
                let plain = plainText(from: runs)
                if !plain.isEmpty {
                    blocks.append(.paragraph(runs: runs, plainText: plain))
                }
            }
        }

        while i < rawLines.count {
            let line = rawLines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block
            if trimmed.hasPrefix("```") {
                flushPara()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < rawLines.count {
                    let cl = rawLines[i]
                    if cl.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(cl)
                    i += 1
                }
                if lang.hasPrefix("superspace-ui") {
                    let label = "[Live Superspace UI Artifact — switch to Web (5) to view]"
                    blocks.append(.paragraph(runs: [InlineRun(text: label, kind: .bold)], plainText: label))
                } else {
                    blocks.append(.codeBlock(language: lang.isEmpty ? "code" : lang, lines: codeLines))
                }
                continue
            }

            // Thinking block (<thinking>...</thinking> or <think>...</think>)
            if let openTag = matchingThinkingOpenTag(in: trimmed) {
                flushPara()
                let closeTag = openTag == "<thinking>" ? "</thinking>" : "</think>"
                let afterOpen = String(trimmed.dropFirst(openTag.count))
                var thinkLines: [String] = []

                if let closeRange = afterOpen.range(of: closeTag) {
                    let inner = String(afterOpen[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    if !inner.isEmpty { thinkLines.append(inner) }
                    i += 1
                } else {
                    let firstPart = afterOpen.trimmingCharacters(in: .whitespaces)
                    if !firstPart.isEmpty { thinkLines.append(firstPart) }
                    i += 1
                    while i < rawLines.count {
                        let tl = rawLines[i]
                        if let closeRange = tl.range(of: closeTag) {
                            let beforeClose = String(tl[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                            if !beforeClose.isEmpty { thinkLines.append(beforeClose) }
                            i += 1
                            break
                        }
                        let cleanTL = tl.trimmingCharacters(in: .whitespaces)
                        if !cleanTL.isEmpty { thinkLines.append(cleanTL) }
                        i += 1
                    }
                }
                let summary = thinkLines.first ?? "Reasoning"
                blocks.append(.thinking(summary: summary, lines: thinkLines))
                continue
            }

            // Empty line breaks paragraph
            if trimmed.isEmpty {
                flushPara()
                i += 1
                continue
            }

            // Standalone horizontal rule (`---`, `***`, `___`)
            if isHorizontalRule(trimmed) {
                flushPara()
                blocks.append(.horizontalRule)
                i += 1
                continue
            }

            // GFM pipe table: header row containing `|` followed by delimiter row (`| --- | :---: | ---: |`)
            if trimmed.contains("|"),
               i + 1 < rawLines.count,
               let alignments = parseTableDelimiterRow(rawLines[i + 1]) {
                let headerCells = splitTableRow(trimmed)
                if !headerCells.isEmpty {
                    flushPara()
                    let colCount = min(8, max(headerCells.count, alignments.count))
                    var normAlign = Array(alignments.prefix(colCount))
                    while normAlign.count < colCount { normAlign.append(.left) }
                    var headers: [[InlineRun]] = []
                    for c in 0..<colCount {
                        let raw = c < headerCells.count ? headerCells[c] : ""
                        headers.append(parseInlineRuns(raw))
                    }
                    i += 2
                    var rows: [[[InlineRun]]] = []
                    while i < rawLines.count && rows.count < 32 {
                        let rowTrimmed = rawLines[i].trimmingCharacters(in: .whitespaces)
                        if rowTrimmed.isEmpty || !rowTrimmed.contains("|") { break }
                        let cells = splitTableRow(rowTrimmed)
                        if cells.isEmpty { break }
                        var parsedRow: [[InlineRun]] = []
                        for c in 0..<colCount {
                            let raw = c < cells.count ? cells[c] : ""
                            parsedRow.append(parseInlineRuns(raw))
                        }
                        rows.append(parsedRow)
                        i += 1
                    }
                    blocks.append(.table(headers: headers, alignments: normAlign, rows: rows))
                    continue
                }
            }

            // Headings (# / ## / ### / ####)
            if trimmed.hasPrefix("#### ") {
                flushPara()
                let runs = parseInlineRuns(String(trimmed.dropFirst(5)))
                blocks.append(.heading(level: 3, runs: runs, plainText: plainText(from: runs)))
                i += 1
                continue
            } else if trimmed.hasPrefix("### ") {
                flushPara()
                let runs = parseInlineRuns(String(trimmed.dropFirst(4)))
                blocks.append(.heading(level: 3, runs: runs, plainText: plainText(from: runs)))
                i += 1
                continue
            } else if trimmed.hasPrefix("## ") {
                flushPara()
                let runs = parseInlineRuns(String(trimmed.dropFirst(3)))
                blocks.append(.heading(level: 2, runs: runs, plainText: plainText(from: runs)))
                i += 1
                continue
            } else if trimmed.hasPrefix("# ") {
                flushPara()
                let runs = parseInlineRuns(String(trimmed.dropFirst(2)))
                blocks.append(.heading(level: 1, runs: runs, plainText: plainText(from: runs)))
                i += 1
                continue
            }

            // Task list checkbox items (`- [ ] `, `- [x] `, `* [ ] `, `* [X] `)
            if let task = parseTaskListItem(line: line, trimmed: trimmed) {
                flushPara()
                let runs = parseInlineRuns(task.body)
                blocks.append(.taskItem(checked: task.checked, indentLevel: task.depth, runs: runs, plainText: plainText(from: runs)))
                i += 1
                continue
            }

            // Bullet list items (- , * , • ) with nested indentation support (2+ leading spaces per level)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushPara()
                let depth = bulletIndentLevel(of: line)
                let glyph = unorderedBulletGlyph(forDepth: depth)
                let marker = String(repeating: "  ", count: depth) + glyph
                let body = String(trimmed.dropFirst(2))
                let runs = parseInlineRuns(body)
                blocks.append(.bullet(marker: marker, runs: runs, plainText: plainText(from: runs)))
                i += 1
                continue
            }

            // Ordered list items ("1. ", "2. ", ...) with nested indentation support
            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed.distance(from: trimmed.startIndex, to: dotIdx) <= 3 {
                let prefix = trimmed[..<dotIdx]
                let afterDot = trimmed.index(after: dotIdx)
                if prefix.allSatisfy(\.isNumber), afterDot < trimmed.endIndex, trimmed[afterDot] == " " {
                    flushPara()
                    let depth = bulletIndentLevel(of: line)
                    let marker = String(repeating: "  ", count: depth) + "\(prefix)."
                    let bodyStart = trimmed.index(after: afterDot)
                    let body = String(trimmed[bodyStart...])
                    let runs = parseInlineRuns(body)
                    blocks.append(.bullet(marker: marker, runs: runs, plainText: plainText(from: runs)))
                    i += 1
                    continue
                }
            }

            // Blockquote lines (`> ...`): group contiguous quoted lines into a dedicated `.blockquote` block
            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushPara()
                var quoteParts: [String] = []
                while i < rawLines.count {
                    let qt = rawLines[i].trimmingCharacters(in: .whitespaces)
                    if qt.hasPrefix("> ") {
                        let inner = String(qt.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                        if !inner.isEmpty { quoteParts.append(inner) }
                        i += 1
                    } else if qt == ">" {
                        i += 1
                    } else {
                        break
                    }
                }
                let joinedQuote = quoteParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joinedQuote.isEmpty {
                    let runs = parseInlineRuns(joinedQuote)
                    blocks.append(.blockquote(runs: runs, plainText: plainText(from: runs)))
                }
                continue
            }

            paraBuf.append(trimmed)
            i += 1
        }
        flushPara()
        return blocks
    }

    /// Concatenates the readable plain text of structured inline runs.
    public static func plainText(from runs: [InlineRun]) -> String {
        if runs.isEmpty { return "" }
        if runs.count == 1 { return runs[0].text }
        var out = ""
        out.reserveCapacity(runs.reduce(0) { $0 + $1.text.count })
        for run in runs {
            out.append(run.text)
        }
        return out
    }

    /// Parses inline Markdown spans into ordered `InlineRun` tokens with zero regex overhead.
    public static func parseInlineRuns(_ text: String) -> [InlineRun] {
        guard !text.isEmpty else { return [] }

        var runs: [InlineRun] = []
        runs.reserveCapacity(8)
        var plainBuf = ""

        func flushPlain() {
            guard !plainBuf.isEmpty else { return }
            if let last = runs.last, last.kind == .plain {
                runs[runs.count - 1] = InlineRun(text: last.text + plainBuf, kind: .plain)
            } else {
                runs.append(InlineRun(text: plainBuf, kind: .plain))
            }
            plainBuf.removeAll(keepingCapacity: true)
        }

        func emit(_ content: String, kind: InlineRunKind) {
            guard !content.isEmpty else { return }
            if kind == .plain {
                plainBuf.append(content)
            } else {
                flushPlain()
                runs.append(InlineRun(text: content, kind: kind))
            }
        }

        func emitStyled(_ content: String, style: InlineRunKind) {
            guard content.contains("`") else {
                emit(content, kind: style)
                return
            }
            var cur = content.startIndex
            let cEnd = content.endIndex
            var segStart = cur
            while cur < cEnd {
                if content[cur] == "`" {
                    var tickEnd = cur
                    var tickCount = 0
                    while tickEnd < cEnd && content[tickEnd] == "`" {
                        tickCount += 1
                        tickEnd = content.index(after: tickEnd)
                    }
                    if let closeStart = findMatchingBackticks(in: content, from: tickEnd, count: tickCount) {
                        if segStart < cur {
                            emit(String(content[segStart..<cur]), kind: style)
                        }
                        var codeStr = String(content[tickEnd..<closeStart])
                        if codeStr.count >= 2 && codeStr.hasPrefix(" ") && codeStr.hasSuffix(" ") && !codeStr.allSatisfy({ $0 == " " }) {
                            codeStr.removeFirst()
                            codeStr.removeLast()
                        }
                        let afterClose = content.index(closeStart, offsetBy: tickCount)
                        if !codeStr.isEmpty {
                            emit(codeStr, kind: .code)
                        }
                        cur = afterClose
                        segStart = cur
                        continue
                    }
                    cur = tickEnd
                    continue
                }
                cur = content.index(after: cur)
            }
            if segStart < cEnd {
                emit(String(content[segStart..<cEnd]), kind: style)
            }
        }

        var i = text.startIndex
        let end = text.endIndex

        while i < end {
            let ch = text[i]

            if ch == "\\" {
                let next = text.index(after: i)
                if next < end {
                    let escaped = text[next]
                    if escaped == "*" || escaped == "_" || escaped == "`" || escaped == "[" || escaped == "]" {
                        plainBuf.append(escaped)
                        i = text.index(after: next)
                        continue
                    }
                }
                plainBuf.append(ch)
                i = text.index(after: i)
                continue
            }

            if ch == "`" {
                var tickEnd = i
                var tickCount = 0
                while tickEnd < end && text[tickEnd] == "`" {
                    tickCount += 1
                    tickEnd = text.index(after: tickEnd)
                }

                if let closeStart = findMatchingBackticks(in: text, from: tickEnd, count: tickCount) {
                    var codeStr = String(text[tickEnd..<closeStart])
                    if codeStr.count >= 2 && codeStr.hasPrefix(" ") && codeStr.hasSuffix(" ") && !codeStr.allSatisfy({ $0 == " " }) {
                        codeStr.removeFirst()
                        codeStr.removeLast()
                    }
                    let afterClose = text.index(closeStart, offsetBy: tickCount)
                    if !codeStr.isEmpty {
                        emit(codeStr, kind: .code)
                    } else {
                        plainBuf.append(contentsOf: text[i..<afterClose])
                    }
                    i = afterClose
                    continue
                } else {
                    plainBuf.append(contentsOf: text[i..<tickEnd])
                    i = tickEnd
                    continue
                }
            }

            if ch == "[" {
                if let parsed = parseMarkdownLink(in: text, from: i) {
                    emit(parsed.label, kind: .link(url: parsed.url))
                    i = parsed.nextIndex
                    continue
                }
                plainBuf.append(ch)
                i = text.index(after: i)
                continue
            }

            if ch == "*" {
                let i1 = text.index(after: i)
                if i1 < end && text[i1] == "*" {
                    let i2 = text.index(after: i1)
                    if i2 < end && text[i2] == "*" {
                        let bodyStart = text.index(after: i2)
                        if bodyStart < end && !text[bodyStart].isWhitespace && text[bodyStart] != "*",
                           let closeStart = findClosingDelimiter("***", in: text, from: bodyStart) {
                            let content = String(text[bodyStart..<closeStart])
                            if !content.isEmpty {
                                emitStyled(content, style: .bold)
                                i = text.index(closeStart, offsetBy: 3)
                                continue
                            }
                        }
                    }

                    if i2 < end && !text[i2].isWhitespace && text[i2] != "*",
                       let closeStart = findClosingDelimiter("**", in: text, from: i2) {
                        let content = String(text[i2..<closeStart])
                        if !content.isEmpty {
                            emitStyled(content, style: .bold)
                            i = text.index(closeStart, offsetBy: 2)
                            continue
                        }
                    }

                    plainBuf.append("**")
                    i = i2
                    continue
                }

                let prevIsWord = (i > text.startIndex) && isWordChar(text[text.index(before: i)])
                if !prevIsWord && i1 < end && !text[i1].isWhitespace && text[i1] != "*" {
                    if let closeIdx = findClosingSingleEmphasis("*", in: text, from: i1) {
                        let content = String(text[i1..<closeIdx])
                        if !content.isEmpty {
                            emitStyled(content, style: .italic)
                            i = text.index(after: closeIdx)
                            continue
                        }
                    }
                }

                plainBuf.append(ch)
                i = i1
                continue
            }

            if ch == "_" {
                let prevIsWord = (i > text.startIndex) && isWordChar(text[text.index(before: i)])
                let i1 = text.index(after: i)

                if i1 < end && text[i1] == "_" {
                    let i2 = text.index(after: i1)
                    if !prevIsWord && i2 < end && !text[i2].isWhitespace && text[i2] != "_",
                       let closeStart = findClosingDelimiter("__", in: text, from: i2, requireRightWordBoundary: true) {
                        let content = String(text[i2..<closeStart])
                        if !content.isEmpty {
                            emitStyled(content, style: .bold)
                            i = text.index(closeStart, offsetBy: 2)
                            continue
                        }
                    }
                    plainBuf.append("__")
                    i = i2
                    continue
                }

                if !prevIsWord && i1 < end && !text[i1].isWhitespace && text[i1] != "_" {
                    if let closeIdx = findClosingSingleEmphasis("_", in: text, from: i1) {
                        let content = String(text[i1..<closeIdx])
                        if !content.isEmpty {
                            emitStyled(content, style: .italic)
                            i = text.index(after: closeIdx)
                            continue
                        }
                    }
                }

                plainBuf.append(ch)
                i = i1
                continue
            }

            plainBuf.append(ch)
            i = text.index(after: i)
        }

        flushPlain()
        return runs
    }

    private static let markdownLinkRegex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\(([^\\)]+)\\)")
    private static let markdownStrikeRegex = try? NSRegularExpression(pattern: "~~([^~]+)~~")
    private static let markdownAsteriskItalicRegex = try? NSRegularExpression(pattern: "(?<!\\w)\\*([^\\s*](?:[^*]*?[^\\s*])?)\\*(?!\\w)")
    private static let markdownUnderscoreItalicRegex = try? NSRegularExpression(pattern: "(?<!\\w)_([^\\s_](?:[^_]*?[^\\s_])?)_(?!\\w)")

    /// Strips raw Markdown inline delimiters (`**`, `__`, `*italic*`, `_italic_`, `~~strike~~`, `` ` ``, `[label](url)`) cleanly for crisp typography.
    public static func cleanInlineMarkdown(_ text: String) -> String {
        var s = text
        if let regex = markdownLinkRegex {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "$1")
        }
        s = s.replacingOccurrences(of: "**", with: "")
        s = s.replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: "`", with: "")
        if let regex = markdownStrikeRegex {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "$1")
        }
        if let regex = markdownAsteriskItalicRegex {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "$1")
        }
        if let regex = markdownUnderscoreItalicRegex {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "$1")
        }
        return s
    }

    /// Extracts bullet nesting depth (`0...3`) and clean marker glyph (`•`, `◦`, `▪`, `1.`, etc.)
    /// from an encoded bullet marker string.
    public static func bulletIndentAndGlyph(from marker: String) -> (depth: Int, glyph: String) {
        var leadingSpaces = 0
        for ch in marker {
            if ch == " " {
                leadingSpaces += 1
            } else if ch == "\t" {
                leadingSpaces += 2
            } else {
                break
            }
        }
        let depth = min(3, leadingSpaces / 2)
        let glyph = marker.trimmingCharacters(in: .whitespaces)
        return (depth, glyph.isEmpty ? "•" : glyph)
    }

    // MARK: - Inline Scanner Helpers

    private static func bulletIndentLevel(of rawLine: String) -> Int {
        var spaces = 0
        for ch in rawLine {
            if ch == " " {
                spaces += 1
            } else if ch == "\t" {
                spaces += 2
            } else {
                break
            }
        }
        return min(3, spaces / 2)
    }

    private static func unorderedBulletGlyph(forDepth depth: Int) -> String {
        switch depth {
        case 0: return "•"
        case 1: return "◦"
        case 2: return "▪"
        default: return "·"
        }
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber
    }

    private static func matchingThinkingOpenTag(in trimmed: String) -> String? {
        if trimmed.hasPrefix("<thinking>") { return "<thinking>" }
        if trimmed.hasPrefix("<think>") { return "<think>" }
        return nil
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let nonSpace = trimmed.filter { !$0.isWhitespace }
        guard nonSpace.count >= 3, let first = nonSpace.first else { return false }
        guard first == "-" || first == "*" || first == "_" else { return false }
        return nonSpace.allSatisfy { $0 == first }
    }

    private static func parseTaskListItem(line: String, trimmed: String) -> (checked: Bool, depth: Int, body: String)? {
        guard trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") else { return nil }
        let afterDash = String(trimmed.dropFirst(2))
        let checked: Bool
        let rest: String
        if afterDash.hasPrefix("[ ] ") {
            checked = false
            rest = String(afterDash.dropFirst(4))
        } else if afterDash.hasPrefix("[x] ") || afterDash.hasPrefix("[X] ") {
            checked = true
            rest = String(afterDash.dropFirst(4))
        } else {
            return nil
        }
        return (checked, bulletIndentLevel(of: line), rest)
    }

    private static func splitTableRow(_ rawLine: String) -> [String] {
        var s = rawLine.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") && !s.hasSuffix("\\|") { s.removeLast() }
        var cells: [String] = []
        var cur = ""
        var inCode = false
        var escaped = false
        for ch in s {
            if escaped {
                cur.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "`" {
                inCode.toggle()
                cur.append(ch)
                continue
            }
            if ch == "|" && !inCode {
                cells.append(cur.trimmingCharacters(in: .whitespaces))
                cur.removeAll(keepingCapacity: true)
            } else {
                cur.append(ch)
            }
        }
        cells.append(cur.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func parseTableDelimiterRow(_ rawLine: String) -> [TableColumnAlignment]? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") && trimmed.contains("-") else { return nil }
        let parts = splitTableRow(trimmed)
        guard !parts.isEmpty else { return nil }
        var aligns: [TableColumnAlignment] = []
        aligns.reserveCapacity(parts.count)
        for p in parts {
            let cell = p.trimmingCharacters(in: .whitespaces)
            guard cell.count >= 2 else { return nil }
            let startsColon = cell.hasPrefix(":")
            let endsColon = cell.hasSuffix(":")
            let innerStart = startsColon ? cell.index(after: cell.startIndex) : cell.startIndex
            let innerEnd = endsColon ? cell.index(before: cell.endIndex) : cell.endIndex
            guard innerStart < innerEnd else { return nil }
            let dashes = cell[innerStart..<innerEnd]
            guard dashes.count >= 2 && dashes.allSatisfy({ $0 == "-" }) else { return nil }
            if startsColon && endsColon {
                aligns.append(.center)
            } else if endsColon {
                aligns.append(.right)
            } else {
                aligns.append(.left)
            }
        }
        return aligns
    }

    private static func findMatchingBackticks(in text: String, from start: String.Index, count: Int) -> String.Index? {
        var cur = start
        let end = text.endIndex
        while cur < end {
            if text[cur] == "`" {
                let runStart = cur
                var runLen = 0
                while cur < end && text[cur] == "`" {
                    runLen += 1
                    cur = text.index(after: cur)
                }
                if runLen == count {
                    return runStart
                }
                continue
            }
            cur = text.index(after: cur)
        }
        return nil
    }

    private static func parseMarkdownLink(
        in text: String,
        from openBracket: String.Index
    ) -> (label: String, url: String, nextIndex: String.Index)? {
        let end = text.endIndex
        var cur = text.index(after: openBracket)
        var bracketDepth = 1
        var closeBracket: String.Index? = nil

        while cur < end {
            let ch = text[cur]
            if ch == "\\" {
                cur = text.index(after: cur)
                if cur < end { cur = text.index(after: cur) }
                continue
            }
            if ch == "\n" { return nil }
            if ch == "[" {
                bracketDepth += 1
            } else if ch == "]" {
                bracketDepth -= 1
                if bracketDepth == 0 {
                    closeBracket = cur
                    break
                }
            }
            cur = text.index(after: cur)
        }

        guard let labelEnd = closeBracket else { return nil }
        let openParen = text.index(after: labelEnd)
        guard openParen < end && text[openParen] == "(" else { return nil }

        let urlStart = text.index(after: openParen)
        var urlCur = urlStart
        var parenDepth = 1
        var closeParen: String.Index? = nil

        while urlCur < end {
            let ch = text[urlCur]
            if ch == "\n" { return nil }
            if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    closeParen = urlCur
                    break
                }
            }
            urlCur = text.index(after: urlCur)
        }

        guard let urlEnd = closeParen else { return nil }
        let rawLabel = String(text[text.index(after: openBracket)..<labelEnd])
        let cleanLabel = cleanInlineMarkdown(rawLabel)
        let rawURL = String(text[urlStart..<urlEnd]).trimmingCharacters(in: .whitespaces)
        guard !cleanLabel.isEmpty, !rawURL.isEmpty else { return nil }
        return (label: cleanLabel, url: rawURL, nextIndex: text.index(after: urlEnd))
    }

    private static func findClosingDelimiter(
        _ delimiter: String,
        in text: String,
        from start: String.Index,
        requireRightWordBoundary: Bool = false
    ) -> String.Index? {
        let end = text.endIndex
        let delimLen = delimiter.count
        var cur = start
        while cur < end {
            if text[cur] == "\\" {
                cur = text.index(after: cur)
                if cur < end { cur = text.index(after: cur) }
                continue
            }
            if text[cur] == "`" {
                var tickEnd = cur
                var tickCount = 0
                while tickEnd < end && text[tickEnd] == "`" {
                    tickCount += 1
                    tickEnd = text.index(after: tickEnd)
                }
                if let closeTick = findMatchingBackticks(in: text, from: tickEnd, count: tickCount) {
                    cur = text.index(closeTick, offsetBy: tickCount)
                    continue
                }
                cur = tickEnd
                continue
            }
            if text[cur...].hasPrefix(delimiter) {
                let prevChar = text[text.index(before: cur)]
                let afterDelim = text.index(cur, offsetBy: delimLen)
                let rightOK = !requireRightWordBoundary || afterDelim == end || !isWordChar(text[afterDelim])
                if !prevChar.isWhitespace && rightOK {
                    return cur
                }
            }
            cur = text.index(after: cur)
        }
        return nil
    }

    private static func findClosingSingleEmphasis(
        _ marker: Character,
        in text: String,
        from start: String.Index
    ) -> String.Index? {
        let end = text.endIndex
        var cur = start
        while cur < end {
            let ch = text[cur]
            if ch == "\\" {
                cur = text.index(after: cur)
                if cur < end { cur = text.index(after: cur) }
                continue
            }
            if ch == "`" {
                var tickEnd = cur
                var tickCount = 0
                while tickEnd < end && text[tickEnd] == "`" {
                    tickCount += 1
                    tickEnd = text.index(after: tickEnd)
                }
                if let closeTick = findMatchingBackticks(in: text, from: tickEnd, count: tickCount) {
                    cur = text.index(closeTick, offsetBy: tickCount)
                    continue
                }
                cur = tickEnd
                continue
            }
            if ch == marker {
                let next = text.index(after: cur)
                if next < end && text[next] == marker {
                    cur = text.index(after: next)
                    continue
                }
                let prev = text[text.index(before: cur)]
                let nextIsWord = next < end && isWordChar(text[next])
                if !prev.isWhitespace && !nextIsWord {
                    return cur
                }
            }
            cur = text.index(after: cur)
        }
        return nil
    }
}
