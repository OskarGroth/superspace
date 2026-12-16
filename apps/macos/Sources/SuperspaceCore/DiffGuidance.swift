import Foundation

/// Risk-first review chapter for uncommitted or branch git diffs.
/// Strictly monochrome sentence-case titles for quiet, high-signal triage.
public enum DiffRiskChapter: Int, CaseIterable, Hashable, Sendable {
    case highRisk = 0
    case coreLogic = 1
    case testsAndDocs = 2

    public var id: String {
        switch self {
        case .highRisk: return "highRisk"
        case .coreLogic: return "coreLogic"
        case .testsAndDocs: return "testsAndDocs"
        }
    }

    public var title: String {
        switch self {
        case .highRisk: return "High risk"
        case .coreLogic: return "Core logic"
        case .testsAndDocs: return "Tests & docs"
        }
    }
}

/// Ordered chapter grouping of changed diff files.
public struct DiffChapterGroup: Equatable, Sendable {
    public let chapter: DiffRiskChapter
    public let files: [ChangedFileModel]

    public var headerTitle: String {
        "\(chapter.title) · \(files.count)"
    }

    public init(chapter: DiffRiskChapter, files: [ChangedFileModel]) {
        self.chapter = chapter
        self.files = files
    }
}

/// Precomputed, immutable guidance snapshot for a `SessionChangesModel` so 120Hz `DiffsView.render`
/// performs strict O(1) lookups per frame with zero per-frame line scanning or sorting.
public struct DiffGuidanceSnapshot: Equatable, Sendable {
    public let orderedFiles: [ChangedFileModel]
    public let chapters: [DiffChapterGroup]
    public let riskByPath: [String: DiffRiskChapter]
    public let suppressionCountByPath: [String: Int]

    public init(
        orderedFiles: [ChangedFileModel],
        chapters: [DiffChapterGroup],
        riskByPath: [String: DiffRiskChapter],
        suppressionCountByPath: [String: Int]
    ) {
        self.orderedFiles = orderedFiles
        self.chapters = chapters
        self.riskByPath = riskByPath
        self.suppressionCountByPath = suppressionCountByPath
    }

    public func suppressionCount(for path: String) -> Int {
        suppressionCountByPath[path] ?? 0
    }

    public func riskChapter(for path: String) -> DiffRiskChapter {
        riskByPath[path] ?? DiffGuidance.classify(path: path)
    }
}

/// Pure, deterministic guided-diff classifier and lint-suppression scanner (AppKit-free).
public enum DiffGuidance {
    /// Minimum total changed files required before showing collapsible chapter headers
    /// so 1–2 file diffs remain ultra-minimal.
    public static let minimumFilesForChapters: Int = 3

    /// Returns `true` when collapsible chapter headers should be displayed.
    public static func shouldShowChapters(fileCount: Int) -> Bool {
        fileCount >= minimumFilesForChapters
    }

    /// Computes risk chapters, risk-first ordering, and per-file lint suppression counts once
    /// for a `SessionChangesModel` snapshot.
    public static func analyze(_ changes: SessionChangesModel) -> DiffGuidanceSnapshot {
        guard !changes.files.isEmpty else {
            return DiffGuidanceSnapshot(
                orderedFiles: [],
                chapters: [],
                riskByPath: [:],
                suppressionCountByPath: [:]
            )
        }
        var buckets: [DiffRiskChapter: [ChangedFileModel]] = [:]
        var riskByPath: [String: DiffRiskChapter] = [:]
        var suppressionCountByPath: [String: Int] = [:]
        riskByPath.reserveCapacity(changes.files.count)
        suppressionCountByPath.reserveCapacity(changes.files.count)

        for file in changes.files {
            let chapter = classify(file: file)
            riskByPath[file.path] = chapter
            buckets[chapter, default: []].append(file)
            let count = lintSuppressionCount(in: file)
            if count > 0 {
                suppressionCountByPath[file.path] = count
            }
        }

        let groups: [DiffChapterGroup] = DiffRiskChapter.allCases.compactMap { chapter in
            guard let list = buckets[chapter], !list.isEmpty else { return nil }
            return DiffChapterGroup(chapter: chapter, files: list)
        }
        let ordered = groups.flatMap(\.files)
        return DiffGuidanceSnapshot(
            orderedFiles: ordered,
            chapters: groups,
            riskByPath: riskByPath,
            suppressionCountByPath: suppressionCountByPath
        )
    }

    /// Classifies a changed diff file into `.highRisk`, `.coreLogic`, or `.testsAndDocs`.
    public static func classify(file: ChangedFileModel) -> DiffRiskChapter {
        classify(path: file.path)
    }

