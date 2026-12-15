import Foundation
import simd

/// Semantic token categories for GPU diff and code-block rendering.
public enum SyntaxTokenKind: Equatable, Hashable, Sendable {
    case plain
    case keyword
    case typeName
    case string
    case number
    case comment
    case property
}

/// Contiguous slice of a single source line tagged with a `SyntaxTokenKind`.
public struct SyntaxSpan: Equatable, Sendable {
    public let text: String
    public let kind: SyntaxTokenKind

    public init(text: String, kind: SyntaxTokenKind) {
        self.text = text
        self.kind = kind
    }
}

/// Fast, zero-regex native syntax tokenizer and quiet obsidian / Nordic palette
/// for the Metal GPU Diff Viewer and Markdown code blocks.
public enum DiffSyntaxHighlighter {

    private enum Language: Hashable {
        case swift
        case tsJs
        case cCppMetal
        case json
        case python
        case bash
        case rust
        case generic
    }

    private struct TokenCacheKey: Hashable {
        let lang: Language
        let lineKey: UTF16ExactStringKey
    }

    private final class CachedTokens {
        let spans: [SyntaxSpan]
        let estimatedBytes: Int
        var lastUsedTick: UInt64

        init(spans: [SyntaxSpan], estimatedBytes: Int, tick: UInt64) {
            self.spans = spans
            self.estimatedBytes = estimatedBytes
            self.lastUsedTick = tick
        }
    }

    private static let tokenCacheLock = NSLock()
    private static var tokenCache: [TokenCacheKey: CachedTokens] = [:]
    private static var tokenCacheTick: UInt64 = 0
    private static var tokenCacheRetainedBytes: Int = 0
    public static let maxCachedTokenLines: Int = 2048
    /// Lines longer than this UTF-8 byte length (e.g. minified JSON or huge streaming code lines)
    /// bypass the global token cache to prevent quadratic prefix memory retention.
    public static let maxCachedLineUTF8Bytes: Int = 512
    /// Hard global byte budget across cached keys and `SyntaxSpan` arrays (~512 KiB).
    public static let maxCachedTokenBytes: Int = 512 * 1024

    public static var cachedTokenBytes: Int {
        tokenCacheLock.lock()
        defer { tokenCacheLock.unlock() }
        return tokenCacheRetainedBytes
    }

    // MARK: - Public API

