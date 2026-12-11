import Foundation
import CoreGraphics
import simd

// MARK: - Modal Sheet State Models (AppKit-Free, iOS/iPadOS/visionOS Portable)

/// State for the pure-Metal Floating Liquid Glass "New Session" sheet (`⌘N`).
public struct NewSessionSheetState {
    public var isOpen: Bool
    public var folders: [String]
    public var selectedFolderIndex: Int
    public var backends: [(label: String, id: String)]
    public var selectedBackendIndex: Int
    public var modes: [(label: String, id: String)]
    public var selectedModeIndex: Int
    public var promptText: String
    public var errorMessage: String?
    public var isSubmitting: Bool
    public var folderBrowserOpen: Bool
    public var folderSearchQuery: String
    public var folderScrollY: Float
    public var folderHighlightIndex: Int
    public var browsingLocalDisk: Bool
    public var localBrowseDir: String
    public var localSubdirs: [String]

    public static let blockedLocalDirNames: Set<String> = [
        ".ssh", ".aws", ".gnupg", ".claude", ".codex", ".claude-profiles", ".kube", "Keychains", ".Trash"
    ]

    public static let defaultBackends: [(label: String, id: String)] = [
        ("Claude", "claude"),
        ("Codex", "codex"),
        ("Gemini", "antigravity")
    ]

    public static let defaultModes: [(label: String, id: String)] = [
        ("Super", "super"),
        ("Auto", "auto"),
        ("Ask", "default"),
        ("Plan", "plan")
    ]

    public init(
        isOpen: Bool = false,
        folders: [String] = [],
        selectedFolderIndex: Int = 0,
        backends: [(label: String, id: String)] = NewSessionSheetState.defaultBackends,
        selectedBackendIndex: Int = 0,
        modes: [(label: String, id: String)] = NewSessionSheetState.defaultModes,
        selectedModeIndex: Int = 2,
        promptText: String = "",
        errorMessage: String? = nil,
        isSubmitting: Bool = false,
        folderBrowserOpen: Bool = false,
        folderSearchQuery: String = "",
        folderScrollY: Float = 0,
        folderHighlightIndex: Int = 0,
        browsingLocalDisk: Bool = false,
        localBrowseDir: String = NSHomeDirectory(),
        localSubdirs: [String] = []
    ) {
        self.isOpen = isOpen
        self.folders = folders
        self.selectedFolderIndex = selectedFolderIndex
        self.backends = backends
        self.selectedBackendIndex = selectedBackendIndex
        self.modes = modes
        self.selectedModeIndex = selectedModeIndex
        self.promptText = promptText
        self.errorMessage = errorMessage
        self.isSubmitting = isSubmitting
        self.folderBrowserOpen = folderBrowserOpen
        self.folderSearchQuery = folderSearchQuery
        self.folderScrollY = folderScrollY
        self.folderHighlightIndex = folderHighlightIndex
        self.browsingLocalDisk = browsingLocalDisk
        self.localBrowseDir = localBrowseDir
        self.localSubdirs = localSubdirs
    }

    public var selectedFolder: String {
        guard !folders.isEmpty else { return "" }
        let idx = max(0, min(folders.count - 1, selectedFolderIndex))
        return folders[idx]
    }

    public var selectedBackendId: String {
        guard !backends.isEmpty else { return "claude" }
        let idx = max(0, min(backends.count - 1, selectedBackendIndex))
        return backends[idx].id
    }

    public var selectedModeId: String {
        guard !modes.isEmpty else { return "default" }
        let idx = max(0, min(modes.count - 1, selectedModeIndex))
        return modes[idx].id
    }

    public var canSubmit: Bool {
        !isSubmitting && !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public mutating func cycleFolder(delta: Int) {
        guard !folders.isEmpty else {
            selectedFolderIndex = 0
            return
        }
        let count = folders.count
        let clamped = max(0, min(count - 1, selectedFolderIndex))
        let next = ((clamped + delta) % count + count) % count
        selectedFolderIndex = next
        errorMessage = nil
    }

    public mutating func selectFolder(at index: Int) {
        guard !folders.isEmpty else {
            selectedFolderIndex = 0
            return
        }
        selectedFolderIndex = max(0, min(folders.count - 1, index))
        folderBrowserOpen = false
        folderSearchQuery = ""
        folderScrollY = 0
        errorMessage = nil
    }

    public mutating func toggleFolderBrowser() {
        folderBrowserOpen.toggle()
        if folderBrowserOpen {
            folderSearchQuery = ""
            folderScrollY = 0
            folderHighlightIndex = max(0, min(max(0, folders.count - 1), selectedFolderIndex))
            browsingLocalDisk = false
        }
    }

    public mutating func updateFolderSearch(_ next: String) {
        folderSearchQuery = next
        folderHighlightIndex = 0
        folderScrollY = 0
    }

    /// Instant fuzzy-ranked matching indices into `folders` for the inline directory browser.
    public func filteredFolderIndices() -> [Int] {
        let q = folderSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            return Array(0..<folders.count)
        }
        var scored: [(idx: Int, score: Int)] = []
        scored.reserveCapacity(min(folders.count, 64))
        for (idx, path) in folders.enumerated() {
            let leaf = (path as NSString).lastPathComponent.lowercased()
            let full = path.lowercased()
            if leaf == q {
                scored.append((idx, 1000))
            } else if leaf.hasPrefix(q) {
                scored.append((idx, 800 - min(200, leaf.count)))
            } else if leaf.contains(q) {
                scored.append((idx, 600 - min(200, leaf.count)))
            } else if full.contains(q) {
                scored.append((idx, 400 - min(200, full.count)))
            } else {
                // Subsequence match on leaf
                var qi = q.startIndex
                for ch in leaf where qi < q.endIndex {
                    if ch == q[qi] { qi = q.index(after: qi) }
                }
                if qi == q.endIndex {
                    scored.append((idx, 200 - min(150, leaf.count)))
                }
            }
        }
        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.idx < b.idx
        }
        return scored.map(\.idx)
    }

    public mutating func stepFolderHighlight(delta: Int) {
        let count = browsingLocalDisk ? localSubdirs.count : filteredFolderIndices().count
        guard count > 0 else {
            folderHighlightIndex = 0
            return
        }
        let next = max(0, min(count - 1, folderHighlightIndex + delta))
        folderHighlightIndex = next
        let rowH: Float = 30
        let listH: Float = 168
        let rowTop = Float(next) * rowH
        let rowBot = rowTop + rowH
        if rowTop < folderScrollY {
            folderScrollY = rowTop
        } else if rowBot > folderScrollY + listH {
            folderScrollY = rowBot - listH
        }
    }

    public mutating func scrollFolderBrowser(deltaY: Float) {
        let count = browsingLocalDisk ? localSubdirs.count : filteredFolderIndices().count
        let rowH: Float = 30
        let listH: Float = 168
        let maxScroll = max(0, Float(count) * rowH - listH)
        folderScrollY = max(0, min(maxScroll, folderScrollY + deltaY))
    }

    public mutating func commitHighlightedFolder() {
        if browsingLocalDisk {
            if folderHighlightIndex >= 0 && folderHighlightIndex < localSubdirs.count {
                navigateLocalDirectory(localSubdirs[folderHighlightIndex])
            } else {
                selectLocalDirectoryAsFolder(localBrowseDir)
            }
            return
        }
        let matches = filteredFolderIndices()
        guard !matches.isEmpty else {
            folderBrowserOpen = false
            return
        }
        let idx = matches[max(0, min(matches.count - 1, folderHighlightIndex))]
        selectFolder(at: idx)
    }

    public mutating func navigateLocalDirectory(_ dirPath: String) {
        let clean = (dirPath as NSString).standardizingPath
        localBrowseDir = clean
        browsingLocalDisk = true
        folderScrollY = 0
        folderHighlightIndex = 0
        localSubdirs = Self.listSafeSubdirectories(at: clean)
    }

    public mutating func selectLocalDirectoryAsFolder(_ dirPath: String) {
        let clean = (dirPath as NSString).standardizingPath
        if let existing = folders.firstIndex(of: clean) {
            selectedFolderIndex = existing
        } else {
            folders.insert(clean, at: 0)
            selectedFolderIndex = 0
        }
        browsingLocalDisk = false
        folderBrowserOpen = false
        folderSearchQuery = ""
        folderScrollY = 0
        errorMessage = nil
    }

    public static func listSafeSubdirectories(at dirPath: String) -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dirPath) else { return [] }
        var dirs: [String] = []
        dirs.reserveCapacity(min(items.count, 128))
        for name in items {
            if blockedLocalDirNames.contains(name) { continue }
            if name.hasPrefix(".") && name != ".config" { continue }
            let full = (dirPath as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
                dirs.append(full)
            }
        }
        return dirs.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public mutating func selectBackend(at index: Int) {
        guard !backends.isEmpty else {
            selectedBackendIndex = 0
            return
        }
        selectedBackendIndex = max(0, min(backends.count - 1, index))
        errorMessage = nil
    }

    public mutating func selectMode(at index: Int) {
        guard !modes.isEmpty else {
            selectedModeIndex = 0
            return
        }
        selectedModeIndex = max(0, min(modes.count - 1, index))
        errorMessage = nil
    }

    public mutating func appendPromptText(_ text: String) {
        guard !text.isEmpty else { return }
        promptText.append(text)
        errorMessage = nil
    }

    public mutating func backspacePrompt() {
        guard !promptText.isEmpty else { return }
        promptText.removeLast()
        errorMessage = nil
    }

    public mutating func reset(folders rawFolders: [String], activeCwd: String? = nil) {
        var unique: [String] = []
        unique.reserveCapacity(rawFolders.count + 1)

        if let cwd = activeCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            unique.append(cwd)
        }
        for folder in rawFolders {
            let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !unique.contains(trimmed) {
                unique.append(trimmed)
            }
        }
        if unique.isEmpty {
            let cwd = FileManager.default.currentDirectoryPath
            if !cwd.isEmpty { unique.append(cwd) }
            let home = NSHomeDirectory()
            if !home.isEmpty && !unique.contains(home) { unique.append(home) }
        }

        self.folders = unique
        if let cwd = activeCwd?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cwd.isEmpty,
           let idx = unique.firstIndex(of: cwd) {
            self.selectedFolderIndex = idx
        } else {
            self.selectedFolderIndex = 0
        }

        if backends.isEmpty {
            self.backends = Self.defaultBackends
        }
        self.selectedBackendIndex = max(0, min(backends.count - 1, selectedBackendIndex))

        if modes.isEmpty {
            self.modes = Self.defaultModes
        }
        self.selectedModeIndex = max(0, min(modes.count - 1, selectedModeIndex))

        self.promptText = ""
        self.errorMessage = nil
        self.isSubmitting = false
        self.folderBrowserOpen = false
        self.folderSearchQuery = ""
        self.folderScrollY = 0
        self.folderHighlightIndex = self.selectedFolderIndex
        self.browsingLocalDisk = false
    }
}