    /// Pure deterministic path classifier:
    /// - **High risk** (pinned first):
    ///   - Core rules & CI policies: `AGENTS.md`, `AGENTS.local.md`, `.github/workflows/`
    ///   - SQL / DB migrations: `migrations/`, `db.ts` (and `db.js`/`db.swift`), `*.sql`
    ///   - Auth / security / sandbox / permissions: `auth`, `secret`, `sandbox`, `entitlements`, `Info.plist`, `permissions`
    /// - **Tests & docs** (last): `test/`, `Tests/`, `__tests__/`, `*.test.*`, `*.spec.*`, `*Tests.swift`, `*.md`
    /// - **Core logic** (middle): non-test source files (`server/`, `web/src/`, `apps/`, etc.)
    public static func classify(path rawPath: String) -> DiffRiskChapter {
        let normalized = normalizePath(rawPath)
        let rawSegments = normalized.split(separator: "/").map(String.init)
        let lower = normalized.lowercased()
        let segments = rawSegments.map { $0.lowercased() }
        let basename = segments.last ?? lower
        let ext = pathExtension(of: basename)

        // 1. Explicit High-Risk rules that win even over `.md` / `.yml` / `.plist` / config files:
        if isExplicitHighRiskPath(lower: lower, segments: segments, basename: basename, ext: ext) {
            return .highRisk
        }

        // 2. Tests & Docs (checked before generic auth/sandbox token match so `test/auth.test.ts` stays in Tests & docs)
        if isTestOrDocPath(segments: segments, basename: basename, ext: ext) {
            return .testsAndDocs
        }

        // 3. Auth / security / sandbox / permissions source files
        if hasHighRiskSecurityToken(rawSegments: rawSegments, basename: basename) {
            return .highRisk
        }

        // 4. Default: Core logic (`server/`, `web/src/`, `apps/`, and other non-test source/config files)
        return .coreLogic
    }