    /// Tokenizes a single line of code for `fileExtension` (accepts `.swift`, `swift`, `tsx`, `metal`, `bash`, etc.).
    public static func tokenize(line: String, fileExtension: String) -> [SyntaxSpan] {
        guard !line.isEmpty else { return [] }
        let lang = resolveLanguage(fileExtension)
        let lineBytes = line.utf8.count
        let shouldCache = lineBytes <= maxCachedLineUTF8Bytes

        let cacheKey: TokenCacheKey?
        if shouldCache {
            let key = TokenCacheKey(lang: lang, lineKey: UTF16ExactStringKey(line))
            tokenCacheLock.lock()
            if let hit = tokenCache[key] {
                tokenCacheTick &+= 1
                hit.lastUsedTick = tokenCacheTick
                let spans = hit.spans
                tokenCacheLock.unlock()
                return spans
            }
            tokenCacheLock.unlock()
            cacheKey = key
        } else {
            cacheKey = nil
        }

        let rawResult: [SyntaxSpan]
        if lang == .json {
            rawResult = tokenizeJSON(line)
        } else {
            rawResult = tokenizeGeneral(line, lang: lang)
        }

        guard let key = cacheKey else {
            return rawResult
        }

        // Compact over-allocated backing storage with a fresh tight allocation (`Array(rawResult)` shares CoW capacity).
        let storedSpans: [SyntaxSpan]
        if rawResult.capacity > rawResult.count + 4 {
            var tight: [SyntaxSpan] = []
            tight.reserveCapacity(rawResult.count)
            tight.append(contentsOf: rawResult)
            storedSpans = tight
        } else {
            storedSpans = rawResult
        }
        let spanTextBytes = storedSpans.reduce(0) { $0 + $1.text.utf8.count }
        let entryBytes = lineBytes
            + spanTextBytes
            + storedSpans.capacity * MemoryLayout<SyntaxSpan>.stride
            + 96
        guard entryBytes <= maxCachedTokenBytes / 4 else {
            return storedSpans
        }

        tokenCacheLock.lock()
        if let existing = tokenCache[key] {
            tokenCacheRetainedBytes = max(0, tokenCacheRetainedBytes - existing.estimatedBytes)
            tokenCache.removeValue(forKey: key)
        }
        if tokenCache.count >= maxCachedTokenLines || tokenCacheRetainedBytes + entryBytes > maxCachedTokenBytes {
            let targetBytes = (maxCachedTokenBytes * 3) / 4
            let targetCount = (maxCachedTokenLines * 3) / 4
            var entries: [(TokenCacheKey, UInt64, Int)] = []
            entries.reserveCapacity(tokenCache.count)
            for (k, v) in tokenCache {
                entries.append((k, v.lastUsedTick, v.estimatedBytes))
            }
            entries.sort { $0.1 < $1.1 }
            for (k, _, b) in entries {
                if tokenCache.count < targetCount && tokenCacheRetainedBytes + entryBytes <= targetBytes {
                    break
                }
                if tokenCache.removeValue(forKey: k) != nil {
                    tokenCacheRetainedBytes = max(0, tokenCacheRetainedBytes - b)
                }
            }
        }
        tokenCacheTick &+= 1
        tokenCache[key] = CachedTokens(spans: storedSpans, estimatedBytes: entryBytes, tick: tokenCacheTick)
        tokenCacheRetainedBytes += entryBytes
        tokenCacheLock.unlock()
        return storedSpans
    }