/// State for the pure-Metal Floating Liquid Glass "Pair Host" sheet (`⌘P`),
/// supporting editable Host URL (`https://*.ts.net` or `http://localhost:*`),
/// 6-digit pairing codes, pasted `#pair-code=<32hex>` links, and 64-hex install keys.
public struct PairHostSheetState: Equatable, Sendable {
    public enum FocusedField: Equatable, Sendable {
        case hostURL
        case code
    }

    public var isOpen: Bool
    public var hostURLText: String
    public var codeDigits: String
    public var focusedField: FocusedField
    public var statusMessage: String?
    public var isError: Bool
    public var isSubmitting: Bool

    public static let maxCodeLength: Int = 6
    public static let pairTokenLength: Int = 32
    public static let directKeyLength: Int = 64

    public init(
        isOpen: Bool = false,
        hostURLText: String = "",
        codeDigits: String = "",
        focusedField: FocusedField = .code,
        statusMessage: String? = nil,
        isError: Bool = false,
        isSubmitting: Bool = false
    ) {
        self.isOpen = isOpen
        self.hostURLText = hostURLText
        self.codeDigits = Self.sanitizeInitialSecret(codeDigits)
        self.focusedField = focusedField
        self.statusMessage = statusMessage
        self.isError = isError
        self.isSubmitting = isSubmitting
    }

    /// Returns a validated lowercase 32-hex single-use pair token when `codeDigits` holds one.
    public var parsedPairToken: String? {
        let lower = codeDigits.lowercased()
        guard lower.count == Self.pairTokenLength, Self.isASCIIHex(lower) else { return nil }
        return lower
    }

    /// Returns a validated lowercase 64-hex direct install key when `codeDigits` holds one.
    public var parsedDirectKey: String? {
        let lower = codeDigits.lowercased()
        guard lower.count == Self.directKeyLength, Self.isASCIIHex(lower) else { return nil }
        return lower
    }

    /// Returns a 6-digit numeric pairing code when `codeDigits` holds exactly 6 ASCII digits.
    public var parsedSixDigitCode: String? {
        guard codeDigits.count == Self.maxCodeLength,
              codeDigits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return codeDigits
    }

    /// True when `codeDigits` is a complete 6-digit code, 32-hex pair token, or 64-hex direct key.
    public var isComplete: Bool {
        parsedSixDigitCode != nil || parsedPairToken != nil || parsedDirectKey != nil
    }

    /// True when the sheet can be submitted (either with a complete credential, or with a valid
    /// host URL and empty code to switch/connect to a local or already-paired host).
    public var canSubmit: Bool {
        guard !isSubmitting else { return false }
        let trimmedHost = hostURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        if codeDigits.isEmpty {
            return !trimmedHost.isEmpty && SuperspaceClient.normalizeAndValidateHostURL(trimmedHost) != nil
        }
        guard isComplete else { return false }
        return trimmedHost.isEmpty || SuperspaceClient.normalizeAndValidateHostURL(trimmedHost) != nil
    }

