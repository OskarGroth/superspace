import Foundation

/// Structured Markdown blocks parsed natively for CoreText + Metal rendering.
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(text: String, isBoldLead: Bool)
    case bullet(text: String, marker: String)
    case codeBlock(language: String, lines: [String])
}

enum MarkdownParser {
    /// Parses assistant replies and `document` artifacts into clean semantic blocks
    /// (headings, bullets, fenced code blocks, paragraphs) with zero HTML/WebView overhead.
    static func parse(_ source: String) -> [MarkdownBlock] {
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

            // Bullet list items (- , * , • )
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushPara()
                blocks.append(.bullet(text: cleanInlineMarkdown(String(trimmed.dropFirst(2))), marker: "•"))
                i += 1
                continue
            }

            // Ordered list items ("1. ", "2. ", ...)
            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed.distance(from: trimmed.startIndex, to: dotIdx) <= 3 {
                let prefix = trimmed[..<dotIdx]
                let afterDot = trimmed.index(after: dotIdx)
                if prefix.allSatisfy(\.isNumber), afterDot < trimmed.endIndex, trimmed[afterDot] == " " {
                    flushPara()
                    let bodyStart = trimmed.index(after: afterDot)
                    blocks.append(.bullet(text: cleanInlineMarkdown(String(trimmed[bodyStart...])), marker: "\(prefix)."))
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

    /// Strips raw Markdown inline delimiters (`**`, `__`, `` ` ``, `[label](url)`) cleanly for crisp typography.
    static func cleanInlineMarkdown(_ text: String) -> String {
        var s = text
        // Convert markdown links [label](url) -> label
        if let regex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\(([^\\)]+)\\)") {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "$1")
        }
        s = s.replacingOccurrences(of: "**", with: "")
        s = s.replacingOccurrences(of: "__", with: "")
        // Keep backticked identifiers crisp by replacing `foo` with subtle guillemet-free clean monospace-style spacing
        s = s.replacingOccurrences(of: "`", with: "")
        return s
    }
}