    private static func tokenizeGeneral(_ line: String, lang: Language) -> [SyntaxSpan] {

        let keywords = keywordSet(for: lang)
        let builtinTypes = typeSet(for: lang)
        let usesHashComment = (lang == .python || lang == .bash)
        let usesSlashComment = (lang == .swift || lang == .tsJs || lang == .cCppMetal || lang == .rust || lang == .generic)
        let allowsBacktickString = (lang == .tsJs || lang == .bash)
        let allowsSingleQuoteString = (lang == .tsJs || lang == .python || lang == .bash || lang == .cCppMetal || lang == .generic)

        var spans: [SyntaxSpan] = []
        spans.reserveCapacity(12)

        func emit(_ text: Substring, _ kind: SyntaxTokenKind) {
            guard !text.isEmpty else { return }
            let str = String(text)
            if kind == .plain, let last = spans.last, last.kind == .plain {
                spans[spans.count - 1] = SyntaxSpan(text: last.text + str, kind: .plain)
            } else {
                spans.append(SyntaxSpan(text: str, kind: kind))
            }
        }

        var i = line.startIndex
        let end = line.endIndex
        var prevNonSpaceChar: Character? = nil

        while i < end {
            let ch = line[i]
            let next = line.index(after: i)

            // 1. Line comments: `//`
            if usesSlashComment && ch == "/" && next < end && line[next] == "/" {
                emit(line[i..<end], .comment)
                break
            }

            // 2. Block comments: `/* ... */` (single-line or trailing portion)
            if usesSlashComment && ch == "/" && next < end && line[next] == "*" {
                var cur = line.index(after: next)
                while cur < end {
                    let afterCur = line.index(after: cur)
                    if line[cur] == "*" && afterCur < end && line[afterCur] == "/" {
                        cur = line.index(after: afterCur)
                        break
                    }
                    cur = afterCur
                }
                emit(line[i..<cur], .comment)
                i = cur
                continue
            }

            // 3. Hash comments (`# ...`) for Python / Bash (and C/C++/Metal preprocessor `#include`/`#define` as keyword)
            if ch == "#" {
                if usesHashComment {
                    emit(line[i..<end], .comment)
                    break
                } else if lang == .cCppMetal || lang == .swift {
                    var cur = next
                    while cur < end && isIdentContinue(line[cur]) {
                        cur = line.index(after: cur)
                    }
                    if cur > next {
                        emit(line[i..<cur], .keyword)
                        prevNonSpaceChar = line[line.index(before: cur)]
                        i = cur
                        continue
                    }
                }
            }

            // 4. Strings (`"..."`, `'...'`, `` `...` ``, and Python/Swift `"""..."""` / `'''...'''`)
            if ch == "\"" || (allowsSingleQuoteString && ch == "'") || (allowsBacktickString && ch == "`") {
                let isTriple = (lang == .python || lang == .swift) && (ch == "\"" || ch == "'")
                    && hasTripleQuote(line, at: i, quote: ch)

                let tokenEnd: String.Index
                if isTriple {
                    tokenEnd = scanTripleString(line, from: i, quote: ch)
                } else {
                    tokenEnd = scanQuotedString(line, from: i, quote: ch)
                }
                emit(line[i..<tokenEnd], .string)
                prevNonSpaceChar = ch
                i = tokenEnd
                continue
            }

            // 5. Swift `@attribute` / Python `@decorator`
            if ch == "@" && (lang == .swift || lang == .python || lang == .tsJs) && next < end && isIdentStart(line[next]) {
                var cur = next
                while cur < end && isIdentContinue(line[cur]) {
                    cur = line.index(after: cur)
                }
                emit(line[i..<cur], .property)
                prevNonSpaceChar = line[line.index(before: cur)]
                i = cur
                continue
            }

            // 6. Bash `$VAR` / `${VAR}` variables
            if lang == .bash && ch == "$" && next < end {
                if line[next] == "{" {
                    var cur = line.index(after: next)
                    while cur < end && line[cur] != "}" {
                        cur = line.index(after: cur)
                    }
                    if cur < end { cur = line.index(after: cur) }
                    emit(line[i..<cur], .property)
                    prevNonSpaceChar = "}"
                    i = cur
                    continue
                } else if isIdentStart(line[next]) || line[next].isNumber || line[next] == "?" || line[next] == "@" || line[next] == "*" {
                    var cur = line.index(after: next)
                    if isIdentStart(line[next]) {
                        while cur < end && isIdentContinue(line[cur]) {
                            cur = line.index(after: cur)
                        }
                    }
                    emit(line[i..<cur], .property)
                    prevNonSpaceChar = line[line.index(before: cur)]
                    i = cur
                    continue
                }
            }

            // 7. Numeric literals
            if ch.isASCII && ch.isNumber {
                let numEnd = scanNumber(line, from: i)
                emit(line[i..<numEnd], .number)
                prevNonSpaceChar = line[line.index(before: numEnd)]
                i = numEnd
                continue
            }

            // 8. Identifiers
            if isIdentStart(ch) {
                var cur = next
                while cur < end && isIdentContinue(line[cur]) {
                    cur = line.index(after: cur)
                }
                if lang == .rust && cur < end && line[cur] == "!" {
                    cur = line.index(after: cur)
                    emit(line[i..<cur], .keyword)
                    prevNonSpaceChar = "!"
                    i = cur
                    continue
                }

                let word = String(line[i..<cur])
                let kind: SyntaxTokenKind
                if keywords.contains(word) {
                    kind = .keyword
                } else if builtinTypes.contains(word) {
                    kind = .typeName
                } else if prevNonSpaceChar == "." {
                    kind = isPascalCaseType(word) ? .typeName : .property
                } else if isPascalCaseType(word) {
                    kind = .typeName
                } else {
                    kind = .plain
                }

                emit(line[i..<cur], kind)
                prevNonSpaceChar = line[line.index(before: cur)]
                i = cur
                continue
            }

            // 9. Plain punctuation / whitespace
            emit(line[i..<next], .plain)
            if !ch.isWhitespace {
                prevNonSpaceChar = ch
            }
            i = next
        }

        return spans
    }