    /// Smart input / paste handler:
    /// - Extracts both Host URL origin and 32-hex token from `#pair-code=<32hex>` links.
    /// - Extracts origin (if present) and 64-hex key from `#pair=<64hex>` links or bare 64-hex keys.
    /// - Accepts bare 32-hex tokens.
    /// - Otherwise appends printable characters to `hostURLText` when `.hostURL` is focused,
    ///   or sanitizes numeric digits (up to 6) when `.code` is focused.
    public mutating func handleInput(_ input: String) {
        guard !isSubmitting, !input.isEmpty else { return }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. `#pair-code=<32hex>` or `pair-code=<32hex>` link (extracts origin + 32-hex token)
        if let token = Self.extractPairToken(from: trimmed) {
            if let origin = Self.extractOrigin(from: trimmed) {
                hostURLText = origin
            }
            codeDigits = token
            clearErrorIfNeeded()
            return
        }

        // 2. `#pair=<64hex>` link or standalone 64-hex install key
        if let key = Self.extractDirectKey(from: trimmed) {
            if let origin = Self.extractOrigin(from: trimmed) {
                hostURLText = origin
            }
            codeDigits = key
            clearErrorIfNeeded()
            return
        }

        // 3. Standalone 32-hex token (e.g., copied directly from a QR token)
        if trimmed.count == Self.pairTokenLength && Self.isASCIIHex(trimmed) {
            codeDigits = trimmed.lowercased()
            clearErrorIfNeeded()
            return
        }

        // 4. Focused Host URL field
        if focusedField == .hostURL {
            let cleaned = String(input.filter { ch in
                !ch.isNewline && ch.unicodeScalars.allSatisfy {
                    $0.value >= 0x20 && ($0.value < 0xF700 || $0.value > 0xF8FF)
                }
            })
            guard !cleaned.isEmpty else { return }
            let trimmedClean = cleaned.trimmingCharacters(in: .whitespaces)
            let looksLikePastedHost = cleaned.count > 4 && (
                trimmedClean.contains("://") ||
                trimmedClean.lowercased().hasSuffix(".ts.net") ||
                trimmedClean.lowercased().hasPrefix("localhost") ||
                trimmedClean.hasPrefix("127.0.0.1")
            )
            if looksLikePastedHost {
                hostURLText = trimmedClean
            } else {
                hostURLText.append(cleaned)
            }
            clearErrorIfNeeded()
            return
        }

        // 5. Focused Code field: 6-digit numeric entry
        let digits = input.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return }
        if codeDigits.count > Self.maxCodeLength || !codeDigits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            codeDigits = String(digits.prefix(Self.maxCodeLength))
        } else {
            let remaining = Self.maxCodeLength - codeDigits.count
            guard remaining > 0 else { return }
            codeDigits.append(contentsOf: digits.prefix(remaining))
        }
        clearErrorIfNeeded()
    }

    /// Backward-compatible alias delegating to `handleInput(_:)`.
    public mutating func appendCharacter(_ input: String) {
        handleInput(input)
    }

    /// Deletes one character from the focused field (or clears an entire pasted 32/64-hex credential at once).
    public mutating func handleBackspace() {
        guard !isSubmitting else { return }
        switch focusedField {
        case .hostURL:
            guard !hostURLText.isEmpty else { return }
            hostURLText.removeLast()
        case .code:
            guard !codeDigits.isEmpty else { return }
            if codeDigits.count > Self.maxCodeLength || !codeDigits.allSatisfy({ $0.isASCII && $0.isNumber }) {
                codeDigits = ""
            } else {
                codeDigits.removeLast()
            }
        }
        clearErrorIfNeeded()
    }

    /// Backward-compatible alias delegating to `handleBackspace()`.
    public mutating func backspace() {
        handleBackspace()
    }

    public mutating func toggleFocusedField() {
        focusedField = (focusedField == .code) ? .hostURL : .code
    }

    public mutating func reset(hostURL: String = "") {
        hostURLText = hostURL
        codeDigits = ""
        focusedField = .code
        statusMessage = nil
        isError = false
        isSubmitting = false
    }

    // MARK: - Sanitization & Parsing Helpers

    private mutating func clearErrorIfNeeded() {
        if isError {
            statusMessage = nil
            isError = false
        }
    }

    private static func isASCIIHex(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        return s.unicodeScalars.allSatisfy { v in
            (v.value >= 48 && v.value <= 57) ||   // 0-9
            (v.value >= 65 && v.value <= 70) ||   // A-F
            (v.value >= 97 && v.value <= 102)     // a-f
        }
    }

    private static func sanitizeInitialSecret(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let token = extractPairToken(from: trimmed) { return token }
        if let key = extractDirectKey(from: trimmed) { return key }
        if trimmed.count == pairTokenLength && isASCIIHex(trimmed) { return trimmed.lowercased() }
        return String(raw.filter { $0.isASCII && $0.isNumber }.prefix(maxCodeLength))
    }

    private static let pairCodeRegex = try? NSRegularExpression(
        pattern: #"(?:^|[#?&])pair-code=([0-9a-fA-F]{32})(?:$|[^0-9a-fA-F])"#,
        options: []
    )
    private static let directKeyParamRegex = try? NSRegularExpression(
        pattern: #"(?:^|[#?&])pair=([0-9a-fA-F]{64})(?:$|[^0-9a-fA-F])"#,
        options: []
    )
    private static let standaloneKeyRegex = try? NSRegularExpression(
        pattern: #"(?:^|[^0-9a-fA-F])([0-9a-fA-F]{64})(?:$|[^0-9a-fA-F])"#,
        options: []
    )

    private static func firstCapture(_ regex: NSRegularExpression?, in text: String) -> String? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange]).lowercased()
    }

    private static func extractPairToken(from text: String) -> String? {
        firstCapture(pairCodeRegex, in: text)
    }

    private static func extractDirectKey(from text: String) -> String? {
        if let param = firstCapture(directKeyParamRegex, in: text) {
            return param
        }
        if text.count == directKeyLength && isASCIIHex(text) {
            return text.lowercased()
        }
        return firstCapture(standaloneKeyRegex, in: text)
    }

    private static func extractOrigin(from text: String) -> String? {
        guard text.contains("://"),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}

// MARK: - Modal Sheet Hit Actions & Regions

public enum ModalSheetHitAction: Equatable, Sendable {
    case dismissSheet
    case selectNewSessionFolder(Int)
    case cycleNewSessionFolder(Int)
    case toggleNewSessionFolderBrowser
    case toggleNewSessionLocalBrowse
    case navigateLocalDir(String)
    case selectLocalDirAsFolder(String)
    case selectNewSessionBackend(Int)
    case selectNewSessionMode(Int)
    case focusNewSessionPrompt
    case submitNewSession
    case focusPairHostURL
    case focusPairCode
    case submitPairCode
}

public struct ModalSheetHitRegion: Equatable, Sendable {
    public let rectPt: CGRect
    public let action: ModalSheetHitAction

    public init(rectPt: CGRect, action: ModalSheetHitAction) {
        self.rectPt = rectPt
        self.action = action
    }
}

// MARK: - Stateless Floating Liquid Glass Modal Sheet Views (`.skyTop`)

/// Pure-Metal Floating Liquid Glass modal sheets (`New Session` and `Pair Host`) rendered in `.skyTop`.
/// Quiet obsidian sci-fi aesthetic with full Dark Obsidian / Nordic Daylight parity and zero AppKit dependency.
public enum ModalSheetsView {
    /// Renders the centered Floating Liquid Glass "New Session" sheet and returns its hit regions
    /// (in back-to-front painter order matching `topHitRegion` reverse lookup) plus the prompt well rect in points.
    public static func renderNewSessionSheet(
        ctx: RenderContext,
        sheet: NewSessionSheetState,
        hostLabel: String,
        elapsedTime: Double,
        windowW: Float,
        windowH: Float
    ) -> (hitRegions: [ModalSheetHitRegion], promptFieldRectPt: CGRect?) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        var hits: [ModalSheetHitRegion] = []
        hits.reserveCapacity(24)

        // 1. Sheet geometry
        let sheetW: Float = min(540, max(364, windowW - 72))
        let hasQuickFolderChips = sheet.folders.count > 1
        let hasError = !(sheet.errorMessage ?? "").isEmpty
        let subtitle: String? = hostLabel.isEmpty ? nil : hostLabel