    /// Stable risk-first ordering of changed files (`High risk` → `Core logic` → `Tests & docs`),
    /// preserving original relative order within each chapter.
    public static func orderedFiles(_ files: [ChangedFileModel]) -> [ChangedFileModel] {
        guard files.count > 1 else { return files }
        return files.enumerated()
            .sorted { lhs, rhs in
                let lc = classify(file: lhs.element).rawValue
                let rc = classify(file: rhs.element).rawValue
                if lc != rc { return lc < rc }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Groups changed files into non-empty risk-first chapters (`High risk`, `Core logic`, `Tests & docs`),
    /// preserving original relative order within each chapter.
    public static func chapters(for files: [ChangedFileModel]) -> [DiffChapterGroup] {
        guard !files.isEmpty else { return [] }
        var buckets: [DiffRiskChapter: [ChangedFileModel]] = [:]
        for file in files {
            let chapter = classify(file: file)
            buckets[chapter, default: []].append(file)
        }
        return DiffRiskChapter.allCases.compactMap { chapter in
            guard let list = buckets[chapter], !list.isEmpty else { return nil }
            return DiffChapterGroup(chapter: chapter, files: list)
        }
    }

    // MARK: - Automatic Lint Suppression Detector

    /// Substring suppression pragmas matched case-insensitively on added (`+`) diff lines.
    private static let literalSuppressionPragmas: [String] = [
        "oxlint-disable",
        "eslint-disable",
        "@ts-ignore",
        "@ts-expect-error",
        "swiftlint:disable",
        "#pragma warning disable",
    ]

    /// Counts how many added (`+`) diff lines in `file` introduce a lint/typecheck suppression pragma.
    /// Removed (`-`), context (` `), and unified diff header (`+++`) lines are ignored.
    public static func lintSuppressionCount(in file: ChangedFileModel) -> Int {
        lintSuppressionLines(in: file).count
    }

    /// Returns all added (`+`) diff lines in `file` whose comment or preprocessor directive text
    /// introduces a lint/typecheck suppression pragma.
    /// Removed (`-`), context (` `), unified diff file header (`+++ a/` / `+++ b/` / `+++ /dev/null`),
    /// and string-literal-only occurrences are ignored; valid added code lines starting with `++`
    /// (e.g. `+++i; // eslint-disable-line`) ARE scanned cleanly.
    public static func lintSuppressionLines(in file: ChangedFileModel) -> [String] {
        guard !file.binary, !file.hunks.isEmpty else { return [] }
        var matches: [String] = []
        for hunk in file.hunks {
            for rawLine in hunk.lines {
                guard rawLine.hasPrefix("+"), !isUnifiedDiffFileHeader(rawLine) else { continue }
                let addedContent = String(rawLine.dropFirst())
                if containsLintSuppressionPragma(addedContent) {
                    matches.append(addedContent)
                }
            }
        }
        return matches
    }

    /// Returns `true` if `line` contains any supported lint/type suppression pragma inside a comment
    /// (`//`, `/* ... */`, `* ...` block-comment continuation, `--`, `#`) or `#pragma` directive,
    /// ignoring occurrences embedded inside string literals.
    public static func containsLintSuppressionPragma(_ line: String) -> Bool {
        let commentText = extractCommentAndDirectiveText(from: line)
        guard !commentText.isEmpty else { return false }
        let lower = commentText.lowercased()
        for pragma in literalSuppressionPragmas where lower.contains(pragma) {
            return true
        }
        return containsWordBoundedNolint(lower)
    }

    /// Identifies unified diff file headers (`+++ b/...`, `+++ a/...`, `+++ /dev/null`) without
    /// misclassifying real added code lines like `+++i; // eslint-disable-line`.
    private static func isUnifiedDiffFileHeader(_ rawLine: String) -> Bool {
        rawLine.hasPrefix("+++ b/")
            || rawLine.hasPrefix("+++ a/")
            || rawLine == "+++ /dev/null"
    }

    /// Extracts comment & `#pragma` directive text from `line`, skipping characters inside
    /// single-quoted, double-quoted, and backtick-quoted string literals (respecting `\` escapes).
    private static func extractCommentAndDirectiveText(from line: String) -> String {
        let bytes = Array(line.utf8)
        let n = bytes.count
        guard n > 0 else { return "" }

        // Handle multi-line block comment continuation lines (`   * eslint-disable-next-line ...`)
        var firstNonWS = 0
        while firstNonWS < n && (bytes[firstNonWS] == 0x20 || bytes[firstNonWS] == 0x09) {
            firstNonWS += 1
        }
        if firstNonWS < n && bytes[firstNonWS] == 0x2A /* '*' */ {
            let afterStar = firstNonWS + 1
            if afterStar >= n || bytes[afterStar] == 0x20 || bytes[afterStar] == 0x09 || bytes[afterStar] == 0x2F /* '/' */ {
                return String(decoding: bytes[firstNonWS..<n], as: UTF8.self)
            }
        }

        var extracted: [UInt8] = []
        var activeQuote: UInt8? = nil
        var escaped = false
        var inBlockComment = false
        var i = 0

        while i < n {
            let b = bytes[i]

            if inBlockComment {
                extracted.append(b)
                if b == 0x2A /* '*' */ && i + 1 < n && bytes[i + 1] == 0x2F /* '/' */ {
                    extracted.append(0x2F)
                    extracted.append(0x20)
                    inBlockComment = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }

            if let quote = activeQuote {
                if escaped {
                    escaped = false
                } else if b == 0x5C /* '\\' */ {
                    escaped = true
                } else if b == quote {
                    activeQuote = nil
                }
                i += 1
                continue
            }

            // Outside strings & comments
            if b == 0x22 /* '"' */ || b == 0x27 /* '\'' */ || b == 0x60 /* '`' */ {
                activeQuote = b
                escaped = false
                i += 1
                continue
            }

            // Line comment `//`
            if b == 0x2F /* '/' */ && i + 1 < n && bytes[i + 1] == 0x2F /* '/' */ {
                extracted.append(contentsOf: bytes[i..<n])
                break
            }

            // Block comment `/*`
            if b == 0x2F /* '/' */ && i + 1 < n && bytes[i + 1] == 0x2A /* '*' */ {
                extracted.append(0x2F)
                extracted.append(0x2A)
                inBlockComment = true
                i += 2
                continue
            }

            // `#pragma` directive or `#` comment (Python / Shell / YAML / Ruby)
            if b == 0x23 /* '#' */ {
                extracted.append(contentsOf: bytes[i..<n])
                break
            }

            // SQL / Lua / Haskell line comment `--` (require whitespace or end after `--` so `i--` is not a comment)
            if b == 0x2D /* '-' */ && i + 1 < n && bytes[i + 1] == 0x2D /* '-' */ {
                let after = i + 2
                if after >= n || bytes[after] == 0x20 || bytes[after] == 0x09 {
                    extracted.append(contentsOf: bytes[i..<n])
                    break
                }
            }

            i += 1
        }

        return extracted.isEmpty ? "" : String(decoding: extracted, as: UTF8.self)
    }

    /// Formats a quiet singular/plural whisper label (`1 lint suppression`, `3 lint suppressions`).
    public static func lintSuppressionLabel(count: Int) -> String {
        count == 1 ? "1 lint suppression" : "\(count) lint suppressions"
    }

    // MARK: - Private Classification Helpers

    private static func normalizePath(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("./") {
            s.removeFirst(2)
        }
        while s.hasPrefix("/") {
            s.removeFirst()
        }
        return s
    }

    private static func pathExtension(of basename: String) -> String {
        guard let dot = basename.lastIndex(of: "."), dot != basename.startIndex else {
            return ""
        }
        return String(basename[basename.index(after: dot)...])
    }

    private static func isExplicitHighRiskPath(
        lower: String,
        segments: [String],
        basename: String,
        ext: String
    ) -> Bool {
        // Core repo rules & CI workflows
        if basename == "agents.md" || basename == "agents.local.md" || basename == "claude.md" {
            return true
        }
        if lower.hasPrefix(".github/workflows/") || lower.contains("/.github/workflows/") {
            return true
        }
        // SQL / DB migrations & DB entrypoint
        if segments.contains("migrations") || ext == "sql" {
            return true
        }
        if basename == "db.ts" || basename == "db.js" || basename == "db.swift" || basename == "schema.prisma" {
            return true
        }
        // Apple entitlements & Info.plist
        if ext == "entitlements" || basename == "info.plist" {
            return true
        }
        return false
    }

    private static func isTestOrDocPath(
        segments: [String],
        basename: String,
        ext: String
    ) -> Bool {
        // Test directories
        if segments.contains(where: { $0 == "test" || $0 == "tests" || $0 == "__tests__" }) {
            return true
        }
        // Test filenames (`*.test.*`, `*.spec.*`, `*Tests.swift`, `*Test.swift`)
        if basename.contains(".test.") || basename.contains(".spec.") {
            return true
        }
        if ext == "swift" && (basename.hasSuffix("tests.swift") || basename.hasSuffix("test.swift")) {
            return true
        }
        // Docs
        if ext == "md" || ext == "mdx" || ext == "rst" {
            return true
        }
        if segments.first == "docs" || segments.contains("docs") && ext == "txt" {
            return true
        }
        return false
    }

    private static func hasHighRiskSecurityToken(rawSegments: [String], basename: String) -> Bool {
        // Tokenize every segment on separators AND camelCase boundaries so `authMiddleware.ts`
        // matches `auth` while `authorBio.ts` does NOT falsely match `auth`.
        let highRiskTokens: Set<String> = [
            "auth", "oauth", "secret", "secrets", "sandbox", "entitlement", "entitlements",
            "permission", "permissions",
        ]
        for segment in rawSegments {
            for token in tokenizeIdentifier(segment) where highRiskTokens.contains(token) {
                return true
            }
        }
        // Also catch raw case-insensitive basename tokens like `info.plist` (handled above) or `entitlements`
        if basename.contains("entitlements") || basename.contains("sandbox") {
            return true
        }
        return false
    }

    /// Splits a path segment on `/`, `.`, `_`, `-`, spaces, and camelCase transitions into lowercase tokens.
    private static func tokenizeIdentifier(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var prevWasLower = false
        for ch in raw {
            if ch == "/" || ch == "." || ch == "_" || ch == "-" || ch == " " {
                if !current.isEmpty {
                    tokens.append(current.lowercased())
                    current = ""
                }
                prevWasLower = false
                continue
            }
            if ch.isUppercase && prevWasLower && !current.isEmpty {
                tokens.append(current.lowercased())
                current = String(ch)
                prevWasLower = false
            } else {
                current.append(ch)
                prevWasLower = ch.isLowercase
            }
        }
        if !current.isEmpty {
            tokens.append(current.lowercased())
        }
        return tokens
    }

    /// Matches Go/linter `nolint` pragmas (`//nolint`, `// nolint:errcheck`, `/* nolint */`) without
    /// matching arbitrary English words containing `nolint` as a substring.
    private static func containsWordBoundedNolint(_ lower: String) -> Bool {
        let needle = "nolint"
        var searchStart = lower.startIndex
        while let range = lower.range(of: needle, range: searchStart..<lower.endIndex) {
            let beforeOK: Bool = {
                guard range.lowerBound > lower.startIndex else { return true }
                let prev = lower[lower.index(before: range.lowerBound)]
                return !(prev.isLetter || prev.isNumber)
            }()
            let afterOK: Bool = {
                guard range.upperBound < lower.endIndex else { return true }
                let next = lower[range.upperBound]
                return !(next.isLetter || next.isNumber)
            }()
            if beforeOK && afterOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }
}