    /// Quiet obsidian (dark, `lightMode = 0`) to calm Nordic daylight (`lightMode = 1`) palette.
    public static func color(for kind: SyntaxTokenKind, lightMode: Float) -> SIMD4<Float> {
        let t = min(max(lightMode, 0.0), 1.0)
        let dark: SIMD4<Float>
        let light: SIMD4<Float>

        switch kind {
        case .plain:
            dark  = SIMD4<Float>(0.86, 0.88, 0.91, 1.0)
            light = SIMD4<Float>(0.14, 0.16, 0.20, 1.0)
        case .keyword:
            dark  = SIMD4<Float>(0.54, 0.72, 0.92, 1.0)
            light = SIMD4<Float>(0.16, 0.38, 0.62, 1.0)
        case .typeName:
            dark  = SIMD4<Float>(0.65, 0.80, 0.86, 1.0)
            light = SIMD4<Float>(0.18, 0.44, 0.50, 1.0)
        case .string:
            dark  = SIMD4<Float>(0.55, 0.78, 0.67, 1.0)
            light = SIMD4<Float>(0.17, 0.46, 0.34, 1.0)
        case .number:
            dark  = SIMD4<Float>(0.86, 0.75, 0.56, 1.0)
            light = SIMD4<Float>(0.58, 0.41, 0.16, 1.0)
        case .comment:
            dark  = SIMD4<Float>(0.48, 0.52, 0.58, 1.0)
            light = SIMD4<Float>(0.46, 0.50, 0.56, 1.0)
        case .property:
            dark  = SIMD4<Float>(0.75, 0.74, 0.85, 1.0)
            light = SIMD4<Float>(0.36, 0.34, 0.52, 1.0)
        }

        return dark * (1.0 - t) + light * t
    }

    // MARK: - JSON Dedicated Scanner

    private static func tokenizeJSON(_ line: String) -> [SyntaxSpan] {
        var spans: [SyntaxSpan] = []
        spans.reserveCapacity(8)

        func emit(_ text: Substring, _ kind: SyntaxTokenKind) {
            guard !text.isEmpty else { return }
            let str = String(text)
            if kind == .plain, let last = spans.last, last.kind == .plain {
                spans[spans.count - 1] = SyntaxSpan(text: last.text + str, kind: .plain)
            } else {
                spans.append(SyntaxSpan(text: str, kind: kind))
            }
        }

        var i = line.startIndex
        let end = line.endIndex

        while i < end {
            let ch = line[i]
            let next = line.index(after: i)

            if ch == "/" && next < end && line[next] == "/" {
                emit(line[i..<end], .comment)
                break
            }

            if ch == "\"" {
                let strEnd = scanQuotedString(line, from: i, quote: "\"")
                var probe = strEnd
                while probe < end && line[probe].isWhitespace {
                    probe = line.index(after: probe)
                }
                let isKey = (probe < end && line[probe] == ":")
                emit(line[i..<strEnd], isKey ? .property : .string)
                i = strEnd
                continue
            }

            if (ch.isASCII && ch.isNumber) || (ch == "-" && next < end && line[next].isASCII && line[next].isNumber) {
                let numStart = i
                let scanStart = (ch == "-") ? next : i
                let numEnd = scanNumber(line, from: scanStart)
                emit(line[numStart..<numEnd], .number)
                i = numEnd
                continue
            }

            if isIdentStart(ch) {
                var cur = next
                while cur < end && isIdentContinue(line[cur]) {
                    cur = line.index(after: cur)
                }
                let word = line[i..<cur]
                if word == "true" || word == "false" || word == "null" {
                    emit(word, .keyword)
                } else {
                    emit(word, .plain)
                }
                i = cur
                continue
            }

            emit(line[i..<next], .plain)
            i = next
        }

        return spans
    }