        let headerH: Float = subtitle != nil ? 62 : 52
        let bodyPadTop: Float = 14
        let folderBarH: Float = 34
        let browserListH: Float = sheet.folderBrowserOpen ? 196 : 0
        let folderBlockH: Float = 20 + folderBarH + (sheet.folderBrowserOpen ? (8 + browserListH) : (hasQuickFolderChips ? 32 : 0))
        let sectionGap: Float = 14
        let backendBlockH: Float = 20 + 32
        let modeBlockH: Float = 20 + 32
        let promptWellH: Float = 74
        let promptBlockH: Float = 20 + promptWellH + 12
        let errorBlockH: Float = hasError ? 24 : 0
        let footerH: Float = 54

        let sheetH: Float = headerH
            + bodyPadTop
            + folderBlockH + sectionGap
            + backendBlockH + sectionGap
            + modeBlockH + sectionGap
            + promptBlockH
            + errorBlockH
            + footerH

        // 2. Canonical Liquid Glass modal chrome (zero [⌘N] badge, zero bright host pill)
        let chrome = UIPrimitives.drawModalChrome(
            ctx: ctx,
            windowW: windowW,
            windowH: windowH,
            sheetW: sheetW,
            sheetH: sheetH,
            title: "New Session",
            subtitle: subtitle
        )
        let sheetX = chrome.sheetX
        let sheetY = chrome.sheetY
        let sheetClip = chrome.sheetClip
        let sheetBounds = CGRect(x: CGFloat(sheetX), y: CGFloat(sheetY), width: CGFloat(sheetW), height: CGFloat(sheetH))

        // Scrim outside sheet dismisses; interior non-control space preserves prompt focus; × button dismisses
        hits.append(ModalSheetHitRegion(
            rectPt: CGRect(x: 0, y: 0, width: CGFloat(windowW), height: CGFloat(windowH)),
            action: .dismissSheet
        ))
        hits.append(ModalSheetHitRegion(rectPt: sheetBounds, action: .focusNewSessionPrompt))
        hits.append(ModalSheetHitRegion(rectPt: chrome.closeRect, action: .dismissSheet))

        let padX: Float = 22
        let innerX = sheetX + padX
        let innerW = sheetW - padX * 2

        ctx.addSolidRect(
            x: sheetX + 18, y: sheetY + headerH, w: sheetW - 36, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: sheetClip
        )

        var cy = sheetY + headerH + bodyPadTop

        // 3. Folder section
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Folder", x: innerX, y: cy, clipPx: sheetClip)
        if sheet.folders.count > 1 {
            let idx = max(0, min(sheet.folders.count - 1, sheet.selectedFolderIndex))
            let counterStr = "\(idx + 1) / \(sheet.folders.count)"
            let counterW = Float(atlas.measureWidth(text: counterStr, role: .mono, sizePt: 10.2))
            ctx.drawLine(
                counterStr,
                x: innerX + innerW - counterW, y: cy + 1,
                role: .mono, sizePt: 10.2,
                color: pal.skyTextMuted, opacity: 0.66, clipPx: sheetClip
            )
        }
        cy += 20

        let browseBtnW: Float = 66
        let folderBarW = innerW - browseBtnW - 6
        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: innerX, y: cy, w: folderBarW, h: folderBarH,
            focused: sheet.folderBrowserOpen, radius: 9, clipPx: sheetClip
        )

        let caretAlphaPreview: Float = sin(elapsedTime * 5.4) > -0.22 ? 0.92 : 0.18
        if sheet.folderBrowserOpen && !sheet.browsingLocalDisk {
            let searchDisplay = sheet.folderSearchQuery.isEmpty
                ? "Filter \(sheet.folders.count) workspaces…"
                : sheet.folderSearchQuery
            let truncSearch = atlas.truncateSingleLine(
                text: searchDisplay,
                role: .regular,
                sizePt: 12.2,
                maxWidthPt: CGFloat(max(60, folderBarW - 24))
            )
            ctx.drawLine(
                truncSearch,
                x: innerX + 11, y: cy + (folderBarH - 14.5) * 0.5,
                role: .regular, sizePt: 12.2,
                color: sheet.folderSearchQuery.isEmpty ? pal.skyTextMuted : pal.skyTextPrimary,
                opacity: sheet.folderSearchQuery.isEmpty ? 0.62 : 0.96,
                clipPx: sheetClip
            )
            let caretOffset = sheet.folderSearchQuery.isEmpty
                ? Float(0)
                : Float(atlas.measureWidth(text: truncSearch, role: .regular, sizePt: 12.2)) + 1.5
            ctx.addSolidRect(
                x: innerX + 11 + caretOffset, y: cy + 8, w: 1.5, h: folderBarH - 16,
                radius: 0.75, fill: pal.skyTextPrimary, opacity: caretAlphaPreview, clipPx: sheetClip
            )
        } else {
            let rawShown = sheet.browsingLocalDisk
                ? sheet.localBrowseDir
                : (sheet.selectedFolder.isEmpty ? "Default workspace" : sheet.selectedFolder)
            let displayPath = formatDisplayPath(rawShown)
            let truncPath = atlas.truncateSingleLine(
                text: displayPath,
                role: .mono,
                sizePt: 11.8,
                maxWidthPt: CGFloat(max(60, folderBarW - 22))
            )
            ctx.drawLine(
                truncPath,
                x: innerX + 11, y: cy + (folderBarH - 14.2) * 0.5,
                role: .mono, sizePt: 11.8,
                color: pal.skyTextPrimary, opacity: 0.94, clipPx: sheetClip
            )
        }

        hits.append(ModalSheetHitRegion(
            rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(folderBarW), height: CGFloat(folderBarH)),
            action: .toggleNewSessionFolderBrowser
        ))

        let browseX = innerX + folderBarW + 6
        let browseRect = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: sheet.folderBrowserOpen ? "Done" : "Browse",
            x: browseX, y: cy, w: browseBtnW, h: folderBarH,
            tone: .neutral,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: browseRect, action: .toggleNewSessionFolderBrowser))

        if sheet.folderBrowserOpen {
            // Inline pure-Metal Directory & Workspace Browser (works over Tailscale & localhost)
            let boxY = cy + folderBarH + 8
            let boxH = browserListH
            let headerStripH: Float = 28
            let listY = boxY + headerStripH
            let listH = max(60, boxH - headerStripH)
            let isRemoteHost = hostLabel.hasSuffix(".ts.net")

            UIPrimitives.drawTextWell(
                ctx: ctx,
                x: innerX, y: boxY, w: innerW, h: boxH,
                focused: false, radius: 10, clipPx: sheetClip
            )

            // Browser top utility strip (Workspaces count / Local Mac browse toggle / Up / Use)
            var ux = innerX + 10
            let matches = sheet.filteredFolderIndices()
            let statusStr = sheet.browsingLocalDisk
                ? formatDisplayPath(sheet.localBrowseDir)
                : "\(matches.count) of \(sheet.folders.count) workspaces"
            let maxStatW: Float = isRemoteHost ? (innerW - 24) : (innerW - 148)
            ctx.drawLine(
                atlas.truncateSingleLine(text: statusStr, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(40, maxStatW))),
                x: ux, y: boxY + 7.5,
                role: .medium, sizePt: 10.5, color: pal.skyTextMuted, opacity: 0.80, clipPx: sheetClip
            )

            if !isRemoteHost {
                var rux = innerX + innerW - 8
                if sheet.browsingLocalDisk {
                    let useW: Float = 44
                    rux -= useW
                    let useRect = UIPrimitives.drawQuietButton(
                        ctx: ctx, label: "Use",
                        x: rux, y: boxY + 4, w: useW, h: 20,
                        tone: .neutral, clipPx: sheetClip
                    )
                    hits.append(ModalSheetHitRegion(rectPt: useRect, action: .selectLocalDirAsFolder(sheet.localBrowseDir)))
                    rux -= 6

                    let parentDir = (sheet.localBrowseDir as NSString).deletingLastPathComponent
                    if !parentDir.isEmpty && parentDir != sheet.localBrowseDir {
                        let upW: Float = 38
                        rux -= upW
                        let upRect = UIPrimitives.drawQuietButton(
                            ctx: ctx, label: "↑ Up",
                            x: rux, y: boxY + 4, w: upW, h: 20,
                            tone: .neutral, clipPx: sheetClip
                        )
                        hits.append(ModalSheetHitRegion(rectPt: upRect, action: .navigateLocalDir(parentDir)))
                        rux -= 6
                    }
                }
                let localW: Float = sheet.browsingLocalDisk ? 78 : 66
                rux -= localW
                let localRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: sheet.browsingLocalDisk ? "Workspaces" : "Local ~",
                    x: rux, y: boxY + 4, w: localW, h: 20,
                    tone: .neutral, clipPx: sheetClip
                )
                hits.append(ModalSheetHitRegion(rectPt: localRect, action: .toggleNewSessionLocalBrowse))
            }

            ctx.addSolidRect(
                x: innerX + 8, y: listY - 0.5, w: innerW - 16, h: 0.5,
                radius: 0, fill: pal.hairlineColor, opacity: 0.85, clipPx: sheetClip
            )

            let listClip = SIMD4<Float>(innerX * scale, listY * scale, innerW * scale, listH * scale)
            let rowH: Float = 30
            let rowCount = sheet.browsingLocalDisk ? sheet.localSubdirs.count : matches.count
            let totalH = Float(rowCount) * rowH
            let maxScroll = max(0, totalH - listH)
            let clampedScroll = max(0, min(maxScroll, sheet.folderScrollY))

            if rowCount == 0 {
                let emptyText = sheet.browsingLocalDisk ? "No subfolders in this directory" : "No matching workspaces"
                ctx.drawLine(
                    emptyText,
                    x: innerX + 12, y: listY + 14,
                    role: .regular, sizePt: 11.5, color: pal.skyTextMuted, opacity: 0.65, clipPx: listClip
                )
            } else {
                let firstIdx = max(0, Int(floor(clampedScroll / rowH)))
                let lastIdx = min(rowCount - 1, Int(ceil((clampedScroll + listH) / rowH)))
                let rowHoverFill = mixColor(SIMD4<Float>(1, 1, 1, 0.095), SIMD4<Float>(0.08, 0.12, 0.22, 0.08), pal.light)
                for rowIdx in firstIdx...lastIdx {
                    let ry = listY + Float(rowIdx) * rowH - clampedScroll
                    let isHighlighted = (rowIdx == sheet.folderHighlightIndex)
                    let fullPath = sheet.browsingLocalDisk ? sheet.localSubdirs[rowIdx] : sheet.folders[matches[rowIdx]]
                    let isCurrentSel = (!sheet.browsingLocalDisk && matches[rowIdx] == sheet.selectedFolderIndex)

                    if isHighlighted || isCurrentSel {
                        ctx.addSolidRect(
                            x: innerX + 4, y: ry + 2, w: innerW - 14, h: rowH - 4,
                            radius: 7, fill: rowHoverFill, border: .zero, borderWidth: 0,
                            opacity: isHighlighted ? 1.0 : 0.65, clipPx: listClip
                        )
                    }

                    let leaf = folderShortName(fullPath)
                    let displayFull = formatDisplayPath(fullPath)
                    let leafW = min(innerW * 0.42, Float(atlas.measureWidth(text: leaf, role: .medium, sizePt: 11.8)))
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: leaf, role: .medium, sizePt: 11.8, maxWidthPt: CGFloat(max(40, innerW * 0.42))),
                        x: innerX + 12, y: ry + 7.5,
                        role: .medium, sizePt: 11.8,
                        color: pal.skyTextPrimary, opacity: (isHighlighted || isCurrentSel) ? 0.98 : 0.88,
                        clipPx: listClip
                    )
                    let parentX = innerX + 12 + leafW + 10
                    let parentMaxW = max(30, (innerX + innerW - 18) - parentX)
                    if parentMaxW > 40 {
                        ctx.drawLine(
                            atlas.truncateSingleLine(text: displayFull, role: .mono, sizePt: 10.2, maxWidthPt: CGFloat(parentMaxW)),
                            x: parentX, y: ry + 8.5,
                            role: .mono, sizePt: 10.2,
                            color: pal.skyTextMuted, opacity: 0.62,
                            clipPx: listClip
                        )
                    }

                    let hitTop = max(listY, ry)
                    let hitBot = min(listY + listH, ry + rowH)
                    if hitBot > hitTop + 2 {
                        let rowRect = CGRect(x: CGFloat(innerX + 4), y: CGFloat(hitTop), width: CGFloat(innerW - 14), height: CGFloat(hitBot - hitTop))
                        let action: ModalSheetHitAction = sheet.browsingLocalDisk
                            ? .navigateLocalDir(fullPath)
                            : .selectNewSessionFolder(matches[rowIdx])
                        hits.append(ModalSheetHitRegion(rectPt: rowRect, action: action))
                    }
                }

                if maxScroll > 2 {
                    UIPrimitives.drawOverlayScrollbar(
                        ctx: ctx,
                        viewportX: innerX,
                        viewportY: listY,
                        viewportW: innerW,
                        viewportH: listH,
                        maxScroll: maxScroll,
                        scrollFraction: clampedScroll / max(1, maxScroll),
                        activityAlpha: 0.85,
                        clipPx: listClip
                    )
                }
            }
            ux = innerX
            _ = ux
        } else if sheet.folders.count > 1 {
            // Quiet borderless quick-pick folder chips row when browser is collapsed
            let chipY = cy + folderBarH + 8
            var chipX = innerX
            let chipIndices = visibleFolderChipIndices(count: sheet.folders.count, selected: sheet.selectedFolderIndex, maxChips: 4)
            for idx in chipIndices {
                let remainingW = (innerX + innerW) - chipX
                if remainingW < 40 { break }
                let raw = sheet.folders[idx]
                let isSelected = (idx == sheet.selectedFolderIndex)
                let chipRect = UIPrimitives.drawQuietChip(
                    ctx: ctx,
                    label: folderShortName(raw),
                    x: chipX,
                    y: chipY,
                    maxW: min(128, remainingW),
                    selected: isSelected,
                    amberAccent: false,
                    clipPx: sheetClip
                )
                hits.append(ModalSheetHitRegion(rectPt: chipRect, action: .selectNewSessionFolder(idx)))
                chipX += Float(chipRect.width) + 6
            }
        }

        cy = sheetY + headerH + bodyPadTop + folderBlockH + sectionGap

        // 4. Backend segmented control
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Backend", x: innerX, y: cy, clipPx: sheetClip)
        cy += 20

        let backendRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: sheet.backends.map(\.label),
            selectedIndex: sheet.selectedBackendIndex,
            amberIndex: nil,
            x: innerX,
            y: cy,
            w: innerW,
            h: 32,
            clipPx: sheetClip
        )
        for (idx, rect) in backendRects.enumerated() {
            hits.append(ModalSheetHitRegion(rectPt: rect, action: .selectNewSessionBackend(idx)))
        }

        cy += 32 + sectionGap

        // 5. Mode segmented control (Super lifts with subtle warm amber; Auto / Ask / Plan in monochrome)
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Mode", x: innerX, y: cy, clipPx: sheetClip)
        cy += 20

        let superIndex = sheet.modes.firstIndex(where: { $0.id == "super" })
        let modeRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: sheet.modes.map(\.label),
            selectedIndex: sheet.selectedModeIndex,
            amberIndex: superIndex,
            x: innerX,
            y: cy,
            w: innerW,
            h: 32,
            clipPx: sheetClip
        )
        for (idx, rect) in modeRects.enumerated() {
            hits.append(ModalSheetHitRegion(rectPt: rect, action: .selectNewSessionMode(idx)))
        }

        cy += 32 + sectionGap

        // 6. Prompt text well (neutral monochrome focus hairline)
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Prompt", x: innerX, y: cy, clipPx: sheetClip)
        cy += 20

        let promptRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: CGFloat(promptWellH))
        let promptClip = SIMD4<Float>(innerX * scale, cy * scale, innerW * scale, promptWellH * scale)

        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: innerX, y: cy, w: innerW, h: promptWellH,
            focused: !sheet.isSubmitting && !sheet.folderBrowserOpen, radius: 10, clipPx: sheetClip
        )

        let caretAlpha: Float = (!sheet.folderBrowserOpen && sin(elapsedTime * 5.4) > -0.22) ? 0.92 : 0.0
        let textX = innerX + 12
        let textY = cy + 12
        let textMaxW = CGFloat(max(60, innerW - 26))

        if sheet.promptText.isEmpty {
            ctx.drawLine(
                "What should the agent work on?",
                x: textX + 3, y: textY,
                role: .regular, sizePt: 13.5,
                color: pal.skyTextMuted, opacity: 0.60, clipPx: promptClip
            )
            if !sheet.isSubmitting {
                ctx.addSolidRect(
                    x: textX, y: textY + 0.5, w: 1.5, h: 16, radius: 0.75,
                    fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: promptClip
                )
            }
        } else {
            let allLines = atlas.wrapLines(
                text: sheet.promptText,
                role: .regular,
                sizePt: 13.5,
                maxWidthPt: textMaxW,
                maxLines: 12
            )
            let visibleLines = Array(allLines.suffix(3))
            let lineH: Float = 18
            for (li, line) in visibleLines.enumerated() {
                ctx.drawLine(
                    line,
                    x: textX, y: textY + Float(li) * lineH,
                    role: .regular, sizePt: 13.5,
                    color: pal.skyTextPrimary, opacity: 0.98, clipPx: promptClip
                )
            }
            if !sheet.isSubmitting {
                let lastLine = visibleLines.last ?? ""
                let lastLineW = Float(atlas.measureWidth(text: lastLine, role: .regular, sizePt: 13.5))
                let caretX = min(innerX + innerW - 12, textX + lastLineW + 1.5)
                let caretY = textY + Float(max(0, visibleLines.count - 1)) * lineH + 0.5
                ctx.addSolidRect(
                    x: caretX, y: caretY, w: 1.5, h: 16, radius: 0.75,
                    fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: promptClip
                )
            }
        }
        hits.append(ModalSheetHitRegion(rectPt: promptRect, action: .focusNewSessionPrompt))

        cy += promptWellH + 10

        // 7. Optional inline validation / submission error
        if let err = sheet.errorMessage, !err.isEmpty {
            let truncErr = atlas.truncateSingleLine(text: err, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(innerW))
            ctx.drawLine(
                truncErr,
                x: innerX + 2, y: cy,
                role: .medium, sizePt: 11.2,
                color: pal.badRose, opacity: 0.96, clipPx: sheetClip
            )
        }

        // 8. Clean footer: Cancel + Monochrome Primary CTA (zero shortcut legend)
        let footerY = sheetY + sheetH - footerH
        ctx.addSolidRect(
            x: sheetX + 18, y: footerY, w: sheetW - 36, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 0.90, clipPx: sheetClip
        )

        let ctaLabel = sheet.isSubmitting ? "Starting…" : "Start Session"
        let ctaW = max(112, Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12)) + 28)
        let cancelW: Float = 76
        let btnH: Float = 30
        let btnY = footerY + (footerH - btnH) * 0.5

        let ctaX = innerX + innerW - ctaW
        let cancelX = ctaX - cancelW - 8

        let cancelRect = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Cancel",
            x: cancelX, y: btnY, w: cancelW, h: btnH,
            tone: .neutral,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: cancelRect, action: .dismissSheet))

        let ctaRect = UIPrimitives.drawPrimaryButton(
            ctx: ctx,
            label: ctaLabel,
            x: ctaX, y: btnY, w: ctaW, h: btnH,
            enabled: sheet.canSubmit,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: ctaRect, action: .submitNewSession))

        return (hitRegions: hits, promptFieldRectPt: promptRect)
    }

    /// Renders the centered Floating Liquid Glass "Pair Host" sheet (Host URL + 6-digit code / pair link / key)
    /// and returns its hit regions plus the active input rect in points.
    public static func renderPairHostSheet(
        ctx: RenderContext,
        sheet: PairHostSheetState,
        hostURLString: String,
        elapsedTime: Double,
        windowW: Float,
        windowH: Float
    ) -> (hitRegions: [ModalSheetHitRegion], promptFieldRectPt: CGRect?) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        var hits: [ModalSheetHitRegion] = []
        hits.reserveCapacity(14)

        // 1. Sheet geometry
        let hasStatus = !(sheet.statusMessage ?? "").isEmpty
        let sheetW: Float = min(476, max(356, windowW - 72))
        let headerH: Float = 52
        let bodyPadTop: Float = 16
        let hostWellH: Float = 36
        let hostSectionH: Float = 20 + hostWellH + 20   // label + URL well + paste hint
        let sectionGap: Float = 14
        let codeH: Float = 54
        let codeSectionH: Float = 20 + codeH            // label + 6 cells or token pill
        let statusBlockH: Float = hasStatus ? 26 : 0
        let bodyPadBottom: Float = 16
        let footerH: Float = 54

        let sheetH: Float = headerH
            + bodyPadTop
            + hostSectionH
            + sectionGap
            + codeSectionH
            + statusBlockH
            + bodyPadBottom
            + footerH

        // 2. Canonical Liquid Glass modal chrome (zero [⌘P] badge)
        let chrome = UIPrimitives.drawModalChrome(
            ctx: ctx,
            windowW: windowW,
            windowH: windowH,
            sheetW: sheetW,
            sheetH: sheetH,
            title: "Pair Host",
            subtitle: nil
        )
        let sheetX = chrome.sheetX
        let sheetY = chrome.sheetY
        let sheetClip = chrome.sheetClip
        let sheetBounds = CGRect(x: CGFloat(sheetX), y: CGFloat(sheetY), width: CGFloat(sheetW), height: CGFloat(sheetH))

        hits.append(ModalSheetHitRegion(
            rectPt: CGRect(x: 0, y: 0, width: CGFloat(windowW), height: CGFloat(windowH)),
            action: .dismissSheet
        ))
        hits.append(ModalSheetHitRegion(
            rectPt: sheetBounds,
            action: sheet.focusedField == .hostURL ? .focusPairHostURL : .focusPairCode
        ))
        hits.append(ModalSheetHitRegion(rectPt: chrome.closeRect, action: .dismissSheet))

        let padX: Float = 22
        let innerX = sheetX + padX
        let innerW = sheetW - padX * 2

        let errorBorder = SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.68)
        let caretAlpha: Float = sin(elapsedTime * 5.4) > -0.22 ? 0.92 : 0.20

        ctx.addSolidRect(
            x: sheetX + 18, y: sheetY + headerH, w: sheetW - 36, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: sheetClip
        )

        var cy = sheetY + headerH + bodyPadTop

        // 3. Section 1: Editable Host URL input well
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Host URL", x: innerX, y: cy, clipPx: sheetClip)
        let scopeHint = "Tailscale .ts.net or localhost"
        let scopeHintW = Float(atlas.measureWidth(text: scopeHint, role: .regular, sizePt: 10.2))
        ctx.drawLine(
            scopeHint,
            x: innerX + innerW - scopeHintW, y: cy + 1,
            role: .regular, sizePt: 10.2,
            color: pal.skyTextMuted, opacity: 0.62, clipPx: sheetClip
        )
        cy += 20

        let hostWellRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: CGFloat(hostWellH))
        let hostWellClip = SIMD4<Float>((innerX + 8) * scale, cy * scale, (innerW - 16) * scale, hostWellH * scale)
        let hostFocused = (sheet.focusedField == .hostURL && !sheet.isSubmitting)

        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: innerX, y: cy, w: innerW, h: hostWellH,
            focused: hostFocused, radius: 9, clipPx: sheetClip
        )
        if sheet.isError && hostFocused {
            ctx.addSolidRect(
                x: innerX, y: cy, w: innerW, h: hostWellH, radius: 9,
                fill: .zero, border: errorBorder, borderWidth: 0.9,
                opacity: 1.0, clipPx: sheetClip
            )
        }

        let hostTextX = innerX + 12
        let hostTextY = cy + (hostWellH - 14.2) * 0.5
        let hostAvailW = max(60, innerW - 26)
        if sheet.hostURLText.isEmpty {
            let placeholder = hostURLString.isEmpty ? "https://my-mac.tailnet.ts.net" : hostURLString
            let truncPlaceholder = atlas.truncateSingleLine(
                text: placeholder, role: .mono, sizePt: 11.8, maxWidthPt: CGFloat(hostAvailW)
            )
            ctx.drawLine(
                truncPlaceholder,
                x: hostTextX + (hostFocused ? 3.5 : 0), y: hostTextY,
                role: .mono, sizePt: 11.8,
                color: pal.skyTextMuted, opacity: 0.62, clipPx: hostWellClip
            )
            if hostFocused {
                ctx.addSolidRect(
                    x: hostTextX, y: cy + 9, w: 1.5, h: 18, radius: 0.75,
                    fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: hostWellClip
                )
            }
        } else {
            // Keep the right end (caret) visible when typing a long URL
            let fullW = Float(atlas.measureWidth(text: sheet.hostURLText, role: .mono, sizePt: 11.8))
            let scrollOffset = max(0, fullW - (hostAvailW - 4))
            ctx.drawLine(
                sheet.hostURLText,
                x: hostTextX - scrollOffset, y: hostTextY,
                role: .mono, sizePt: 11.8,
                color: pal.skyTextPrimary, opacity: 0.98, clipPx: hostWellClip
            )
            if hostFocused {
                let caretX = min(innerX + innerW - 12, hostTextX + fullW - scrollOffset + 1.5)
                ctx.addSolidRect(
                    x: caretX, y: cy + 9, w: 1.5, h: 18, radius: 0.75,
                    fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: hostWellClip
                )
            }
        }
        hits.append(ModalSheetHitRegion(rectPt: hostWellRect, action: .focusPairHostURL))

        cy += hostWellH + 6
        let pasteHint = atlas.truncateSingleLine(
            text: "Paste a #pair-code link to auto-fill both",
            role: .regular, sizePt: 10.4, maxWidthPt: CGFloat(innerW)
        )
        ctx.drawLine(
            pasteHint,
            x: innerX + 2, y: cy,
            role: .regular, sizePt: 10.4,
            color: pal.skyTextMuted, opacity: 0.68, clipPx: sheetClip
        )
        cy += 14 + sectionGap

        // 4. Section 2: Pairing code or link
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Pairing code or link", x: innerX, y: cy, clipPx: sheetClip)
        let optHint = "Optional if already paired"
        let optHintW = Float(atlas.measureWidth(text: optHint, role: .regular, sizePt: 10.2))
        ctx.drawLine(
            optHint,
            x: innerX + innerW - optHintW, y: cy + 1,
            role: .regular, sizePt: 10.2,
            color: pal.skyTextMuted, opacity: 0.62, clipPx: sheetClip
        )
        cy += 20

        let codeFocused = (sheet.focusedField == .code && !sheet.isSubmitting)
        let isDigitCellsMode = sheet.codeDigits.count <= PairHostSheetState.maxCodeLength
            && sheet.codeDigits.allSatisfy { $0.isASCII && $0.isNumber }

        let activeMonoBorder = mixColor(
            SIMD4<Float>(1, 1, 1, 0.36),
            SIMD4<Float>(0.10, 0.15, 0.25, 0.38),
            pal.light
        )
        let codeSectionRect: CGRect

        if isDigitCellsMode {
            // Six sculpted monochrome digit cells (`0 0 0  ·  0 0 0`, zero electric blue)
            let cellCount = PairHostSheetState.maxCodeLength
            let cellGap: Float = 8
            let midGroupGap: Float = 14
            let maxTotalW = innerW - 8
            let cellW = min(50, floor((maxTotalW - cellGap * 4 - midGroupGap) / Float(cellCount)))
            let totalCellsW = cellW * Float(cellCount) + cellGap * 4 + midGroupGap
            let cellsStartX = sheetX + (sheetW - totalCellsW) * 0.5
            let cellsY = cy

            let digits = Array(sheet.codeDigits.prefix(cellCount))
            let activeCellIndex = min(digits.count, cellCount - 1)

            let emptyCellFill = mixColor(SIMD4<Float>(0.012, 0.016, 0.028, 0.50), SIMD4<Float>(1, 1, 1, 0.64), pal.light)
            let activeCellFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(1, 1, 1, 0.84), pal.light)
            let filledCellFill = mixColor(SIMD4<Float>(1, 1, 1, 0.12), SIMD4<Float>(1, 1, 1, 0.90), pal.light)
            let unfocusedCellBorder = mixColor(SIMD4<Float>(1, 1, 1, 0.11), SIMD4<Float>(0.08, 0.12, 0.22, 0.12), pal.light)
            let filledCellBorder = mixColor(SIMD4<Float>(1, 1, 1, 0.22), SIMD4<Float>(0.08, 0.12, 0.22, 0.20), pal.light)

            var curX = cellsStartX
            for i in 0..<cellCount {
                if i == 3 {
                    let dotX = curX + (midGroupGap - cellGap) * 0.5 - 2
                    ctx.addSolidRect(
                        x: dotX, y: cellsY + codeH * 0.5 - 2, w: 4, h: 4, radius: 2,
                        fill: pal.skyTextMuted, opacity: 0.34, clipPx: sheetClip
                    )
                    curX += midGroupGap - cellGap
                }

                let isFilled = i < digits.count
                let isActive = codeFocused && (
                    (i == digits.count && digits.count < cellCount)
                    || (digits.count == cellCount && i == activeCellIndex && sheet.isError)
                )

                let cellFill: SIMD4<Float> = isFilled ? filledCellFill : (isActive ? activeCellFill : emptyCellFill)
                let cellBorder: SIMD4<Float> = (sheet.isError && codeFocused)
                    ? errorBorder
                    : (isActive ? activeMonoBorder : (isFilled ? filledCellBorder : unfocusedCellBorder))
                let borderW: Float = (isActive || (sheet.isError && codeFocused)) ? 0.95 : 0.6

                ctx.addSolidRect(
                    x: curX, y: cellsY, w: cellW, h: codeH, radius: 11,
                    fill: cellFill, border: cellBorder, borderWidth: borderW,
                    opacity: 1.0, clipPx: sheetClip
                )

                if isFilled {
                    let ch = String(digits[i])
                    let dw = Float(atlas.measureWidth(text: ch, role: .monoMedium, sizePt: 22.0))
                    ctx.drawLine(
                        ch,
                        x: curX + (cellW - dw) * 0.5,
                        y: cellsY + 14.5,
                        role: .monoMedium, sizePt: 22.0,
                        color: pal.skyTextPrimary, opacity: 1.0, clipPx: sheetClip
                    )
                } else if isActive {
                    ctx.addSolidRect(
                        x: curX + (cellW - 1.6) * 0.5,
                        y: cellsY + 16,
                        w: 1.6, h: 22, radius: 0.8,
                        fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: sheetClip
                    )
                } else {
                    ctx.addSolidRect(
                        x: curX + (cellW - 10) * 0.5,
                        y: cellsY + codeH - 13,
                        w: 10, h: 1.5, radius: 0.75,
                        fill: pal.skyTextMuted, opacity: 0.24, clipPx: sheetClip
                    )
                }

                curX += cellW + cellGap
            }

            codeSectionRect = CGRect(
                x: CGFloat(cellsStartX),
                y: CGFloat(cellsY),
                width: CGFloat(totalCellsW),
                height: CGFloat(codeH)
            )
            hits.append(ModalSheetHitRegion(rectPt: codeSectionRect, action: .focusPairCode))
        } else {
            // Sleek single token pill for pasted 32-hex pair tokens or 64-hex install keys
            codeSectionRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: CGFloat(codeH))
            let tokenFill = mixColor(
                SIMD4<Float>(pal.goodGreen.x, pal.goodGreen.y, pal.goodGreen.z, 0.14),
                SIMD4<Float>(pal.goodGreen.x, pal.goodGreen.y, pal.goodGreen.z, 0.10),
                pal.light
            )
            let tokenBorder = sheet.isError
                ? errorBorder
                : (codeFocused ? activeMonoBorder : pal.hairlineColor)

            ctx.addSolidRect(
                x: innerX, y: cy, w: innerW, h: codeH, radius: 11,
                fill: tokenFill, border: tokenBorder, borderWidth: codeFocused ? 0.95 : 0.7,
                opacity: 1.0, clipPx: sheetClip
            )

            let badgeTitle: String
            if sheet.parsedPairToken != nil {
                badgeTitle = "Pair token ready (32 hex)"
            } else if sheet.parsedDirectKey != nil {
                badgeTitle = "Install key ready (64 hex)"
            } else {
                badgeTitle = "Credential ready (\(sheet.codeDigits.count) chars)"
            }

            let dotY = cy + 15.5
            ctx.addSolidRect(
                x: innerX + 14, y: dotY, w: 7, h: 7, radius: 3.5,
                fill: pal.goodGreen, opacity: 0.96, clipPx: sheetClip
            )
            ctx.drawLine(
                badgeTitle,
                x: innerX + 28, y: cy + 11,
                role: .semibold, sizePt: 12.6,
                color: pal.skyTextPrimary, opacity: 0.98, clipPx: sheetClip
            )

            let masked = "\(sheet.codeDigits.prefix(8))••••••••\(sheet.codeDigits.suffix(6))  ·  ⌫ to clear"
            let truncMasked = atlas.truncateSingleLine(
                text: masked, role: .mono, sizePt: 10.4, maxWidthPt: CGFloat(max(60, innerW - 42))
            )
            ctx.drawLine(
                truncMasked,
                x: innerX + 28, y: cy + 30.5,
                role: .mono, sizePt: 10.4,
                color: pal.skyTextMuted, opacity: 0.84, clipPx: sheetClip
            )
            hits.append(ModalSheetHitRegion(rectPt: codeSectionRect, action: .focusPairCode))
        }

        // 5. Optional status / error line
        if let msg = sheet.statusMessage, !msg.isEmpty {
            let truncMsg = atlas.truncateSingleLine(text: msg, role: .medium, sizePt: 11.4, maxWidthPt: CGFloat(innerW))
            let msgW = Float(atlas.measureWidth(text: truncMsg, role: .medium, sizePt: 11.4))
            let msgColor: SIMD4<Float> = sheet.isError ? pal.badRose : pal.goodGreen
            ctx.drawLine(
                truncMsg,
                x: sheetX + (sheetW - msgW) * 0.5,
                y: cy + codeH + 12,
                role: .medium, sizePt: 11.4,
                color: msgColor, opacity: 0.96, clipPx: sheetClip
            )
        }

        // 6. Clean footer: Cancel + Monochrome Primary CTA (zero shortcut legend)
        let footerY = sheetY + sheetH - footerH
        ctx.addSolidRect(
            x: sheetX + 18, y: footerY, w: sheetW - 36, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 0.90, clipPx: sheetClip
        )

        let hasSecret = !sheet.codeDigits.isEmpty
        let ctaLabel: String
        if sheet.isSubmitting {
            ctaLabel = hasSecret ? "Pairing…" : "Connecting…"
        } else {
            ctaLabel = hasSecret ? "Pair & Connect" : "Connect"
        }
        let ctaW = max(96, Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12)) + 28)
        let cancelW: Float = 76
        let btnH: Float = 30
        let btnY = footerY + (footerH - btnH) * 0.5

        let ctaX = innerX + innerW - ctaW
        let cancelX = ctaX - cancelW - 8

        let cancelRect = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Cancel",
            x: cancelX, y: btnY, w: cancelW, h: btnH,
            tone: .neutral,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: cancelRect, action: .dismissSheet))

        let ctaReady = sheet.canSubmit || (!sheet.isSubmitting && !hasSecret && !hostURLString.isEmpty)
        let ctaRect = UIPrimitives.drawPrimaryButton(
            ctx: ctx,
            label: ctaLabel,
            x: ctaX, y: btnY, w: ctaW, h: btnH,
            enabled: ctaReady,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: ctaRect, action: .submitPairCode))

        let activeRect = sheet.focusedField == .hostURL ? hostWellRect : codeSectionRect
        return (hitRegions: hits, promptFieldRectPt: activeRect)
    }

    // MARK: - Path Formatting Helpers

    private static func formatDisplayPath(_ rawPath: String) -> String {
        let home = NSHomeDirectory()
        if !home.isEmpty && rawPath == home {
            return "~"
        }
        if !home.isEmpty && rawPath.hasPrefix(home + "/") {
            return "~" + rawPath.dropFirst(home.count)
        }
        return rawPath
    }

    private static func folderShortName(_ rawPath: String) -> String {
        let home = NSHomeDirectory()
        if !home.isEmpty && rawPath == home {
            return "~"
        }
        let url = URL(fileURLWithPath: rawPath)
        let last = url.lastPathComponent
        return last.isEmpty ? rawPath : last
    }

    private static func visibleFolderChipIndices(count: Int, selected: Int, maxChips: Int) -> [Int] {
        guard count > 0, maxChips > 0 else { return [] }
        if count <= maxChips {
            return Array(0..<count)
        }
        let clamped = max(0, min(count - 1, selected))
        let start = max(0, min(count - maxChips, clamped - 1))
        return Array(start..<(start + maxChips))
    }
}