    // MARK: - Low-Level Scanner Helpers

    private static func isIdentStart(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = s.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 95
    }

    private static func isIdentContinue(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = s.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 95
    }

    private static func isHexDigit(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = s.value
        return (v >= 48 && v <= 57) || (v >= 65 && v <= 70) || (v >= 97 && v <= 102)
    }

    private static func isPascalCaseType(_ word: String) -> Bool {
        guard word.count >= 2, let first = word.first, first.isASCII, first.isUppercase else {
            return false
        }
        return word.contains { $0.isASCII && $0.isLowercase }
    }

    private static func hasTripleQuote(_ line: String, at start: String.Index, quote: Character) -> Bool {
        let end = line.endIndex
        let i1 = line.index(after: start)
        guard i1 < end && line[i1] == quote else { return false }
        let i2 = line.index(after: i1)
        return i2 < end && line[i2] == quote
    }

    private static func scanTripleString(_ line: String, from start: String.Index, quote: Character) -> String.Index {
        let end = line.endIndex
        var cur = line.index(start, offsetBy: 3, limitedBy: end) ?? end
        while cur < end {
            if line[cur] == "\\" {
                cur = line.index(after: cur)
                if cur < end { cur = line.index(after: cur) }
                continue
            }
            if line[cur] == quote && hasTripleQuote(line, at: cur, quote: quote) {
                return line.index(cur, offsetBy: 3, limitedBy: end) ?? end
            }
            cur = line.index(after: cur)
        }
        return end
    }

    private static func scanQuotedString(_ line: String, from start: String.Index, quote: Character) -> String.Index {
        let end = line.endIndex
        var cur = line.index(after: start)
        while cur < end {
            let ch = line[cur]
            if ch == "\\" {
                cur = line.index(after: cur)
                if cur < end { cur = line.index(after: cur) }
                continue
            }
            if ch == quote {
                return line.index(after: cur)
            }
            cur = line.index(after: cur)
        }
        return end
    }

    private static func scanNumber(_ line: String, from start: String.Index) -> String.Index {
        let end = line.endIndex
        var cur = start

        if line[cur] == "0" {
            let next = line.index(after: cur)
            if next < end {
                let prefix = line[next]
                if prefix == "x" || prefix == "X" {
                    cur = line.index(after: next)
                    while cur < end && (isHexDigit(line[cur]) || line[cur] == "_") {
                        cur = line.index(after: cur)
                    }
                    return scanNumericSuffix(line, from: cur)
                } else if prefix == "b" || prefix == "B" || prefix == "o" || prefix == "O" {
                    cur = line.index(after: next)
                    while cur < end && ((line[cur].isASCII && line[cur].isNumber) || line[cur] == "_") {
                        cur = line.index(after: cur)
                    }
                    return scanNumericSuffix(line, from: cur)
                }
            }
        }

        var seenDot = false
        while cur < end {
            let ch = line[cur]
            if (ch.isASCII && ch.isNumber) || ch == "_" {
                cur = line.index(after: cur)
            } else if ch == "." && !seenDot {
                let afterDot = line.index(after: cur)
                if afterDot < end && line[afterDot].isASCII && line[afterDot].isNumber {
                    seenDot = true
                    cur = afterDot
                } else {
                    break
                }
            } else {
                break
            }
        }

        if cur < end && (line[cur] == "e" || line[cur] == "E") {
            let afterExp = line.index(after: cur)
            if afterExp < end {
                var expCur = afterExp
                if line[expCur] == "+" || line[expCur] == "-" {
                    expCur = line.index(after: expCur)
                }
                if expCur < end && line[expCur].isASCII && line[expCur].isNumber {
                    cur = expCur
                    while cur < end && ((line[cur].isASCII && line[cur].isNumber) || line[cur] == "_") {
                        cur = line.index(after: cur)
                    }
                }
            }
        }

        return scanNumericSuffix(line, from: cur)
    }

    private static func scanNumericSuffix(_ line: String, from start: String.Index) -> String.Index {
        let end = line.endIndex
        var cur = start
        while cur < end && isIdentContinue(line[cur]) {
            cur = line.index(after: cur)
        }
        return cur
    }

    // MARK: - Language Resolution & Tables

    private static func resolveLanguage(_ rawExt: String) -> Language {
        let trimmedWS = rawExt.trimmingCharacters(in: .whitespacesAndNewlines)
        var s = trimmedWS[...]
        while s.first == "." { s = s.dropFirst() }
        while s.last == "." { s = s.dropLast() }
        guard !s.isEmpty else { return .generic }
        let normalized = s.lowercased()

        switch normalized {
        case "swift":
            return .swift
        case "ts", "tsx", "js", "jsx", "mjs", "cjs", "typescript", "javascript":
            return .tsJs
        case "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "metal", "msl", "glsl":
            return .cCppMetal
        case "json", "jsonc", "jsonl":
            return .json
        case "py", "pyi", "python":
            return .python
        case "sh", "bash", "zsh", "shell", "env":
            return .bash
        case "rs", "rust":
            return .rust
        default:
            return .generic
        }
    }

    private static func keywordSet(for lang: Language) -> Set<String> {
        switch lang {
        case .swift: return swiftKeywords
        case .tsJs: return tsJsKeywords
        case .cCppMetal: return cCppMetalKeywords
        case .json: return ["true", "false", "null"]
        case .python: return pythonKeywords
        case .bash: return bashKeywords
        case .rust: return rustKeywords
        case .generic: return genericKeywords
        }
    }

    private static func typeSet(for lang: Language) -> Set<String> {
        switch lang {
        case .swift: return swiftTypes
        case .tsJs: return tsJsTypes
        case .cCppMetal: return cCppMetalTypes
        case .json: return []
        case .python: return pythonTypes
        case .bash: return []
        case .rust: return rustTypes
        case .generic: return []
        }
    }

    private static let swiftKeywords: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "continue",
        "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough",
        "false", "fileprivate", "final", "for", "func", "get", "guard", "if", "import",
        "in", "indirect", "init", "inout", "internal", "is", "lazy", "let", "mutating",
        "nil", "nonisolated", "open", "operator", "override", "private", "protocol",
        "public", "repeat", "required", "rethrows", "return", "self", "Self", "set",
        "some", "static", "struct", "subscript", "super", "switch", "throw", "throws",
        "true", "try", "typealias", "unowned", "var", "weak", "where", "while", "any"
    ]

    private static let swiftTypes: Set<String> = [
        "Any", "AnyObject", "Array", "Bool", "CGFloat", "CGPoint", "CGRect", "CGSize",
        "Character", "Data", "Date", "Dictionary", "Double", "Error", "Float", "Int",
        "Int8", "Int16", "Int32", "Int64", "Never", "Optional", "Result", "SIMD2",
        "SIMD3", "SIMD4", "Set", "String", "Substring", "UInt", "UInt8", "UInt16",
        "UInt32", "UInt64", "URL", "UUID", "Void", "Sendable", "Equatable", "Hashable",
        "Codable", "Identifiable"
    ]

    private static let tsJsKeywords: Set<String> = [
        "abstract", "as", "async", "await", "break", "case", "catch", "class", "const",
        "continue", "debugger", "declare", "default", "delete", "do", "else", "enum",
        "export", "extends", "false", "finally", "for", "from", "function", "get", "if",
        "implements", "import", "in", "infer", "instanceof", "interface", "is", "keyof",
        "let", "module", "namespace", "new", "null", "of", "override", "private",
        "protected", "public", "readonly", "return", "satisfies", "set", "static",
        "super", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined",
        "var", "void", "while", "with", "yield"
    ]

    private static let tsJsTypes: Set<String> = [
        "Array", "BigInt", "Boolean", "Date", "Error", "Function", "Map", "Number",
        "Object", "Partial", "Pick", "Omit", "Promise", "Readonly", "Record", "RegExp",
        "Required", "Set", "String", "Symbol", "Uint8Array", "Float32Array", "any",
        "bigint", "boolean", "never", "number", "object", "string", "symbol", "unknown"
    ]

    private static let cCppMetalKeywords: Set<String> = [
        "alignas", "alignof", "auto", "break", "case", "catch", "class", "const",
        "constant", "constexpr", "continue", "default", "delete", "device", "do", "else",
        "enum", "explicit", "extern", "false", "for", "fragment", "friend", "goto", "if",
        "inline", "kernel", "mutable", "namespace", "new", "noexcept", "nullptr", "NULL",
        "operator", "override", "private", "protected", "public", "register", "return",
        "sizeof", "static", "static_cast", "struct", "switch", "template", "this",
        "thread", "threadgroup", "throw", "true", "try", "typedef", "typename", "union",
        "unsigned", "using", "vertex", "virtual", "volatile", "while"
    ]

    private static let cCppMetalTypes: Set<String> = [
        "bool", "char", "double", "float", "float2", "float3", "float4", "float2x2",
        "float3x3", "float4x4", "half", "half2", "half3", "half4", "int", "int8_t",
        "int16_t", "int32_t", "int64_t", "int2", "int3", "int4", "long", "pid_t",
        "sampler", "short", "size_t", "ssize_t", "texture1d", "texture2d", "texture3d",
        "uchar", "uint", "uint2", "uint3", "uint4", "uint8_t", "uint16_t", "uint32_t",
        "uint64_t", "ushort", "void"
    ]

    private static let pythonKeywords: Set<String> = [
        "False", "None", "True", "and", "as", "assert", "async", "await", "break",
        "case", "class", "continue", "def", "del", "elif", "else", "except", "finally",
        "for", "from", "global", "if", "import", "in", "is", "lambda", "match",
        "nonlocal", "not", "or", "pass", "raise", "return", "self", "try", "while",
        "with", "yield"
    ]

    private static let pythonTypes: Set<String> = [
        "Any", "Callable", "Dict", "List", "Optional", "Sequence", "Set", "Tuple",
        "Union", "bool", "bytes", "dict", "float", "frozenset", "int", "list", "object",
        "set", "str", "tuple", "type"
    ]

    private static let bashKeywords: Set<String> = [
        "break", "case", "cd", "continue", "declare", "do", "done", "echo", "elif",
        "else", "esac", "eval", "exec", "exit", "export", "false", "fi", "for",
        "function", "if", "in", "local", "printf", "read", "readonly", "return",
        "select", "set", "shift", "source", "then", "trap", "true", "typeset", "unset",
        "until", "while"
    ]

    private static let rustKeywords: Set<String> = [
        "Self", "as", "async", "await", "break", "const", "continue", "crate", "dyn",
        "else", "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let",
        "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "static",
        "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while"
    ]

    private static let rustTypes: Set<String> = [
        "Box", "Option", "Result", "String", "Vec", "Arc", "Rc", "HashMap", "HashSet",
        "BTreeMap", "bool", "char", "f32", "f64", "i8", "i16", "i32", "i64", "i128",
        "isize", "str", "u8", "u16", "u32", "u64", "u128", "usize"
    ]

    private static let genericKeywords: Set<String> = [
        "break", "case", "class", "const", "continue", "default", "do", "else", "enum",
        "export", "false", "fn", "for", "func", "function", "if", "import", "in", "let",
        "match", "new", "nil", "null", "private", "public", "return", "static", "struct",
        "switch", "this", "true", "try", "type", "var", "void", "while"
    ]
}
